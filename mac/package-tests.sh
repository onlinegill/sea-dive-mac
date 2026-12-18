#!/bin/bash
# Run after validate.sh and test-scenarios.sh. No installations or live controls.
set -euo pipefail
cd "$(dirname "$0")"
if [[ ! -d .build/SeaDive.app || ! -f .build/Scenarios/Report.json ]]; then
  echo 'Build SeaDive with ./validate.sh and run ./test-scenarios.sh first.' >&2
  exit 1
fi
stage="$(mktemp -d .build/kit.XXXXXX)"
trap 'rm -rf "$stage"' EXIT
root="$stage/SeaDive Tests"
app="$root/Playground.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" .build/Previews
bin="$app/Contents/MacOS/Playground"
swiftc -O -target "$(uname -m)-apple-macosx14.0" Fixtures/HelperPlayground.swift -o "$bin"
install -m 644 Assets/SeaDive.icns "$app/Contents/Resources/SeaDive.icns"
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>io.github.onlinegill.SeaDive.Playground</string>
  <key>CFBundleExecutable</key><string>Playground</string>
  <key>CFBundleName</key><string>Playground</string>
  <key>CFBundleIconFile</key><string>SeaDive.icns</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>CFBundleShortVersionString</key><string>0.1.0</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
PLIST
plutil -lint "$app/Contents/Info.plist"
codesign --force --timestamp=none --sign - "$app"
"$bin" --export-preview "$PWD/.build/Previews/Playground.png"
test -s .build/Previews/Playground.png
if [[ ! -s .build/Previews/Twilight.png ]]; then
  SEA_DIVE_PREVIEW_DIR="$PWD/.build/Previews" swift test --filter PreviewExportTests.testExportNativePreviews
fi
ditto .build/SeaDive.app "$root/SeaDive.app"
cp .build/Previews/Twilight.png .build/Scenarios/Report.{json,md} "$root/"
cp ../docs/DESKTOP-SCENARIOS.md "$root/Start here.txt"
COPYFILE_DISABLE=1 ditto -c -k --norsrc --noextattr --noqtn --keepParent "$root" "$stage/SeaDive-Test-Kit.zip"
if unzip -Z1 "$stage/SeaDive-Test-Kit.zip" | grep -Eq '(^|/)(__MACOSX|\.DS_Store)(/|$)'; then
  echo "The test kit ZIP contains macOS metadata junk." >&2
  exit 1
fi
ditto -x -k "$stage/SeaDive-Test-Kit.zip" "$stage/check"
for app in SeaDive Playground; do
  codesign --verify --strict "$stage/check/SeaDive Tests/$app.app"
done
for clip in a b; do
  cmp "Fixtures/Replay/warnings-$clip.mp4" "$stage/check/SeaDive Tests/SeaDive.app/Contents/Resources/Replay/warnings-$clip.mp4"
done
mv "$stage/SeaDive-Test-Kit.zip" .build/
echo "Created .build/SeaDive-Test-Kit.zip"
