#!/bin/bash

set -e

CONFIG_HOME="${XDG_CONFIG_HOME:-$HOME/.config}"
OPENCODE_CONFIG_DIR="$CONFIG_HOME/opencode"

# Install opencode
curl -fsSL https://opencode.ai/install | bash

# Ensure brew is available
bash "$(dirname "$0")/install-homebrew.sh"
eval "$(/home/linuxbrew/.linuxbrew/bin/brew shellenv 2>/dev/null)" || true

# Ensure node/npx is available for oh-my-opencode
if ! command -v npx &>/dev/null; then
    echo "Node.js not found. Installing via Homebrew..."
    brew install node
fi

# Ensure opencode config dir and base config before oh-my-opencode install
mkdir -p "$OPENCODE_CONFIG_DIR"
cat > "$OPENCODE_CONFIG_DIR/opencode.json" << 'EOJSON'
{
  "$schema": "https://opencode.ai/config.json",
  "model": "github-copilot/claude-sonnet-4.6",
  "enabled_providers": ["github-copilot"],
  "plugin": ["oh-my-opencode"]
}
EOJSON

# Configure oh-my-opencode agents to use GitHub Copilot models
# Models mapped to omo defaults (https://github.com/code-yeongyu/oh-my-openagent/blob/dev/docs/reference/configuration.md)
# using github-copilot as the provider for all.
#
# Default → GitHub Copilot equivalent:
#   sisyphus:          claude-opus-4-6       → github-copilot/claude-opus-4.6
#   hephaestus:        gpt-5.3-codex         → github-copilot/gpt-5.3-codex
#   oracle:            gpt-5.4               → github-copilot/gpt-5.4
#   librarian:         gemini-3-flash        → github-copilot/claude-haiku-4.5  (Gemini unavailable via Copilot; haiku is the closest fast/cheap model)
#   explore:           grok-code-fast-1      → github-copilot/grok-code-fast-1
#   multimodal-looker: gpt-5.3-codex         → github-copilot/gpt-5.3-codex
#   momus/metis:       follow oracle/sisyphus family
#   visual-engineering: gemini-3.1-pro       → github-copilot/claude-sonnet-4.6 (Gemini unavailable via Copilot)
#   ultrabrain:        gpt-5.2-codex         → github-copilot/gpt-5.4           (closest high-reasoning GPT on Copilot)
#   quick:             gpt-5-nano            → github-copilot/gpt-5.3-codex     (smallest available GPT on Copilot)
cat > "$OPENCODE_CONFIG_DIR/oh-my-opencode.json" << 'EOJSON'
{
  "$schema": "https://raw.githubusercontent.com/code-yeongyu/oh-my-opencode/master/assets/oh-my-opencode.schema.json",
  "model_fallback": false,
  "agents": {
    "sisyphus": {
      "model": "github-copilot/claude-opus-4.6"
    },
    "hephaestus": {
      "model": "github-copilot/gpt-5.3-codex"
    },
    "prometheus": {
      "model": "github-copilot/claude-opus-4.6"
    },
    "metis": {
      "model": "github-copilot/claude-opus-4.6"
    },
    "oracle": {
      "model": "github-copilot/gpt-5.4"
    },
    "momus": {
      "model": "github-copilot/gpt-5.4"
    },
    "librarian": {
      "model": "github-copilot/claude-haiku-4.5"
    },
    "explore": {
      "model": "github-copilot/grok-code-fast-1"
    },
    "multimodal-looker": {
      "model": "github-copilot/gpt-5.3-codex"
    },
    "atlas": {
      "model": "github-copilot/claude-opus-4.6"
    }
  },
  "categories": {
    "visual-engineering": {
      "model": "github-copilot/claude-sonnet-4.6"
    },
    "ultrabrain": {
      "model": "github-copilot/gpt-5.4"
    },
    "quick": {
      "model": "github-copilot/gpt-5.3-codex"
    },
    "unspecified-low": {
      "model": "github-copilot/claude-sonnet-4.6"
    },
    "unspecified-high": {
      "model": "github-copilot/claude-sonnet-4.6"
    },
    "writing": {
      "model": "github-copilot/claude-sonnet-4.6"
    },
    "deep": {
      "model": "github-copilot/claude-opus-4.6"
    },
    "artistry": {
      "model": "github-copilot/claude-sonnet-4.6"
    }
  }
}
EOJSON

# Install oh-my-opencode
# Adjust flags to match your subscriptions:
#   --claude=yes|max20   --openai=yes|no   --gemini=yes|no
#   --copilot=yes|no     --opencode-zen=yes|no
npx --yes oh-my-opencode install --no-tui \
    --claude=no \
    --openai=no \
    --gemini=no \
    --copilot=yes \
    --opencode-zen=no \
    --zai-coding-plan=no

# opencode
# opencode auth login
#┌─ The Magic Word ─────────────────────────────────────────────────┐
#│ Pro Tip: Include ultrawork (or ulw) in your prompt.               │
#│ All features work like magic—parallel agents, background tasks,   │
#│ deep exploration, and relentless execution until completion.      │
#└───────────────────────────────────────────────────────────────────┘

# After install:
# 1. Run: opencode
# 2. Run: /connect → search GitHub Copilot → auth at github.com/login/device
# 3. Type: ultrawork <your task>  (oh-my-opencode feature - multi-agent orchestration)
