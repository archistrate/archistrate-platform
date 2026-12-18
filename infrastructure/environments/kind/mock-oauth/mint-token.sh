#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# mint-token.sh — mint an RS256 JWT signed by the shared mock OAuth test key,
# and (optionally) rotate that key.
#
# TEST-ONLY. The private key in ./signing.key is a throwaway committed to the
# repo on purpose so local testing is turnkey. It is NEVER used in dev/prod and
# is not a secret. Do not copy this pattern to a real environment.
#
# Usage:
#   ./mint-token.sh                        # default claims (aud=kafka-broker)
#   ./mint-token.sh --sub app-1 --user alice --aud kafka-broker --ttl 3600
#   ./mint-token.sh --rotate               # regenerate the keypair + JWKS, then
#                                          #   rewrite manifests/jwks.yaml
#
# The token's claims must match what the consumer validates:
#   iss = https://mock-oauth.kind.archistrate.dev   (Strimzi validIssuerUri)
#   aud = <clientId>                 (Strimzi clientId, when checkAudience=true)
#   preferred_username = <user>      (Strimzi userNameClaim)
# ---------------------------------------------------------------------------
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
KEY="$SCRIPT_DIR/signing.key"
JWKS_MANIFEST="$SCRIPT_DIR/manifests/jwks.yaml"
KID="mock-oauth-key"
ISS="https://mock-oauth.kind.archistrate.dev"

AUD="kafka-broker"
SUB="mock-oauth-test"
USER="app-user"
TTL="3600"
ROTATE="false"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --aud) AUD="$2"; shift 2 ;;
    --sub) SUB="$2"; shift 2 ;;
    --user) USER="$2"; shift 2 ;;
    --ttl) TTL="$2"; shift 2 ;;
    --rotate) ROTATE="true"; shift ;;
    -h|--help) grep '^#' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown arg: $1" >&2; exit 1 ;;
  esac
done

b64url() { openssl base64 -A | tr '+/' '-_' | tr -d '='; }

rotate_key() {
  echo "Rotating signing key ($KEY) and JWKS ($JWKS_MANIFEST)..." >&2
  openssl genrsa -out "$KEY" 2048 2>/dev/null
  openssl rsa -in "$KEY" -pubout -out "$SCRIPT_DIR/signing.pub" 2>/dev/null
  local modhex n jwks
  modhex="$(openssl rsa -in "$KEY" -noout -modulus 2>/dev/null | sed 's/Modulus=//')"
  n="$(python3 -c "import base64,binascii,sys; print(base64.urlsafe_b64encode(binascii.unhexlify(sys.argv[1])).decode().rstrip('='))" "$modhex")"
  jwks="{\"keys\":[{\"kty\":\"RSA\",\"use\":\"sig\",\"alg\":\"RS256\",\"kid\":\"$KID\",\"e\":\"AQAB\",\"n\":\"$n\"}]}"
  # Rewrite the single JWKS line in the DirectResponse body.
  python3 - "$JWKS_MANIFEST" "$jwks" <<'PY'
import re, sys
path, jwks = sys.argv[1], sys.argv[2]
src = open(path).read()
src = re.sub(r'(\n\s*)\{"keys":\[.*?\]\}', lambda m: m.group(1) + jwks, src, count=1)
open(path, "w").write(src)
PY
  echo "Rotated. Re-apply manifests/ and restart consumers to pick up the new key." >&2
}

if [[ "$ROTATE" == "true" ]]; then
  rotate_key
  exit 0
fi

if [[ ! -f "$KEY" ]]; then
  echo "signing key not found ($KEY); run: $0 --rotate" >&2
  exit 1
fi

now="$(date +%s)"
exp="$((now + TTL))"

header="$(printf '{"alg":"RS256","typ":"JWT","kid":"%s"}' "$KID" | b64url)"
payload="$(printf '{"iss":"%s","sub":"%s","aud":"%s","preferred_username":"%s","iat":%s,"exp":%s}' \
  "$ISS" "$SUB" "$AUD" "$USER" "$now" "$exp" | b64url)"
signing_input="${header}.${payload}"
signature="$(printf '%s' "$signing_input" | openssl dgst -sha256 -sign "$KEY" -binary | b64url)"

echo "${signing_input}.${signature}"
