#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Build platform-owned container images and record their digests.
#
# Counterpart of mirror-images.sh for images the platform BUILDS rather than
# copies (an images.yaml entry with a `build:` block). For each such entry:
#   1. docker buildx build <build.context> (-f <build.dockerfile>) with every
#      <build.args> key as --build-arg, for <build.platforms> (default
#      linux/amd64,linux/arm64: the remote kind host is an arm64 Mac, EKS
#      nodes are amd64)
#   2. pushes <registry.target>/images/<name>:<tag>
#   3. resolves the pushed digest and writes it back into images.yaml
#
# Entries WITHOUT `build:` are ignored here (mirror-images.sh handles them).
#
# Usage:
#   scripts/staging/build-images.sh [component ...]
#     (no args) every component under infrastructure/images/
#     component  limit to specific component dir name(s)
#
# Env:
#   DRY_RUN=1   build for the local platform only and --load into docker
#               (no push, no digest writeback) — local verification
#
# Requires docker with buildx (+ QEMU/binfmt for cross-platform builds) and,
# for digest resolution, `crane` or `docker buildx imagetools`. In CI, log in
# to GHCR first (build-images.yml).
# ---------------------------------------------------------------------------
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
REGISTRY_FILE="$REPO_ROOT/infrastructure/registry.yaml"
IMAGES_DIR="$REPO_ROOT/infrastructure/images"

command -v yq     >/dev/null 2>&1 || { echo "Error: yq is required.";     exit 1; }
command -v docker >/dev/null 2>&1 || { echo "Error: docker is required."; exit 1; }

TARGET="$(yq -r '.registry.target' "$REGISTRY_FILE")"
if [[ -z "$TARGET" || "$TARGET" == "null" || "$TARGET" == *"<REGISTRY_NAMESPACE>"* ]]; then
  echo "Error: set registry.target in $REGISTRY_FILE to your GHCR namespace."
  exit 1
fi

if [[ $# -gt 0 ]]; then
  components=("$@")
else
  mapfile -t components < <(cd "$IMAGES_DIR" && ls -1d */ 2>/dev/null | sed 's:/$::')
fi

resolve_digest() {
  local ref="$1"
  if command -v crane >/dev/null 2>&1; then
    crane digest "$ref" 2>/dev/null || true
  else
    docker buildx imagetools inspect "$ref" --format '{{json .Manifest.Digest}}' 2>/dev/null | tr -d '"' || true
  fi
}

rc=0
for comp in "${components[@]}"; do
  file="$IMAGES_DIR/$comp/images.yaml"
  [[ -f "$file" ]] || { echo "==> Skipping '$comp' (no images.yaml)."; continue; }
  n="$(yq -r '.images | length' "$file")"
  [[ "$n" == "0" || "$n" == "null" ]] && continue

  for i in $(seq 0 $((n - 1))); do
    [[ "$(yq -r ".images[$i].build // \"\" | type" "$file")" == "!!map" ]] || continue

    name="$(yq -r ".images[$i].name" "$file")"
    tag="$(yq -r ".images[$i].tag" "$file")"
    context="$REPO_ROOT/$(yq -r ".images[$i].build.context" "$file")"
    dockerfile="$(yq -r ".images[$i].build.dockerfile // \"Dockerfile\"" "$file")"
    platforms="$(yq -r ".images[$i].build.platforms // \"linux/amd64,linux/arm64\"" "$file")"
    dest="$TARGET/images/$name:$tag"

    build_args=()
    while IFS= read -r kv; do
      [[ -n "$kv" ]] && build_args+=(--build-arg "$kv")
    done < <(yq -r ".images[$i].build.args // {} | to_entries | .[] | .key + \"=\" + .value" "$file")

    echo "==> [$comp] build $context ($dockerfile) -> $dest"
    if [[ "${DRY_RUN:-0}" == "1" ]]; then
      docker buildx build --load "${build_args[@]}" -f "$context/$dockerfile" -t "$dest" "$context" \
        || { echo "::error::build failed for $dest"; rc=1; }
      continue
    fi

    docker buildx build --push --platform "$platforms" "${build_args[@]}" \
      --label "org.opencontainers.image.revision=$(git -C "$REPO_ROOT" rev-parse HEAD 2>/dev/null || echo unknown)" \
      -f "$context/$dockerfile" -t "$dest" "$context" \
      || { echo "::error::build/push failed for $dest"; rc=1; continue; }

    dg="$(resolve_digest "$dest")"
    if [[ -n "$dg" ]]; then
      echo "    digest: $dg"
      DIGEST_VAL="$dg" yq -i ".images[$i].digest = strenv(DIGEST_VAL)" "$file"
    else
      echo "    warning: could not resolve digest (left unchanged)."
    fi
  done
done

exit "$rc"
