#!/bin/sh

if ! command -v brew >/dev/null 2>&1; then
    echo "Homebrew not found. Installing..."
    /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
    # Add brew to PATH for the current session (Linux path)
    eval "$(/home/linuxbrew/.linuxbrew/bin/brew shellenv)"
fi
