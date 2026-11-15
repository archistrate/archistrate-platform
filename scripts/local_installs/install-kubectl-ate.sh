#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Install kubectl-ate (Agent Substrate CLI, used as `kubectl ate`).
#
# The version is the one the platform runs, read from
# infrastructure/images/substrate/images.yaml (substrate-bootstrap build args),
# so the local CLI never drifts from the cluster. The download is verified
# against the checksum pinned there (linux), or the release's .sha256 (macOS).
#
# Usage:  scripts/local_installs/install-kubectl-ate.sh
# Env:    KUBECTL_ATE_VERSION  override the pinned version (e.g. v1.0.2)
#         INSTALL_DIR          default: the first writable of $(brew --prefix)/bin
#                              and ~/.local/bin, else /usr/local/bin (sudo)
# Requires: curl, yq, sha256sum or shasum.
# ---------------------------------------------------------------------------
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IMAGES_FILE="$SCRIPT_DIR/../../infrastructure/images/substrate/images.yaml"

command -v curl >/dev/null 2>&1 || { echo "Error: curl is required."; exit 1; }
command -v yq >/dev/null 2>&1 || { echo "Error: yq is required (scripts/local_installs/install_yq.sh)."; exit 1; }

args() { yq -r ".images[] | select(.name == \"substrate-bootstrap\") | .build.args.$1 // \"\"" "$IMAGES_FILE"; }
PINNED_VERSION="$(args KUBECTL_ATE_VERSION)"
VERSION="${KUBECTL_ATE_VERSION:-$PINNED_VERSION}"
[[ -n "$VERSION" ]] || { echo "Error: no KUBECTL_ATE_VERSION in $IMAGES_FILE"; exit 1; }

case "$(uname -s)" in
  Linux) OS=linux ;;
  Darwin) OS=darwin ;;
  *) echo "Error: unsupported OS $(uname -s)"; exit 1 ;;
esac
case "$(uname -m)" in
  x86_64|amd64) ARCH=amd64 ;;
  aarch64|arm64) ARCH=arm64 ;;
  *) echo "Error: unsupported architecture $(uname -m)"; exit 1 ;;
esac

ASSET="kubectl-ate-$OS-$ARCH"
URL="https://github.com/kagent-dev/substrate/releases/download/$VERSION/$ASSET"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

echo "==> Downloading $ASSET $VERSION"
curl -fsSLo "$TMP/kubectl-ate" "$URL"

# Pinned checksum (linux, pinned version) > the release's own .sha256.
EXPECTED=""
if [[ "$OS" == linux && "$VERSION" == "$PINNED_VERSION" ]]; then
  EXPECTED="$(args "KUBECTL_ATE_SHA256_$(tr '[:lower:]' '[:upper:]' <<<"$ARCH")")"
fi
if [[ -z "$EXPECTED" ]]; then
  EXPECTED="$(curl -fsSL "$URL.sha256" | awk '{print $1}')"
  echo "    checksum from the release (.sha256)"
else
  echo "    checksum pinned in images/substrate/images.yaml"
fi
if command -v sha256sum >/dev/null 2>&1; then
  ACTUAL="$(sha256sum "$TMP/kubectl-ate" | awk '{print $1}')"
else
  ACTUAL="$(shasum -a 256 "$TMP/kubectl-ate" | awk '{print $1}')"
fi
[[ "$ACTUAL" == "$EXPECTED" ]] || { echo "Error: checksum mismatch (expected $EXPECTED, got $ACTUAL)"; exit 1; }

if [[ -z "${INSTALL_DIR:-}" ]]; then
  for d in "$(command -v brew >/dev/null 2>&1 && brew --prefix)/bin" "$HOME/.local/bin"; do
    if [[ "$d" != "/bin" && -d "$d" && -w "$d" ]]; then INSTALL_DIR="$d"; break; fi
  done
  INSTALL_DIR="${INSTALL_DIR:-/usr/local/bin}"
fi
SUDO=""
mkdir -p "$INSTALL_DIR" 2>/dev/null || true
[[ -w "$INSTALL_DIR" ]] || SUDO="sudo"
$SUDO install -m 0755 "$TMP/kubectl-ate" "$INSTALL_DIR/kubectl-ate"
echo "==> Installed $INSTALL_DIR/kubectl-ate ($VERSION)"
case ":$PATH:" in
  *":$INSTALL_DIR:"*) kubectl ate --version ;;
  *) echo "    Add $INSTALL_DIR to PATH, then use it as: kubectl ate ..." ;;
esac
