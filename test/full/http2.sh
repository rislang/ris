#!/usr/bin/env bash
# Standalone HTTP/2, in addition to the peers in std_http_exercise.sh.
set -eu
cd "$(dirname "$0")/../.."
RIS="${RIS:-$PWD/bin/ris}"
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
for mode in plain release; do
  flags=()
  [ "$mode" = plain ] || flags+=(--release)
  "$RIS" build "${flags[@]}" -o "$WORK/h2" test/cli/http2_exercise.ri
  "$WORK/h2" >"$WORK/out" 2>&1
  cat "$WORK/out"
  grep -q '^ALL CHECKS PASSED$' "$WORK/out"
done
