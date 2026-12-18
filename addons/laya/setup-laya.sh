#!/usr/bin/env bash
set -euo pipefail

# Installs NandhaKishorM/laya (System 1 decision engine) into an isolated venv
# for use as SeaDive's default decision addon.
ADDON_DIR="${LAYA_ADDON_DIR:-$HOME/Library/Application Support/SeaDive/laya}"
VENV_DIR="$ADDON_DIR/.venv"

mkdir -p "$ADDON_DIR"

if command -v uv >/dev/null 2>&1; then
  echo "Creating Laya virtual environment with uv at $VENV_DIR..."
  uv venv --python 3.12 "$VENV_DIR"
  uv pip install --python "$VENV_DIR/bin/python" "laya[serve]"
else
  PYTHON_BIN="$(command -v python3 || true)"
  if [ -z "$PYTHON_BIN" ]; then
    echo "Error: Python 3.10+ is required to install the Laya addon." >&2
    exit 1
  fi
  echo "Creating Laya virtual environment with $PYTHON_BIN at $VENV_DIR..."
  "$PYTHON_BIN" -m venv "$VENV_DIR"
  "$VENV_DIR/bin/python" -m pip install --upgrade pip
  "$VENV_DIR/bin/python" -m pip install "laya[serve]"
fi

"$VENV_DIR/bin/python" -I -c "import laya; print('Installed Laya', laya.__version__)"
echo "Done. Start the server with: $VENV_DIR/bin/laya-serve"
