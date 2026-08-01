#!/bin/bash
# ---------------------------------------------------------------------------
# Deploy the External Secrets Operator (ESO) to a local KIND cluster.
#
# ESO is SHARED infrastructure — deploy it once per cluster; any workload
# (PostgreSQL, apps, ...) can then define SecretStore/ExternalSecret resources
# in its own namespace. The chart + image are pulled from YOUR GHCR namespace
# (mirrored by the mirror-external-secrets GitHub Actions workflow).
#
# Prereqs:
#   - A running KIND cluster (scripts/deploy/kind/deploy-kind.sh)
#   - helm, kubectl, yq installed
#   - registry.target in variables.yaml set to your GHCR namespace
#   - You are logged in to GHCR:  helm registry login ghcr.io
# ---------------------------------------------------------------------------
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
VARIABLES_FILE="$SCRIPT_DIR/variables.yaml"

# --- kubeconfig selection (mirrors deploy-kagent.sh) ------------------------
PREFERRED_KUBECONFIG="$HOME/.kube/config_kind"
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

echo "Target registry : $TARGET"
echo "ESO chart       : $ESO_VER"
echo "ESO image       : $TARGET/images/external-secrets:$ESO_IMG_TAG"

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
    --set installCRDs=true \
    --set "image.repository=${TARGET}/images/external-secrets" \
    --set "image.tag=${ESO_IMG_TAG}" \
    --wait

echo "==> Waiting for the ESO webhook to become ready..."
kubectl -n external-secrets wait --for=condition=available --timeout=300s \
    deployment/external-secrets-webhook || true

echo "Done. External Secrets Operator is installed."
echo "Consumers can now create SecretStore/ExternalSecret resources in their own"
echo "namespaces (see scripts/deploy/kind/postgres/external-secrets.yaml)."
