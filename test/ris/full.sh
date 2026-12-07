#!/usr/bin/env bash
# The full gate, run before a merge to main (AGENTS.md, Time budget): the
# quick gate (test/ris/check.sh) and then the tests that need real network
# or real waits, each in test/full/. Fails if the whole run takes over
# 900 s (600 s until 2026-12-05: 1545 proof builds take ~510 s until the
# tape check is cached); RIS_FULL_BUDGET may raise that on a slower
# machine only.
#
#   bash test/ris/full.sh
set -uo pipefail
cd "$(dirname "$0")/../.."
# Reuse the quick gate's program builds in the integration scripts too.
export RIS_CACHE_DIR="${RIS_CHECK_CACHE:-$PWD/.build/check-cache}"
export RIS_CACHE_KEEP="${RIS_CACHE_KEEP:-1000}"
export RIS_RELEASE_SPLIT="${RIS_RELEASE_SPLIT:-1}" # exercises.sh says why
start=$SECONDS
status=0
# The quick gate with every mutation proof, not just the changed ones:
# each script runs once, its proofs as jobs beside the others
# (test/cli/lib/proof_jobs.sh). Its own 300 s give way to this budget.
# RIS_FULL_DIR and RIS_FULL_SKIP_CHECK serve test/cli/full_report_test.sh.
full_dir=${RIS_FULL_DIR:-test/full}
[ -n "${RIS_FULL_SKIP_CHECK:-}" ] ||
  RIS_PROOFS=all RIS_CHECK_BUDGET="${RIS_FULL_BUDGET:-900}" \
    bash test/ris/check.sh || status=1
# The tests that wait on real time use little CPU: FULL_JOBS at once
# (4), each with its own 60 s. std_artifacts is a runner, like
# exercises.sh: its workers each have 60 s, and the full gate's
# remaining budget bounds it.
out=$(mktemp -d)
for t in "$full_dir"/*.sh; do
  [ -e "$t" ] || continue
  limit=60
  if [ "${t##*/}" = std_artifacts.sh ]; then
    limit=$((${RIS_FULL_BUDGET:-900} - (SECONDS - start)))
    [ "$limit" -gt 0 ] || limit=1
  fi
  echo "$t $limit"
done | OUT="$out" xargs -P "${FULL_JOBS:-4}" -L1 bash -c '
  t="$1"; limit="$2"; out="$OUT"; n="${t##*/}"
  t0=$(date +%s)
  timeout -k 10 "$limit" bash "$t" >"$out/$n.log" 2>&1
  echo "$? $(( $(date +%s) - t0 ))" >"$out/$n.rc"
' _ || true
for t in "$full_dir"/*.sh; do
  [ -e "$t" ] || continue
  n="${t##*/}"
  read -r rc secs <"$out/$n.rc" 2>/dev/null || { rc=255; secs=0; }
  if [ "$rc" -eq 0 ]; then
    echo "ok       $t (${secs}s)"
  else
    echo "FAILED   $t (exit $rc, ${secs}s)"
    # Its FAIL lines first: the tail alone may be ok lines.
    { grep -m 12 -E 'FAIL|Error|Traceback' "$out/$n.log"
      tail -5 "$out/$n.log"; } | sed 's/^/    /'
    # A test that dies before it prints still names why.
    if [ ! -s "$out/$n.log" ]; then
      case $rc in
        124|137) why="killed at its ${secs}s limit" ;;
        255) why="no exit status recorded: its runner never finished" ;;
        *) why="it printed nothing before it exited" ;;
      esac
      echo "    no output: $why (exit $rc)"
    fi
    status=1
  fi
done
rm -rf "$out"
took=$((SECONDS - start)) budget=${RIS_FULL_BUDGET:-900}
echo "full.sh: ${took}s (budget ${budget}s)"
if [ "$took" -gt "$budget" ]; then
  echo "FAIL: full.sh took ${took}s, over its ${budget}s budget"
  status=1
fi
[ "$status" -eq 0 ] && echo "PASS: full gate" || echo "FAIL: full gate"
exit $status
