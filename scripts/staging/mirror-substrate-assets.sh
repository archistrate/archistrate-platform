#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# mirror-substrate-assets.sh — mirror Agent Substrate sandbox assets (gVisor
# release tarballs) into an EKS environment's S3 assets bucket.
#
# Usage:
#   scripts/staging/mirror-substrate-assets.sh <dev|prod>
#   DRY_RUN=1 scripts/staging/mirror-substrate-assets.sh dev   # plan only
#
# The asset list is NOT duplicated here: it is the vendored chart's
# gvisor-default SandboxConfig (infrastructure/charts/substrate, chart patch
# 0002), rendered twice —
#   * with chart defaults        -> upstream source URLs (gs://gvisor/...)
#   * with the env's values      -> mirror URLs (gvisorAssets.baseURL, s3://...)
# — paired by position, with upstream's sha256 pins. So a chart bump that adds a
# gVisor version is mirrored by simply re-running this script.
#
# Each asset is downloaded over HTTPS from the public GCS bucket, verified
# against the pinned sha256 (a mismatch aborts), and uploaded with the digest
# recorded as object metadata (x-amz-meta-sha256). Objects already present with
# the same sha256 are skipped, so the script is idempotent. atelet re-verifies
# the sha256 of every asset it fetches.
#
# Run this BEFORE syncing a substrate chart bump in dev/prod: an s3:// asset the
# mirror lacks is NOT fetched from the internet as a fallback, so new worker
# nodes could not start gVisor sandboxes.
#
# Requires: helm, yq, curl, sha256sum, aws (credentials allowed to
# s3:PutObject/GetObject on the assets bucket — an operator/CI role, never the
# cluster: atelet only has s3:GetObject).
# ---------------------------------------------------------------------------
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
CHART="$REPO_ROOT/infrastructure/charts/substrate"
TEMPLATE="templates/sandboxconfig-gvisor.yaml"
DRY_RUN="${DRY_RUN:-0}"

ENV_NAME="${1:-}"
case "$ENV_NAME" in
  dev|prod) ;;
  *) echo "Usage: $0 <dev|prod>"; exit 2 ;;
esac
VALUES="$REPO_ROOT/infrastructure/environments/$ENV_NAME/substrate/substrate-values.yaml"

for bin in helm yq curl sha256sum; do
  command -v "$bin" >/dev/null 2>&1 || { echo "Error: $bin is required."; exit 1; }
done
if [[ "$DRY_RUN" != "1" ]]; then
  command -v aws >/dev/null 2>&1 || { echo "Error: aws CLI is required."; exit 1; }
fi

render() {
  # $@: extra helm args. Prints "<url> <sha256>" per asset, in document order.
  helm template substrate "$CHART" --namespace ate-system --show-only "$TEMPLATE" "$@" \
    | yq -r '.spec.versions[].assets[][] | .url + " " + .sha256'
}

mapfile -t SOURCES < <(render)
mapfile -t TARGETS < <(render -f "$VALUES")

[[ "${#SOURCES[@]}" -gt 0 ]] || { echo "Error: no assets rendered from $CHART/$TEMPLATE"; exit 1; }
[[ "${#SOURCES[@]}" -eq "${#TARGETS[@]}" ]] || { echo "Error: source/target asset counts differ"; exit 1; }

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

echo "Mirroring ${#SOURCES[@]} substrate sandbox asset(s) for $ENV_NAME"
rc=0
for i in "${!SOURCES[@]}"; do
  read -r src src_sha <<<"${SOURCES[$i]}"
  read -r dst dst_sha <<<"${TARGETS[$i]}"
  if [[ "$src_sha" != "$dst_sha" ]]; then
    echo "::error::asset $i: sha256 differs between default and $ENV_NAME render"; exit 1
  fi
  if [[ "$src" == "$dst" ]]; then
    echo "  = $src (gvisorAssets.baseURL unset for $ENV_NAME; nothing to mirror)"
    continue
  fi
  [[ "$src" == gs://* ]] || { echo "::error::unexpected source scheme: $src"; exit 1; }
  [[ "$dst" == s3://* ]] || { echo "::error::mirror URL must be s3://: $dst"; exit 1; }

  src_https="https://storage.googleapis.com/${src#gs://}"
  dst_path="${dst#s3://}"
  bucket="${dst_path%%/*}"
  key="${dst_path#*/}"

  if [[ "$DRY_RUN" == "1" ]]; then
    echo "  ~ $src_https -> $dst (sha256 $src_sha) [dry run]"
    continue
  fi

  existing="$(aws s3api head-object --bucket "$bucket" --key "$key" \
    --query 'Metadata.sha256' --output text 2>/dev/null || true)"
  if [[ "$existing" == "$src_sha" ]]; then
    echo "  = $dst (present, sha256 matches)"
    continue
  fi

  file="$WORK/asset-$i"
  echo "  ↓ $src_https"
  curl -fsSL --retry 3 -o "$file" "$src_https"
  got="$(sha256sum "$file" | cut -d' ' -f1)"
  if [[ "$got" != "$src_sha" ]]; then
    echo "::error::sha256 mismatch for $src_https: got $got, pinned $src_sha"
    rc=1
    rm -f "$file"
    continue
  fi
  aws s3 cp --only-show-errors "$file" "$dst" --metadata "sha256=$src_sha"
  echo "  ↑ $dst"
  rm -f "$file"
done

exit "$rc"
