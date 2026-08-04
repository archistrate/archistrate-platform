#!/bin/bash
# ---------------------------------------------------------------------------
# Deploy the External Secrets Operator (ESO) to a target environment.
#
# ESO is SHARED infrastructure — deploy it once per cluster; any workload
# (PostgreSQL, apps, ...) can then define SecretStore/ExternalSecret resources
# in its own namespace. The chart + image are pulled from YOUR GHCR namespace
# (mirrored by the mirror-external-secrets GitHub Actions workflow).
#
# Prereqs:
#   - A running cluster for the selected environment
#   - helm, kubectl, yq installed
#   - registry.target in the selected environment variables file set to your GHCR namespace
#   - Either:
#       a) You are already logged in to GHCR: helm registry login ghcr.io
#       b) You export GHCR_USER + GHCR_TOKEN (or GITHUB_TOKEN), and this script
#          will log in for you.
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

# --- kubeconfig selection (mirrors deploy-kagent.sh) ------------------------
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

ESO_VER="$(yq -r '.helmCharts.externalSecrets.version' "$VARIABLES_FILE")"
ESO_IMG_TAG="$(yq -r '.images.externalSecrets.tag' "$VARIABLES_FILE")"
REGISTRY_HOST="${TARGET%%/*}"

echo "Environment     : $ENVIRONMENT"
echo "Target registry : $TARGET"
echo "ESO chart       : $ESO_VER"
echo "ESO image       : $TARGET/images/external-secrets:$ESO_IMG_TAG"
echo "Values file     : $VALUES_FILE"

# --- optional helm registry login via env vars ------------------------------
LOGIN_USER="${GHCR_USER:-${GITHUB_ACTOR:-}}"
LOGIN_TOKEN="${GHCR_TOKEN:-${GITHUB_TOKEN:-}}"
PULL_SECRET_NAME="${GHCR_PULL_SECRET_NAME:-ghcr-pull-secret}"

if [[ -n "$LOGIN_TOKEN" ]]; then
    if [[ -z "$LOGIN_USER" ]]; then
        echo "Error: token provided, but no username found."
        echo "Set GHCR_USER (or GITHUB_ACTOR) along with GHCR_TOKEN/GITHUB_TOKEN."
        exit 1
    fi

    echo "==> Logging in to $REGISTRY_HOST using env token..."
    echo "$LOGIN_TOKEN" | helm registry login "$REGISTRY_HOST" \
        --username "$LOGIN_USER" \
        --password-stdin
else
    echo "==> No GHCR_TOKEN/GITHUB_TOKEN provided; using existing Helm registry login session."
fi

echo "==> Verifying access to mirrored chart..."
if ! helm show chart "oci://${TARGET}/charts/external-secrets" --version "${ESO_VER}" >/dev/null 2>&1; then
    echo "Error: unable to access oci://${TARGET}/charts/external-secrets:${ESO_VER}."
    echo "Authenticate first with one of these options:"
    echo "  1) helm registry login ${REGISTRY_HOST} -u <github-user>"
    echo "  2) export GHCR_USER=<github-user> and GHCR_TOKEN=<pat>, then rerun this script"
    exit 1
fi

echo "==> Ensuring external-secrets namespace exists..."
kubectl create namespace external-secrets --dry-run=client -o yaml | kubectl apply -f -

HELM_IMAGE_PULL_ARGS=()
if kubectl -n external-secrets get secret "$PULL_SECRET_NAME" >/dev/null 2>&1; then
    echo "==> Reusing existing image pull secret: $PULL_SECRET_NAME"
    HELM_IMAGE_PULL_ARGS+=(--set "imagePullSecrets[0].name=${PULL_SECRET_NAME}")
elif [[ -n "$LOGIN_TOKEN" && -n "$LOGIN_USER" ]]; then
    echo "==> Creating image pull secret '$PULL_SECRET_NAME' for $REGISTRY_HOST..."
    kubectl -n external-secrets create secret docker-registry "$PULL_SECRET_NAME" \
        --docker-server="$REGISTRY_HOST" \
        --docker-username="$LOGIN_USER" \
        --docker-password="$LOGIN_TOKEN" \
        --dry-run=client -o yaml | kubectl apply -f -
    HELM_IMAGE_PULL_ARGS+=(--set "imagePullSecrets[0].name=${PULL_SECRET_NAME}")
else
    echo "==> No pull secret credentials provided and no existing pull secret found."
    echo "    If mirrored images are private, set GHCR_USER + GHCR_TOKEN (or GITHUB_TOKEN)."
fi

# --- Install External Secrets Operator (from mirrored GHCR chart) -----------
# Override image.repository/tag so all ESO pods (controller, webhook,
# cert-controller) pull from the GHCR mirror rather than upstream. `image.tag`
# defaults to the chart appVersion; we pin it to images.externalSecrets.tag.
# When bumping the chart, set that tag to the appVersion the new chart ships.
echo "==> Installing External Secrets Operator..."
helm upgrade --install external-secrets \
    "oci://${TARGET}/charts/external-secrets" \
    --version "${ESO_VER}" \
    --namespace external-secrets \
    --create-namespace \
    -f "$VALUES_FILE" \
    --wait

echo "==> Waiting for the ESO webhook to become ready..."
kubectl -n external-secrets wait --for=condition=available --timeout=300s \
    deployment/external-secrets-webhook || true

echo "Done. External Secrets Operator is installed."
echo "Consumers can now create SecretStore/ExternalSecret resources in their own"
echo "namespaces (see scripts/deploy/kind/postgres/external-secrets.yaml)."
