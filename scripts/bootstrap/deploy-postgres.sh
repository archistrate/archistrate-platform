#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Bootstrap PostgreSQL (CloudNativePG) GitOps prerequisites, then let Argo CD
# own it.
#
# Creates ONLY the objects Argo CD cannot create for itself, so the GitOps apps
# (operator, storage, migrations, cluster) can reconcile afterwards:
#
#   cnpg-system  namespace for the CloudNativePG operator
#   postgres     namespace for the cluster (labelled for NetworkPolicy)
#   RBAC         Argo CD application-controller grants in both namespaces
#   pull secret  GHCR mirror credentials in both namespaces (optional)
#
# It does NOT install charts and does NOT apply the StorageClass/PVs (those are
# GitOps-managed via releases/<env>-postgres-storage.yaml). The full imperative,
# Argo CD-independent install lives in scripts/manual/deploy-postgres.sh.
#
# Host-level kind storage (the PV local.path dirs + persistence) is handled by
# scripts/kind/deploy-kind.sh + kind/kind-config.yaml extraMounts.
#
# Usage:
#   scripts/bootstrap/deploy-postgres.sh [environment]   # default: kind
# ---------------------------------------------------------------------------
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
ENVIRONMENT="${1:-kind}"
OPERATOR_NAMESPACE="cnpg-system"
NAMESPACE="postgres"
MANIFESTS="$REPO_ROOT/infrastructure/environments/$ENVIRONMENT/postgres/manifests"
NAMESPACE_FILE="$MANIFESTS/namespace.yaml"
RBAC="$MANIFESTS/argocd-rbac.yaml"
REGISTRY_FILE="$REPO_ROOT/infrastructure/registry.yaml"

command -v kubectl >/dev/null 2>&1 || { echo "Error: kubectl is required."; exit 1; }
command -v yq >/dev/null 2>&1 || { echo "Error: yq is required."; exit 1; }
[[ -f "$RBAC" ]] || { echo "Error: required file missing: $RBAC"; exit 1; }
[[ -f "$REGISTRY_FILE" ]] || { echo "Error: required file missing: $REGISTRY_FILE"; exit 1; }

case "$ENVIRONMENT" in
  kind) PREFERRED_KUBECONFIG="$HOME/.kube/config_kind" ;;
  *)    PREFERRED_KUBECONFIG="$HOME/.kube/config" ;;
esac
FALLBACK_KUBECONFIG="$HOME/.kube/config"
if [[ -f "$PREFERRED_KUBECONFIG" ]] && kubectl --kubeconfig "$PREFERRED_KUBECONFIG" config current-context >/dev/null 2>&1; then
  export KUBECONFIG="$PREFERRED_KUBECONFIG"
elif [[ -f "$FALLBACK_KUBECONFIG" ]] && kubectl --kubeconfig "$FALLBACK_KUBECONFIG" config current-context >/dev/null 2>&1; then
  export KUBECONFIG="$FALLBACK_KUBECONFIG"
else
  echo "Error: no valid kubeconfig with a current context was found."; exit 1
fi

kubectl cluster-info >/dev/null 2>&1 || { echo "Error: cluster unreachable (KUBECONFIG=$KUBECONFIG)"; exit 1; }

echo "==> Ensuring namespace '$OPERATOR_NAMESPACE'..."
kubectl create namespace "$OPERATOR_NAMESPACE" --dry-run=client -o yaml | kubectl apply -f -
if [[ -f "$NAMESPACE_FILE" ]]; then
  echo "==> Applying labelled namespace '$NAMESPACE' from namespace.yaml..."
  kubectl apply -f "$NAMESPACE_FILE"
else
  echo "==> Ensuring namespace '$NAMESPACE'..."
  kubectl create namespace "$NAMESPACE" --dry-run=client -o yaml | kubectl apply -f -
fi

TARGET="$(yq -r '.registry.target' "$REGISTRY_FILE")"
LOGIN_USER="${GHCR_USER:-${GITHUB_ACTOR:-}}"
LOGIN_TOKEN="${GHCR_TOKEN:-${GITHUB_TOKEN:-}}"
PULL_SECRET_NAME="${GHCR_PULL_SECRET_NAME:-ghcr-pull-secret}"
if [[ -n "$LOGIN_TOKEN" && -n "$LOGIN_USER" ]]; then
  for ns in "$OPERATOR_NAMESPACE" "$NAMESPACE"; do
    echo "==> Creating image pull secret '$PULL_SECRET_NAME' in '$ns'..."
    kubectl -n "$ns" create secret docker-registry "$PULL_SECRET_NAME" \
      --docker-server="${TARGET%%/*}" --docker-username="$LOGIN_USER" \
      --docker-password="$LOGIN_TOKEN" --docker-email="${GHCR_EMAIL:-unused@example.com}" \
      --dry-run=client -o yaml | kubectl apply -f -
  done
else
  echo "==> No GHCR credentials; assuming the mirror is public or the pull secret already exists."
fi

echo "==> Applying Argo CD controller RBAC in '$OPERATOR_NAMESPACE' and '$NAMESPACE'..."
kubectl apply -f "$RBAC"

echo "Done. Argo CD can now reconcile PostgreSQL."
echo "Register/sync: scripts/argocd/argocd-sync.sh $ENVIRONMENT"
