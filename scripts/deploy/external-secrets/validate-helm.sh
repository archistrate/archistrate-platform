#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ENVIRONMENT="${1:-kind}"
ENV_DIR="$SCRIPT_DIR/$ENVIRONMENT"
# Version/registry is shared across environments (single source of truth).
VARIABLES_FILE="$SCRIPT_DIR/variables.yaml"
VALUES_DIR="$ENV_DIR/values"
CONFIG_VALUES="$VALUES_DIR/values.yaml"
CURRENT_RELEASE_VALUES="$VALUES_DIR/current-release-values.yaml"
NEW_CHART_VALUES="$VALUES_DIR/new-chart-values.yaml"
RELEASE_NAME="${HELM_RELEASE_NAME:-external-secrets}"
NAMESPACE="${HELM_NAMESPACE:-external-secrets}"

if [[ ! -f "$VARIABLES_FILE" ]]; then
  echo "Error: shared variables file not found: $VARIABLES_FILE"
  exit 1
fi

if [[ ! -d "$VALUES_DIR" ]]; then
  echo "Error: values directory not found for environment '$ENVIRONMENT': $VALUES_DIR"
  exit 1
fi

if [[ ! -f "$CONFIG_VALUES" ]]; then
  echo "Error: values file not found for environment '$ENVIRONMENT': $CONFIG_VALUES"
  exit 1
fi

TARGET="$(yq -r '.registry.target' "$VARIABLES_FILE")"
CHART_VERSION="$(yq -r '.helmCharts.externalSecrets.version' "$VARIABLES_FILE")"
IMAGE_TAG="$(yq -r '.images.externalSecrets.tag' "$VARIABLES_FILE")"

if [[ "$TARGET" == "ghcr.io/<REGISTRY_NAMESPACE>" || -z "$TARGET" ]]; then
  echo "Error: set registry.target in $VARIABLES_FILE to your GHCR namespace."
  exit 1
fi

CHART_REF="oci://${TARGET}/charts/external-secrets"

echo "==> Gathering values for $ENVIRONMENT"
echo "  chart: $CHART_REF:$CHART_VERSION"
echo "  image tag: $IMAGE_TAG"
echo "  env values: $CONFIG_VALUES"

if helm status "$RELEASE_NAME" -n "$NAMESPACE" >/dev/null 2>&1; then
  echo "==> Capturing current Helm release values"
  helm get values "$RELEASE_NAME" -n "$NAMESPACE" -o yaml > "$CURRENT_RELEASE_VALUES"
  echo "Current release values written to: $CURRENT_RELEASE_VALUES"
else
  echo "==> No existing Helm release found for '$RELEASE_NAME' in namespace '$NAMESPACE'."
  echo "Skipping current release export because this is a first-time install."
  echo "The current-release values file will stay empty until the release exists."
  : > "$CURRENT_RELEASE_VALUES"
fi

echo "==> Pulling chart defaults from the mirrored OCI chart"
helm show values "$CHART_REF" --version "$CHART_VERSION" > "$NEW_CHART_VALUES"
echo "Chart defaults written to: $NEW_CHART_VALUES"

echo "==> Your environment override file remains at: $CONFIG_VALUES"
echo "Use it as the merge target when you want to combine the current release values with the new chart defaults."

if command -v diff >/dev/null 2>&1 && [[ -s "$CURRENT_RELEASE_VALUES" ]] && [[ -s "$NEW_CHART_VALUES" ]]; then
  echo "==> Comparing current release values with the new chart defaults"
  diff -u "$CURRENT_RELEASE_VALUES" "$NEW_CHART_VALUES" || true
fi
