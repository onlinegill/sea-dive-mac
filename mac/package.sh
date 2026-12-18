#!/bin/bash
# Create signed local test artifacts. This script never installs or launches the app.
set -euo pipefail
cd "$(dirname "$0")"

# A distributable archive is universal unless explicitly requested otherwise.
export SEA_DIVE_UNIVERSAL="${SEA_DIVE_UNIVERSAL:-1}"
./build-app.sh

app="$PWD/.build/SeaDive.app"
version="$(plutil -extract CFBundleShortVersionString raw -o - "$app/Contents/Info.plist")"
if [[ "$SEA_DIVE_UNIVERSAL" == 1 ]]; then
  arch_label=universal
else
  arch_label="$(uname -m)"
fi
stem="SeaDive-$version-$arch_label"
zip_name="$stem.zip"
pkg_name="$stem.pkg"

codesign --verify --strict --deep "$app"
for script in setup-laya.sh run-laya.sh; do
  test -x "$app/Contents/Resources/Laya/$script"
done
if [[ "$SEA_DIVE_UNIVERSAL" == 1 ]]; then
  archs="$(xcrun lipo -archs "$app/Contents/MacOS/SeaDive")"
  if [[ " $archs " != *" arm64 "* || " $archs " != *" x86_64 "* ]]; then
    echo "Expected a universal executable, found: $archs" >&2
    exit 1
  fi
fi

stage="$(mktemp -d .build/archive.XXXXXX)"
trap 'rm -rf "$stage"' EXIT

# Retain the executable bit and verify the unpacked app before publishing the ZIP.
# Omit resource forks, extended attributes and quarantine data so the archive is
# a plain, clean app bundle with no __MACOSX or .DS_Store entries.
COPYFILE_DISABLE=1 ditto -c -k --norsrc --noextattr --noqtn --keepParent "$app" "$stage/$zip_name"
if unzip -Z1 "$stage/$zip_name" | grep -Eq '(^|/)(__MACOSX|\.DS_Store)(/|$)'; then
  echo "The ZIP contains macOS metadata junk." >&2
  exit 1
fi
ditto -x -k "$stage/$zip_name" "$stage/check"
codesign --verify --strict --deep "$stage/check/SeaDive.app"
for script in setup-laya.sh run-laya.sh; do
  test -x "$stage/check/SeaDive.app/Contents/Resources/Laya/$script"
done
cmp "$app/Contents/MacOS/SeaDive" "$stage/check/SeaDive.app/Contents/MacOS/SeaDive"

args=(--component "$app" /Applications)
if [[ -n "${SEA_DIVE_INSTALLER_IDENTITY:-}" ]]; then
  args+=(--sign "$SEA_DIVE_INSTALLER_IDENTITY" --timestamp)
fi
productbuild "${args[@]}" "$stage/$pkg_name"
pkgutil --expand "$stage/$pkg_name" "$stage/expanded"
test -s "$stage/expanded/Distribution"
if [[ -n "${SEA_DIVE_INSTALLER_IDENTITY:-}" ]]; then
  pkgutil --check-signature "$stage/$pkg_name"
fi

(cd "$stage" && shasum -a 256 "$zip_name" "$pkg_name" > SHA256SUMS.txt)
mv "$stage/$zip_name" "$stage/$pkg_name" "$stage/SHA256SUMS.txt" .build/
printf 'Created %s/.build/%s, %s and SHA256SUMS.txt for local testing.\n' "$PWD" "$zip_name" "$pkg_name"
echo "These artifacts have not been notarized. Gatekeeper may block downloads."
