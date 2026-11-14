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
#     substrate-db login passwords and the RustFS (local S3) root keys,
#     generated ONCE and kept on re-run;
#   * ConfigMap substrate-oidc-ca (ate-system) — the per-machine kgateway dev
#     certificate (<repo>/tls.crt, from kind/scripts/deploy-kgateway.sh), so
#     ate-api-server can verify Keycloak's https://iam.local issuer.
# dev/prod: no-op (AWS Secrets Manager entry devenv-<env>/substrate; CA-signed
# Keycloak issuer).
#
# Usage:
#   scripts/bootstrap/deploy-substrate.sh [environment]  # kind default
# ---------------------------------------------------------------------------
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
ENVIRONMENT="${1:-kind}"
NAMESPACE="ate-system"
VAULT="substrate-local-vault"
GATEWAY_CERT="${GATEWAY_CERT:-$REPO_ROOT/tls.crt}"

if [[ "$ENVIRONMENT" != "kind" ]]; then
  echo "==> substrate: nothing to seed for '$ENVIRONMENT' (secrets come from AWS Secrets Manager devenv-$ENVIRONMENT/substrate)."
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

echo "==> Waiting for namespace '$NAMESPACE' (created by the Argo CD prereq wave)..."
deadline=$((SECONDS + 180))
until kubectl get namespace "$NAMESPACE" >/dev/null 2>&1; do
  if (( SECONDS >= deadline )); then
    echo "Error: namespace '$NAMESPACE' did not appear within 180s."
    echo "Bootstrap Argo CD + the substrate ApplicationSet first: scripts/bootstrap/deploy-argo-cd.sh $ENVIRONMENT"
    exit 1
  fi
  sleep 3
done

kubectl -n "$NAMESPACE" get secret "$VAULT" >/dev/null 2>&1 \
  || kubectl -n "$NAMESPACE" create secret generic "$VAULT" >/dev/null

seed_if_absent() {
  kubectl -n "$NAMESPACE" get secret "$VAULT" -o "jsonpath={.data.$1}" 2>/dev/null | grep -q . \
    || kubectl -n "$NAMESPACE" patch secret "$VAULT" --type merge -p "{\"stringData\":{\"$1\":\"$2\"}}" >/dev/null
}

echo "==> Ensuring substrate DB login passwords + RustFS keys (generated once)..."
# Hex keeps the passwords URL-safe inside the ESO-rendered connection strings.
seed_if_absent substrate-db-owner-password "$(openssl rand -hex 32)"
seed_if_absent substrate-db-readwrite-password "$(openssl rand -hex 32)"
seed_if_absent objectstore-access-key "substrate-$(openssl rand -hex 8)"
seed_if_absent objectstore-secret-key "$(openssl rand -hex 32)"

if [[ -s "$GATEWAY_CERT" ]]; then
  echo "==> Publishing the kgateway dev certificate as ConfigMap substrate-oidc-ca (Keycloak issuer trust)..."
  kubectl -n "$NAMESPACE" create configmap substrate-oidc-ca --from-file=ca.crt="$GATEWAY_CERT" \
    --dry-run=client -o yaml | kubectl apply -f - >/dev/null
else
  echo "==> $GATEWAY_CERT not found (run kind/scripts/deploy-kgateway.sh); ate-api-server will not trust https://iam.local until it is seeded."
fi

echo "Done. Re-sync kind-substrate-bootstrap after a certificate change so ate-api-server picks it up."
