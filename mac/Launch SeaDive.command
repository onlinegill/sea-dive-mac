#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
echo "Building and installing SeaDive into Applications. The first build may take a few minutes."
./install.sh
echo "Look for the SeaDive icon in the menu bar."
