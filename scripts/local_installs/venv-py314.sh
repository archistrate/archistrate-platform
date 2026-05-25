#!/bin/sh

set -e

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
PYTHON_DIR="$(CDPATH= cd -- "$SCRIPT_DIR/../../python" && pwd)"
VENV_PATH="$PYTHON_DIR/.venv"
REQUIREMENTS_FILE="$PYTHON_DIR/requirements.txt"

echo "$VENV_PATH"

if [ ! -f "$REQUIREMENTS_FILE" ]; then
	echo "Error: requirements file not found at $REQUIREMENTS_FILE" >&2
	exit 1
fi

PY314_CMD=""
if command -v python3.14 >/dev/null 2>&1; then
	PY314_CMD="python3.14"
elif command -v py >/dev/null 2>&1 && py -3.14 -c "import sys" >/dev/null 2>&1; then
	PY314_CMD="py -3.14"
fi

if [ -z "$PY314_CMD" ]; then
	echo "Python 3.14 not found. Attempting installation via install-python314.sh..."
	"$SCRIPT_DIR/install-python314.sh"

	if command -v python3.14 >/dev/null 2>&1; then
		PY314_CMD="python3.14"
	elif command -v py >/dev/null 2>&1 && py -3.14 -c "import sys" >/dev/null 2>&1; then
		PY314_CMD="py -3.14"
	else
		echo "Error: Python 3.14 is still not available after install attempt." >&2
		echo "Install Python 3.14 and re-run this script." >&2
		exit 1
	fi
fi

VENV_OK=0
if [ -f "$VENV_PATH/bin/python" ]; then
	if "$VENV_PATH/bin/python" -c "import sys; raise SystemExit(0 if sys.version_info[:2] == (3, 14) else 1)" >/dev/null 2>&1; then
		VENV_OK=1
	fi
elif [ -f "$VENV_PATH/Scripts/python.exe" ]; then
	if "$VENV_PATH/Scripts/python.exe" -c "import sys; raise SystemExit(0 if sys.version_info[:2] == (3, 14) else 1)" >/dev/null 2>&1; then
		VENV_OK=1
	fi
fi

if [ "$VENV_OK" -eq 1 ]; then
	echo "Using existing Python 3.14 virtual environment"
else
	if [ -d "$VENV_PATH" ]; then
		echo "Existing venv is not Python 3.14; recreating..."
		rm -rf "$VENV_PATH"
	fi
	$PY314_CMD -m venv "$VENV_PATH"
fi

if [ -f "$VENV_PATH/bin/activate" ]; then
	. "$VENV_PATH/bin/activate"
elif [ -f "$VENV_PATH/Scripts/activate" ]; then
	. "$VENV_PATH/Scripts/activate"
else
	echo "Error: could not find venv activate script under $VENV_PATH" >&2
	exit 1
fi

python -m pip install --upgrade pip
python -m pip install -r "$REQUIREMENTS_FILE"

python -c "import sys; print('venv python:', sys.version.split()[0]); raise SystemExit(0 if sys.version_info[:2] == (3, 14) else 1)"
