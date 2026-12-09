#!/usr/bin/env bash
# Forwarding a struct lends handles without inventing a live view.
set -euo pipefail
cd "$(dirname "$0")/../.."
RIS=${RIS:-./bin/ris}
export RIS_CACHE_DIR=${RIS_CACHE_DIR:-$PWD/.build/check-cache}
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
for mode in plain release; do
  flags=()
  [ "$mode" = plain ] || flags+=(--release)
  if ! "$RIS" build "${flags[@]}" test/cli/struct_builder_shrink.ri \
      -o "$WORK/run" >"$WORK/build" 2>&1; then
    tail -12 "$WORK/build"
    exit 1
  fi
  out=$(RIS_TAPE_POISON=1 "$WORK/run")
  test "$out" = 'kept'
  echo "$mode: $out"
  if "$RIS" build "${flags[@]}" \
      test/cli/struct_builder_shrink_live_view.ri --no-codegen \
      >"$WORK/refused" 2>&1; then
    echo 'FAIL: live builder view survived truncate'
    exit 1
  fi
  grep -q 'cannot shrink tape storage with a live view' "$WORK/refused"
  grep -q 'via render -> write -> truncate' "$WORK/refused"
  echo "$mode: PASS: live builder view through forwarding refused"
done
