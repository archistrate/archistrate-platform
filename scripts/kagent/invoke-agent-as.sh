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
# Sign-in and port-forward: lib-kagent-user.sh (shared with sessions-as.sh).
# ---------------------------------------------------------------------------
set -euo pipefail

[[ $# -eq 3 && "$1" == */* ]] || { sed -n '/^# Usage:/,/^# Env:/p' "$0" | sed 's/^# \{0,1\}//' | head -n -1; exit 2; }
AGENT_NS="${1%%/*}"; AGENT="${1#*/}"; USERNAME="$2"; MESSAGE="$3"
# shellcheck source-path=SCRIPTDIR source=lib-kagent-user.sh
source "$(dirname "$0")/lib-kagent-user.sh"
kagent_user_preflight
AGENT_TIMEOUT="${AGENT_TIMEOUT:-300}"
log() { echo "==> $*" >&2; }
if [[ -z "${AGENT_USER_PASSWORD:-}" ]]; then read -r -s -p "Password for $USERNAME (input hidden): " AGENT_USER_PASSWORD; echo >&2; fi

KAGENT_TMP="$(mktemp -d)"; chmod 700 "$KAGENT_TMP"
cleanup() { [[ -n "$KAGENT_PF_PID" ]] && kill "$KAGENT_PF_PID" 2>/dev/null; rm -rf "$KAGENT_TMP"; }
trap cleanup EXIT

# --- 1. user token via the kagent client (authorization code) ----------------
kagent_user_signin "$USERNAME" "$AGENT_USER_PASSWORD"
TOKEN="$KAGENT_TOKEN"
if [[ "${SHOW_CLAIMS:-0}" == "1" ]]; then
  payload="$(cut -d. -f2 <<<"$TOKEN" | tr '_-' '/+')"; while (( ${#payload} % 4 )); do payload+="="; done
  base64 -d <<<"$payload" 2>/dev/null | jq -c '{sub, preferred_username, aud, groups}' >&2
fi

# --- 2. A2A SendMessage through a port-forward ---------------------------------
kagent_port_forward
body="$(jq -cn --arg t "$MESSAGE" --arg m "$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')" \
  '{jsonrpc:"2.0",id:1,method:"SendMessage",params:{message:{messageId:$m,role:"ROLE_USER",parts:[{text:$t}]}}}')"
log "Sent to $AGENT_NS/$AGENT; waiting for the reply (up to ${AGENT_TIMEOUT}s, often 1-3 min)..."
START=$SECONDS
resp="$(curl -sS --max-time "$AGENT_TIMEOUT" -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' -H 'A2A-Version: 1.0' \
  "$KAGENT_URL/agents/$AGENT_NS/$AGENT" -d "$body")"

# --- 3. reply -------------------------------------------------------------------
log "Reply after $(( SECONDS - START ))s"
if [[ -n "$(jq -r '.error // empty' <<<"$resp")" ]]; then
  echo "A2A error: $(jq -c '.error' <<<"$resp")"; exit 1
fi
state="$(jq -r '.result.task.status.state // .result.message.role // "unknown"' <<<"$resp")"
echo "[$USERNAME -> $AGENT_NS/$AGENT] $state"
jq -r '[.result.task.artifacts[]?.parts[]?.text, .result.task.status.message.parts[]?.text, .result.message.parts[]?.text]
       | map(select(. != null)) | join("\n")' <<<"$resp"
