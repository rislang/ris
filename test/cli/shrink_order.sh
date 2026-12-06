#!/usr/bin/env bash
# The shrink checker's answer must not depend on the order it solves defs
# in. It solves callees first; RIS_SHRINK_ORDER=definition and reverse
# visit them otherwise; RIS_SHRINK_ORDER=all solves in all three in one
# build (the other two only for their summaries). For each program below
# every summary (RIS_DBG_SUMMARY) must agree, and the build must pass.
# time.ri's parse_rfc3339 was refused callee-first and accepted in
# definition order: `answer` dropped the TimeParseError's hold on *str*
# once its callee was solved before it.
#
#   bash test/cli/shrink_order.sh
set -u
REPO="$(cd "$(dirname "$0")/../.." && pwd)"
RIS="${RIS:-$REPO/bin/ris}"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
cat >"$WORK/time.ri" <<'EOF'
import std/time::{Time}

t = Time.parse_rfc3339("2024-02-29T12:30:45Z")
puts t.year
EOF
status=0
programs=("$WORK/time.ri" "$REPO/samples/ris/respond.ri"
  "$REPO/samples/ris/web.ri" "$REPO/test/cli/std_http_exercise.ri")
# One build per program, SHRINK_ORDER_JOBS at a time (4): each solves
# in every order, so the front end runs once, not three times.
one() { # one <index> <program>
  local w="$WORK/$1"
  mkdir -p "$w"
  RIS_DBG_SUMMARY=1 RIS_SHRINK_ORDER=all "$RIS" build --no-codegen \
    -o "$w/out" "$2" >"$w/log" 2>&1
  echo "exit $?" >"$w/exit"
  # Each solve prints `ORDER <kind> <order>`, then its summaries. A
  # macro's location names its address, which differs per run.
  sed -E 's/macro_[0-9]+/macro/g' "$w/log" | awk -v w="$w" '
    /^ORDER / { f = w "/" $3 ".txt"; print "ORDER " $2 >> f; next }
    /^SUMMARY/ && f { print >> f }'
}
export -f one
export RIS WORK
for i in "${!programs[@]}"; do
  echo "$i ${programs[$i]}"
done | xargs -P "${SHRINK_ORDER_JOBS:-4}" -L1 bash -c 'one "$@"' _
for i in "${!programs[@]}"; do
  w="$WORK/$i" name="${programs[$i]#"$REPO"/}"
  if ! grep -q '^SUMMARY' "$w/callee.txt" 2>/dev/null; then
    echo "FAILED   $name: no summaries printed"; tail -3 "$w/log"; status=1
  elif ! cmp -s "$w/callee.txt" "$w/definition.txt" ||
      ! cmp -s "$w/callee.txt" "$w/reverse.txt"; then
    echo "FAILED   $name: the answer depends on the solve order"
    diff "$w/callee.txt" "$w/definition.txt" | head -6 | cut -c1-200
    diff "$w/callee.txt" "$w/reverse.txt" | head -6 | cut -c1-200
    status=1
  elif ! grep -qx 'exit 0' "$w/exit"; then
    echo "FAILED   $name: refused"; grep Error "$w/log" | head -3
    status=1
  else
    echo "ok       $name: one answer in every order"
  fi
done
exit $status
