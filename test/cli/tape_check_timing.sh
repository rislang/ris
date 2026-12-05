#!/usr/bin/env bash
# Keep the tape analysis of a representative TLS server below five seconds
# with a release compiler (`ris build -s`, "Semantic (tape check)").
# A compiler not built in release mode runs the checks about three times
# slower: it gets 20 s, so the test still catches a quadratic walk.
set -euo pipefail
cd "$(dirname "$0")/../.."
ris="${RIS:-./bin/ris}"
budget=5
if "$ris" --version 2>&1 | grep -q "not built in release mode"; then
  budget=20
fi
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
"$ris" build -s -o "$work/answer" \
  test/ris/answer_tls.ri >"$work/stats" 2>&1 || {
  tail -20 "$work/stats"
  exit 1
}
tr '\r' '\n' <"$work/stats" | awk -v budget="$budget" '
  /Semantic \(tape check\):.*[0-9][0-9]:[0-9][0-9]:/ {
    for (i = 1; i <= NF; i++) {
      if ($i ~ /^[0-9]+:[0-9]+:[0-9]+\./) {
        split($i, t, ":")
        seconds = t[1] * 3600 + t[2] * 60 + t[3]
        found = 1
      }
    }
  }
  END {
    if (!found) { print "FAIL: missing tape check timing"; exit 1 }
    printf "tape check: %.3fs (budget %ds)\n", seconds, budget
    if (seconds > budget) exit 1
  }'
