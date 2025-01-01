#!/bin/sh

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
. ~/repos/dotfiles/python/.venv/bin/activate
pip install -r ~/repos/dotfiles/python/requirements.txt

# Rust

# Docker
brew install docker
echo >> /Users/stevenenglehardt/.zprofile
# shellcheck disable=SC2016
echo 'eval "$(/opt/homebrew/bin/brew shellenv)"' >> /Users/stevenenglehardt/.zprofile 
eval "$(/opt/homebrew/bin/brew shellenv)"
mkdir -p ~/.docker
touch ~/.docker/daemon.json
printf "\n{\n\t\"hosts\": [\"unix:///var/run/docker.sock\", \"tcp://0.0.0.0:2375\"]\n}" >> ~/.docker/daemon.json

brew install docker-compose

brew install docker-buildx

# Kubectl
brew install kubectl

# K9s
brew install k9s

# Kind
brew install kind
