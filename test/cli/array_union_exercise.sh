#!/usr/bin/env bash
# Array state moves through a union; scratch elements must not escape.
set -euo pipefail
cd "$(dirname "$0")/../.."
RIS=${RIS:-./bin/ris}
export RIS_CACHE_DIR=${RIS_CACHE_DIR:-$PWD/.build/check-cache}
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
RIS_TAPE_POISON=1 "$RIS" run test/cli/array_union_runtime.ri
for mode in plain release; do
  flags=()
  [ "$mode" = plain ] || flags+=(--release)
  if ! "$RIS" build "${flags[@]}" test/cli/array_union_exercise.ri \
      -o "$WORK/run" >"$WORK/build" 2>&1; then
    tail -12 "$WORK/build"
    exit 1
  fi
  out=$(RIS_TAPE_POISON=1 "$WORK/run")
  test "$out" = \
    'PASS: Array union results and errors survive scratch reuse'
  echo "$mode: $out"
done
if "$RIS" build test/cli/array_union_escape.ri --no-codegen \
    >"$WORK/refused" 2>&1; then
  echo 'FAIL: scratch element escaped'
  exit 1
fi
grep -q 'cannot return a value made in this def `escaping`' \
  "$WORK/refused"
echo 'PASS: scratch element in Array union refused'
