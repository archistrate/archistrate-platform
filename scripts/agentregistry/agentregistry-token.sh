#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Get a Keycloak access token for the Agent Registry CLI (`arctl`), using the
# OAuth 2.0 device flow.
#
# Uses the PUBLIC Keycloak client `agentregistry-cli` (agentregistry tier,
# environments/<env>/agentregistry/manifests/keycloak-client.yaml). The token
# must carry realm role agentregistry-user (read) or agentregistry-publisher
# (publish/edit/delete) in its `groups` claim (requested via the
# microprofile-jwt scope): agentregistry-oauth2-proxy and agentgateway reject
# anything else (agentregistry/manifests/{oauth2-proxy,agentgateway}.yaml).
# Tokens live 5 minutes (realm default); re-run for a fresh one.
#
# Usage:
#   export ARCTL_API_TOKEN=$(scripts/agentregistry/agentregistry-token.sh [issuer])  # prompts on stderr
#   arctl --registry-url https://agentregistry.kind.archistrate.dev get servers
# issuer default: https://iam.kind.archistrate.dev/realms/platform (kind). KIND ONLY: the edge
# cert comes from the local kind CA, so point Go at it for arctl
# (SSL_CERT_FILE=$TLS_DIR/ca.crt, Linux/WSL; see use-cluster.sh trust-ca); this script passes -k when the
# issuer is *.kind.archistrate.dev.
# ---------------------------------------------------------------------------
set -euo pipefail

ISSUER="${1:-https://iam.kind.archistrate.dev/realms/platform}"
CLIENT_ID="${AGENTREGISTRY_CLI_CLIENT_ID:-agentregistry-cli}"
CURL=(curl -fsS)
[[ "$ISSUER" == https://*.kind.archistrate.dev/* ]] && CURL+=(-k)
command -v jq >/dev/null 2>&1 || { echo "Error: jq is required." >&2; exit 1; }

device="$("${CURL[@]}" -d "client_id=$CLIENT_ID" -d "scope=openid microprofile-jwt" \
  "$ISSUER/protocol/openid-connect/auth/device")"
echo "Open $(jq -r '.verification_uri_complete' <<<"$device") and sign in" >&2
echo "(code: $(jq -r '.user_code' <<<"$device"))." >&2

interval="$(jq -r '.interval // 5' <<<"$device")"
deadline=$((SECONDS + $(jq -r '.expires_in // 600' <<<"$device")))
while (( SECONDS < deadline )); do
  sleep "$interval"
  if resp="$("${CURL[@]}" -d "client_id=$CLIENT_ID" \
        -d "grant_type=urn:ietf:params:oauth:grant-type:device_code" \
        -d "device_code=$(jq -r '.device_code' <<<"$device")" \
        "$ISSUER/protocol/openid-connect/token" 2>/dev/null)"; then
    jq -r '.access_token' <<<"$resp"
    exit 0
  fi
done
echo "Error: device authorization timed out." >&2
exit 1
