#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Deploy the External Secrets Operator (ESO) to an environment using the
# vendored Helm chart.
#
# ESO is SHARED infrastructure: it syncs secrets from an external vault into
# native Kubernetes Secrets for ANY workload (PostgreSQL, apps, ...). Deploy it
# once per cluster; consumers then define SecretStore/ExternalSecret resources
# in their own namespaces (e.g. infrastructure/environments/kind/postgres/
# manifests/external-secrets.yaml).
#
# This is the imperative/local path (primarily for kind). In GitOps, ArgoCD
# reconciles the same chart + values via infrastructure/releases/. See
# platforms/external-secrets/docs/RUNBOOK.md.
#
# Usage:
#   scripts/manual/deploy-external-secrets.sh [environment]   # default: kind
#
# Prereqs: a running cluster, and helm/kubectl/yq. For image pulls from a
# private mirror, export GHCR_USER + GHCR_TOKEN.
# ---------------------------------------------------------------------------
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
ENVIRONMENT="${1:-kind}"

CHART="$REPO_ROOT/infrastructure/charts/external-secrets"
ENV_DIR="$REPO_ROOT/infrastructure/environments/$ENVIRONMENT/external-secrets"
VALUES_FILE="$ENV_DIR/operator-values.yaml"
REGISTRY_FILE="$REPO_ROOT/infrastructure/registry.yaml"

for f in "$CHART/Chart.yaml" "$VALUES_FILE" "$REGISTRY_FILE"; do
  [[ -f "$f" ]] || { echo "Error: required file missing: $f"; exit 1; }
done
command -v helm >/dev/null 2>&1 || { echo "Error: helm is required."; exit 1; }
command -v kubectl >/dev/null 2>&1 || { echo "Error: kubectl is required."; exit 1; }
command -v yq >/dev/null 2>&1 || { echo "Error: yq is required."; exit 1; }

# --- kubeconfig selection ---------------------------------------------------
case "$ENVIRONMENT" in
  kind) PREFERRED_KUBECONFIG="$HOME/.kube/config_kind" ;;
  *)    PREFERRED_KUBECONFIG="$HOME/.kube/config" ;;
esac
FALLBACK_KUBECONFIG="$HOME/.kube/config"
if [[ -f "$PREFERRED_KUBECONFIG" ]] && kubectl --kubeconfig "$PREFERRED_KUBECONFIG" config current-context >/dev/null 2>&1; then
  export KUBECONFIG="$PREFERRED_KUBECONFIG"
elif [[ -f "$FALLBACK_KUBECONFIG" ]] && kubectl --kubeconfig "$FALLBACK_KUBECONFIG" config current-context >/dev/null 2>&1; then
  echo "Warning: $PREFERRED_KUBECONFIG has no current context. Falling back to $FALLBACK_KUBECONFIG."
  export KUBECONFIG="$FALLBACK_KUBECONFIG"
else
  echo "Error: no valid kubeconfig with a current context was found."; exit 1
fi
kubectl cluster-info >/dev/null 2>&1 || { echo "Error: cluster unreachable (KUBECONFIG=$KUBECONFIG)"; exit 1; }

TARGET="$(yq -r '.registry.target' "$REGISTRY_FILE")"
LOGIN_USER="${GHCR_USER:-${GITHUB_ACTOR:-}}"
LOGIN_TOKEN="${GHCR_TOKEN:-${GITHUB_TOKEN:-}}"
PULL_SECRET_NAME="${GHCR_PULL_SECRET_NAME:-ghcr-pull-secret}"
REGISTRY_HOST="${TARGET%%/*}"

echo "Environment : $ENVIRONMENT"
echo "Registry    : $TARGET"
echo "Chart       : $CHART (-f $(basename "$VALUES_FILE"))"

# --- Namespace + optional pull secret ---------------------------------------
echo "==> Ensuring external-secrets namespace exists..."
kubectl create namespace external-secrets --dry-run=client -o yaml | kubectl apply -f -

# Grant Argo CD's controller RBAC in this namespace (for GitOps management).
if [[ -f "$ENV_DIR/manifests/prereq/argocd-rbac.yaml" ]]; then
  echo "==> Applying Argo CD controller RBAC in external-secrets..."
  kubectl apply -f "$ENV_DIR/manifests/prereq/argocd-rbac.yaml"
fi

if [[ -n "$LOGIN_TOKEN" && -n "$LOGIN_USER" ]] && ! kubectl -n external-secrets get secret "$PULL_SECRET_NAME" >/dev/null 2>&1; then
  echo "==> Creating image pull secret '$PULL_SECRET_NAME'..."
  kubectl -n external-secrets create secret docker-registry "$PULL_SECRET_NAME" \
    --docker-server="$REGISTRY_HOST" --docker-username="$LOGIN_USER" \
    --docker-password="$LOGIN_TOKEN" --docker-email="${GHCR_EMAIL:-unused@example.com}" \
    --dry-run=client -o yaml | kubectl apply -f -
elif ! kubectl -n external-secrets get secret "$PULL_SECRET_NAME" >/dev/null 2>&1; then
  echo "==> No GHCR creds and no existing pull secret; assuming mirror is public."
fi

# --- Install External Secrets Operator (vendored chart) ---------------------
echo "==> Installing External Secrets Operator (chart)..."
helm upgrade --install external-secrets "$CHART" \
  --namespace external-secrets --create-namespace \
  -f "$VALUES_FILE" --wait

echo "==> Waiting for the ESO webhook to become ready..."
kubectl -n external-secrets wait --for=condition=available --timeout=300s \
  deployment/external-secrets-webhook || true

echo "Done. External Secrets Operator is installed."
echo "Consumers can now create SecretStore/ExternalSecret resources in their own"
echo "namespaces (e.g. infrastructure/environments/kind/postgres/manifests/external-secrets.yaml)."
