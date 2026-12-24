#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# List or delete a Keycloak user's kagent sessions, AS that user.
#
# kagent sessions are creator-scoped: only the user who started one can read or
# delete it (kagent 1.0 SessionService). A session pins its Agent's Substrate
# actor template and golden tag, and keeps a suspended actor, until it is
# deleted or `config.sessions.idleTtl` expires it (3 days on kind). So delete a
# user's sessions BEFORE removing the user or the Agent (ADR 0008 decision 4).
#
# Calls the controller's MCP endpoint (/mcp: list_sessions, delete_session, the
# same service as SessionService.ListSessions/DeleteSession) through a
# port-forward, with the user's token (lib-kagent-user.sh).
#
# Usage:
#   AGENT_USER_PASSWORD=... scripts/kagent/sessions-as.sh <username> list   [<namespace>/<agent>]
#   AGENT_USER_PASSWORD=... scripts/kagent/sessions-as.sh <username> delete [<namespace>/<agent>]
#   AGENT_USER_TOKEN=... scripts/kagent/sessions-as.sh <client id> list|delete [<namespace>/<agent>]
#   (prompts for the password when neither is set)
#     AGENT_USER_TOKEN  a token of the owner instead of a sign-in: for the sessions of a
#              machine caller (client credentials; manifests/agent-callers.yaml), which can't sign in
#     list     one line per session in any state: <id> <namespace>/<agent> <state>
#     delete   deletes them (retries while a turn or another operation is in flight)
#     <namespace>/<agent>  only that Agent's sessions (default: all of the user's)
# Env: KUBECONFIG (honoured), ISSUER, REDIRECT_URI (see lib-kagent-user.sh)
# Requires: kubectl, curl, jq; cluster access to read Secret keycloak/kagent-oidc-client.
# ---------------------------------------------------------------------------
set -euo pipefail

usage() { sed -n '/^# Usage:/,/^# Env:/p' "$0" | sed 's/^# \{0,1\}//' | head -n -1; exit 2; }
[[ $# -ge 2 && $# -le 3 ]] || usage
USERNAME="$1"; ACTION="$2"; AGENT_REF="${3:-}"
[[ "$ACTION" == list || "$ACTION" == delete ]] || usage
[[ -z "$AGENT_REF" || "$AGENT_REF" == */* ]] || usage
# shellcheck source-path=SCRIPTDIR source=lib-kagent-user.sh
source "$(dirname "$0")/lib-kagent-user.sh"
kagent_user_preflight
if [[ -z "${AGENT_USER_TOKEN:-}" && -z "${AGENT_USER_PASSWORD:-}" ]]; then read -r -s -p "Password for $USERNAME (input hidden): " AGENT_USER_PASSWORD; echo >&2; fi

KAGENT_TMP="$(mktemp -d)"; chmod 700 "$KAGENT_TMP"
cleanup() { [[ -n "$KAGENT_PF_PID" ]] && kill "$KAGENT_PF_PID" 2>/dev/null; rm -rf "$KAGENT_TMP"; }
trap cleanup EXIT

if [[ -n "${AGENT_USER_TOKEN:-}" ]]; then KAGENT_TOKEN="$AGENT_USER_TOKEN"; else kagent_user_signin "$USERNAME" "$AGENT_USER_PASSWORD"; fi
kagent_port_forward

# mcp_call <tool> <arguments JSON>: prints the tool's structured result; returns 1
# (message on stderr) on a JSON-RPC or tool error. The endpoint is stateless, so
# no initialize is needed; it may answer as JSON or as one SSE event.
mcp_call() {
  local body resp json
  body="$(jq -cn --arg n "$1" --argjson a "$2" '{jsonrpc:"2.0",id:1,method:"tools/call",params:{name:$n,arguments:$a}}')"
  resp="$(curl -sS --max-time 60 -H "Authorization: Bearer $KAGENT_TOKEN" -H 'Content-Type: application/json' \
    -H 'Accept: application/json, text/event-stream' "$KAGENT_URL/mcp" -d "$body")" \
    || { echo "Error: $1: request failed" >&2; return 1; }
  json="$(sed -n 's/^data: //p' <<<"$resp")"
  [[ -n "$json" ]] || json="$resp"
  jq -e . >/dev/null 2>&1 <<<"$json" || { echo "Error: $1: unexpected answer: ${resp:0:300}" >&2; return 1; }
  if jq -e '.error // .result.isError // false' >/dev/null <<<"$json"; then
    echo "Error: $1: $(jq -r '.error.message // ([.result.content[]?.text] | join(" "))' <<<"$json")" >&2
    return 1
  fi
  jq -c '.result.structuredContent // {}' <<<"$json"
}

list_sessions() {
  local args token="" page
  args='{"all_states":true,"page_size":100}'
  if [[ -n "$AGENT_REF" ]]; then
    args="$(jq -c --arg ns "${AGENT_REF%%/*}" --arg n "${AGENT_REF#*/}" '. + {agent:{namespace:$ns,name:$n}}' <<<"$args")"
  fi
  while :; do
    page="$(mcp_call list_sessions "$(jq -c --arg t "$token" 'if $t == "" then . else . + {page_token:$t} end' <<<"$args")")"
    jq -r '.sessions[]? | "\(.id) \(.agent) \(.state)"' <<<"$page"
    token="$(jq -r '.next_page_token // ""' <<<"$page")"
    [[ -n "$token" ]] || break
  done
}

sessions="$(list_sessions)"
if [[ "$ACTION" == list ]]; then
  [[ -z "$sessions" ]] || printf '%s\n' "$sessions"
  exit 0
fi

failed=0
while read -r id agent _; do
  [[ -n "$id" ]] || continue
  deleted=0
  for attempt in 1 2 3 4 5 6; do
    if mcp_call delete_session "$(jq -cn --arg id "$id" '{session_id:$id}')" >/dev/null 2>"$KAGENT_TMP/err"; then
      deleted=1; break
    fi
    if grep -qi 'not found' "$KAGENT_TMP/err"; then deleted=1; break; fi
    if (( attempt < 6 )); then sleep 5; fi
  done
  if (( deleted )); then echo "- $id ($agent)"; else cat "$KAGENT_TMP/err" >&2; failed=$((failed + 1)); fi
done <<<"$sessions"
(( failed == 0 )) || { echo "Error: $failed session(s) not deleted." >&2; exit 1; }
echo "==> No sessions left for $USERNAME${AGENT_REF:+ on $AGENT_REF}" >&2
