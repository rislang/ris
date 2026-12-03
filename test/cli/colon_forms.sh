#!/usr/bin/env bash
# spec: 7.7@b7cb1364
# One colon form (SPEC 7.7), through the real verbs: `ris build` takes
# `fun f(x: T) -> R`, lib fields `x: T`, `record P, x: T` and
# `record(P, x: T)`, typed locals `x: T = v`, lib globals `$x: T`,
# `enum E -> T` and bounds `T has Trait`; it refuses each old spaced
# form naming the new one, and `ris check types --fix` rewrites them.
# Other bound spellings are refused naming `T has U`.
set -euo pipefail

REPO="$(cd "$(dirname "$0")/../.." && pwd)"
RIS="${RIS:-$REPO/bin/ris}"
mkdir -p "$REPO/test/cli/.work"
WORK="$(mktemp -d "$REPO/test/cli/.work/XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
fail() { echo "FAILED colon_forms: $*" >&2; exit 1; }

cat >"$WORK/new.ri" <<'EOF'
@[Ffi]
module colon_new

import std/traits::{Comparable}

lib LibX
  struct TV
    sec, usec: Int64
  end

  fun abs(x: Int32) -> Int32
  $environ: UInt8**
end

enum Level -> Int32
  Low
  High
end

module Showy
  expect def show -> String
end

module Loud
  expect Showy
end

record P, x: Int32, y: Int32
record(Q, z: Int32)

def biggest(a: T, b: T) -> T forall T has Comparable
  a > b ? a : b
end

# `has?`, a local and a named argument called `has` stay names.
def has?(n: Int32) -> Bool
  n > 0
end

def pick(has: Int32) -> Int32
  has
end

g: Int32? = nil
g = 3
has = 2
puts LibX.abs(-4), Level::High.value, P.new(1, 2).y, Q.new(5).z
puts biggest(3, 9), g, has?(has), pick(has: 1), true ? 1 : 0
EOF
"$RIS" build -o "$WORK/new" "$WORK/new.ri" >"$WORK/build.log" 2>&1 ||
  fail "new forms do not build: $(cat "$WORK/build.log")"
out=$("$WORK/new")
[ "$out" = $'4\n1\n2\n5\n9\n3\ntrue\n1\n1' ] || fail "new forms printed: $out"
# The formatter keeps the new forms as written.
cp "$WORK/new.ri" "$WORK/formatted.ri"
"$RIS" check format --fix "$WORK/formatted.ri" >/dev/null 2>&1 ||
  fail "format refuses the new forms"
cmp -s "$WORK/new.ri" "$WORK/formatted.ri" ||
  fail "format changed the new forms: $(diff "$WORK/new.ri" "$WORK/formatted.ri")"

# A fun's `->` stands on the line of its `)`: on the next line `->(...)`
# is a proc literal in the body.
cat >"$WORK/arrow.ri" <<'EOF'
fun twice(x: Int32) -> Int32
  x * 2
end

fun show(x: Int32)
->(y: Int32) { puts y }.call(x)
end

show(twice(4))
EOF
"$RIS" build -o "$WORK/arrow" "$WORK/arrow.ri" >"$WORK/build.log" 2>&1 ||
  fail "fun with a proc literal line does not build: $(cat "$WORK/build.log")"
[ "$("$WORK/arrow")" = 8 ] || fail "fun with a proc literal line printed: $("$WORK/arrow")"

# Each old form, one at a time: refused, naming the new form.
check_old() {
  local name=$1 want=$2 body=$3
  printf '@[Ffi]\nmodule colon_old\n\nimport std/traits::{Comparable}\n\n%s\n' \
    "$body" >"$WORK/$name.ri"
  if refused=$("$RIS" build -o "$WORK/$name" "$WORK/$name.ri" 2>&1); then
    fail "old $name builds: $refused"
  fi
  grep -qF -- "$want" <<<"$refused" ||
    fail "old $name refused without \`$want\`: $refused"
}
check_old fun_param 'x: Int32' $'lib LibX\n  fun abs(x : Int32) -> Int32\nend'
check_old fun_result '-> Int32' $'lib LibX\n  fun abs(x: Int32) : Int32\nend'
check_old fun_bare '-> Int32' $'lib LibX\n  fun getpid : Int32\nend'
check_old lib_field 'sec: Int64' $'lib LibX\n  struct TV\n    sec : Int64\n  end\nend'
check_old lib_global '$environ: UInt8**' $'lib LibX\n  $environ : UInt8**\nend'
check_old record 'x: Int32' 'record P, x : Int32'
check_old local 'g: Int32' $'g : Int32 = 1\nputs g'
check_old field 'x: Int32' $'class A\n  getter x : Int32 = 1\nend'
check_old enum 'enum Level -> Int32' $'enum Level : Int32\n  Low\nend'
check_old forall 'T has Comparable' \
  $'def big(a: T) -> T forall T : Comparable\n  a\nend'
check_old trait 'a trait is written `module Loud`, with `expect Comparable`' \
  $'trait Loud : Comparable\nend'
check_old where 'Elem has Comparable' \
  $'module Box\n  type Elem\n  def top -> Int32 where Elem : Comparable\n    1\n  end\nend'
# The other bound spellings an agent may try.
for spelling in '< Comparable' 'impl Comparable' 'is Comparable' ':Comparable'; do
  check_old "bound_${#spelling}" 'a bound is written `T has Comparable`' \
    "def big(a: T) -> T forall T $spelling
  a
end"
done
# A bare parameter after a bound that the signature never uses.
check_old bare 'a parameter takes one bound, `T has Comparable`' \
  $'def big(a: T) -> T forall T has Comparable, Showy\n  a\nend'

# `ris check types --fix` rewrites every old form, also in a
# `{% if %}` branch, and a second run changes nothing.
cat >"$WORK/old.ri" <<'EOF'
@[Ffi]
module colon_fix

import std/traits::{Comparable}

lib LibX
  struct TV
    sec, usec : Int64
  end
  fun abs(x : Int32) : Int32
  {% if flag?(:unix) %}
    fun getpid : Int32
  {% end %}
  $environ : UInt8**
end

enum Level : Int32
  Low
  High
end

record P, x : Int32, y : Int32

def biggest(a: T, b: T) -> T forall T : Comparable
  a > b ? a : b
end

g : Int32? = nil
g = 3
puts LibX.abs(-4), Level::High.value, P.new(1, 2).y, biggest(3, 9), g
EOF
"$RIS" check types --fix --rewrite-only "$WORK/old.ri" >/dev/null 2>&1 || true
for line in \
  '    sec, usec: Int64' \
  '  fun abs(x: Int32) -> Int32' \
  '    fun getpid -> Int32' \
  '  $environ: UInt8**' \
  'enum Level -> Int32' \
  'record P, x: Int32, y: Int32' \
  'def biggest(a: T, b: T) -> T forall T has Comparable' \
  'g: Int32? = nil'; do
  grep -qxF -- "$line" "$WORK/old.ri" ||
    fail "not rewritten to '$line': $(cat "$WORK/old.ri")"
done
cp "$WORK/old.ri" "$WORK/once.ri"
"$RIS" check types --fix --rewrite-only "$WORK/old.ri" >/dev/null 2>&1 || true
cmp -s "$WORK/old.ri" "$WORK/once.ri" || fail "--fix is not idempotent"
"$RIS" build -o "$WORK/old" "$WORK/old.ri" >"$WORK/build.log" 2>&1 ||
  fail "rewritten file does not build: $(cat "$WORK/build.log")"
out=$("$WORK/old")
[ "$out" = $'4\n1\n2\n9\n3' ] || fail "rewritten file printed: $out"
echo "colon_forms: ok"
