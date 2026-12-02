#!/usr/bin/env bash
# Run the existing parser/printer and formatter roundtrip tests from source.
set -euo pipefail
cd "$(dirname "$0")/../.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
if ! make .build/syntax_roundtrip_test >"$work/build.log" 2>&1; then
  tail -30 "$work/build.log"
  exit 1
fi
if ! .build/syntax_roundtrip_test >"$work/test.log" 2>&1; then
  tail -60 "$work/test.log"
  exit 1
fi
tail -1 "$work/test.log"
