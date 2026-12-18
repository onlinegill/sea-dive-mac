#!/bin/bash
# Resolve the helper relative to this file and input paths relative to the caller.
set -euo pipefail
exec python3 "$(dirname "$0")/Fixtures/ScenarioReport.py" "$@"
