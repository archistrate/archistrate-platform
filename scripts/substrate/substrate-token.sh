#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Get a Keycloak ID token for the Agent Substrate API (OAuth 2.0 device flow).
#
# Uses the PUBLIC Keycloak client `substrate` (substrate tier,
# environments/<env>/substrate/manifests/keycloak-client.yaml). ate-api-server
# trusts the realm as its `keycloak` JWT provider with audience `substrate`
# (manifests/bootstrap/providers.json) — the ID token's `aud` is the client id,
# so this prints the ID token (not the access token). Your principal in
# Substrate is the token's `sub`; a platform admin grants it a role:
#   user:<sub>  in  kubectl ate update access-policy --global (or -a <atespace>)
#
# Usage:
#   scripts/substrate/substrate-token.sh [issuer] | kubectl ate --token-file=- get atespaces
#   SUBSTRATE_TOKEN_SUB=1 scripts/substrate/substrate-token.sh   # print your `sub` instead
# issuer default: https://iam.kind.archistrate.dev/realms/platform (kind; -k for the
# self-signed dev certificate on *.kind.archistrate.dev issuers only).
# ---------------------------------------------------------------------------
set -euo pipefail

ISSUER="${1:-https://iam.kind.archistrate.dev/realms/platform}"
CLIENT_ID="${SUBSTRATE_CLIENT_ID:-substrate}"
CURL=(curl -fsS)
[[ "$ISSUER" == https://*.kind.archistrate.dev/* ]] && CURL+=(-k)
command -v jq >/dev/null 2>&1 || { echo "Error: jq is required." >&2; exit 1; }

device="$("${CURL[@]}" -d "client_id=$CLIENT_ID" -d "scope=openid" \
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
    id_token="$(jq -r '.id_token' <<<"$resp")"
    if [[ "${SUBSTRATE_TOKEN_SUB:-0}" == "1" ]]; then
      payload="$(cut -d. -f2 <<<"$id_token" | tr '_-' '/+')"
      while (( ${#payload} % 4 )); do payload+="="; done
      base64 -d <<<"$payload" | jq -r '.sub'
    else
      echo "$id_token"
    fi
    exit 0
  fi
done
echo "Error: device authorization expired." >&2
exit 1
