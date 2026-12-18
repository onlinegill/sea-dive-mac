#!/usr/bin/env bash
set -euo pipefail

ADDON_DIR="${LAYA_ADDON_DIR:-$HOME/Library/Application Support/SeaDive/laya}"
LAYA_BIN="${LAYA_SERVE_BIN:-$ADDON_DIR/.venv/bin/laya-serve}"

if [ ! -x "$LAYA_BIN" ]; then
  if command -v laya-serve >/dev/null 2>&1; then
    LAYA_BIN="$(command -v laya-serve)"
  else
    echo "Laya addon is not installed yet. Run addons/laya/setup-laya.sh first." >&2
    exit 1
  fi
fi

export LAYA_HOST="${LAYA_HOST:-127.0.0.1}"
export LAYA_PORT="${LAYA_PORT:-8000}"
export LAYA_DEFAULT_MODEL="${LAYA_DEFAULT_MODEL:-english}"
export LAYA_PRELOAD="${LAYA_PRELOAD:-0}"

echo "Starting Laya decision server on http://${LAYA_HOST}:${LAYA_PORT}/v1/systemone ..."
exec "$LAYA_BIN"
