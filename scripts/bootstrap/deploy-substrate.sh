#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Seed the substrate tier's OUT-OF-BAND inputs on kind (standalone; normally
# run automatically by scripts/argocd/deploy-applicationsets.sh).
#
# Namespaces + Argo CD RBAC are GitOps prerequisites (substrate ApplicationSet,
# wave -2), and substrate's CA pools / actor JWT keys are generated IN the
# cluster by the bootstrap Sync-hook Job. This only seeds what Argo CD cannot
# put in Git on kind:
#   * substrate-local-vault (ate-system) — the mock vault ESO reads: the
#     substrate-db login passwords (snapshot-store keys: deploy-rustfs.sh),
#     generated ONCE and kept on re-run;
#   * ConfigMap substrate-oidc-ca (ate-system) — the per-machine local kind CA
#     that signs the fallback kgateway cert (ca.crt in deploy-kgateway.sh's
#     TLS_DIR) plus the Let's Encrypt roots (Step 0.7's public gateway cert), so
#     ate-api-server can verify Keycloak's https://iam.kind.archistrate.dev issuer.
# dev/prod: no-op (AWS Secrets Manager entry archistrate-<env>/substrate; CA-signed
# Keycloak issuer).
#
# Usage:
#   scripts/bootstrap/deploy-substrate.sh [environment]  # kind default
# ---------------------------------------------------------------------------
set -euo pipefail

ENVIRONMENT="${1:-kind}"
NAMESPACE="ate-system"
VAULT="substrate-local-vault"
TLS_DIR="${TLS_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/archistrate/tls}"
GATEWAY_CA="${GATEWAY_CA:-$TLS_DIR/ca.crt}"
PUBLIC_ROOTS="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/kind/certs/letsencrypt-roots.pem"

if [[ "$ENVIRONMENT" != "kind" ]]; then
  echo "==> substrate: nothing to seed for '$ENVIRONMENT' (secrets come from AWS Secrets Manager archistrate-$ENVIRONMENT/substrate)."
  exit 0
fi

command -v kubectl >/dev/null 2>&1 || { echo "Error: kubectl is required."; exit 1; }
command -v openssl >/dev/null 2>&1 || { echo "Error: openssl is required."; exit 1; }

PREFERRED_KUBECONFIG="$HOME/.kube/config_kind"
FALLBACK_KUBECONFIG="$HOME/.kube/config"
if [[ -f "$PREFERRED_KUBECONFIG" ]] && kubectl --kubeconfig "$PREFERRED_KUBECONFIG" config current-context >/dev/null 2>&1; then
  export KUBECONFIG="$PREFERRED_KUBECONFIG"
elif [[ -f "$FALLBACK_KUBECONFIG" ]] && kubectl --kubeconfig "$FALLBACK_KUBECONFIG" config current-context >/dev/null 2>&1; then
  export KUBECONFIG="$FALLBACK_KUBECONFIG"
else
  echo "Error: no valid kubeconfig with a current context was found."; exit 1
fi
kubectl cluster-info >/dev/null 2>&1 || { echo "Error: cluster unreachable (KUBECONFIG=$KUBECONFIG)"; exit 1; }

# Wait for the namespace, then restore its saved local vaults (seed-namespace.sh).
# shellcheck source=scripts/bootstrap/seed-namespace.sh
source "$(dirname "${BASH_SOURCE[0]}")/seed-namespace.sh"
wait_for_seed_namespace "$NAMESPACE" substrate "$ENVIRONMENT"

kubectl -n "$NAMESPACE" get secret "$VAULT" >/dev/null 2>&1 \
  || kubectl -n "$NAMESPACE" create secret generic "$VAULT" >/dev/null

seed_if_absent() {
  kubectl -n "$NAMESPACE" get secret "$VAULT" -o "jsonpath={.data.$1}" 2>/dev/null | grep -q . \
    || kubectl -n "$NAMESPACE" patch secret "$VAULT" --type merge -p "{\"stringData\":{\"$1\":\"$2\"}}" >/dev/null
}

echo "==> Ensuring substrate DB login passwords (generated once)..."
# Hex keeps the passwords URL-safe inside the ESO-rendered connection strings.
seed_if_absent substrate-db-owner-password "$(openssl rand -hex 32)"
seed_if_absent substrate-db-readwrite-password "$(openssl rand -hex 32)"

TRUST="$(grep -v '^#' "$PUBLIC_ROOTS")"
if [[ -s "$GATEWAY_CA" ]]; then
  TRUST="$(cat "$GATEWAY_CA")"$'\n'"$TRUST"
else
  echo "==> $GATEWAY_CA not found (run kind/scripts/deploy-kgateway.sh): only the public gateway cert will be trusted."
fi
echo "==> Publishing ConfigMap substrate-oidc-ca (local kind CA + Let's Encrypt roots; Keycloak issuer trust)..."
kubectl -n "$NAMESPACE" create configmap substrate-oidc-ca --from-literal=ca.crt="$TRUST" \
  --dry-run=client -o yaml | kubectl apply -f - >/dev/null

echo "Done. Re-sync kind-substrate-bootstrap after a certificate change so ate-api-server picks it up."
