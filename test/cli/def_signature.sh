#!/usr/bin/env bash
# spec: 7.7@357b3709
# koja's def signature (SPEC 7.7), through the real verbs: `ris run` on a
# new-form file prints what its `-> T | E` defs answer; `ris run` refuses
# an old-form file, naming the new form, and `ris check types --fix`
# rewrites it (`x: T`, `-> R`, the union kept as written, fields too),
# after which the file runs and checks clean.
set -euo pipefail

REPO="$(cd "$(dirname "$0")/../.." && pwd)"
RIS="${RIS:-$REPO/bin/ris}"
mkdir -p "$REPO/test/cli/.work"
WORK="$(mktemp -d "$REPO/test/cli/.work/XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
fail() { echo "FAILED def_signature: $*" >&2; exit 1; }

errors='@[OnTape]
struct ParseError
  getter message: String

  def initialize(@message: String)
  end
end

impl Error for ParseError
end
'

cat >"$WORK/new.ri" <<EOF
$errors
class Counter
  property count: Int32 = 0
  @step: Int32 = 2

  def bump -> Int32
    @count += @step
  end
end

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
c = Counter.new
c.bump
puts c.bump
EOF
out=$("$RIS" run "$WORK/new.ri" 2>&1) || fail "new form does not run: $out"
want=$'41\nbad x\ntrue\n4'
[ "$out" = "$want" ] || fail "new form printed: $out"
# The formatter keeps the new form as written, fields included.
cp "$WORK/new.ri" "$WORK/formatted.ri"
fmt=$("$RIS" check format --fix "$WORK/formatted.ri" 2>&1) ||
  fail "format refuses the new form: $fmt"
cmp -s "$WORK/new.ri" "$WORK/formatted.ri" ||
  fail "format changed the new form: $(diff "$WORK/new.ri" "$WORK/formatted.ri")"
# A nameless block arg keeps its space: `& : T`, not `&: T`.
printf 'def each_line(text: String, & : String -> Nil) -> Nil\n  yield text\nend\n' >"$WORK/block.ri"
"$RIS" check format --fix "$WORK/block.ri" >/dev/null 2>&1 || true
grep -qF '& : String -> Nil' "$WORK/block.ri" ||
  fail "format changed a nameless block arg: $(cat "$WORK/block.ri")"

cat >"$WORK/old.ri" <<EOF
@[OnTape]
struct ParseError
  getter message : String

  def initialize(@message : String)
  end
end

impl Error for ParseError
end

class Counter
  property count : Int32 = 0
  @step : Int32 = 2

  def bump : Int32
    @count += @step
  end

  def self.zero : self
    new
  end
end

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
puts Counter.zero.bump
EOF

# `ris run` refuses the old form and names the new one.
if refused=$("$RIS" run "$WORK/old.ri" 2>&1); then
  fail "old form runs: $refused"
fi
grep -qF 'old def signature: write `def ' <<<"$refused" ||
  fail "old form refused without the new form: $refused"
grep -qF '`ris check --fix` makes the edit' <<<"$refused" ||
  fail "refusal names no fix: $refused"
checked=$("$RIS" check types "$WORK/old.ri" 2>&1) && fail "old form checks clean: $checked"
grep -qF 'old def signature' <<<"$checked" || fail "check names no old form: $checked"

"$RIS" check types --fix "$WORK/old.ri" >/dev/null 2>&1 || true
for line in \
  'def parse_age(text: String, limit: Int32 = 150) -> Int32 | ParseError' \
  'def log_line(msg: String) -> Nil | ParseError' \
  'def double -> Int32' \
  'def self.zero -> self' \
  'def bump -> Int32' \
  'getter message: String' \
  'def initialize(@message: String)' \
  'property count: Int32 = 0' \
  '@step: Int32 = 2'; do
  grep -qF -- "$line" "$WORK/old.ri" || fail "not rewritten to '$line': $(cat "$WORK/old.ri")"
done

after=$("$RIS" run "$WORK/old.ri" 2>&1) || fail "rewritten file does not run: $after"
[ "$after" = $'41\ntrue\n2\n2' ] || fail "rewritten file printed: $after"
again=$("$RIS" check types "$WORK/old.ri" 2>&1) || fail "rewritten file fails check: $again"
"$RIS" check format "$WORK/old.ri" >/dev/null 2>&1 ||
  fail "rewritten file is not formatted: $("$RIS" check format "$WORK/old.ri" 2>&1)"

# Every old-form def in a file is rewritten in one run, also those after
# a spec block and a second `import` (found in rispacks/db).
cat >"$WORK/late.ri" <<'EOF'
module app/late

import app/core::*

def first(n : Int32) : Int32
  n
end

spec 1.1  # first answers its argument.
  assert first(1) == 1
end

import app/extra::{helper}

private def prove_late : Bool
  true
end

private def last(s : String) : String
  s
end
EOF
"$RIS" check types --fix --rewrite-only "$WORK/late.ri" >/dev/null 2>&1 || true
for line in \
  'def first(n: Int32) -> Int32' \
  'private def prove_late -> Bool' \
  'private def last(s: String) -> String'; do
  grep -qF -- "$line" "$WORK/late.ri" ||
    fail "late def not rewritten to '$line': $(cat "$WORK/late.ri")"
done

# The library is in the new form: a user file that calls into std/ checks
# clean, run from the repo root with the in-tree binary.
lib=$(cd "$REPO" && "$RIS" check types samples/ris/std_time.ri 2>&1) ||
  fail "a file using std fails check: $lib"
echo "def_signature: ok"
