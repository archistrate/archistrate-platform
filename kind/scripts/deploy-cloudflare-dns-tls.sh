#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Step 0.7: public DNS + Let's Encrypt TLS for *.kind.archistrate.dev.
#
#   1. Upserts the DNS-only (not proxied) A record *.kind.archistrate.dev -> the
#      kind host's LAN IP in Cloudflare.
#   2. Stores the token as Secret cert-manager/cloudflare-dns-api-token.
#   3. Applies public-tls.yaml (ClusterIssuer letsencrypt-dns01-cloudflare + the
#      gateway Certificate) and waits for the certificate.
#
# Run after the cert-manager tier is Healthy, and again after a kind rebuild
# (deploy-kgateway.sh starts the gateway on the local-CA fallback cert).
#
# Cloudflare API token (My Profile > API Tokens > Create Custom Token):
#   Permissions:    Zone / DNS / Edit  and  Zone / Zone / Read
#   Zone Resources: Include / Specific zone / archistrate.dev
#
# Usage:
#   CLOUDFLARE_API_TOKEN=... kind/scripts/deploy-cloudflare-dns-tls.sh
#   KIND_REMOTE_IP  LAN IP the wildcard points at [192.168.1.47]
# ---------------------------------------------------------------------------
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
LAN_IP="${KIND_REMOTE_IP:-192.168.1.47}"
ZONE_NAME="archistrate.dev"
DNS_NAME="*.kind.${ZONE_NAME}"
CF_API="https://api.cloudflare.com/client/v4"

if [[ -z "${CLOUDFLARE_API_TOKEN:-}" ]]; then
    echo "Error: CLOUDFLARE_API_TOKEN is not set (see the header for the token's permissions)." >&2
    exit 1
fi
for cmd in curl jq kubectl; do
    command -v "$cmd" >/dev/null 2>&1 || { echo "Error: $cmd is required." >&2; exit 1; }
done
kubectl get crd clusterissuers.cert-manager.io >/dev/null 2>&1 \
    || { echo "Error: cert-manager is not installed yet (wait for the kind-cert-manager tier)." >&2; exit 1; }

cf() {  # <method> <path> [json-body]; the token never reaches argv or the output
    local args=(--silent --show-error -X "$1" -H @- -H "Content-Type: application/json")
    [[ $# -ge 3 ]] && args+=(--data "$3")
    printf 'Authorization: Bearer %s\n' "$CLOUDFLARE_API_TOKEN" | curl "${args[@]}" "${CF_API}$2"
}

check() {  # <json> <what>
    if [[ "$(jq -r '.success' <<<"$1")" != "true" ]]; then
        echo "Error: Cloudflare $2 failed: $(jq -c '.errors' <<<"$1")" >&2
        exit 1
    fi
}

resp="$(cf GET "/zones?name=${ZONE_NAME}")"
check "$resp" "zone lookup (needs Zone / Zone / Read)"
zone_id="$(jq -r '.result[0].id // empty' <<<"$resp")"
[[ -n "$zone_id" ]] || { echo "Error: the token cannot see zone ${ZONE_NAME}." >&2; exit 1; }

resp="$(cf GET "/zones/${zone_id}/dns_records?type=A&name=${DNS_NAME}")"
check "$resp" "DNS record lookup"
record_id="$(jq -r '.result[0].id // empty' <<<"$resp")"
payload="$(jq -cn --arg name "$DNS_NAME" --arg ip "$LAN_IP" \
    '{type: "A", name: $name, content: $ip, ttl: 1, proxied: false, comment: "kind gateway (LAN only)"}')"
if [[ -n "$record_id" ]]; then
    check "$(cf PUT "/zones/${zone_id}/dns_records/${record_id}" "$payload")" "DNS record update (needs Zone / DNS / Edit)"
    echo "Updated ${DNS_NAME} -> ${LAN_IP} (DNS only)"
else
    check "$(cf POST "/zones/${zone_id}/dns_records" "$payload")" "DNS record create (needs Zone / DNS / Edit)"
    echo "Created ${DNS_NAME} -> ${LAN_IP} (DNS only)"
fi

printf '%s' "$CLOUDFLARE_API_TOKEN" | kubectl create secret generic cloudflare-dns-api-token \
    --namespace cert-manager --from-file=api-token=/dev/stdin \
    --dry-run=client -o yaml | kubectl apply --server-side --force-conflicts -f - >/dev/null
echo "Stored Secret cert-manager/cloudflare-dns-api-token"

kubectl apply -f "$SCRIPT_DIR/public-tls.yaml"
echo "Waiting for Certificate kgateway-system/distributed-tls (DNS-01 takes 1-3 minutes)..."
if ! kubectl wait certificate/distributed-tls -n kgateway-system --for=condition=Ready --timeout=300s; then
    kubectl get challenges -n kgateway-system -o wide >&2 || true
    exit 1
fi
kubectl get secret distributed-tls -n kgateway-system -o jsonpath='{.data.tls\.crt}' | base64 -d \
    | openssl x509 -noout -issuer -enddate
echo "Done. Re-run scripts/bootstrap/deploy-substrate.sh and deploy-rustfs.sh once so their"
echo "OIDC trust bundles include the Let's Encrypt roots (kind/certs/letsencrypt-roots.pem)."
