#!/usr/bin/env bash
# Installs the MCP Inspector (@modelcontextprotocol/inspector) on macOS or WSL/Ubuntu.
# Run afterwards with: mcp-inspector   (UI at http://localhost:6274)
set -euo pipefail

MIN_NODE_MAJOR=22

node_major() {
  command -v node >/dev/null 2>&1 || { echo 0; return; }
  node -p 'process.versions.node.split(".")[0]'
}

install_node() {
  case "$(uname -s)" in
    Darwin)
      command -v brew >/dev/null 2>&1 || { echo "Homebrew required: install it from https://brew.sh" >&2; exit 1; }
      brew install node
      ;;
    Linux)
      if command -v brew >/dev/null 2>&1; then
        brew install node
      else
        sudo apt-get update
        sudo apt-get install -y ca-certificates curl
        curl -fsSL "https://deb.nodesource.com/setup_${MIN_NODE_MAJOR}.x" | sudo -E bash -
        sudo apt-get install -y nodejs
      fi
      ;;
    *) echo "Unsupported OS: $(uname -s)" >&2; exit 1 ;;
  esac
}

if [ "$(node_major)" -lt "$MIN_NODE_MAJOR" ]; then
  echo "Node.js >= ${MIN_NODE_MAJOR} not found; installing..."
  install_node
  hash -r
fi

# Avoid sudo for global installs when the npm prefix isn't user-writable (e.g. apt/NodeSource node).
NPM_PREFIX="$(npm config get prefix)"
if [ ! -w "$NPM_PREFIX/lib" ] && [ ! -w "$NPM_PREFIX" ]; then
  NPM_PREFIX="$HOME/.npm-global"
  mkdir -p "$NPM_PREFIX"
  npm config set prefix "$NPM_PREFIX"
  export PATH="$NPM_PREFIX/bin:$PATH"
  for rc in "$HOME/.bashrc" "$HOME/.zshrc"; do
    [ -f "$rc" ] && ! grep -q '.npm-global/bin' "$rc" && \
      echo 'export PATH="$HOME/.npm-global/bin:$PATH"' >> "$rc"
  done
  echo "Using user npm prefix $NPM_PREFIX (added to PATH in shell rc files)."
fi

npm install -g @modelcontextprotocol/inspector@latest

echo "node $(node --version), npm $(npm --version)"
command -v mcp-inspector
echo "Installed. Run 'mcp-inspector' (or 'npx @modelcontextprotocol/inspector')."
