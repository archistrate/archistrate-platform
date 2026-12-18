#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Invoke a kagent Agent AS a given Keycloak user, to test per-user behaviour
# (user-token-passthrough agents, IDENTITIES.md §7.6 Pattern A).
#
# 1. Signs the user in through the `kagent` client's authorization-code flow
#    (the same ID token oauth2-proxy forwards from the browser: aud=kagent,
#    realm roles in `groups`), by posting the Keycloak login form.
# 2. Port-forwards kagent-controller:8083 and sends one A2A 1.0 `SendMessage`
#    to /agents/<namespace>/<agent> with that token. The controller identifies
#    the user from it (trusted-proxy) and forwards it to the agent runtime.
#    NOTE: the port-forward bypasses agentgateway's `kagent-user` check on the
#    UI path; the controller and every downstream check still apply.
# 3. Prints the agent's reply (or the error).
#
# Usage:
#   AGENT_USER_PASSWORD=... scripts/kagent/invoke-agent-as.sh <namespace>/<agent> <username> "<message>"
#   (prompts for the password when AGENT_USER_PASSWORD is unset)
# Env: KUBECONFIG (honoured), ISSUER (default https://iam.kind.archistrate.dev/realms/platform),
#      REDIRECT_URI (default https://kagent.kind.archistrate.dev/oauth2/callback), SHOW_CLAIMS=1,
#      AGENT_TIMEOUT (seconds to wait for the reply, default 300)
# An agent turn (model + tool calls) often takes one to several minutes;
# progress goes to stderr, the reply to stdout.
# Requires: kubectl, curl, jq; cluster access to read Secret keycloak/kagent-oidc-client.
# ---------------------------------------------------------------------------
set -euo pipefail

[[ $# -eq 3 && "$1" == */* ]] || { sed -n '/^# Usage:/,/^# Env:/p' "$0" | sed 's/^# \{0,1\}//' | head -n -1; exit 2; }
AGENT_NS="${1%%/*}"; AGENT="${1#*/}"; USERNAME="$2"; MESSAGE="$3"
ISSUER="${ISSUER:-https://iam.kind.archistrate.dev/realms/platform}"
REDIRECT_URI="${REDIRECT_URI:-https://kagent.kind.archistrate.dev/oauth2/callback}"
for c in kubectl curl jq; do command -v "$c" >/dev/null 2>&1 || { echo "Error: $c is required."; exit 1; }; done
if [[ -z "${KUBECONFIG:-}" && -f "$HOME/.kube/config_kind" ]]; then export KUBECONFIG="$HOME/.kube/config_kind"; fi
AGENT_TIMEOUT="${AGENT_TIMEOUT:-300}"
log() { echo "==> $*" >&2; }
kubectl --request-timeout=10s -n keycloak get secret kagent-oidc-client -o name >/dev/null \
  || { echo "Error: cannot read keycloak/kagent-oidc-client (KUBECONFIG=${KUBECONFIG:-default}; e.g. export KUBECONFIG=~/.kube/config-remote)"; exit 1; }
if [[ -z "${AGENT_USER_PASSWORD:-}" ]]; then read -r -s -p "Password for $USERNAME (input hidden): " AGENT_USER_PASSWORD; echo >&2; fi
CURL=(curl -sS); [[ "$ISSUER" == https://*.kind.archistrate.dev/* ]] && CURL+=(-k)

TMP="$(mktemp -d)"; chmod 700 "$TMP"; PF_PID=""
cleanup() { [[ -n "$PF_PID" ]] && kill "$PF_PID" 2>/dev/null; rm -rf "$TMP"; }
trap cleanup EXIT

# --- 1. user token via the kagent client (authorization code) ----------------
log "Signing in $USERNAME via the kagent client ($ISSUER)"
CLIENT_SECRET="$(kubectl -n keycloak get secret kagent-oidc-client -o jsonpath='{.data.client-secret}' | base64 -d)"
page="$("${CURL[@]}" -c "$TMP/jar" -b "$TMP/jar" -G "$ISSUER/protocol/openid-connect/auth" \
  --data-urlencode client_id=kagent --data-urlencode response_type=code --data-urlencode "redirect_uri=$REDIRECT_URI" \
  --data-urlencode "scope=openid profile email microprofile-jwt" --data-urlencode state=invoke)"
action="$(grep -o '<form[^>]*action="[^"]*"' <<<"$page" | head -1 | sed -E 's/.*action="([^"]*)".*/\1/; s/&amp;/\&/g' || true)"
[[ -n "$action" ]] || { echo "Error: no Keycloak login form (issuer reachable?)"; exit 1; }
redirect="$("${CURL[@]}" -c "$TMP/jar" -b "$TMP/jar" -o /dev/null -w '%{redirect_url}' "$action" \
  --data-urlencode "username=$USERNAME" --data-urlencode "password=$AGENT_USER_PASSWORD" -d credentialId=)"
code="$(sed -nE 's/.*[?&]code=([^&]*).*/\1/p' <<<"$redirect")"
[[ -n "$code" ]] || { echo "Error: login failed for $USERNAME (wrong password, or a required action is pending)"; exit 1; }
TOKEN="$("${CURL[@]}" "$ISSUER/protocol/openid-connect/token" -d grant_type=authorization_code -d client_id=kagent \
  --data-urlencode "client_secret=$CLIENT_SECRET" --data-urlencode "redirect_uri=$REDIRECT_URI" -d "code=$code" | jq -r '.id_token // empty')"
[[ -n "$TOKEN" ]] || { echo "Error: token exchange failed"; exit 1; }
if [[ "${SHOW_CLAIMS:-0}" == "1" ]]; then
  payload="$(cut -d. -f2 <<<"$TOKEN" | tr '_-' '/+')"; while (( ${#payload} % 4 )); do payload+="="; done
  base64 -d <<<"$payload" 2>/dev/null | jq -c '{sub, preferred_username, aud, groups}' >&2
fi

# --- 2. A2A SendMessage through a port-forward ---------------------------------
PORT="$(( 20000 + RANDOM % 20000 ))"
log "Port-forwarding kagent-system/kagent-controller:8083 -> 127.0.0.1:$PORT"
kubectl -n kagent-system port-forward svc/kagent-controller "$PORT:8083" >"$TMP/pf.log" 2>&1 & PF_PID=$!
ready=0
for _ in $(seq 1 20); do curl -s -o /dev/null "http://127.0.0.1:$PORT/" && { ready=1; break; }; sleep 0.5; done
(( ready )) || { echo "Error: port-forward did not come up:"; cat "$TMP/pf.log"; exit 1; }
body="$(jq -cn --arg t "$MESSAGE" --arg m "$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')" \
  '{jsonrpc:"2.0",id:1,method:"SendMessage",params:{message:{messageId:$m,role:"ROLE_USER",parts:[{text:$t}]}}}')"
log "Sent to $AGENT_NS/$AGENT; waiting for the reply (up to ${AGENT_TIMEOUT}s, often 1-3 min)..."
START=$SECONDS
resp="$(curl -sS --max-time "$AGENT_TIMEOUT" -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' -H 'A2A-Version: 1.0' \
  "http://127.0.0.1:$PORT/agents/$AGENT_NS/$AGENT" -d "$body")"

# --- 3. reply -------------------------------------------------------------------
log "Reply after $(( SECONDS - START ))s"
if [[ -n "$(jq -r '.error // empty' <<<"$resp")" ]]; then
  echo "A2A error: $(jq -c '.error' <<<"$resp")"; exit 1
fi
state="$(jq -r '.result.task.status.state // .result.message.role // "unknown"' <<<"$resp")"
echo "[$USERNAME -> $AGENT_NS/$AGENT] $state"
jq -r '[.result.task.artifacts[]?.parts[]?.text, .result.task.status.message.parts[]?.text, .result.message.parts[]?.text]
       | map(select(. != null)) | join("\n")' <<<"$resp"
