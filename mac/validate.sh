#!/bin/bash
# Test and package without requiring a model, display session or microphone.
set -euo pipefail
cd "$(dirname "$0")"
if (( $# > 1 )) || [[ $# == 1 && "${1:-}" != --run ]]; then
  echo "Usage: ./validate.sh [--run]" >&2
  exit 2
fi
mkdir -p .build
echo "Writing build and test output to $PWD/.build/validation.log"
exec > >(tee .build/validation.log) 2>&1
sw_vers
uname -m
/usr/sbin/sysctl -n machdep.cpu.brand_string
swift --version
swiftc -typecheck Fixtures/HelperPlayground.swift
swift test
./package.sh
echo "Build, tests and package checks passed."
if [[ "${1:-}" == --run ]]; then
  open .build/SeaDive.app
fi
