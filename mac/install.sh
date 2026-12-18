#!/bin/bash
# Build and install SeaDive into /Applications, then open the installed copy.
set -euo pipefail

usage() {
  cat >&2 <<'EOF'
Usage: ./install.sh [--no-launch] [--universal]

Builds SeaDive, replaces /Applications/SeaDive.app and opens the installed
copy. Set SEA_DIVE_SIGN_IDENTITY to a code-signing identity to keep macOS
permission grants stable across rebuilds. If the installed copy was signed
with a local identity, that identity is reused automatically.
EOF
}

launch=1
universal="${SEA_DIVE_UNIVERSAL:-0}"
while (( $# > 0 )); do
  case "$1" in
    --no-launch) launch=0 ;;
    --universal) universal=1 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage; exit 2 ;;
  esac
  shift
done

cd "$(dirname "$0")"
destination="/Applications/SeaDive.app"
export SEA_DIVE_UNIVERSAL="$universal"

if [[ -z "${SEA_DIVE_SIGN_IDENTITY:-}" && -d "$destination" ]]; then
  existing_identity="$(codesign -dv --verbose=4 "$destination" 2>&1 |
    sed -n 's/^Authority=//p' | head -n 1)"
  if [[ -n "$existing_identity" ]] &&
     security find-identity -v -p codesigning 2>/dev/null | grep -Fq "\"$existing_identity\""; then
    export SEA_DIVE_SIGN_IDENTITY="$existing_identity"
    echo "Reusing installed signing identity: $existing_identity"
  fi
fi

./build-app.sh
built="$PWD/.build/SeaDive.app"
codesign --verify --strict --deep "$built"
for script in setup-laya.sh run-laya.sh; do
  if [[ ! -x "$built/Contents/Resources/Laya/$script" ]]; then
    echo "The built app is missing Contents/Resources/Laya/$script." >&2
    exit 1
  fi
done

if pgrep -x SeaDive >/dev/null 2>&1; then
  echo "Asking the running SeaDive to quit…"
  osascript -e 'tell application id "io.github.onlinegill.SeaDive" to quit' >/dev/null 2>&1 || true
  for _ in $(seq 1 40); do
    pgrep -x SeaDive >/dev/null 2>&1 || break
    sleep 0.25
  done
  if pgrep -x SeaDive >/dev/null 2>&1; then
    echo "SeaDive is still running. Quit it and run install.sh again." >&2
    exit 1
  fi
fi

if [[ ! -w /Applications ]]; then
  echo "/Applications is not writable by this user." >&2
  exit 1
fi

stage="$(mktemp -d /Applications/.SeaDive-install.XXXXXX)"
backup=""
cleanup() {
  if [[ -n "$backup" && -e "$backup" ]]; then
    rm -rf "$destination"
    mv "$backup" "$destination" || true
  fi
  rm -rf "$stage"
}
trap cleanup EXIT

ditto "$built" "$stage/SeaDive.app"
codesign --verify --strict --deep "$stage/SeaDive.app"
if [[ -e "$destination" ]]; then
  backup="/Applications/.SeaDive-backup.$$"
  rm -rf "$backup"
  mv "$destination" "$backup"
fi
mv "$stage/SeaDive.app" "$destination"
codesign --verify --strict --deep "$destination"
if [[ -n "$backup" ]]; then
  rm -rf "$backup"
  backup=""
fi
trap 'rm -rf "$stage"' EXIT

signature="$(codesign -dv --verbose=4 "$destination" 2>&1 | sed -n 's/^Authority=//p' | head -n 1)"
if [[ -z "$signature" ]]; then signature="ad hoc"; fi
printf 'Installed %s (%s)\n' "$destination" "$signature"
if [[ "$launch" == 1 ]]; then
  open "$destination"
  echo "Opened SeaDive from Applications."
else
  echo "Launch with: open \"$destination\""
fi
