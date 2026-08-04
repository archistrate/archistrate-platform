#!/bin/bash
# ---------------------------------------------------------------------------
# Snapshot the CURRENT CloudNativePG operator release values and the NEW chart
# defaults so you can compare/merge before an upgrade.
#
#   values.yaml               = your environment OVERRIDES (source of truth)
#   current-release-values.yaml = what the live release actually has
#   new-chart-values.yaml     = defaults shipped by the new chart version
#
# Usage:
#   ./validate-helm.sh [environment]      # environment defaults to "kind"
# ---------------------------------------------------------------------------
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
RELEASE_NAME="${HELM_RELEASE_NAME:-cloudnative-pg}"
NAMESPACE="${HELM_NAMESPACE:-cnpg-system}"

require_yq() { command -v yq >/dev/null 2>&1 || { echo "Error: yq is required."; exit 1; }; }
require_yq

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
CHART_VERSION="$(yq -r '.helmCharts.cloudnativePg.version' "$VARIABLES_FILE")"
IMAGE_TAG="$(yq -r '.images.cnpgOperator.tag' "$VARIABLES_FILE")"

if [[ "$TARGET" == "ghcr.io/<REGISTRY_NAMESPACE>" || -z "$TARGET" ]]; then
  echo "Error: set registry.target in $VARIABLES_FILE to your GHCR namespace."
  exit 1
fi

CHART_REF="oci://${TARGET}/charts/cloudnative-pg"

echo "==> Gathering values for $ENVIRONMENT"
echo "  chart: $CHART_REF:$CHART_VERSION"
echo "  image tag: $IMAGE_TAG"
echo "  env values: $CONFIG_VALUES"

# Keep the snapshot fresh regardless of run order; sets
# RELEASE_SNAPSHOT_POPULATED=1 only when a live release was actually captured.
RELEASE_SNAPSHOT_POPULATED=0
refresh_release_snapshot() {
  local out="$1"
  mkdir -p "$(dirname "$out")"
  if helm status "$RELEASE_NAME" -n "$NAMESPACE" >/dev/null 2>&1; then
    if helm get values "$RELEASE_NAME" -n "$NAMESPACE" -o yaml > "$out" 2>/dev/null; then
      RELEASE_SNAPSHOT_POPULATED=1
      local n
      n="$(grep -cvE '^[[:space:]]*(#|$)' "$out" 2>/dev/null || true)"
      echo "==> Release '$RELEASE_NAME' found in '$NAMESPACE'; captured ${n:-0} value line(s)."
      echo "    -> $out"
    else
      echo "==> WARNING: could not read values for '$RELEASE_NAME'; leaving snapshot unchanged."
    fi
  else
    {
      echo "# No live Helm release '$RELEASE_NAME' in namespace '$NAMESPACE'"
      echo "# as of $(date -u '+%Y-%m-%dT%H:%M:%SZ')."
      echo "# First-time install: this snapshot populates after the deploy script runs."
    } > "$out"
    echo "==> No live release '$RELEASE_NAME' in '$NAMESPACE' (first install)."
    echo "    Wrote placeholder note -> $out"
  fi
}

echo "==> Refreshing current-release snapshot"
refresh_release_snapshot "$CURRENT_RELEASE_VALUES"

echo "==> Pulling chart defaults from the mirrored OCI chart"
helm show values "$CHART_REF" --version "$CHART_VERSION" > "$NEW_CHART_VALUES"
echo "Chart defaults written to: $NEW_CHART_VALUES"

echo "==> Your environment override file remains at: $CONFIG_VALUES"
echo "Use it as the merge target when you want to combine the current release values with the new chart defaults."

if command -v diff >/dev/null 2>&1 && [[ "$RELEASE_SNAPSHOT_POPULATED" == "1" ]] && [[ -s "$NEW_CHART_VALUES" ]]; then
  echo "==> Comparing current release values with the new chart defaults"
  diff -u "$CURRENT_RELEASE_VALUES" "$NEW_CHART_VALUES" || true
fi
