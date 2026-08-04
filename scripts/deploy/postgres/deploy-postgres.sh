#!/bin/bash
# ---------------------------------------------------------------------------
# Deploy the PostgreSQL (CloudNativePG) stack to a target environment.
#
# Pulls the CloudNativePG operator Helm chart and the PostgreSQL image from YOUR
# GHCR namespace (mirrored by the mirror-postgres GitHub Actions workflow).
# Nothing is vendored into git.
#
# Version/registry is shared across environments (single source of truth in
# variables.yaml). Only per-environment VALUES overlays differ
# (see <env>/values/values.yaml). Promotion re-points an environment at the
# same already-published artifact; it never rebuilds.
#
# Usage:
#   ./deploy-postgres.sh [environment]      # environment defaults to "kind"
#
# Prereqs:
#   - A running cluster for the selected environment
#   - The External Secrets Operator installed (shared infra):
#       ../external-secrets/deploy-external-secrets.sh
#   - helm, kubectl, yq installed
#   - registry.target in variables.yaml set to your GHCR namespace
#   - You are logged in to GHCR:  helm registry login ghcr.io
# ---------------------------------------------------------------------------
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ENVIRONMENT="${1:-kind}"
ENV_DIR="$SCRIPT_DIR/$ENVIRONMENT"
# Version/registry is shared across environments (single source of truth).
# Only the values overlay differs per environment.
VARIABLES_FILE="$SCRIPT_DIR/variables.yaml"
VALUES_FILE="$ENV_DIR/values/values.yaml"

if [[ ! -d "$ENV_DIR" ]]; then
    echo "Error: environment '$ENVIRONMENT' is not configured."
    echo "Expected directory: $ENV_DIR"
    exit 1
fi

if [[ ! -f "$VARIABLES_FILE" ]]; then
    echo "Error: shared variables file not found: $VARIABLES_FILE"
    exit 1
fi

if [[ ! -f "$VALUES_FILE" ]]; then
    echo "Error: values file not found for environment '$ENVIRONMENT': $VALUES_FILE"
    exit 1
fi

# --- kubeconfig selection (mirrors deploy-external-secrets.sh) ---------------
case "$ENVIRONMENT" in
    kind)
        PREFERRED_KUBECONFIG="$HOME/.kube/config_kind"
        ;;
    *)
        PREFERRED_KUBECONFIG="$HOME/.kube/config"
        ;;
esac
FALLBACK_KUBECONFIG="$HOME/.kube/config"
if [[ -f "$PREFERRED_KUBECONFIG" ]] && kubectl --kubeconfig "$PREFERRED_KUBECONFIG" config current-context >/dev/null 2>&1; then
    export KUBECONFIG="$PREFERRED_KUBECONFIG"
elif [[ -f "$FALLBACK_KUBECONFIG" ]] && kubectl --kubeconfig "$FALLBACK_KUBECONFIG" config current-context >/dev/null 2>&1; then
    echo "Warning: $PREFERRED_KUBECONFIG has no current context. Falling back to $FALLBACK_KUBECONFIG."
    export KUBECONFIG="$FALLBACK_KUBECONFIG"
else
    echo "Error: no valid kubeconfig with a current context was found."
    exit 1
fi

if ! kubectl cluster-info >/dev/null 2>&1; then
    echo "Error: kubernetes cluster is unreachable using KUBECONFIG=$KUBECONFIG"
    exit 1
fi

# --- read config from variables.yaml ----------------------------------------
require_yq() { command -v yq >/dev/null 2>&1 || { echo "Error: yq is required."; exit 1; }; }
require_yq

TARGET="$(yq -r '.registry.target' "$VARIABLES_FILE")"
if [[ "$TARGET" == "ghcr.io/<REGISTRY_NAMESPACE>" || -z "$TARGET" ]]; then
    echo "Error: set registry.target in $VARIABLES_FILE to your GHCR namespace (e.g. ghcr.io/your-org)."
    exit 1
fi

LOGIN_USER="${GHCR_USER:-${GITHUB_ACTOR:-}}"
LOGIN_TOKEN="${GHCR_TOKEN:-${GITHUB_TOKEN:-}}"
PULL_SECRET_NAME="${GHCR_PULL_SECRET_NAME:-ghcr-pull-secret}"
REGISTRY_HOST="${TARGET%%/*}"

ensure_pull_secret() {
    local namespace="$1"

    kubectl create namespace "$namespace" --dry-run=client -o yaml | kubectl apply -f - >/dev/null 2>&1

    if [[ -z "$LOGIN_TOKEN" || -z "$LOGIN_USER" ]]; then
        echo "==> No GHCR credentials available; skipping pull-secret creation in namespace $namespace."
        return 0
    fi

    kubectl -n "$namespace" create secret docker-registry "$PULL_SECRET_NAME" \
        --docker-server="$REGISTRY_HOST" \
        --docker-username="$LOGIN_USER" \
        --docker-password="$LOGIN_TOKEN" \
        --docker-email="${GHCR_EMAIL:-unused@example.com}" \
        --dry-run=client -o yaml | kubectl apply -f -

    for sa in default; do
        kubectl -n "$namespace" get serviceaccount "$sa" >/dev/null 2>&1 && \
            kubectl -n "$namespace" patch serviceaccount "$sa" \
                --type='merge' \
                -p "{\"imagePullSecrets\":[{\"name\":\"$PULL_SECRET_NAME\"}]}" >/dev/null 2>&1 || true
    done

    if [[ "$namespace" == "postgres" ]]; then
        kubectl -n "$namespace" get serviceaccount postgres >/dev/null 2>&1 && \
            kubectl -n "$namespace" patch serviceaccount postgres \
                --type='merge' \
                -p "{\"imagePullSecrets\":[{\"name\":\"$PULL_SECRET_NAME\"}]}" >/dev/null 2>&1 || true
    fi
}

CNPG_VER="$(yq -r '.helmCharts.cloudnativePg.version' "$VARIABLES_FILE")"
CNPG_OP_TAG="$(yq -r '.images.cnpgOperator.tag' "$VARIABLES_FILE")"
PG_TAG="$(yq -r '.images.postgres.tag' "$VARIABLES_FILE")"

echo "Environment     : $ENVIRONMENT"
echo "Target registry : $TARGET"
echo "CNPG chart      : $CNPG_VER"
echo "CNPG operator   : $TARGET/images/cloudnative-pg:$CNPG_OP_TAG"
echo "Postgres image  : $TARGET/images/postgresql:$PG_TAG"
echo "Values file     : $VALUES_FILE"

echo "==> Ensuring GHCR pull secret is available in CNPG namespaces..."
ensure_pull_secret cnpg-system
ensure_pull_secret postgres

# --- 0) Require the External Secrets Operator (shared infra) -----------------
# ESO is deployed independently so it can be reused by any workload. It must be
# present before this stack, because the CNPG Cluster consumes secrets that ESO
# materializes from your vault.
if ! kubectl get crd externalsecrets.external-secrets.io >/dev/null 2>&1; then
    echo "Error: External Secrets Operator is not installed on this cluster."
    echo "Deploy it first (shared infrastructure):"
    echo "  ../external-secrets/deploy-external-secrets.sh"
    exit 1
fi

# --- 1) CloudNativePG operator (from mirrored GHCR chart) --------------------
# The per-environment values overlay pins the operator image to the GHCR mirror
# and wires the image pull secret. `image.tag` defaults to the chart appVersion;
# the overlay pins it to images.cnpgOperator.tag. When bumping the chart, set
# that tag to the operator version the new chart release actually ships.
echo "==> Installing CloudNativePG operator..."
helm upgrade --install cloudnative-pg \
    "oci://${TARGET}/charts/cloudnative-pg" \
    --version "${CNPG_VER}" \
    --namespace cnpg-system \
    --create-namespace \
    -f "$VALUES_FILE" \
    --wait

# --- 2) Namespace + secret wiring + cluster ---------------------------------
echo "==> Creating postgres namespace..."
kubectl create namespace postgres --dry-run=client -o yaml | kubectl apply -f -

echo "==> Ensuring postgres data directories exist on KIND worker node..."
if [[ "$ENVIRONMENT" == "kind" ]]; then
    if docker inspect distributed-cluster-worker >/dev/null 2>&1; then
        docker exec distributed-cluster-worker mkdir -p \
            /opt/postgres-data/instance-1 \
            /opt/postgres-data/instance-2 \
            /opt/postgres-data/instance-3
    else
        echo "    Skipping: distributed-cluster-worker container not found (non-KIND env)."
    fi

    echo "==> Applying dedicated StorageClass, PVs, and PVCs (KIND local-path)..."
    kubectl apply -f "$SCRIPT_DIR/postgres-storage.yaml"
else
    echo "    Skipping KIND-specific local storage prep for environment '$ENVIRONMENT'."
    echo "    Configure a cloud StorageClass in postgres-cluster.yaml for dev/prod."
fi

echo "==> Applying External Secrets (SecretStore + ExternalSecret placeholders)..."
echo "    NOTE: fill in the <...> vault placeholders in external-secrets.yaml first."
kubectl apply -f "$SCRIPT_DIR/external-secrets.yaml"

echo "==> Rendering + applying CloudNativePG Cluster (substituting registry + version)..."
sed -e "s|ghcr.io/<REGISTRY_NAMESPACE>|${TARGET}|g" \
    -e "s|<POSTGRES_VERSION>|${PG_TAG}|g" \
    -e "s|<PULL_SECRET_NAME>|${PULL_SECRET_NAME}|g" \
    "$SCRIPT_DIR/postgres-cluster.yaml" \
    | kubectl apply -f -

echo "==> Waiting for the postgres cluster to become ready..."
kubectl -n postgres wait --for=condition=Ready cluster/postgres --timeout=300s || {
    echo "Cluster not ready yet. Check ExternalSecret sync and vault config:"
    echo "  kubectl -n postgres get externalsecret,secret,cluster"
    exit 1
}

echo "Done. PostgreSQL is available in-cluster at:"
echo "  postgres-rw.postgres.svc.cluster.local:5432  (read-write)"
echo "  postgres-ro.postgres.svc.cluster.local:5432  (read-only)"

# --- 4) Additional databases (Database CRD) ----------------------------------
# postgres-databases.yaml declares extra databases (e.g. mydb) via the CNPG
# Database CRD. Applied after the cluster is ready so the managed roles and
# ESO-synced secrets already exist when CNPG tries to set database ownership.
echo "==> Applying additional databases (postgres-databases.yaml)..."
kubectl apply -f "$SCRIPT_DIR/postgres-databases.yaml"
