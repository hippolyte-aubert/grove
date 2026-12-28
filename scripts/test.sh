#!/bin/bash
# Builds once, then runs every test suite in parallel. Prints full output only for failures.
set -uo pipefail
cd "$(dirname "$0")/.."
source scripts/sdk.sh
BUILD="${GROVE_TEST_BUILD:-.build/tests}"
LOGS=$(mktemp -d); trap 'rm -rf "$LOGS"' EXIT
swift build --build-tests --scratch-path "$BUILD" >"$LOGS/build" 2>&1 || { grep -E "error" "$LOGS/build" | cut -c1-400 | sort -u; exit 1; }
suites=$(grep -hoE '@Suite struct [A-Za-z]+' Tests/GroveCoreTests/*.swift | awk '{print $3}')
pids=()
for s in $suites; do
  ( swift test --skip-build --scratch-path "$BUILD" --filter "$s" >"$LOGS/$s" 2>&1; echo $? >"$LOGS/$s.status" ) & pids+=($!)
done
wait "${pids[@]}"
failed=0
for s in $suites; do
  if [ "$(cat "$LOGS/$s.status")" = 0 ] && grep -qE "Test run with [1-9][0-9]* tests?" "$LOGS/$s"; then
    echo "PASS $s: $(grep -oE 'Test run with .*' "$LOGS/$s" | tail -1)"
  else failed=1; echo "FAIL $s"; grep -E "error|recorded an issue" "$LOGS/$s" | cut -c1-600; fi
done
exit $failed
