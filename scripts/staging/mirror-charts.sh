#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Vendor (mirror) upstream Helm charts into infrastructure/charts/<name>/.
#
# Reads the chart list from infrastructure/registry.yaml and, for each chart
# with a pinned upstreamRepo + version, pulls and UNPACKS the chart source into
# its target directory. This is the "vendor full chart source" model: the chart
# files are committed to git so ArgoCD renders them straight from the repo.
#
# Usage:
#   scripts/staging/mirror-charts.sh [chart-name ...]
#     (no args) refresh every chart with a pinned version
#     chart-name limit to specific chart(s) by their `name` in registry.yaml
#
# Exit status is non-zero if any pinned chart fails to vendor.
# ---------------------------------------------------------------------------
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
REGISTRY_FILE="$REPO_ROOT/infrastructure/registry.yaml"
CHARTS_DIR="$REPO_ROOT/infrastructure/charts"

command -v helm >/dev/null 2>&1 || { echo "Error: helm is required."; exit 1; }
command -v yq   >/dev/null 2>&1 || { echo "Error: yq is required.";   exit 1; }
[[ -f "$REGISTRY_FILE" ]] || { echo "Error: $REGISTRY_FILE not found."; exit 1; }

# Selection: all charts, or only those named on the command line.
declare -A WANT=()
for a in "$@"; do WANT["$a"]=1; done

count="$(yq -r '.charts | length' "$REGISTRY_FILE")"
rc=0

for i in $(seq 0 $((count - 1))); do
  name="$(yq -r ".charts[$i].name" "$REGISTRY_FILE")"
  repo="$(yq -r ".charts[$i].upstreamRepo" "$REGISTRY_FILE")"
  uname="$(yq -r ".charts[$i].upstreamName" "$REGISTRY_FILE")"
  version="$(yq -r ".charts[$i].version" "$REGISTRY_FILE")"

  # Honour an explicit selection.
  if [[ ${#WANT[@]} -gt 0 && -z "${WANT[$name]:-}" ]]; then continue; fi

  if [[ -z "$repo" || "$repo" == "null" || -z "$version" || "$version" == "null" ]]; then
    echo "==> Skipping '$name' (no upstreamRepo/version pinned)."
    continue
  fi

  dest="$CHARTS_DIR/$name"
  echo "==> Vendoring $uname:$version from $repo -> infrastructure/charts/$name"

  tmp="$(mktemp -d)"
  if [[ "$repo" == oci://* ]]; then
    chart_ref="${repo%/}/$uname"
    pull_args=("$chart_ref" --version "$version" --untar --untardir "$tmp")
  else
    pull_args=("$uname" --repo "$repo" --version "$version" --untar --untardir "$tmp")
  fi
  if ! helm pull "${pull_args[@]}"; then
    echo "::error::failed to pull $uname:$version from $repo"
    rm -rf "$tmp"; rc=1; continue
  fi

  # helm untars into <tmp>/<upstreamName>; replace the vendored copy atomically.
  rm -rf "$dest"
  mkdir -p "$CHARTS_DIR"
  mv "$tmp/$uname" "$dest"
  rm -rf "$tmp"

  vv="$(yq -r '.version' "$dest/Chart.yaml" 2>/dev/null || echo '?')"
  echo "    vendored chart version: $vv"
done

exit "$rc"
