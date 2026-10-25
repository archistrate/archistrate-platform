#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Mirror container images into the GHCR namespace and record their digests.
#
# For every entry in infrastructure/images/<component>/images.yaml this script:
#   1. copies <source>:<tag> -> <registry.target>/images/<name>:<tag>
#   2. resolves the pushed digest and writes it back into the images.yaml
#      (the `digest` field) so deployments can pin by digest.
#
# Requires `crane` (preferred) or `skopeo`. In CI, log in to GHCR first.
#
# Usage:
#   scripts/staging/mirror-images.sh [component ...]
#     (no args) mirror every component under infrastructure/images/
#     component  limit to specific component dir name(s)
#
# Env:
#   DRY_RUN=1   resolve+print digests without copying (no registry writes)
# ---------------------------------------------------------------------------
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
REGISTRY_FILE="$REPO_ROOT/infrastructure/registry.yaml"
IMAGES_DIR="$REPO_ROOT/infrastructure/images"

command -v yq >/dev/null 2>&1 || { echo "Error: yq is required."; exit 1; }
[[ -f "$REGISTRY_FILE" ]] || { echo "Error: $REGISTRY_FILE not found."; exit 1; }

TARGET="$(yq -r '.registry.target' "$REGISTRY_FILE")"
if [[ -z "$TARGET" || "$TARGET" == "null" || "$TARGET" == *"<REGISTRY_NAMESPACE>"* ]]; then
  echo "Error: set registry.target in $REGISTRY_FILE to your GHCR namespace."
  exit 1
fi

# Choose a copy/inspect backend.
COPY=""; DIGEST=""
if command -v crane >/dev/null 2>&1; then
  COPY="crane copy"; DIGEST="crane digest"
elif command -v skopeo >/dev/null 2>&1; then
  COPY="skopeo copy docker://__SRC__ docker://__DST__"; DIGEST="skopeo"
else
  echo "Error: need 'crane' or 'skopeo' to mirror images."; exit 1
fi

# Which components?
if [[ $# -gt 0 ]]; then
  components=("$@")
else
  mapfile -t components < <(cd "$IMAGES_DIR" && ls -1d */ 2>/dev/null | sed 's:/$::')
fi

rc=0
for comp in "${components[@]}"; do
  file="$IMAGES_DIR/$comp/images.yaml"
  [[ -f "$file" ]] || { echo "==> Skipping '$comp' (no images.yaml)."; continue; }

  n="$(yq -r '.images | length' "$file")"
  [[ "$n" == "0" || "$n" == "null" ]] && { echo "==> '$comp' has no images."; continue; }

  for i in $(seq 0 $((n - 1))); do
    name="$(yq -r ".images[$i].name" "$file")"
    source="$(yq -r ".images[$i].source" "$file")"
    tag="$(yq -r ".images[$i].tag" "$file")"
    dest="$TARGET/images/$name:$tag"
    # Platform-BUILT images (a `build:` block) are produced by build-images.sh,
    # not copied from upstream; `source` is only their base image.
    if [[ "$(yq -r ".images[$i].build // \"\" | type" "$file")" == "!!map" ]]; then
      echo "==> [$comp] $name:$tag is built (scripts/staging/build-images.sh) — skipping mirror."
      continue
    fi

    echo "==> [$comp] $source:$tag -> $dest"
    if [[ "${DRY_RUN:-0}" != "1" ]]; then
      if [[ "$DIGEST" == "crane digest" ]]; then
        crane copy "$source:$tag" "$dest" || { echo "::error::copy failed for $source:$tag"; rc=1; continue; }
        dg="$(crane digest "$dest" 2>/dev/null || true)"
      else
        skopeo copy "docker://$source:$tag" "docker://$dest" || { echo "::error::copy failed for $source:$tag"; rc=1; continue; }
        dg="$(skopeo inspect --format '{{.Digest}}' "docker://$dest" 2>/dev/null || true)"
      fi
    else
      # Dry-run: just resolve the SOURCE digest for reporting.
      if command -v crane >/dev/null 2>&1; then dg="$(crane digest "$source:$tag" 2>/dev/null || true)"; else dg=""; fi
    fi

    if [[ -n "${dg:-}" ]]; then
      echo "    digest: $dg"
      DIGEST_VAL="$dg" yq -i ".images[$i].digest = strenv(DIGEST_VAL)" "$file"
    else
      echo "    warning: could not resolve digest (left unchanged)."
    fi
  done
done

exit "$rc"
