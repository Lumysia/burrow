#!/usr/bin/env bash
set -euo pipefail

bin=$(swift build --show-bin-path "$@")
logs=$(mktemp -d)
failed=0
printf '%s\n' "$bin"/*-test-runner | BURROW_TEST_LOGS="$logs" BURROW_TEST_LIMIT="${BURROW_TEST_LIMIT:-600}" xargs -P "$(getconf _NPROCESSORS_ONLN)" -I{} bash -c '
  name=$(basename "$1")
  log="$BURROW_TEST_LOGS/$name.log"
  status=0
  timeout -k 10 "$BURROW_TEST_LIMIT" "$1" --testing-library swift-testing > "$log" 2>&1 || status=$?
  exec 9> "$BURROW_TEST_LOGS/lock"
  flock 9
  echo "==> $name"
  cat "$log"
  if [ "$status" = 124 ] || [ "$status" = 137 ]; then
    echo "$name ran past ${BURROW_TEST_LIMIT}s. Started and never finished:"
    comm -23 \
      <(sed -n "/ Test run started/d; s/^[^ ]* Test \(.*\) started\.$/\1/p" "$log" | sort) \
      <(sed -En "s/^[^ ]* Test (.*) (passed|failed) after .*/\1/p" "$log" | sed -E "s/ with [0-9]+ test cases$//" | sort)
  fi
  [ "$status" = 0 ] || { echo "exit $status: $name"; exit 1; }
' _ {} || failed=1
rm -r "$logs"
exit "$failed"
