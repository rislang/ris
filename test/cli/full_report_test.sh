#!/usr/bin/env bash
# full.sh names why a test failed even when its log is empty: a test that
# exits 1 printing nothing, and one killed at its limit.
set -u
cd "$(dirname "$0")/../.."
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
printf 'exit 1\n' >"$dir/silent.sh"
printf 'exit 0\n' >"$dir/fine.sh"
out=$(RIS_FULL_DIR="$dir" RIS_FULL_SKIP_CHECK=1 timeout 30 \
  bash test/ris/full.sh 2>&1)
rc=$?
status=0
if [ "$rc" -eq 0 ]; then
  echo "FAILED   full_report: full.sh passed with a failing test"; status=1
fi
if ! grep -q 'no output: it printed nothing before it exited (exit 1)' \
    <<<"$out"; then
  echo "FAILED   full_report: an empty log printed no reason:"
  sed 's/^/    /' <<<"$out"; status=1
fi
grep -q "ok       $dir/fine.sh" <<<"$out" || {
  echo "FAILED   full_report: the passing test is not ok"; status=1; }
[ "$status" -eq 0 ] && echo "runs     full_report"
exit $status
