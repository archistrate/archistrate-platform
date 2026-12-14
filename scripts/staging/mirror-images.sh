#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Mirror container images into the GHCR namespace and record their digests.
#
# For every entry in infrastructure/images/<component>/images.yaml this script:
#   1. checks that the source publishes every REQUIRED_PLATFORMS entry (the
#      remote kind host is an arm64 Mac, EKS nodes are amd64); a single-arch
#      source fails instead of being mirrored and "working by luck" under
#      emulation
#   2. copies <source>:<tag> -> <registry.target>/images/<name>:<tag>, the WHOLE
#      multi-arch index (crane copy does by default; skopeo needs --all)
#   3. resolves the pushed digest and writes it back into the images.yaml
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
#   DRY_RUN=1   check platforms + resolve digests without copying (no registry writes)
#   REQUIRED_PLATFORMS  space-separated os/arch list [linux/amd64 linux/arm64]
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

REQUIRED_PLATFORMS="${REQUIRED_PLATFORMS:-linux/amd64 linux/arm64}"

# Choose a copy/inspect backend.
if command -v crane >/dev/null 2>&1; then
  BACKEND=crane
elif command -v skopeo >/dev/null 2>&1; then
  BACKEND=skopeo
else
  echo "Error: need 'crane' or 'skopeo' to mirror images."; exit 1
fi

raw_manifest() {
  if [[ "$BACKEND" == crane ]]; then crane manifest "$1"; else skopeo inspect --raw "docker://$1"; fi
}
raw_config() {
  if [[ "$BACKEND" == crane ]]; then crane config "$1"; else skopeo inspect --config --raw "docker://$1"; fi
}

# os/arch of every image in <ref> (an index lists several; a plain manifest is
# one image whose platform is in its config blob). arm64/v8 counts as arm64.
image_platforms() {
  local m
  m="$(raw_manifest "$1")" || return 1
  if [[ "$(yq -p json -r '.manifests | type' <<<"$m")" == "!!seq" ]]; then
    yq -p json -r '.manifests[].platform | select(.) | .os + "/" + .architecture' <<<"$m"
  else
    raw_config "$1" | yq -p json -r '.os + "/" + .architecture'
  fi | sort -u
}

missing_platforms() {
  local have p out=""
  have="$(image_platforms "$1")" || { echo "(manifest unreadable)"; return; }
  for p in $REQUIRED_PLATFORMS; do
    grep -qxF "$p" <<<"$have" || out+="$p "
  done
  echo "${out% }"
}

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
    missing="$(missing_platforms "$source:$tag")"
    if [[ -n "$missing" ]]; then
      echo "::error::$source:$tag lacks required platform(s): $missing (REQUIRED_PLATFORMS=\"$REQUIRED_PLATFORMS\")"
      rc=1; continue
    fi

    if [[ "${DRY_RUN:-0}" != "1" ]]; then
      ref="$dest"
      if [[ "$BACKEND" == crane ]]; then
        crane copy "$source:$tag" "$dest" || { echo "::error::copy failed for $source:$tag"; rc=1; continue; }
      else
        skopeo copy --all --preserve-digests "docker://$source:$tag" "docker://$dest" \
          || { echo "::error::copy failed for $source:$tag"; rc=1; continue; }
      fi
    else
      # Dry-run: just resolve the SOURCE digest for reporting.
      ref="$source:$tag"
    fi
    # Digest of the top-level manifest (the index for multi-arch images).
    if [[ "$BACKEND" == crane ]]; then
      dg="$(crane digest "$ref" 2>/dev/null || true)"
    else
      # Hash the exact bytes (pipefail: a failed inspect yields no digest).
      if h="$(skopeo inspect --raw "docker://$ref" 2>/dev/null | sha256sum)"; then dg="sha256:${h%% *}"; else dg=""; fi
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
