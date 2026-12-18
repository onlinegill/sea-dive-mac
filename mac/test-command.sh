#!/bin/bash
# Feed a test transcript into the app's command router, without a microphone. Only --safari opens a normal tab.
set -euo pipefail
cd "$(dirname "$0")"
mode=fixture
case "${1:-}" in
  --safari) mode=safari; shift ;;
  --live) mode=live; shift ;;
  --webkit) mode=webkit; shift ;;
  --fixture) shift ;;
esac
if [[ $# -gt 1 || "${1:-}" == --* ]]; then
  echo 'Usage: ./mac/test-command.sh [--fixture|--live|--webkit|--safari] ["Open Safari and go to GitHub and circle the GitHub logo and take a screenshot of it"]' >&2
  exit 2
fi
export SEA_DIVE_TEST_MODE="$mode"
export SEA_DIVE_TEST_COMMAND="${1-Open Safari and go to GitHub and circle the GitHub logo and take a screenshot of it}"
export SEA_DIVE_TEST_OUTPUT="$PWD/.build/CommandTest/$mode"
mkdir -p "$SEA_DIVE_TEST_OUTPUT"
rm -f "$SEA_DIVE_TEST_OUTPUT/GitHub.png" "$SEA_DIVE_TEST_OUTPUT/Source.txt"
swift test --filter GitHubCommandTests.testSubmittedCommand
test -s "$SEA_DIVE_TEST_OUTPUT/GitHub.png"
test -s "$SEA_DIVE_TEST_OUTPUT/Source.txt"
printf 'Saved %s/GitHub.png\n' "$SEA_DIVE_TEST_OUTPUT"
