#!/bin/sh

_VENV_PATH="$(cd "$(dirname "$0")/../python" && pwd)/.venv"
echo "$_VENV_PATH"
#export KUBECONFIG="$_VENV_PATH"

python3.11 -m venv "$_VENV_PATH"
. "$_VENV_PATH/bin/activate"
pip install --upgrade pip
pip install -r "$(cd "$(dirname "$0")/../python" && pwd)/requirements.txt"
