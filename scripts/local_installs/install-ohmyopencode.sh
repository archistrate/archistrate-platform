#!/bin/bash

set -e

CONFIG_HOME="${XDG_CONFIG_HOME:-$HOME/.config}"
OPENCODE_CONFIG_DIR="$CONFIG_HOME/opencode"

# Install opencode
curl -fsSL https://opencode.ai/install | bash

# Ensure brew is available
bash "$(dirname "$0")/install-homebrew.sh"
eval "$(/home/linuxbrew/.linuxbrew/bin/brew shellenv 2>/dev/null)" || true

# Ensure bun/bunx is available for oh-my-opencode
if ! command -v bunx &>/dev/null; then
    echo "Bun not found. Installing via official installer..."
    curl -fsSL https://bun.sh/install | bash
    export PATH="$HOME/.bun/bin:$PATH"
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

# Configure oh-my-openagent models using your available GitHub Copilot providers.
# Current upstream behavior uses oh-my-openagent.json as the canonical runtime file;
# oh-my-opencode.json is treated as legacy compatibility.
#
# Mapping notes:
#   - High reasoning: gpt-5.4 (oracle, momus, ultrabrain, deep)
#   - Coding specialist: gpt-5.3-codex (hephaestus)
#   - Balanced general-purpose: claude-sonnet-4.6 (sisyphus, prometheus, unspecified-high, writing, artistry)
#   - Fast/low-cost: claude-haiku-4.5 (librarian, quick, unspecified-low)
#   - Multimodal/visual: gemini-3.1-pro (multimodal-looker, visual-engineering)
#   - Broad exploration: gemini-2.5-pro (explore, atlas)

# Install oh-my-openagent
# Adjust flags to match your subscriptions:
#   --claude=yes|max20   --openai=yes|no   --gemini=yes|no
#   --copilot=yes|no     --opencode-zen=yes|no
bunx oh-my-openagent install --no-tui \
    --claude=no \
    --openai=no \
    --gemini=no \
    --copilot=yes \
    --opencode-zen=no \
    --zai-coding-plan=no

# Write canonical runtime config after install.
# The installer regenerates oh-my-openagent.json with defaults, so we apply our
# model mapping afterward and mirror it to the legacy oh-my-opencode.json.
cat > "$OPENCODE_CONFIG_DIR/oh-my-openagent.json" << 'EOJSON'
{
  "$schema": "https://raw.githubusercontent.com/code-yeongyu/oh-my-openagent/dev/assets/oh-my-opencode.schema.json",
  "model_fallback": false,
  "agents": {
    "sisyphus": {
      "model": "github-copilot/claude-sonnet-4.6"
    },
    "hephaestus": {
      "model": "github-copilot/gpt-5.3-codex"
    },
    "prometheus": {
      "model": "github-copilot/claude-sonnet-4.6"
    },
    "metis": {
      "model": "github-copilot/gpt-5.4"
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
      "model": "github-copilot/gemini-2.5-pro"
    },
    "multimodal-looker": {
      "model": "github-copilot/gemini-3.1-pro"
    },
    "atlas": {
      "model": "github-copilot/gemini-2.5-pro"
    }
  },
  "categories": {
    "visual-engineering": {
      "model": "github-copilot/gemini-3.1-pro"
    },
    "ultrabrain": {
      "model": "github-copilot/gpt-5.4"
    },
    "quick": {
      "model": "github-copilot/claude-haiku-4.5"
    },
    "unspecified-low": {
      "model": "github-copilot/claude-haiku-4.5"
    },
    "unspecified-high": {
      "model": "github-copilot/claude-sonnet-4.6"
    },
    "writing": {
      "model": "github-copilot/claude-sonnet-4.6"
    },
    "deep": {
      "model": "github-copilot/gpt-5.4"
    },
    "artistry": {
      "model": "github-copilot/claude-sonnet-4.6"
    }
  }
}
EOJSON

cp "$OPENCODE_CONFIG_DIR/oh-my-openagent.json" "$OPENCODE_CONFIG_DIR/oh-my-opencode.json"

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
