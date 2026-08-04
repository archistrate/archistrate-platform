#!/bin/bash
# ---------------------------------------------------------------------------
# Show what a `helm upgrade` of the CloudNativePG operator WOULD change for a
# given environment, BEFORE you apply it. This is the pre-upgrade gate.
#
# Primary path : uses the `helm-diff` plugin (databus23/helm-diff) to render a
#                live-vs-desired manifest diff for the release.
# Fallback path: if the plugin is absent, pulls the mirrored OCI chart, extracts
#                the .tgz, renders the NEW manifest with your env values, and
#                diffs it against the CURRENT live manifest (`helm get manifest`).
#                If there is no live release yet (first install), it just prints
#                the rendered manifest that WOULD be created.
#
# NOTE: this diffs the CNPG OPERATOR chart only. The Postgres Cluster/Storage/
# Database CRs are raw manifests applied by deploy-postgres.sh; review those with
# `kubectl diff -f <manifest>` after the operator is in place.
#
# Usage:
#   ./helm-diff.sh [environment]      # environment defaults to "kind"
#
# Env overrides:
#   HELM_RELEASE_NAME  (default: cloudnative-pg)
#   HELM_NAMESPACE     (default: cnpg-system)
# ---------------------------------------------------------------------------
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ENVIRONMENT="${1:-kind}"
ENV_DIR="$SCRIPT_DIR/$ENVIRONMENT"
# Version/registry is shared across environments (single source of truth).
VARIABLES_FILE="$SCRIPT_DIR/variables.yaml"
VALUES_FILE="$ENV_DIR/values/values.yaml"
RELEASE_NAME="${HELM_RELEASE_NAME:-cloudnative-pg}"
NAMESPACE="${HELM_NAMESPACE:-cnpg-system}"
VALUES_DIR="$ENV_DIR/values"
CURRENT_RELEASE_VALUES="$VALUES_DIR/current-release-values.yaml"

require_yq() { command -v yq >/dev/null 2>&1 || { echo "Error: yq is required."; exit 1; }; }
require_yq

if [[ ! -f "$VARIABLES_FILE" ]]; then
  echo "Error: shared variables file not found: $VARIABLES_FILE"
  exit 1
fi

if [[ ! -f "$VALUES_FILE" ]]; then
  echo "Error: values file not found for environment '$ENVIRONMENT': $VALUES_FILE"
  exit 1
fi

TARGET="$(yq -r '.registry.target' "$VARIABLES_FILE")"
CHART_VERSION="$(yq -r '.helmCharts.cloudnativePg.version' "$VARIABLES_FILE")"

if [[ "$TARGET" == "ghcr.io/<REGISTRY_NAMESPACE>" || -z "$TARGET" ]]; then
  echo "Error: set registry.target in $VARIABLES_FILE to your GHCR namespace."
  exit 1
fi

CHART_REF="oci://${TARGET}/charts/cloudnative-pg"

echo "==> Pre-upgrade diff for environment: $ENVIRONMENT"
echo "  release : $RELEASE_NAME (namespace: $NAMESPACE)"
echo "  chart   : $CHART_REF:$CHART_VERSION"
echo "  values  : $VALUES_FILE"

# Keep <env>/values/current-release-values.yaml fresh regardless of run order.
refresh_release_snapshot() {
  local out="$1"
  mkdir -p "$(dirname "$out")"
  if helm status "$RELEASE_NAME" -n "$NAMESPACE" >/dev/null 2>&1; then
    if helm get values "$RELEASE_NAME" -n "$NAMESPACE" -o yaml > "$out" 2>/dev/null; then
      local n
      n="$(grep -cvE '^[[:space:]]*(#|$)' "$out" 2>/dev/null || true)"
      echo "==> Snapshot refreshed: '$RELEASE_NAME' has ${n:-0} value line(s) -> $out"
    else
      echo "==> WARNING: could not read values for '$RELEASE_NAME'; leaving snapshot unchanged."
    fi
  else
    {
      echo "# No live Helm release '$RELEASE_NAME' in namespace '$NAMESPACE'"
      echo "# as of $(date -u '+%Y-%m-%dT%H:%M:%SZ')."
      echo "# First-time install: this snapshot populates after the deploy script runs."
    } > "$out"
    echo "==> No live release '$RELEASE_NAME'; wrote placeholder note -> $out"
  fi
}

refresh_release_snapshot "$CURRENT_RELEASE_VALUES"

# --- Detect the helm-diff plugin --------------------------------------------
has_helm_diff() {
  helm plugin list 2>/dev/null | awk '{print $1}' | grep -qix "diff"
}

if has_helm_diff; then
  echo "==> Using helm-diff plugin (live vs desired manifest)"
  helm diff upgrade "$RELEASE_NAME" "$CHART_REF" \
    --version "$CHART_VERSION" \
    --namespace "$NAMESPACE" \
    --install \
    -f "$VALUES_FILE"
  exit 0
fi

echo "==> helm-diff plugin not found; using manifest fallback."
echo "    (install the plugin for richer diffs:"
echo "       helm plugin install https://github.com/databus23/helm-diff )"

WORKDIR="$(mktemp -d)"
trap 'rm -rf "$WORKDIR"' EXIT

echo "==> Pulling + extracting chart ${CHART_REF}:${CHART_VERSION}"
helm pull "$CHART_REF" --version "$CHART_VERSION" --destination "$WORKDIR" >/dev/null
CHART_TGZ="$WORKDIR/cloudnative-pg-${CHART_VERSION}.tgz"
tar -xzf "$CHART_TGZ" -C "$WORKDIR"
CHART_DIR="$WORKDIR/cloudnative-pg"

NEW_MANIFEST="$WORKDIR/new-manifest.yaml"
CURRENT_MANIFEST="$WORKDIR/current-manifest.yaml"

echo "==> Rendering desired manifest from the new chart + env values"
helm template "$RELEASE_NAME" "$CHART_DIR" \
  --namespace "$NAMESPACE" \
  -f "$VALUES_FILE" > "$NEW_MANIFEST"

if helm status "$RELEASE_NAME" -n "$NAMESPACE" >/dev/null 2>&1; then
  echo "==> Capturing current live manifest"
  helm get manifest "$RELEASE_NAME" -n "$NAMESPACE" > "$CURRENT_MANIFEST"
  echo "==> Diff (current -> desired)"
  diff -u "$CURRENT_MANIFEST" "$NEW_MANIFEST" || true
else
  echo "==> No live release found; this is a first-time install."
  echo "==> Desired manifest that WOULD be created:"
  cat "$NEW_MANIFEST"
fi
