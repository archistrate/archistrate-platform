#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Bootstrap kagent prerequisites, then let Argo CD own it.
#
# Creates the kagent namespace and grants Argo CD's application-controller
# access to it. The kagent CRDs, controller, UI, kmcp and local storage are
# GitOps-managed by releases/<env>-kagent-*.yaml.
#
# Only objects are created here (namespace, RBAC, pull secret) — NOT the chart
# or any custom resources — so no kagent pods start until Argo CD syncs.
#
# Usage:
#   scripts/bootstrap/deploy-kagent.sh [environment]  # kind default
# ---------------------------------------------------------------------------
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
ENVIRONMENT="${1:-kind}"
NAMESPACE="kagent"
MANIFESTS="$REPO_ROOT/infrastructure/environments/$ENVIRONMENT/kagent/manifests"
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

echo "==> Ensuring namespace '$NAMESPACE'..."
kubectl create namespace "$NAMESPACE" --dry-run=client -o yaml | kubectl apply -f -

if [[ -n "${OPENAI_API_KEY:-}" ]]; then
  echo "==> Seeding local OpenAI backing secret in '$NAMESPACE'..."
  kubectl -n "$NAMESPACE" create secret generic kagent-local-vault \
    --from-literal=OPENAI_API_KEY="$OPENAI_API_KEY" \
    --dry-run=client -o yaml | kubectl apply -f -
else
  echo "==> OPENAI_API_KEY is not set; kagent-openai will remain unavailable until kagent-local-vault is seeded."
fi

TARGET="$(yq -r '.registry.target' "$REGISTRY_FILE")"
LOGIN_USER="${GHCR_USER:-${GITHUB_ACTOR:-}}"
LOGIN_TOKEN="${GHCR_TOKEN:-${GITHUB_TOKEN:-}}"
PULL_SECRET_NAME="${GHCR_PULL_SECRET_NAME:-ghcr-pull-secret}"
if [[ -n "$LOGIN_TOKEN" && -n "$LOGIN_USER" ]]; then
  echo "==> Creating image pull secret '$PULL_SECRET_NAME' in '$NAMESPACE'..."
  kubectl -n "$NAMESPACE" create secret docker-registry "$PULL_SECRET_NAME" \
    --docker-server="${TARGET%%/*}" --docker-username="$LOGIN_USER" \
    --docker-password="$LOGIN_TOKEN" --docker-email="${GHCR_EMAIL:-unused@example.com}" \
    --dry-run=client -o yaml | kubectl apply -f -
else
  echo "==> No GHCR credentials; assuming the mirror is public or the pull secret already exists."
fi

echo "==> Applying Argo CD controller RBAC in '$NAMESPACE'..."
kubectl apply -f "$RBAC"
echo "Done. Argo CD can now reconcile kagent."
echo "Register/sync: scripts/argocd/argocd-sync.sh $ENVIRONMENT"
