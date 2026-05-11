#!/bin/sh

curl --proto '=https' --tlsv1.3 https://sh.rustup.rs -sSf | sh -s -- -y
source $HOME/.cargo/env
rustc --version
rustup component add rust-src
echo 'source $HOME/.cargo/env' >> ~/.zshrc
echo 'export RUST_SRC_PATH="$(rustc --print sysroot)/lib/rustlib/src/rust/src"' >> ~/.zshrc
#(default) sh % ./install-rust.sh  
#info: downloading installer
#warn: It looks like you have an existing rustup settings file at:
#warn: /Users/stevenenglehardt/.rustup/settings.toml
