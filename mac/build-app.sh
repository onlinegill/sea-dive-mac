#!/bin/bash
# Build in a staging directory so failed signing leaves the last good app intact.
set -euo pipefail

if [[ "$(uname -s)" != Darwin ]]; then
  echo "SeaDive requires macOS 14 or newer and the Swift toolchain." >&2
  exit 1
fi
cd "$(dirname "$0")"
os_version="$(sw_vers -productVersion)"
if (( ${os_version%%.*} < 14 )); then
  echo "SeaDive requires macOS 14 or newer." >&2
  exit 1
fi
if ! xcrun --find swift >/dev/null 2>&1; then
  echo "Install Xcode 15 or later, or run xcode-select --install for the command line tools." >&2
  exit 1
fi

# Command Line Tools 27 on this Mac ship a SwiftUI macro plugin that cannot
# resolve @State. Prefer an explicitly selected SDK, then retry with a bundled
# 26.x SDK if the default one fails. Xcode toolchains normally build directly.
swift_sdk_args=()
if [[ -n "${SEA_DIVE_SWIFT_SDK:-}" ]]; then
  swift_sdk_args=(--sdk "$SEA_DIVE_SWIFT_SDK")
elif [[ "$(xcrun --show-sdk-path 2>/dev/null || true)" == /Library/Developer/CommandLineTools/SDKs/* &&
        "$(xcrun --show-sdk-version 2>/dev/null || true)" == 27.* ]]; then
  for candidate in /Library/Developer/CommandLineTools/SDKs/MacOSX26*.sdk; do
    if [[ -d "$candidate" ]]; then
      echo "Using compatible SDK $candidate (the default CLT 27 SDK cannot resolve SwiftUI macros)." >&2
      swift_sdk_args=(--sdk "$candidate")
      break
    fi
  done
fi
swift_build() {
  if (( ${#swift_sdk_args[@]} > 0 )); then
    swift build "${swift_sdk_args[@]}" "$@" && return 0
    return 1
  fi
  if swift build "$@"; then return 0; fi
  for candidate in /Library/Developer/CommandLineTools/SDKs/MacOSX26*.sdk; do
    [[ -d "$candidate" ]] || continue
    echo "The default SDK failed; retrying with $candidate" >&2
    if swift build --sdk "$candidate" "$@"; then
      swift_sdk_args=(--sdk "$candidate")
      return 0
    fi
  done
  return 1
}

if [[ "${SEA_DIVE_UNIVERSAL:-0}" == 1 ]]; then
  binaries=()
  for arch in arm64 x86_64; do
    args=(--triple "$arch-apple-macosx14.0" --scratch-path "$PWD/.build/universal/$arch" -c release)
    swift_build "${args[@]}" --product SeaDive
    binaries+=("$(swift_build "${args[@]}" --show-bin-path)/SeaDive")
  done
else
  swift_build -c release --product SeaDive
  bin_dir="$(swift_build -c release --show-bin-path)"
fi
stage="$(mktemp -d .build/package.XXXXXX)"
trap 'rm -rf "$stage"' EXIT
app="$stage/SeaDive.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
install -m 644 Assets/SeaDive.icns "$app/Contents/Resources/SeaDive.icns"
binary="$app/Contents/MacOS/SeaDive"
if [[ "${SEA_DIVE_UNIVERSAL:-0}" == 1 ]]; then
  xcrun lipo -create "${binaries[@]}" -output "$binary"
  # Remove the linker's debug map, which contains absolute object file paths.
  xcrun strip -S "$binary"
  chmod 755 "$binary"
  archs="$(xcrun lipo -archs "$binary")"
  if [[ " $archs " != *" arm64 "* || " $archs " != *" x86_64 "* ]]; then
    echo "Expected a universal executable, found: $archs" >&2
    exit 1
  fi
  if LC_ALL=C grep -aFq "$PWD/" "$binary"; then
    echo "The universal executable contains a local build path." >&2
    exit 1
  fi
else
  install -m 755 "$bin_dir/SeaDive" "$binary"
fi
if [[ -f ../LICENSE ]]; then
  install -m 644 ../LICENSE "$app/Contents/Resources/LICENSE"
fi
mkdir -p "$app/Contents/Resources/Replay"
install -m 644 Fixtures/Replay/warnings-{a,b}.mp4 "$app/Contents/Resources/Replay/"
mkdir -p "$app/Contents/Resources/Laya"
for script in setup-laya.sh run-laya.sh; do
  if [[ ! -f "../addons/laya/$script" ]]; then
    echo "Missing Laya addon script: addons/laya/$script" >&2
    exit 1
  fi
  install -m 755 "../addons/laya/$script" "$app/Contents/Resources/Laya/$script"
done
install -m 644 Info.plist "$app/Contents/Info.plist"

plutil -lint "$app/Contents/Info.plist"
executable="$(plutil -extract CFBundleExecutable raw -o - "$app/Contents/Info.plist")"
if [[ "$executable" != SeaDive || ! -x "$app/Contents/MacOS/$executable" ]]; then
  echo "Missing or mismatched SeaDive executable." >&2
  exit 1
fi

# Prefer SEA_DIVE_SIGN_IDENTITY, then a stable local signing identity created by
# setup-signing.sh, then an ad hoc fallback. The self-signed identity gives TCC a
# certificate-backed designated requirement that survives rebuilds; ad hoc builds
# at least get an identifier-based requirement instead of a changing cdhash.
bundle_id="$(plutil -extract CFBundleIdentifier raw -o - "$app/Contents/Info.plist")"
identity="${SEA_DIVE_SIGN_IDENTITY:-}"
local_keychain="${SEA_DIVE_SIGNING_KEYCHAIN:-$HOME/Library/Keychains/SeaDive.keychain-db}"
local_passfile="${SEA_DIVE_SIGNING_PASSWORD_FILE:-$HOME/Library/Application Support/SeaDive/signing-keychain-password}"
local_identity="${SEA_DIVE_LOCAL_SIGNING_IDENTITY:-SeaDive Local Signing}"
use_local_keychain=0
if [[ -z "$identity" && -f "$local_keychain" && -s "$local_passfile" ]] &&
   security find-identity -p codesigning "$local_keychain" 2>/dev/null | grep -Fq "\"$local_identity\""; then
  security unlock-keychain -p "$(cat "$local_passfile")" "$local_keychain" >/dev/null
  identity="$local_identity"
  use_local_keychain=1
fi
if [[ -z "$identity" ]]; then
  identity="-"
fi

if [[ "$identity" == "Developer ID Application:"* ]]; then
  codesign --force --sign "$identity" --timestamp --options runtime \
    --entitlements SeaDive.entitlements "$app"
elif [[ "$identity" == "-" ]]; then
  codesign --force --identifier "$bundle_id" --sign - --timestamp=none \
    --requirements "=designated => identifier \"$bundle_id\"" "$app"
elif [[ "$use_local_keychain" == 1 ]]; then
  codesign --force --keychain "$local_keychain" --sign "$identity" --timestamp=none "$app"
else
  codesign --force --sign "$identity" --timestamp=none "$app"
fi
codesign --verify --strict --verbose=2 "$app"

rm -rf .build/SeaDive.app
mv "$app" .build/SeaDive.app
printf 'Built %s/.build/SeaDive.app\n' "$PWD"
