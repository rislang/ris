#!/usr/bin/env bash
# spec: 7.7@4da6c7f6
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
# Lambda and block parameters take `name: T` too, and format keeps them.
cat >"$WORK/block.ri" <<'EOF'
def each_twice(n: Int32, &: Int32 -> Nil) -> Nil
  yield n
  yield n
end

def each_named(n: Int32, &block: Int32 -> Nil) -> Nil
  block.call(n)
end

adult = ->(age: Int32) { age >= 18 }
puts adult.call(20)
each_twice(3) { |x| puts x }
each_named(5) { |x| puts x }
EOF
cp "$WORK/block.ri" "$WORK/block_new.ri"
out=$("$RIS" run "$WORK/block.ri" 2>&1) || fail "new lambda/block form does not run: $out"
[ "$out" = $'true\n3\n3\n5' ] || fail "new lambda/block form printed: $out"
fmt=$("$RIS" check format --fix "$WORK/block.ri" 2>&1) ||
  fail "format refuses the new lambda/block form: $fmt"
cmp -s "$WORK/block_new.ri" "$WORK/block.ri" ||
  fail "format changed the lambda/block form: $(diff "$WORK/block_new.ri" "$WORK/block.ri")"

# The old spaced forms are refused, naming the new form, and rewritten.
cat >"$WORK/block_old.ri" <<'EOF'
def each_twice(n: Int32, & : Int32 -> Nil) -> Nil
  yield n
  yield n
end

def each_named(n: Int32, &block : Int32 -> Nil) -> Nil
  block.call(n)
end

def check(age: Int32) -> Bool
  test = ->(a : Int32) { a >= 18 }
  test.call(age)
end

adult = ->(age : Int32) { age >= 18 }
puts adult.call(20)
puts check(10)
each_twice(3) { |x| puts x }
each_named(5) { |x| puts x }
EOF
cp "$WORK/block_old.ri" "$WORK/block_old_formatted.ri"
fmt=$("$RIS" check format --fix "$WORK/block_old_formatted.ri" 2>&1) ||
  fail "format refuses old lambda/block syntax before types fixes it: $fmt"
cmp -s "$WORK/block_old.ri" "$WORK/block_old_formatted.ri" ||
  fail "format migrated old lambda/block syntax"
# One old form at a time: each refusal names its own new form.
for form in '&: Int32 -> Nil' '&block: Int32 -> Nil' '->(age: Int32)'; do
  case $form in
    '&: '*) sed 's/&block : /\&block: /; s/(age : /(age: /; s/(a : /(a: /' ;;
    '&block'*) sed 's/& : /\&: /; s/(age : /(age: /; s/(a : /(a: /' ;;
    *) sed 's/& : /\&: /; s/&block : /\&block: /; s/(a : /(a: /' ;;
  esac <"$WORK/block_old.ri" >"$WORK/one_old.ri"
  if refused=$("$RIS" run "$WORK/one_old.ri" 2>&1); then
    fail "old form of '$form' runs: $refused"
  fi
  grep -qF -- "$form" <<<"$refused" ||
    fail "old form of '$form' refused without the new form: $refused"
done
"$RIS" check types --fix "$WORK/block_old.ri" >/dev/null 2>&1 || true
for line in \
  'def each_twice(n: Int32, &: Int32 -> Nil) -> Nil' \
  'def each_named(n: Int32, &block: Int32 -> Nil) -> Nil' \
  'test = ->(a: Int32) { a >= 18 }' \
  'adult = ->(age: Int32) { age >= 18 }'; do
  grep -qF -- "$line" "$WORK/block_old.ri" ||
    fail "not rewritten to '$line': $(cat "$WORK/block_old.ri")"
done
after=$("$RIS" run "$WORK/block_old.ri" 2>&1) ||
  fail "rewritten lambda/block file does not run: $after"
[ "$after" = $'true\nfalse\n3\n3\n5' ] ||
  fail "rewritten lambda/block file printed: $after"

# Whitespace before a colon includes tabs and newlines, not only spaces.
for gap in $'\t' $'\n'; do
  for form in proc anonymous named; do
    case $form in
      proc)
        printf 'f = ->(x%s: Int32) { x }\nputs f.call(7)\n' "$gap" \
          >"$WORK/whitespace.ri"
        replacement='->(x: Int32)'
        ;;
      anonymous|named)
        block='&'
        [ "$form" = named ] && block='&block'
        printf 'def f(%s%s: Int32 -> Nil) -> Nil\n  yield 7\nend\nf { |x| puts x }\n' \
          "$block" "$gap" >"$WORK/whitespace.ri"
        replacement="$block: Int32 -> Nil"
        ;;
    esac
    if refused=$("$RIS" run "$WORK/whitespace.ri" 2>&1); then
      fail "spaced $form parameter runs: $refused"
    fi
    grep -qF -- "$replacement" <<<"$refused" ||
      fail "spaced $form refusal lacks replacement: $refused"
    "$RIS" check types --fix "$WORK/whitespace.ri" >/dev/null 2>&1 || true
    after=$("$RIS" run "$WORK/whitespace.ri" 2>&1) ||
      fail "rewritten spaced $form does not run: $after"
    [ "$after" = 7 ] || fail "rewritten spaced $form printed: $after"
  done
done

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
grep -qE 'old (def signature: write `def |type declaration: write `)' <<<"$refused" ||
  fail "old form refused without the new form: $refused"
grep -qF '`ris check --fix` makes the edit' <<<"$refused" ||
  fail "refusal names no fix: $refused"
checked=$("$RIS" check types "$WORK/old.ri" 2>&1) && fail "old form checks clean: $checked"
grep -qE 'old (def signature|type declaration)' <<<"$checked" || fail "check names no old form: $checked"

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
  identity = ->(n : Int32) { n }
  assert identity.call(first(1)) == 1
end

import app/extra::{helper}

private def prove_late : Bool
  true
end

private def last(s : String) : String
  # Leave `->(text : String)` and `& : String -> Nil` in comments.
  literal = "->(text : String)"
  identity = ->(text : String) { text }
  identity.call(s)
end
EOF
"$RIS" check types --fix --rewrite-only "$WORK/late.ri" >/dev/null 2>&1 || true
for line in \
  'def first(n: Int32) -> Int32' \
  'private def prove_late -> Bool' \
  'private def last(s: String) -> String' \
  'identity = ->(n: Int32) { n }' \
  'identity = ->(text: String) { text }' \
  '# Leave `->(text : String)` and `& : String -> Nil` in comments.' \
  'literal = "->(text : String)"'; do
  grep -qF -- "$line" "$WORK/late.ri" ||
    fail "late def not rewritten to '$line': $(cat "$WORK/late.ri")"
done

# The library is in the new form: a user file that calls into std/ checks
# clean, run from the repo root with the in-tree binary.
lib=$(cd "$REPO" && "$RIS" check types samples/ris/std_time.ri 2>&1) ||
  fail "a file using std fails check: $lib"
echo "def_signature: ok"
