#!/bin/bash
# Build two disposable, offline windows. No model credentials, downloads, or real files.
set -euo pipefail
cd "$(dirname "$0")"
case "${1:-}" in
  ""|--build-only) ;;
  *) echo 'Usage: ./mac/demo.sh [--build-only]' >&2; exit 2 ;;
esac
target="$PWD/.build/TransferDemo"
mkdir -p "$target"
swiftc -parse-as-library Fixtures/TransferDemo/main.swift -o "$target/Sample"
for name in "Forecast Reader" "Practice Notebook"; do
  app="$target/$name.app"
  mkdir -p "$app/Contents/MacOS"
  install -m 755 "$target/Sample" "$app/Contents/MacOS/$name"
  cat >"$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>local.seadive.fixture.${name// /}</string>
  <key>CFBundleName</key><string>$name</string>
  <key>CFBundleExecutable</key><string>$name</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleVersion</key><string>1</string>
</dict></plist>
PLIST
  plutil -lint "$app/Contents/Info.plist"
  codesign --sign - --timestamp=none --force "$app"
  codesign --verify --strict "$app"
done
if [[ "${1:-}" != --build-only ]]; then
  open "$target/Forecast Reader.app" "$target/Practice Notebook.app"
  printf '%s\n' 'Ask SeaDive to read the Today window in Forecast Reader, write the temperature, conditions and wind speed in the blank note in Practice Notebook, then circle the temperature in the note.'
fi
