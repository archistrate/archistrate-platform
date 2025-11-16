show_env() {
  if [[ -n $VIRTUAL_ENV ]]; then
    echo "($(basename $VIRTUAL_ENV))"
    #echo "($($VIRTUAL_ENV))"
  elif [[ -n $CONDA_DEFAULT_ENV ]]; then
    echo "($CONDA_DEFAULT_ENV)"
  else
    echo "(default)"
  fi
}

setopt prompt_subst

# simple prompt: env in parentheses, last path segment, then prompt char
PROMPT='$(show_env) %1~ %# '

bindkey -v
bindkey '^R' history-incremental-search-backward
export CLICOLOR=1
export LSCOLORS=ExFxBxDxCxegedabagacad
alias ls='ls -G'

# Only create if it doesn't exist
if [ ! -d /mnt/my_directory ]; then
    mkdir -p ~/mnt/kind_local_storage
    chown $USER:$(id -gn) ~/mnt/kind_local_storage
fi

# Custom PATH
export PATH="/opt/homebrew/opt/curl/bin:$PATH"

export DEFAULT_USER=$USER

alias ll='ls -la'
alias gs='git status'

export KUBECONFIG=~/.kube/config_kind
source $HOME/.cargo/env
export RUST_SRC_PATH="$(rustc --print sysroot)/lib/rustlib/src/rust/src"export OPENAI_API_KEY="your-api-key-here"
export ANTHROPIC_API_KEY="your-anthropic-api-key-here"
