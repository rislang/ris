#!/usr/bin/env bash
# Copied structs retain their storage handles, never callee scratch.
set -euo pipefail
cd "$(dirname "$0")/../.."
RIS=${RIS:-./bin/ris}
export RIS_CACHE_DIR=${RIS_CACHE_DIR:-$PWD/.build/check-cache}
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
for mode in plain release; do
  flags=()
  [ "$mode" = plain ] || flags+=(--release)
  if ! "$RIS" build "${flags[@]}" test/cli/struct_storage_alias.ri \
      -o "$WORK/run" >"$WORK/build" 2>&1; then
    tail -12 "$WORK/build"
    exit 1
  fi
  out=$(RIS_TAPE_POISON=1 "$WORK/run")
  test "$out" = 'PASS: attribute views survive'
  echo "$mode: $out"
done
if "$RIS" build test/cli/struct_storage_alias_escape.ri --no-codegen \
    >"$WORK/refused" 2>&1; then
  echo 'FAIL: scratch attribute escaped'
  exit 1
fi
grep -q 'cannot store data made in this def' "$WORK/refused"
echo 'PASS: scratch attribute refused'
