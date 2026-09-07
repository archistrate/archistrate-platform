#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Seed kagent's OUT-OF-BAND secret (standalone; normally automatic).
#
# Namespace + Argo CD controller RBAC are now GitOps sync-wave "-2"
# prerequisites (environments/<env>/kagent/manifests/prereq), rendered by the
# kagent ApplicationSet. deploy-argo-cd.sh already auto-seeds this secret, so run
# this only to (re)seed it standalone: it ensures the namespace exists and seeds
# the TRUE secret Argo CD can't put in git — the OPENAI_API_KEY backing Secret
# (kagent-local-vault, read by an ExternalSecret).
#
# Usage:
#   scripts/bootstrap/deploy-kagent.sh [environment]  # kind default
# ---------------------------------------------------------------------------
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
ENVIRONMENT="${1:-kind}"
NAMESPACE="kagent"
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

# --- /etc/hosts entries so the kgateway HTTPRoutes resolve locally -----------
# kagent.local served by the shared gateway on 127.0.0.1. Also iam.local.
HOST="kagent.local"
if ! grep -qE "[[:space:]]${HOST}([[:space:]]|$)" /etc/hosts 2>/dev/null; then
  HOST_ENTRY="127.0.0.1   ${HOST}"
  echo "Adding '$HOST_ENTRY' to /etc/hosts..."
  echo "$HOST_ENTRY" | sudo tee -a /etc/hosts > /dev/null
fi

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

echo "Done. OPENAI vault seeded; Argo CD manages kagent (namespace/RBAC are GitOps prereqs; image pull auth is node-level)."
echo "Install/observe: scripts/bootstrap/deploy-argo-cd.sh $ENVIRONMENT"
