#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Deploy the PostgreSQL platform (CloudNativePG) to an environment using BOTH
# vendored Helm charts plus the surrounding raw manifests.
#
#   operator chart : infrastructure/charts/cloudnative-pg-operator
#   cluster chart  : infrastructure/charts/cloudnative-pg-cluster
#   raw manifests  : infrastructure/environments/<env>/postgres/manifests/{namespace,external-secrets,storage,networking}
#
# This is the imperative/local path (primarily for kind). In dev/prod, ArgoCD
# reconciles the same charts + values via infrastructure/releases/. See
# platforms/postgres/docs/RUNBOOK.md.
#
# Usage:
#   scripts/manual/deploy-postgres.sh [environment]   # default: kind
#
# Prereqs: a running cluster, the External Secrets Operator installed
# (shared infra), and helm/kubectl/yq. For image pulls from a private mirror,
# export GHCR_USER + GHCR_TOKEN.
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
CL_CHART="$CHARTS/cloudnative-pg-cluster"
OP_VALUES="$PROD_DIR/operator-values.yaml"
CL_VALUES="$PROD_DIR/cluster-values.yaml"

for f in "$OP_CHART/Chart.yaml" "$CL_CHART/Chart.yaml" "$OP_VALUES" "$CL_VALUES" "$REGISTRY_FILE"; do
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
echo "Cluster     : $CL_CHART (-f $(basename "$CL_VALUES"))"

ensure_pull_secret() {
  local ns="$1"
  kubectl create namespace "$ns" --dry-run=client -o yaml | kubectl apply -f - >/dev/null 2>&1 || true
  [[ -z "$LOGIN_TOKEN" || -z "$LOGIN_USER" ]] && { echo "==> No GHCR creds; skipping pull-secret in $ns."; return 0; }
  kubectl -n "$ns" create secret docker-registry "$PULL_SECRET_NAME" \
    --docker-server="$REGISTRY_HOST" --docker-username="$LOGIN_USER" \
    --docker-password="$LOGIN_TOKEN" --docker-email="${GHCR_EMAIL:-unused@example.com}" \
    --dry-run=client -o yaml | kubectl apply -f -
}

echo "==> Ensuring GHCR pull secret in cnpg-system + postgres..."
ensure_pull_secret cnpg-system
ensure_pull_secret postgres

# --- 0) External Secrets Operator must be present ---------------------------
if ! kubectl get crd externalsecrets.external-secrets.io >/dev/null 2>&1; then
  echo "Error: External Secrets Operator not installed. Deploy shared infra first:"
  echo "  scripts/manual/deploy-external-secrets.sh"
  exit 1
fi

# --- 1) Operator chart ------------------------------------------------------
echo "==> Installing CloudNativePG operator (chart)..."
helm upgrade --install cloudnative-pg "$OP_CHART" \
  --namespace cnpg-system --create-namespace \
  -f "$OP_VALUES" --wait

# --- 2) Namespace + secret wiring -------------------------------------------
echo "==> Applying postgres namespace + External Secrets..."
apply_if_present() {
  local f="$1"
  if [[ -f "$f" ]]; then kubectl apply -f "$f"; else echo "    (skip: $(basename "$f") not present for $ENVIRONMENT)"; fi
}
apply_if_present "$MANIFESTS/prereq/namespaces.yaml"
echo "    NOTE: fill in vault placeholders in external-secrets.yaml first."
apply_if_present "$MANIFESTS/external-secrets.yaml"
echo "==> Granting Argo CD controller RBAC in cnpg-system + postgres..."
apply_if_present "$MANIFESTS/prereq/argocd-rbac.yaml"

# --- 3) kind-only local storage ---------------------------------------------
if [[ "$ENVIRONMENT" == "kind" ]]; then
  if docker inspect distributed-cluster-worker >/dev/null 2>&1; then
    docker exec distributed-cluster-worker mkdir -p \
      /opt/postgres-data/instance-1 /opt/postgres-data/instance-2 /opt/postgres-data/instance-3
  fi
  echo "==> Applying dedicated StorageClass + local PVs (kind)..."
  apply_if_present "$MANIFESTS/storage.yaml"
else
  echo "    Skipping kind-only local storage; set cluster.storage.storageClass for $ENVIRONMENT."
fi

# --- 4) Cluster chart -------------------------------------------------------
# Migration SQL ConfigMap must exist BEFORE the cluster installs: the kind
# cluster-values reference `postgres-migrations` via postInitApplicationSQLRefs,
# and CNPG reads it during initdb (which runs in the helm install below).
echo "==> Applying postgres-migrations ConfigMap (kustomize)..."
kubectl apply -k "$REPO_ROOT/infrastructure/products/postgres/migrations/"

echo "==> Installing CloudNativePG cluster (chart)..."
helm upgrade --install postgres "$CL_CHART" \
  --namespace postgres --create-namespace \
  -f "$CL_VALUES" --wait

echo "==> Waiting for the postgres cluster to become ready..."
kubectl -n postgres wait --for=condition=Ready cluster/postgres --timeout=300s || {
  echo "Cluster not ready. Check ESO sync + vault config:"
  echo "  kubectl -n postgres get externalsecret,secret,cluster"
  exit 1
}

# --- 5) Networking (best-effort; requires kgateway) -------------------------
if [[ -f "$MANIFESTS/networking.yaml" ]]; then
  echo "==> Applying NetworkPolicy / ReferenceGrant / TCPRoute..."
  kubectl apply -f "$MANIFESTS/networking.yaml" || \
    echo "    warning: networking.yaml not fully applied (kgateway CRDs may be absent)."
else
  echo "==> No networking.yaml for $ENVIRONMENT; skipping."
fi

echo "Done. PostgreSQL is available in-cluster at:"
echo "  postgres-rw.postgres.svc.cluster.local:5432  (read-write)"
echo "  postgres-ro.postgres.svc.cluster.local:5432  (read-only)"
