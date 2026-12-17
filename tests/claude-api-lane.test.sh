#!/usr/bin/env bash
# Offline behavior checks for the Claude API wrapper and deployment patch.
set -euo pipefail
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
TMP_ROOT=$(fm_test_tmproot claude-api-lane)
python3 "$ROOT/tests/fixtures/claude-api-lane-check.py" "$ROOT" "$TMP_ROOT"
