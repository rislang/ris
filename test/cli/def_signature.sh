#!/usr/bin/env bash
# spec: 7.7@b7864842
# koja's def signature (SPEC 7.7), through the real verbs: `ris run` on a
# new-form file prints what its `-> T | E` defs answer; `ris check types`
# on an old-form file warns, and `ris check types --fix` rewrites it to
# the new form (`x: T`, `-> R`, the union kept as written),
# after which the file runs the same and warns no more.
set -euo pipefail

REPO="$(cd "$(dirname "$0")/../.." && pwd)"
RIS="${RIS:-$REPO/bin/ris}"
mkdir -p "$REPO/test/cli/.work"
WORK="$(mktemp -d "$REPO/test/cli/.work/XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
fail() { echo "FAILED def_signature: $*" >&2; exit 1; }

errors='@[OnTape]
struct ParseError
  getter message : String

  def initialize(@message : String)
  end
end

impl Error for ParseError
end
'

cat >"$WORK/new.ri" <<EOF
$errors
def parse_age(text: String, limit: Int32 = 150) -> Int32 | ParseError
  age = text.to_i?
  fail ParseError.new("bad #{text}") unless age
  age
end

def log_line(msg: String) -> Nil | ParseError
  fail ParseError.new("empty") if msg.empty?
end

puts parse_age("41").or_panic
case r = parse_age("x")
in Int32      then puts "no"
in ParseError then puts it.message
end
puts log_line("").is_a?(ParseError)
EOF
out=$("$RIS" run "$WORK/new.ri" 2>&1) || fail "new form does not run: $out"
want=$'41\nbad x\ntrue'
[ "$out" = "$want" ] || fail "new form printed: $out"
# The formatter keeps the new form as written.
cp "$WORK/new.ri" "$WORK/formatted.ri"
fmt=$("$RIS" check format --fix "$WORK/formatted.ri" 2>&1) ||
  fail "format refuses the new form: $fmt"
grep -qF 'def parse_age(text: String, limit: Int32 = 150) -> Int32 | ParseError' \
  "$WORK/formatted.ri" || fail "format changed the new form: $(cat "$WORK/formatted.ri")"
grep -qF 'def log_line(msg: String) -> Nil | ParseError' "$WORK/formatted.ri" ||
  fail "format changed a nil-success union: $(cat "$WORK/formatted.ri")"
# A nameless block arg keeps its space: `& : T`, not `&: T`.
printf 'def each_line(text : String, & : String -> Nil) : Nil\n  yield text\nend\n' >"$WORK/block.ri"
"$RIS" check format --fix "$WORK/block.ri" >/dev/null 2>&1 || true
grep -qF '& : String -> Nil' "$WORK/block.ri" ||
  fail "format changed a nameless block arg: $(cat "$WORK/block.ri")"

cat >"$WORK/old.ri" <<EOF
$errors
def parse_age(text : String, limit : Int32 = 150) : Int32 | ParseError
  age = text.to_i?
  return ParseError.new("bad #{text}") unless age
  age
end

def log_line(msg : String) : Nil | ParseError
  return ParseError.new("empty") if msg.empty?
end

def double : Int32
  2
end

puts parse_age("41").or_panic
puts log_line("").is_a?(ParseError)
puts double
EOF
before=$("$RIS" run "$WORK/old.ri" 2>&1) || fail "old form does not run: $before"
[ "$before" = $'41\ntrue\n2' ] || fail "old form printed: $before"

warned=$("$RIS" check types "$WORK/old.ri" 2>&1) || true
grep -qF 'old def signature: write `def parse_age(text: String, limit: Int32 = 150) -> Int32 | ParseError`' \
  <<<"$warned" || fail "no old-form warning: $warned"

"$RIS" check types --fix "$WORK/old.ri" >/dev/null 2>&1 || true
grep -qF 'def parse_age(text: String, limit: Int32 = 150) -> Int32 | ParseError' \
  "$WORK/old.ri" || fail "not rewritten: $(cat "$WORK/old.ri")"
grep -qF 'def log_line(msg: String) -> Nil | ParseError' "$WORK/old.ri" ||
  fail "nil success not rewritten: $(cat "$WORK/old.ri")"
grep -qF 'def double -> Int32' "$WORK/old.ri" ||
  fail "no-parens def not rewritten: $(cat "$WORK/old.ri")"

after=$("$RIS" run "$WORK/old.ri" 2>&1) || fail "rewritten file does not run: $after"
[ "$after" = "$before" ] || fail "rewritten file printed: $after"
again=$("$RIS" check types "$WORK/old.ri" 2>&1) || fail "rewritten file fails check: $again"
if grep -qF 'old def signature' <<<"$again"; then
  fail "rewritten file still warns: $again"
fi

# The library keeps the old form until its port: a user file that calls
# into std/ gets no warning for std/'s own defs, run from the repo root
# with the in-tree binary (std/ is then reached as `.build/../src/std`).
lib=$(cd "$REPO" && "$RIS" check types samples/ris/std_time.ri 2>&1) ||
  fail "a file using std fails check: $lib"
if grep -qF 'old def signature' <<<"$lib"; then
  fail "std's own defs warn in a user's check: $(grep -m3 -B2 'old def signature' <<<"$lib")"
fi
echo "def_signature: ok"
