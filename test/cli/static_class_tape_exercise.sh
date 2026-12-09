#!/usr/bin/env bash
# Program class references survive tape blocks; scratch instances do not.
set -euo pipefail
cd "$(dirname "$0")/../.."
RIS=${RIS:-./bin/ris}
export RIS_CACHE_DIR=${RIS_CACHE_DIR:-$PWD/.build/check-cache}
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
for mode in plain release; do
  flags=()
  [ "$mode" = plain ] || flags+=(--release)
  for fixture in static_class_tape_control static_class_tape hash_class_read; do
    if ! "$RIS" build "${flags[@]}" "test/cli/$fixture.ri" \
        -o "$WORK/run" >"$WORK/build" 2>&1; then
      tail -12 "$WORK/build"
      exit 1
    fi
    out=$(RIS_TAPE_POISON=1 "$WORK/run")
    test "$out" = kept
    echo "$mode: PASS: $fixture prints kept"
  done
done
for fixture in static_class_tape_escape static_class_tape_mixed_escape; do
if "$RIS" build "test/cli/$fixture.ri" --no-codegen \
    >"$WORK/refused" 2>&1; then
  echo 'FAIL: scratch class instance escaped'
  exit 1
fi
grep -q 'is a variable of the code around this tape block' "$WORK/refused"
grep -q 'its storage ends with the scope' "$WORK/refused"
echo "PASS: $fixture refused"
done
