#!/usr/bin/env bash
# run-one.sh <test-file> <test-function>: run one registered test from a suite
f=$1; t=$2
. "$(dirname "$f")/lib.sh"
fm_test_run() { printf '1..1\n'; "$T_ONLY"; printf 'FM_TEST_COMPLETE\n'; }
T_ONLY=$t
. "$f"
