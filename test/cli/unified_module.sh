#!/usr/bin/env bash
# spec: 7.8@af80e648
# One module system (SPEC 7.8), through the real verbs: `ris build` takes
# `module M` with `expect def` and `expect B`, `include M` in a type's own
# body (generic too, with `type Elem = T`), `extend X with M` for another
# module's type, and `expect def` in an abstract class; it refuses each
# old form and each rule's breach naming the safe form, and `ris check
# types --fix` rewrites `trait`, `abstract def`, `has` and own-type impls.
set -euo pipefail

REPO="$(cd "$(dirname "$0")/../.." && pwd)"
RIS="${RIS:-$REPO/bin/ris}"
# check.sh passes a path relative to the repo; parts of this test cd away.
case $RIS in /*) ;; *) RIS="$REPO/${RIS#./}" ;; esac
mkdir -p "$REPO/test/cli/.work"
WORK="$(mktemp -d "$REPO/test/cli/.work/XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
fail() { echo "FAILED unified_module: $*" >&2; exit 1; }

cat >"$WORK/new.ri" <<'EOF'
module Show
  expect def show -> String
end

module Ord
  expect Show
  expect def rank -> Int32

  def above?(other: Int32) -> Bool
    rank > other
  end
end

module Bag
  type Elem

  expect def first -> Elem
end

# A mixin with a field, as before.
module Counted
  @count = 0

  def bump -> Int32
    @count += 1
  end
end

struct Duck
  def initialize(@n: Int32)
  end

  include Show
  include Ord

  def show -> String
    "duck #{@n}"
  end

  def rank -> Int32
    @n
  end
end

struct Box(T)
  def initialize(@v: T)
  end

  include Show
  include Bag
  type Elem = T

  def show -> String
    "box #{@v}"
  end

  def first -> T
    @v
  end
end

class Tally
  include Counted
end

# Another module's type: `extend` in M's module.
extend Int32 with Show
  def show -> String
    "int #{self}"
  end
end

abstract class Animal
  expect def sound -> Int32
end

class Cow < Animal
  def sound -> Int32
    7
  end
end

def describe(x: T) -> String forall T has Show
  x.show
end

t = Tally.new
t.bump
puts describe(Duck.new(3)), Duck.new(3).above?(2), describe(Box.new(1))
puts Box.new(5).first, describe(4), t.bump, Cow.new.sound
EOF
"$RIS" build -o "$WORK/new" "$WORK/new.ri" >"$WORK/build.log" 2>&1 ||
  fail "new forms do not build: $(cat "$WORK/build.log")"
out=$("$WORK/new")
[ "$out" = $'duck 3\ntrue\nbox 1\n5\nint 4\n2\n7' ] ||
  fail "new forms printed: $out"
cp "$WORK/new.ri" "$WORK/formatted.ri"
"$RIS" check format --fix "$WORK/formatted.ri" >/dev/null 2>&1 ||
  fail "format refuses the new forms"
cmp -s "$WORK/new.ri" "$WORK/formatted.ri" ||
  fail "format changed the new forms: $(diff "$WORK/new.ri" "$WORK/formatted.ri")"

# refuses NAME LINE MESSAGE: $WORK/NAME.ri does not build, and the error
# is MESSAGE at LINE.
refuses() {
  local name=$1 line=$2 message=$3 log
  if log=$("$RIS" build -o "$WORK/$name" "$WORK/$name.ri" 2>&1); then
    fail "$name builds"
  fi
  grep -qF "$name.ri:$line:" <<<"$log" || fail "$name: not at line $line: $log"
  grep -qF -- "$message" <<<"$log" || fail "$name: no '$message': $log"
  # ris has no `trait`: only a refusal of the written word may say it.
  [ "$name" = trait ] || printf '%s\n' "$log" >>"$WORK/refusals.log"
}

printf 'trait Show\n  def show -> String\n    "s"\n  end\nend\n' >"$WORK/trait.ri"
refuses trait 1 'a trait is written `module Show` (SPEC 7.8)'

printf 'module Show\n  abstract def show -> String\nend\n' >"$WORK/abstract.ri"
refuses abstract 2 'a required method is written `expect def` (SPEC 7.8)'

# Rule 3: an own type takes the module in its body.
cat >"$WORK/own_impl.ri" <<'EOF'
module Show
  expect def show -> String
end

struct Duck
end

impl Show for Duck
  def show -> String
    "d"
  end
end
EOF
refuses own_impl 8 'Duck is this module'"'"'s own type: write `include Show` in Duck'"'"'s body'

# Rule 1 and 4: every expected method, named with its signature.
cat >"$WORK/missing.ri" <<'EOF'
module Duck
  expect def quack -> String
end

struct Mallard
  include Duck
end
EOF
refuses missing 6 'Mallard includes Duck but has no `quack`: Duck expects `def quack -> String`'

# Rule 5: a module taken before one it expects.
cat >"$WORK/order.ri" <<'EOF'
module Comparable
  expect def cmp -> Int32
end

module Num
  expect Comparable
  expect def zero? -> Bool
end

struct N
  include Num
  include Comparable
  def cmp -> Int32
    0
  end

  def zero? -> Bool
    true
  end
end
EOF
refuses order 11 'Num expects Comparable: include Comparable before Num'

# Rule 2: `include` in a reopening of another module's type.
cat >"$WORK/reopen.ri" <<'EOF'
module Show
  expect def show -> String
end

struct ::Int32
  include Show
  def show -> String
    "i"
  end
end
EOF
refuses reopen 6 'for a type of another module write `extend Int32 with Show`'

# Rule 3: `impl` gives another module's type no fields.
cat >"$WORK/impl_fields.ri" <<'EOF'
module Store
  @n = 0
  expect def tag -> Int32
end

extend Int32 with Store
  def tag -> Int32
    1
  end
end
EOF
refuses impl_fields 6 'Store has fields or an `include`; only `include Store` in a type'"'"'s own body takes it'

# Rule 3: nor a module of a third module, through the one it implements.
mkdir -p "$WORK/third/lib"
cat >"$WORK/third/lib/plain.ri" <<'EOF'
module lib/plain

pub struct Holder
  module Plain
    def hi -> Int32
      1
    end
  end
end
EOF
cat >"$WORK/third/main.ri" <<'EOF'
module main

import lib/plain::{Holder}

module Tagged
  include Holder::Plain
  expect def tag -> Int32
end

extend Int32 with Tagged
  def tag -> Int32
    1
  end
end

puts 3.hi
EOF
if log=$(cd "$WORK/third" && "$RIS" build -o main main.ri 2>&1); then
  fail "third-module include through impl builds"
fi
grep -qF 'Tagged has fields or an `include`; only `include Tagged`' <<<"$log" ||
  fail "third: $log"

printf 'module Show\n  expect def show -> String\nend\n\nstruct D\n  extend Show\nend\n' >"$WORK/extend.ri"
refuses extend 6 'Ruby'"'"'s `extend Show` is not ris; write `include Show`'

printf 'module Show\n  expect def show -> String\nend\n\nstruct D\n  expect Show\nend\n' >"$WORK/expect_in_type.ri"
refuses expect_in_type 6 'a type takes a module with `include Show`'

# Rule 8: an abstract class's `expect def`, answered by each subclass.
cat >"$WORK/abstract_class.ri" <<'EOF'
abstract class Animal
  expect def sound -> Int32
end

class Cow < Animal
end

Cow.new
EOF
refuses abstract_class 5 '`expect def Animal#sound()` must be implemented by Cow'

# The contract rule: `has` and `impl` take a module that expects
# something and has no field and no `include`.
cat >"$WORK/bound_empty.ri" <<'EOF'
module Greet
  def hi -> Int32
    1
  end
end

struct P
  include Greet
end

def g(x: T) -> Int32 forall T has Greet
  x.hi
end

puts g(P.new)
EOF
refuses bound_empty 11 'Greet expects nothing, so it can'"'"'t be a bound: give it an `expect def` (SPEC 7.8)'

cat >"$WORK/bound_fields.ri" <<'EOF'
module Greet
  @n = 0
  expect def hi -> Int32
end

struct P
  include Greet
  def hi -> Int32
    1
  end
end

def g(x: T) -> Int32 forall T has Greet
  x.hi
end

puts g(P.new)
EOF
refuses bound_fields 13 'Greet has instance fields or an `include`, so it is a mixin and can'"'"'t be a bound'

cat >"$WORK/impl_empty.ri" <<'EOF'
module Greet
  def hi -> Int32
    1
  end
end

extend Int32 with Greet
EOF
refuses impl_empty 7 'Greet expects nothing, so it is no contract; write `include Greet` in the type'"'"'s body (SPEC 7.8)'

cat >"$WORK/impl_include.ri" <<'EOF'
module Plain
  def hi -> Int32
    1
  end
end

module Greet
  include Plain
end

extend Int32 with Greet
EOF
refuses impl_include 11 'Greet has fields or an `include`; only `include Greet` in a type'"'"'s own body takes it (SPEC 7.8)'

# A mixin cannot make its includers satisfy a module dependency yet.
cat >"$WORK/mixin_expect.ri" <<'EOF'
module Show
  expect def show -> String
end

module Store
  @n = 0
  expect Show
end
EOF
refuses mixin_expect 7 'a module with fields or an `include` can'"'"'t `expect Show` yet; its includers write `include Show` themselves (SPEC 7.8)'

cat >"$WORK/impl_module.ri" <<'EOF'
module Show
  expect def show -> String
end

module Plain
  def hi -> Int32
    1
  end
end

extend Plain with Show
  def show -> String
    "p"
  end
end
EOF
refuses impl_module 11 'Plain is a module, not a type'

cat >"$WORK/where_top.ri" <<'EOF'
module Show
  expect def show -> String
end

def g(x: T) -> String where T has Show
  x.show
end
EOF
refuses where_top 5 'same bounds: `forall T has Show` (SPEC 7.7)'

! grep -qiw trait "$WORK/refusals.log" ||
  fail "a refusal says trait: $(grep -iw trait "$WORK/refusals.log")"

# `ris check types --fix` rewrites the old forms.
cat >"$WORK/old.ri" <<'EOF'
trait Show
  abstract def show -> String
end

trait Loud has Show
  abstract def volume -> Int32
end

# A duck.
struct Duck
  def initialize(@n: Int32)
  end
end

# Shows a duck.
impl Show for Duck
  # by number
  def show -> String
    "duck #{@n}"
  end
end

impl Loud for Duck
  def volume -> Int32
    @n * 2
  end
end

puts Duck.new(2).show, Duck.new(2).volume
EOF
"$RIS" check types --fix --rewrite-only "$WORK/old.ri" >/dev/null 2>&1 ||
  fail "fix failed"
cat >"$WORK/want.ri" <<'EOF'
module Show
  expect def show -> String
end

module Loud
  expect Show
  expect def volume -> Int32
end

# A duck.
struct Duck
  def initialize(@n: Int32)
  end

  # Shows a duck.
  include Show

  # by number
  def show -> String
    "duck #{@n}"
  end

  include Loud

  def volume -> Int32
    @n * 2
  end
end

puts Duck.new(2).show, Duck.new(2).volume
EOF
cmp -s "$WORK/old.ri" "$WORK/want.ri" ||
  fail "fix wrote: $(diff "$WORK/want.ri" "$WORK/old.ri")"
"$RIS" build -o "$WORK/old" "$WORK/old.ri" >"$WORK/build.log" 2>&1 ||
  fail "fixed file does not build: $(cat "$WORK/build.log")"
[ "$("$WORK/old")" = $'duck 2\n4' ] || fail "fixed file printed: $("$WORK/old")"

echo "unified_module: ok"
