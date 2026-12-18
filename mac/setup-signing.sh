#!/bin/bash
# Create a stable local code-signing certificate for development builds.
# The keychain and passphrase stay in the user's Library, never in the repository.
set -euo pipefail

identity="${SEA_DIVE_LOCAL_SIGNING_IDENTITY:-SeaDive Local Signing}"
keychain="${SEA_DIVE_SIGNING_KEYCHAIN:-$HOME/Library/Keychains/SeaDive.keychain-db}"
passfile="${SEA_DIVE_SIGNING_PASSWORD_FILE:-$HOME/Library/Application Support/SeaDive/signing-keychain-password}"

if [[ -f "$keychain" && -s "$passfile" ]]; then
  if security find-identity -p codesigning "$keychain" 2>/dev/null | grep -Fq "\"$identity\""; then
    security unlock-keychain -p "$(cat "$passfile")" "$keychain" >/dev/null
    echo "Local signing identity already available: $identity"
    echo "Keychain: $keychain"
    exit 0
  fi
fi

mkdir -p "$(dirname "$keychain")" "$(dirname "$passfile")"
umask 077
if [[ ! -s "$passfile" ]]; then
  openssl rand -hex 24 > "$passfile"
fi
chmod 600 "$passfile"
password="$(cat "$passfile")"

tmp="$(mktemp -d "${TMPDIR:-/tmp}/seadive-signing.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT

openssl req -x509 -newkey rsa:2048 -nodes \
  -keyout "$tmp/key.pem" -out "$tmp/cert.pem" -days 3650 \
  -subj "/CN=$identity" \
  -addext "keyUsage=critical,digitalSignature" \
  -addext "extendedKeyUsage=critical,codeSigning" \
  -addext "basicConstraints=critical,CA:FALSE" >/dev/null 2>&1
if ! openssl pkcs12 -export -legacy -inkey "$tmp/key.pem" -in "$tmp/cert.pem" \
     -out "$tmp/cert.p12" -passout "pass:$password" >/dev/null 2>&1; then
  openssl pkcs12 -export -inkey "$tmp/key.pem" -in "$tmp/cert.pem" \
    -out "$tmp/cert.p12" -passout "pass:$password" >/dev/null 2>&1
fi

if [[ -f "$keychain" ]]; then
  security unlock-keychain -p "$password" "$keychain"
else
  security create-keychain -p "$password" "$keychain"
fi
security unlock-keychain -p "$password" "$keychain"
security import "$tmp/cert.p12" -k "$keychain" -P "$password" \
  -T /usr/bin/codesign >/dev/null
security set-key-partition-list -S apple-tool:,apple:,codesign: \
  -s -k "$password" "$keychain" >/dev/null
security find-identity -p codesigning "$keychain"

echo "Created local signing identity: $identity"
echo "Keychain: $keychain"
echo "This certificate is for local builds only. Use SEA_DIVE_SIGN_IDENTITY for a Developer ID."
