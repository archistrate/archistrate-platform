# shellcheck shell=bash
# shellcheck disable=SC2034  # KAGENT_* globals are read by the sourcing script
# ---------------------------------------------------------------------------
# Act on the kagent controller API AS a Keycloak user. Sourced by
# invoke-agent-as.sh and sessions-as.sh.
#
#   kagent_user_preflight            tools, KUBECONFIG default, Secret access
#   kagent_user_signin <user> <pw>   sets KAGENT_TOKEN: the user's ID token from
#                                    the `kagent` client's authorization-code flow
#                                    (what oauth2-proxy forwards: aud=kagent, realm
#                                    roles in `groups`), by posting the login form
#   kagent_port_forward              port-forwards kagent-system/kagent-controller:8083;
#                                    sets KAGENT_URL and KAGENT_PF_PID
#
# The caller creates a private temp dir in KAGENT_TMP and, on exit, kills
# KAGENT_PF_PID and removes the dir. The port-forward bypasses agentgateway's
# `kagent-user` check on the UI path; the controller and every downstream check
# still apply.
# Env: KUBECONFIG (honoured), ISSUER (default https://iam.kind.archistrate.dev/realms/platform),
#      REDIRECT_URI (default https://kagent.kind.archistrate.dev/oauth2/callback)
# ---------------------------------------------------------------------------

ISSUER="${ISSUER:-https://iam.kind.archistrate.dev/realms/platform}"
REDIRECT_URI="${REDIRECT_URI:-https://kagent.kind.archistrate.dev/oauth2/callback}"
KAGENT_CURL=(curl -sS); [[ "$ISSUER" == https://*.kind.archistrate.dev/* ]] && KAGENT_CURL+=(-k)
KAGENT_TOKEN=""; KAGENT_URL=""; KAGENT_PF_PID=""

kagent_user_preflight() {
  local c
  for c in kubectl curl jq; do command -v "$c" >/dev/null 2>&1 || { echo "Error: $c is required." >&2; exit 1; }; done
  if [[ -z "${KUBECONFIG:-}" && -f "$HOME/.kube/config_kind" ]]; then export KUBECONFIG="$HOME/.kube/config_kind"; fi
  kubectl --request-timeout=10s -n keycloak get secret kagent-oidc-client -o name >/dev/null \
    || { echo "Error: cannot read keycloak/kagent-oidc-client (KUBECONFIG=${KUBECONFIG:-default}; e.g. export KUBECONFIG=~/.kube/config-remote)" >&2; exit 1; }
}

kagent_user_signin() {
  local username="$1" password="$2" client_secret page action redirect code
  echo "==> Signing in $username via the kagent client ($ISSUER)" >&2
  client_secret="$(kubectl -n keycloak get secret kagent-oidc-client -o jsonpath='{.data.client-secret}' | base64 -d)"
  page="$("${KAGENT_CURL[@]}" -c "$KAGENT_TMP/jar" -b "$KAGENT_TMP/jar" -G "$ISSUER/protocol/openid-connect/auth" \
    --data-urlencode client_id=kagent --data-urlencode response_type=code --data-urlencode "redirect_uri=$REDIRECT_URI" \
    --data-urlencode "scope=openid profile email microprofile-jwt" --data-urlencode state=invoke)"
  action="$(grep -o '<form[^>]*action="[^"]*"' <<<"$page" | head -1 | sed -E 's/.*action="([^"]*)".*/\1/; s/&amp;/\&/g' || true)"
  [[ -n "$action" ]] || { echo "Error: no Keycloak login form (issuer reachable?)" >&2; exit 1; }
  redirect="$("${KAGENT_CURL[@]}" -c "$KAGENT_TMP/jar" -b "$KAGENT_TMP/jar" -o /dev/null -w '%{redirect_url}' "$action" \
    --data-urlencode "username=$username" --data-urlencode "password=$password" -d credentialId=)"
  code="$(sed -nE 's/.*[?&]code=([^&]*).*/\1/p' <<<"$redirect")"
  [[ -n "$code" ]] || { echo "Error: login failed for $username (wrong password, or a required action is pending)" >&2; exit 1; }
  KAGENT_TOKEN="$("${KAGENT_CURL[@]}" "$ISSUER/protocol/openid-connect/token" -d grant_type=authorization_code -d client_id=kagent \
    --data-urlencode "client_secret=$client_secret" --data-urlencode "redirect_uri=$REDIRECT_URI" -d "code=$code" | jq -r '.id_token // empty')"
  [[ -n "$KAGENT_TOKEN" ]] || { echo "Error: token exchange failed" >&2; exit 1; }
}

kagent_port_forward() {
  local port ready=0
  port="$(( 20000 + RANDOM % 20000 ))"
  echo "==> Port-forwarding kagent-system/kagent-controller:8083 -> 127.0.0.1:$port" >&2
  kubectl -n kagent-system port-forward svc/kagent-controller "$port:8083" >"$KAGENT_TMP/pf.log" 2>&1 & KAGENT_PF_PID=$!
  for _ in $(seq 1 20); do curl -s -o /dev/null "http://127.0.0.1:$port/" && { ready=1; break; }; sleep 0.5; done
  (( ready )) || { echo "Error: port-forward did not come up:" >&2; cat "$KAGENT_TMP/pf.log" >&2; exit 1; }
  KAGENT_URL="http://127.0.0.1:$port"
}
