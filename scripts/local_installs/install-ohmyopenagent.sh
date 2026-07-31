#!/bin/bash

set -e

CONFIG_HOME="${XDG_CONFIG_HOME:-$HOME/.config}"
OPENCODE_CONFIG_DIR="$CONFIG_HOME/opencode"

# Opt out of oh-my-openagent's anonymous telemetry (PostHog, us.i.posthog.com).
# Telemetry fires at runtime inside opencode, so export these for the install AND
# persist them to shell rc files so every future opencode session stays opted out.
export OMO_DISABLE_POSTHOG=1
export OMO_SEND_ANONYMOUS_TELEMETRY=0

persist_telemetry_optout() {
    rc_file="$1"
    [ -n "$rc_file" ] || return 0
    if [ -f "$rc_file" ] && grep -q "OMO_DISABLE_POSTHOG" "$rc_file" 2>/dev/null; then
        return 0
    fi
    {
        echo ""
        echo "# Disable oh-my-openagent anonymous telemetry (added by install-ohmyopencode.sh)"
        echo "export OMO_DISABLE_POSTHOG=1"
        echo "export OMO_SEND_ANONYMOUS_TELEMETRY=0"
    } >> "$rc_file"
    echo "Telemetry opt-out written to $rc_file"
}

# Persist to the rc files most likely to be sourced (bash on Linux, zsh on macOS).
persist_telemetry_optout "$HOME/.bashrc"
[ -f "$HOME/.zshrc" ] && persist_telemetry_optout "$HOME/.zshrc"

# Install opencode
curl -fsSL https://opencode.ai/install | bash

# Ensure brew is available (cross-platform: macOS Apple Silicon/Intel + Linux)
bash "$(dirname "$0")/install-homebrew.sh"
for _brew_bin in /opt/homebrew/bin/brew /usr/local/bin/brew /home/linuxbrew/.linuxbrew/bin/brew; do
    if [ -x "$_brew_bin" ]; then
        eval "$("$_brew_bin" shellenv)"
        break
    fi
done

# Ensure ast-grep (sg) is available for oh-my-openagent's structural-search skill.
# The published oh-my-openagent package omits its bundled ast-grep installer, so we
# provision it here via brew. Note: /usr/bin/sg on Linux is shadow-utils, NOT ast-grep.
if ! command -v ast-grep &>/dev/null; then
    echo "Installing ast-grep via brew..."
    brew install ast-grep
fi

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
  "plugin": ["oh-my-openagent"]
}
EOJSON

# Configure oh-my-openagent models using your available GitHub Copilot providers.
# Current upstream behavior uses oh-my-openagent.json as the canonical runtime file;
# oh-my-opencode.json is treated as legacy compatibility.
#
# Mapping notes (model IDs validated against: opencode models github-copilot):
#   - Top orchestration:  claude-opus-4.8 (sisyphus)
#   - High reasoning:     gpt-5.5 (metis, oracle, momus, ultrabrain, deep)
#   - Coding specialist:  gpt-5.3-codex (hephaestus)
#   - Balanced general:   claude-sonnet-4.6 (prometheus, unspecified-high, writing, artistry)
#   - Fast/low-cost:      claude-haiku-4.5 (librarian, quick, unspecified-low)
#   - Multimodal/visual:  gemini-3.1-pro-preview (multimodal-looker, visual-engineering)
#   - Broad exploration:  gemini-2.5-pro (explore, atlas)

# Install oh-my-openagent
# Adjust flags to match your subscriptions. All provider toggles accept no|yes
# (--claude also accepts max20). --platform accepts opencode|codex|both.
bunx oh-my-openagent install --no-tui \
    --platform=opencode \
    --claude=no \
    --openai=no \
    --gemini=no \
    --copilot=yes \
    --opencode-zen=no \
    --zai-coding-plan=no \
    --kimi-for-coding=no \
    --opencode-go=no \
    --bailian-coding-plan=no \
    --minimax-cn-coding-plan=no \
    --minimax-coding-plan=no \
    --vercel-ai-gateway=no

# Write canonical runtime config after install.
# The installer regenerates oh-my-openagent.json with defaults, so we apply our
# model mapping afterward. (oh-my-openagent.json is the canonical runtime file;
# the legacy oh-my-opencode.json mirror is no longer needed.)
cat > "$OPENCODE_CONFIG_DIR/oh-my-openagent.json" << 'EOJSON'
{
  "$schema": "https://raw.githubusercontent.com/code-yeongyu/oh-my-openagent/dev/assets/oh-my-opencode.schema.json",
  "model_fallback": false,
  "agents": {
    "sisyphus": {
      "model": "github-copilot/claude-opus-4.8"
    },
    "hephaestus": {
      "model": "github-copilot/gpt-5.3-codex"
    },
    "prometheus": {
      "model": "github-copilot/claude-sonnet-4.6"
    },
    "metis": {
      "model": "github-copilot/gpt-5.5"
    },
    "oracle": {
      "model": "github-copilot/gpt-5.5"
    },
    "momus": {
      "model": "github-copilot/gpt-5.5"
    },
    "librarian": {
      "model": "github-copilot/claude-haiku-4.5"
    },
    "explore": {
      "model": "github-copilot/gemini-2.5-pro"
    },
    "multimodal-looker": {
      "model": "github-copilot/gemini-3.1-pro-preview"
    },
    "atlas": {
      "model": "github-copilot/gemini-2.5-pro"
    }
  },
  "categories": {
    "visual-engineering": {
      "model": "github-copilot/gemini-3.1-pro-preview"
    },
    "ultrabrain": {
      "model": "github-copilot/gpt-5.5"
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
      "model": "github-copilot/gpt-5.5"
    },
    "artistry": {
      "model": "github-copilot/claude-sonnet-4.6"
    }
  }
}
EOJSON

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
