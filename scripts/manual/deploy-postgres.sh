#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Deploy the PostgreSQL platform (CloudNativePG OPERATOR) to an environment.
#
#   operator chart : infrastructure/charts/cloudnative-pg-operator
#   prereq bundle  : infrastructure/environments/<env>/postgres/manifests/prereq
#                    (cnpg-system namespace + Argo CD controller RBAC)
#
# The operator is CLUSTER-WIDE. Application-owned Postgres clusters are deployed
# by the application that needs them, INTO that application's own namespace,
# reusing the vendored cloudnative-pg-cluster chart (see keycloak / argo-workflows).
# There is no shared `postgres` namespace or shared cluster.
#
# This is the imperative/local path (primarily for kind). In dev/prod, ArgoCD
# reconciles the same operator chart + values via infrastructure/releases/. See
# platforms/postgres/docs/RUNBOOK.md.
#
# Usage:
#   scripts/manual/deploy-postgres.sh [environment]   # default: kind
#
# Prereqs: a running cluster and helm/kubectl/yq. For image pulls from a private
# mirror, export GHCR_USER + GHCR_TOKEN.
# ---------------------------------------------------------------------------
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
ENVIRONMENT="${1:-kind}"

CHARTS="$REPO_ROOT/infrastructure/charts"
ENV_DIR="$REPO_ROOT/infrastructure/environments/$ENVIRONMENT"
PROD_DIR="$ENV_DIR/postgres"
MANIFESTS="$PROD_DIR/manifests"
REGISTRY_FILE="$REPO_ROOT/infrastructure/registry.yaml"

OP_CHART="$CHARTS/cloudnative-pg-operator"
OP_VALUES="$PROD_DIR/operator-values.yaml"

for f in "$OP_CHART/Chart.yaml" "$OP_VALUES" "$REGISTRY_FILE"; do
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
echo "Operator    : $OP_CHART (-f $(basename "$OP_VALUES"))"

ensure_pull_secret() {
  local ns="$1"
  kubectl create namespace "$ns" --dry-run=client -o yaml | kubectl apply -f - >/dev/null 2>&1 || true
  [[ -z "$LOGIN_TOKEN" || -z "$LOGIN_USER" ]] && { echo "==> No GHCR creds; skipping pull-secret in $ns."; return 0; }
  kubectl -n "$ns" create secret docker-registry "$PULL_SECRET_NAME" \
    --docker-server="$REGISTRY_HOST" --docker-username="$LOGIN_USER" \
    --docker-password="$LOGIN_TOKEN" --docker-email="${GHCR_EMAIL:-unused@example.com}" \
    --dry-run=client -o yaml | kubectl apply -f -
}

echo "==> Ensuring GHCR pull secret in cnpg-system..."
ensure_pull_secret cnpg-system

# --- 1) Prereq bundle (namespace + Argo CD controller RBAC) ------------------
apply_if_present() {
  local f="$1"
  if [[ -f "$f" ]]; then kubectl apply -f "$f"; else echo "    (skip: $(basename "$f") not present for $ENVIRONMENT)"; fi
}
echo "==> Applying prereq (cnpg-system namespace + Argo CD RBAC)..."
apply_if_present "$MANIFESTS/prereq/namespaces.yaml"
apply_if_present "$MANIFESTS/prereq/argocd-rbac.yaml"

# --- 2) Operator chart ------------------------------------------------------
echo "==> Installing CloudNativePG operator (chart)..."
helm upgrade --install cloudnative-pg "$OP_CHART" \
  --namespace cnpg-system --create-namespace \
  -f "$OP_VALUES" --wait

echo "Done. The CloudNativePG operator is running in cnpg-system and watches all"
echo "namespaces. Deploy application-owned clusters with the cloudnative-pg-cluster"
echo "chart into each application's own namespace (see keycloak / argo-workflows)."
