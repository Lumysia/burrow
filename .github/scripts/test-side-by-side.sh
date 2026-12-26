#!/usr/bin/env bash
set -euo pipefail

bin=$(swift build --show-bin-path "$@")
logs=$(mktemp -d)
failed=0
printf '%s\n' "$bin"/*-test-runner | BURROW_TEST_LOGS="$logs" xargs -P 3 -I{} bash -c '
  log="$BURROW_TEST_LOGS/$(basename "$1").log"
  "$1" --testing-library swift-testing > "$log" 2>&1 || { echo "exit $?: $(basename "$1")" >> "$log"; exit 1; }
' _ {} || failed=1
tail -n +1 "$logs"/*.log
rm -r "$logs"
exit "$failed"
