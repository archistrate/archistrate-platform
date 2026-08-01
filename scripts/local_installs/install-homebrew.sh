#!/bin/sh

if ! command -v brew >/dev/null 2>&1; then
    echo "Homebrew not found. Installing..."
    /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
    # Add brew to PATH for the current session (macOS Apple Silicon/Intel + Linux)
    for _brew_bin in /opt/homebrew/bin/brew /usr/local/bin/brew /home/linuxbrew/.linuxbrew/bin/brew; do
        if [ -x "$_brew_bin" ]; then
            eval "$("$_brew_bin" shellenv)"
            break
        fi
    done
fi
