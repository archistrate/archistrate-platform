#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Bootstrap External Secrets Operator (ESO) GitOps prerequisites, then let
# Argo CD own it.
#
# Creates ONLY the objects Argo CD cannot create for itself, so the GitOps app
# (releases/<env>-external-secrets-operator.yaml) can reconcile the ESO chart:
#
#   external-secrets  namespace
#   RBAC              Argo CD application-controller grant in that namespace
#   pull secret       GHCR mirror credentials (optional)
#
# It does NOT install the ESO chart. The full imperative, Argo CD-independent
# install lives in scripts/manual/deploy-external-secrets.sh.
#
# Usage:
#   scripts/bootstrap/deploy-external-secrets.sh [environment]   # default: kind
# ---------------------------------------------------------------------------
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
ENVIRONMENT="${1:-kind}"
NAMESPACE="external-secrets"
MANIFESTS="$REPO_ROOT/infrastructure/environments/$ENVIRONMENT/external-secrets/manifests"
RBAC="$MANIFESTS/argocd-rbac.yaml"
REGISTRY_FILE="$REPO_ROOT/infrastructure/registry.yaml"

command -v kubectl >/dev/null 2>&1 || { echo "Error: kubectl is required."; exit 1; }
command -v yq >/dev/null 2>&1 || { echo "Error: yq is required."; exit 1; }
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

echo "==> Ensuring namespace '$NAMESPACE'..."
kubectl create namespace "$NAMESPACE" --dry-run=client -o yaml | kubectl apply -f -

TARGET="$(yq -r '.registry.target' "$REGISTRY_FILE")"
LOGIN_USER="${GHCR_USER:-${GITHUB_ACTOR:-}}"
LOGIN_TOKEN="${GHCR_TOKEN:-${GITHUB_TOKEN:-}}"
PULL_SECRET_NAME="${GHCR_PULL_SECRET_NAME:-ghcr-pull-secret}"
if [[ -n "$LOGIN_TOKEN" && -n "$LOGIN_USER" ]] && ! kubectl -n "$NAMESPACE" get secret "$PULL_SECRET_NAME" >/dev/null 2>&1; then
  echo "==> Creating image pull secret '$PULL_SECRET_NAME' in '$NAMESPACE'..."
  kubectl -n "$NAMESPACE" create secret docker-registry "$PULL_SECRET_NAME" \
    --docker-server="${TARGET%%/*}" --docker-username="$LOGIN_USER" \
    --docker-password="$LOGIN_TOKEN" --docker-email="${GHCR_EMAIL:-unused@example.com}" \
    --dry-run=client -o yaml | kubectl apply -f -
else
  echo "==> No GHCR credentials or secret already present; skipping pull secret."
fi

if [[ -f "$RBAC" ]]; then
  echo "==> Applying Argo CD controller RBAC in '$NAMESPACE'..."
  kubectl apply -f "$RBAC"
fi

echo "Done. Argo CD can now reconcile the External Secrets Operator."
echo "Register/sync: scripts/argocd/argocd-sync.sh $ENVIRONMENT"
