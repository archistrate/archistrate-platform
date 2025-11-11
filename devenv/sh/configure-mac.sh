#!/bin/sh

# Configure zshrc
zshrc_lines=$(cat << 'EOF'
export CLICOLOR=1
export LSCOLORS=ExFxBxDxCxegedabagacad
alias ls='ls -G'
EOF
)

if ! grep -Fxq "$zshrc_lines" ~/.zshrc; then
    echo "$zshrc_lines" >> ~/.zshrc
fi

. ~/.zshrc


# Homebrew
/bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"

# .ssh
ssh-keygen -t rsa -b 2048 -N "" # Add key to AWS before further execution; create separate .sh file and have it pause asking "Did you add the ssh public key to Codecommit in AWS and GitHub?"
eval "$(ssh-agent -s)"
ssh-add -K ~/.ssh/id_rsa
# Create an entry in ~/.ssh/config with AWS configuration in it

# Python
cd ~/repos/dotfiles || exit
git clone git@github.com:senglehardt/dotfiles.git
brew install python@3.11
python -m venv .venv # within dotfiles
# shellcheck disable=SC1090
. ~/repos/dotfiles/python/.venv/bin/activate
pip install -r ~/repos/dotfiles/python/requirements.txt

# Rust
brew install curl
echo 'export PATH="/opt/homebrew/opt/curl/bin:$PATH"' >> /Users/stevenenglehardt/.zshrc
source ~/.zshrc 
curl --proto '=https' --tlsv1.3 https://sh.rustup.rs -sSf | sh
brew install rust-analyzer
# C compiler
xcode-select --install # This might already by installed
brew install gcc cmake autoconf automake libtool pkg-config


: <<'END'
This will download and install the official compiler for the Rust
programming language, and its package manager, Cargo.

Rustup metadata and toolchains will be installed into the Rustup
home directory, located at:

  /Users/stevenenglehardt/.rustup

This can be modified with the RUSTUP_HOME environment variable.

The Cargo home directory is located at:

  /Users/stevenenglehardt/.cargo

This can be modified with the CARGO_HOME environment variable.

The cargo, rustc, rustup and other commands will be added to
Cargo's bin directory, located at:

  /Users/stevenenglehardt/.cargo/bin

This path will then be added to your PATH environment variable by
modifying the profile files located at:

  /Users/stevenenglehardt/.profile
  /Users/stevenenglehardt/.zshenv

You can uninstall at any time with rustup self uninstall and
these changes will be reverted.

Current installation options:


   default host triple: aarch64-apple-darwin
     default toolchain: stable (default)
               profile: default
  modify PATH variable: yes

1) Proceed with standard installation (default - just press enter)
2) Customize installation
3) Cancel installation
END

# Docker (+Desktop)
brew install --cask docker

# Kubectl
brew install kubectl

# K9s
brew install k9s

# Kind
brew install kind

# Protobuf
brew install protobuf

# Uninstalling docker after running brew install --cask docker
brew uninstall --cask docker
rm -rf ~/.docker
sudo rm -rf /var/lib/docker
sudo rm -rf /var/log/docker


# Docker without Docker Desktop
brew install docker
echo >> /Users/stevenenglehardt/.zprofile
# shellcheck disable=SC2016
echo 'eval "$(/opt/homebrew/bin/brew shellenv)"' >> /Users/stevenenglehardt/.zprofile 
#eval "$(/opt/homebrew/bin/brew shellenv)"
mkdir -p ~/.docker
touch ~/.docker/daemon.json
printf "\n{\n\t\"hosts\": [\"unix:///var/run/docker.sock\", \"tcp://0.0.0.0:2375\"]\n}\n" >> ~/.docker/daemon.json
brew install docker-compose
brew install docker-credential-helper

# Colima (containerd runtime support)
brew install colima
printf "\n{\n\t\"auths\": {},\n\t\"credsStore\": \"osxkeychain\",\n\t\"currentContext\": \"colima\"\n}\n" >> ~/.docker/config.json
colima start #--runtime containerd --docker-opt "features.containerd-snapshotter:true" # brew services start colima
#colima stop
#colima delete
#colima start --runtime containerd #--docker-opt "features.containerd-snapshotter:true" # brew services start colima
sudo ln ~/.colima/default/docker.sock /var/run
ls /var/run # confirm docker.sock is now in this directory /var/run

#???
export DOCKER_HOST="unix://$HOME/.colima/default/docker.sock"

# Can you use buildx with Colima?

## Buildx configuration: enables multi-platform builds that support both AMD and ARM64
brew install docker-buildx
mkdir -p ~/.docker/cli-plugins
ln -sfn /opt/homebrew/opt/docker-buildx/bin/docker-buildx ~/.docker/cli-plugins/docker-buildx

# Uninstall Docker (version without Docker Desktop)
brew uninstall docker
brew uninstall docker-compose
brew uninstall docker-credential-helper
brew uninstall docker-buildx
rm -rf ~/.docker
sudo rm -rf /var/lib/docker
sudo rm -rf /var/log/docker
brew uninstall colima
rm -rf ~/.colima
