#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Step 0.7: public DNS + Let's Encrypt TLS for *.kind.archistrate.dev.
#
#   1. Upserts the DNS-only (not proxied) A record *.kind.archistrate.dev -> the
#      kind host's LAN IP in Cloudflare.
#   2. Stores the token as Secret cert-manager/cloudflare-dns-api-token.
#   3. Applies public-tls.yaml (ClusterIssuer letsencrypt-dns01-cloudflare + the
#      gateway Certificate) and waits for the certificate.
#   4. Saves the issued Secret to $TLS_DIR/public-tls-secret.json, so the next
#      rebuild's deploy-kgateway.sh starts on it (no new order: Let's Encrypt
#      allows 5 identical certificates per week).
#
# The kind bootstrap runs this through scripts/bootstrap/deploy-cert-manager.sh
# once cert-manager is up. OIDC clients verify the gateway cert, so SSO needs it.
#
# Cloudflare API token (My Profile > API Tokens > Create Custom Token):
#   Permissions:    Zone / DNS / Edit  and  Zone / Zone / Read
#   Zone Resources: Include / Specific zone / archistrate.dev
#
# Usage:
#   CLOUDFLARE_API_TOKEN=... kind/scripts/deploy-cloudflare-dns-tls.sh
#   CLOUDFLARE_API_TOKEN=... kind/scripts/deploy-cloudflare-dns-tls.sh --check   # token only, no cluster
#   KIND_REMOTE_IP         LAN IP the wildcard points at (required; set by the owner profile)
#   TLS_DIR                where the Secret snapshot is saved [~/.local/state/archistrate/tls]
#   CERT_MANAGER_TIMEOUT   seconds to wait for cert-manager's webhook [900]
# ---------------------------------------------------------------------------
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
LAN_IP="${KIND_REMOTE_IP:-}"
ZONE_NAME="archistrate.dev"
DNS_NAME="*.kind.${ZONE_NAME}"
CF_API="https://api.cloudflare.com/client/v4"
TLS_DIR="${TLS_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/archistrate/tls}"
SNAPSHOT="$TLS_DIR/public-tls-secret.json"
CHECK_ONLY=""
[[ "${1:-}" == "--check" ]] && CHECK_ONLY=1

if [[ -z "${CLOUDFLARE_API_TOKEN:-}" ]]; then
    echo "Error: CLOUDFLARE_API_TOKEN is not set (see kind/scripts/deploy-cloudflare-dns-tls.sh for its permissions)." >&2
    exit 1
fi
for cmd in curl jq; do
    command -v "$cmd" >/dev/null 2>&1 || { echo "Error: $cmd is required." >&2; exit 1; }
done

cf() {  # <method> <path> [json-body]; the token never reaches argv or the output
    local args=(--silent --show-error -X "$1" -H @- -H "Content-Type: application/json")
    [[ $# -ge 3 ]] && args+=(--data "$3")
    printf 'Authorization: Bearer %s\n' "$CLOUDFLARE_API_TOKEN" | curl "${args[@]}" "${CF_API}$2"
}

check() {  # <json> <what>
    if [[ "$(jq -r '.success' <<<"$1" 2>/dev/null)" != "true" ]]; then
        echo "Error: Cloudflare $2 failed: $(jq -c '.errors' <<<"$1" 2>/dev/null || echo "$1")" >&2
        exit 1
    fi
}

resp="$(cf GET "/zones?name=${ZONE_NAME}")"
check "$resp" "zone lookup (needs Zone / Zone / Read)"
zone_id="$(jq -r '.result[0].id // empty' <<<"$resp")"
[[ -n "$zone_id" ]] || { echo "Error: the token cannot see zone ${ZONE_NAME}." >&2; exit 1; }

resp="$(cf GET "/zones/${zone_id}/dns_records?type=A&name=${DNS_NAME}")"
check "$resp" "DNS record lookup (needs Zone / DNS / Edit)"
record_id="$(jq -r '.result[0].id // empty' <<<"$resp")"

if [[ -n "$CHECK_ONLY" ]]; then
    echo "Cloudflare token OK (zone ${ZONE_NAME} visible, DNS records readable)."
    exit 0
fi
[[ -n "$LAN_IP" ]] || { echo "Error: KIND_REMOTE_IP (the LAN IP ${DNS_NAME} points at) is not set." >&2; exit 1; }

command -v kubectl >/dev/null 2>&1 || { echo "Error: kubectl is required." >&2; exit 1; }
echo "Waiting for cert-manager (CRDs + webhook, up to ${CERT_MANAGER_TIMEOUT:-900}s)..."
deadline=$((SECONDS + ${CERT_MANAGER_TIMEOUT:-900}))
until kubectl get crd clusterissuers.cert-manager.io >/dev/null 2>&1 \
    && kubectl -n cert-manager wait deployment/cert-manager-webhook --for=condition=Available --timeout=5s >/dev/null 2>&1; do
    if (( SECONDS >= deadline )); then
        echo "Error: cert-manager is not ready (is the kind-cert-manager tier synced?)." >&2
        exit 1
    fi
    sleep 10
done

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

# The webhook can report Available a few seconds before it serves admission calls.
for attempt in 1 2 3 4 5 6; do
    kubectl apply -f "$SCRIPT_DIR/public-tls.yaml" && break
    [[ $attempt == 6 ]] && exit 1
    sleep 10
done
echo "Waiting for Certificate kgateway-system/archistrate-tls (a new order takes 1-3 minutes)..."
if ! kubectl wait certificate/archistrate-tls -n kgateway-system --for=condition=Ready --timeout=600s; then
    kubectl get challenges -n kgateway-system -o wide >&2 || true
    exit 1
fi
kubectl get secret archistrate-tls -n kgateway-system -o jsonpath='{.data.tls\.crt}' | base64 -d \
    | openssl x509 -noout -issuer -enddate

mkdir -p "$TLS_DIR" && chmod 700 "$TLS_DIR"
(umask 077 && kubectl get secret archistrate-tls -n kgateway-system -o json | jq '
    del(.metadata.uid, .metadata.resourceVersion, .metadata.creationTimestamp, .metadata.managedFields,
        .metadata.ownerReferences, .metadata.annotations["kubectl.kubernetes.io/last-applied-configuration"])' \
    > "$SNAPSHOT")
echo "Saved $SNAPSHOT (deploy-kgateway.sh restores it on the next rebuild)."
