#!/usr/bin/env bash
# spec: 7.9@b964d990
# `extend X with M` (SPEC 7.8, doc/drafts/extend-with), through the real
# verbs: `ris build` takes the one-line and the body form, several modules
# on one line and a generic target; it refuses each rule's breach naming
# the safe form; `ris check types --fix` rewrites `impl M for X`; the
# formatter keeps the form; a `.rimod` carries it and `mod context`
# prints it.
set -euo pipefail

REPO="$(cd "$(dirname "$0")/../.." && pwd)"
RIS="${RIS:-$REPO/bin/ris}"
case $RIS in /*) ;; *) RIS="$REPO/${RIS#./}" ;; esac
mkdir -p "$REPO/test/cli/.work"
WORK="$(mktemp -d "$REPO/test/cli/.work/XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
fail() { echo "FAILED extend_with: $*" >&2; exit 1; }
PSEP=":"

# Rules 1, 2, 7, 11: answers only, one line, every T, `expect B` first.
cat >"$WORK/ok.ri" <<'EOF'
module Show
  expect def show -> String
end

module Rank
  expect Show
  expect def rank -> Int32

  def above?(other: Int32) -> Bool
    rank > other
  end
end

module Hop
  expect def size -> Int32
end

module Born
  expect def self.born -> String
end

extend Int32 with Show, Rank
  def show -> String
    "i#{self}"
  end

  def rank -> Int32
    self
  end
end

extend String with Hop

extend Float64 with Born
  def self.born -> String
    "float"
  end
end

extend Array(T) with Show
  def show -> String
    "arr#{size}"
  end
end

extend Tuple(*T) with Show
  def show -> String
    "tuple of #{size}"
  end
end

puts 5.show
puts 5.above?(3)
puts "abcdef".size
puts Float64.born
puts [1, 2].show
puts({1, "a"}.show)
EOF
log=$("$RIS" build -o "$WORK/ok" "$WORK/ok.ri" 2>&1) || fail "ok: $log"
out=$("$WORK/ok")
[ "$out" = $'i5\ntrue\n6\nfloat\narr2\ntuple of 2' ] || fail "ok ran: $out"

cp "$WORK/ok.ri" "$WORK/formatted.ri"
"$RIS" check format --fix "$WORK/formatted.ri" >/dev/null 2>&1 ||
  fail "format refuses extend"
cmp -s "$WORK/ok.ri" "$WORK/formatted.ri" ||
  fail "format changed extend: $(diff "$WORK/ok.ri" "$WORK/formatted.ri")"

refuses() {
  local name=$1 line=$2 message=$3 log
  if log=$(cd "$WORK" && "$RIS" build -o "$WORK/$name" "$WORK/$name.ri" 2>&1); then
    fail "$name builds"
  fi
  grep -qF "$name.ri:$line:" <<<"$log" || fail "$name: not at line $line: $log"
  grep -qF -- "$message" <<<"$log" || fail "$name: no '$message': $log"
}

SHOW='module Show\n  expect def show -> String\nend\n\n'

printf "$SHOW"'extend Int32 with Show\n  def show -> String\n    "s"\n  end\n\n  def foo -> Int32\n    1\n  end\nend\n' >"$WORK/helper.ri"
refuses helper 10 '`extend Int32 with Show` may only answer Show, and `def foo` answers nothing; write `def foo(x: Int32)` in this module, taking Int32 as an argument'

printf "$SHOW"'extend Int32 with Show\n  LIMIT = 3\n\n  def show -> String\n    "s"\n  end\nend\n' >"$WORK/constant.ri"
refuses constant 6 'may only answer Show, and a constant answers nothing'

printf "$SHOW"'struct Box(T)\n  def initialize(@v: T)\n  end\nend\n\nextend Box(T) with Show where T has Show\n  def show -> String\n    "b"\n  end\nend\n' >"$WORK/bound.ri"
refuses bound 10 'Bounds on an extend'"'"'s parameters (`where T has Show`) are not built yet; write one extend per concrete type'

printf "$SHOW"'extend Array(T) with Show forall T\n  def show -> String\n    "a"\n  end\nend\n' >"$WORK/forall.ri"
refuses forall 5 'A target'"'"'s parameters are bound by it; write `extend Array(T) with Show`'

printf "$SHOW"'extend Int32 with Show\nend\n' >"$WORK/empty.ri"
refuses empty 5 'There is nothing to answer; write `extend Int32 with Show` on one line'

printf "$SHOW"'struct Point\nend\n\nextend Point with Show\n  def show -> String\n    "p"\n  end\nend\n' >"$WORK/own.ri"
refuses own 8 'Point is this module'"'"'s type; write `include Show` in Point'"'"'s body'

printf "$SHOW"'extend Array(Int32) with Show\n  def show -> String\n    "a"\n  end\nend\n' >"$WORK/special.ri"
refuses special 5 '`extend Array(Int32) with Show` specialises Array; write `extend Array(T) with Show` for every T'

printf "$SHOW"'struct T\nend\n\nextend Array(T) with Show\n  def show -> String\n    "a"\n  end\nend\n' >"$WORK/shadow.ri"
refuses shadow 8 'T names a type here, so `Array(T)` specialises; rename the parameter, e.g. `extend Array(U) with Show`'

printf "$SHOW"'module Shape\n  expect def area -> Int32\nend\n\nextend Shape with Show\n  def show -> String\n    "s"\n  end\nend\n' >"$WORK/blanket.ri"
refuses blanket 9 'Shape is a module, not a type, so this is a blanket impl (II.7); write one extend per type'

printf 'module Storage\n  @count = 0\nend\n\nextend Int32 with Storage\n' >"$WORK/mixin.ri"
refuses mixin 5 'Storage has fields or an `include`; only `include Storage` in a type'"'"'s own body takes it'

printf 'module Tagging\n  def tag -> String\n    "t"\n  end\nend\n\nextend Int32 with Tagging\n' >"$WORK/nothing.ri"
refuses nothing 7 'Tagging expects nothing, so it is no contract; write `include Tagging` in the type'"'"'s body'

printf "$SHOW"'extend Int32 with Show\n  def show -> String\n    "a"\n  end\nend\n\nextend Int32 with Show\n' >"$WORK/twice.ri"
refuses twice 11 'Int32 already takes Show at'
grep -qF 'twice.ri:5; drop this one' <<<"$("$RIS" build -o "$WORK/t" "$WORK/twice.ri" 2>&1)" ||
  fail "twice names no first site"

printf "$SHOW"'module Rank\n  expect Show\n  expect def rank -> Int32\nend\n\nextend Int32 with Rank\n  def rank -> Int32\n    1\n  end\nend\n' >"$WORK/order.ri"
refuses order 10 'Rank expects Show, which Int32 does not take here; write `extend Int32 with Show, Rank`'

printf "$SHOW"'module Rank\n  expect Show\n  expect def rank -> Int32\nend\n\nextend Int32 with Rank\n  def show -> String\n    "s"\n  end\n\n  def rank -> Int32\n    1\n  end\nend\n' >"$WORK/unlisted.ri"
refuses unlisted 11 '`show` answers Show, which this line does not list; write `extend Int32 with Show, Rank`'

printf 'module Sized\n  expect def abs -> Int32\nend\n\nextend Int32 with Sized\n  def abs -> Int32\n    1\n  end\nend\n' >"$WORK/met.ri"
refuses met 6 'Int32 already answers `abs`'
grep -qF 'drop it here' <<<"$("$RIS" build -o "$WORK/t" "$WORK/met.ri" 2>&1)" ||
  fail "met names no drop"

printf "$SHOW"'extend Int32 with Show\n' >"$WORK/missing.ri"
refuses missing 5 'Int32 takes Show by `extend` but has no `show`: Show expects `def show -> String`'

printf "$SHOW"'struct D\n  extend Show\nend\n' >"$WORK/ruby.ri"
refuses ruby 6 'Ruby'"'"'s `extend Show` is not ris; write `include Show` in the type'"'"'s body or `extend X with Show`'

# Rules 1 (default clash), 3 (place, split) and 14 need modules.
mkdir -p "$WORK/mods/geo" "$WORK/mods/fmt" "$WORK/mods/ord"
cat >"$WORK/mods/geo/box.ri" <<'EOF'
module geo/box

pub struct Box
  getter side: Int32

  def initialize(@side: Int32)
  end

  def label -> String
    "box"
  end
end
EOF
cat >"$WORK/mods/geo/shape.ri" <<'EOF'
module geo/shape

import geo/box::{Box}

pub module Shape
  expect def area -> Int32
end

extend Box with Shape
  def area -> Int32
    side * side
  end
end
EOF
cat >"$WORK/mods/fmt/show.ri" <<'EOF'
module fmt/show

pub module Show
  expect def show -> String
end
EOF
cat >"$WORK/mods/fmt/named.ri" <<'EOF'
module fmt/named

import geo/box::{Box}

pub module Named
  expect def name -> String

  def label -> String
    "named"
  end
end

extend Box with Named
  def name -> String
    "n"
  end
end
EOF
cat >"$WORK/mods/fmt/place.ri" <<'EOF'
module fmt/place

import fmt/show::{Show}

extend Int32 with Show
  def show -> String
    "i"
  end
end
EOF
cat >"$WORK/mods/fmt/split.ri" <<'EOF'
module fmt/split

import fmt/show::{Show}

pub module Hashy
  expect def hashy -> Int32
end

extend Int32 with Show, Hashy
  def show -> String
    "i"
  end

  def hashy -> Int32
    1
  end
end
EOF
cat >"$WORK/mods/ord/a.ri" <<'EOF'
module ord/a

pub module A
  expect def m -> Int32
end

extend Int32 with A
  def m -> Int32
    1
  end
end
EOF
cat >"$WORK/mods/ord/b.ri" <<'EOF'
module ord/b

pub module B
  expect def m -> Int32
end

extend Int32 with B
  def m -> Int32
    2
  end
end
EOF
export RIS_PATH="$REPO/src${PSEP}$WORK/mods"
modrefuses() {
  local name=$1 file=$2 line=$3 message=$4 log
  printf '%s\n' "$5" >"$WORK/mods/$name.ri"
  if log=$(cd "$WORK/mods" && "$RIS" build -o "$WORK/$name" "$name.ri" 2>&1); then
    fail "$name builds"
  fi
  grep -qF "$file:$line:" <<<"$log" || fail "$name: not at $file:$line: $log"
  grep -qF -- "$message" <<<"$log" || fail "$name: no '$message': $log"
}
modrefuses clash named.ri 13 'Named'"'"'s default `label` and Box'"'"'s own `label` clash; answer it in Box'"'"'s owner or drop Named here' \
  'import fmt/named::{Named}'
modrefuses place place.ri 5 '`extend Int32 with Show` cannot stand here; write it in Show'"'"'s module' \
  'import fmt/place'
modrefuses split split.ri 9 'Show and Hashy live in different modules; write one `extend` line in each' \
  'import fmt/split'
modrefuses pair b.ri 8 "rename one contract's method, or take one on a type wrapping Int32" \
  'import ord/a
import ord/b
puts 1.m'

# A `.rimod` carries the extend; `mod context` prints it.
cat >"$WORK/mods/main.ri" <<'EOF'
import geo/box::{Box}
import geo/shape::{Shape}

puts Box.new(3).area
EOF
(cd "$WORK/mods" && "$RIS" build --emit-rimod rimods -o "$WORK/m1" main.ri >"$WORK/emit.log" 2>&1) ||
  fail "emit: $(cat "$WORK/emit.log")"
[ "$("$WORK/m1")" = 9 ] || fail "m1 ran: $("$WORK/m1")"
mv "$WORK/mods/geo/shape.ri" "$WORK/shape.ri.away"
(cd "$WORK/mods" && "$RIS" build --use-rimod rimods -o "$WORK/m2" main.ri >"$WORK/use.log" 2>&1) ||
  fail "use rimod: $(cat "$WORK/use.log")"
[ "$("$WORK/m2")" = 9 ] || fail "m2 ran: $("$WORK/m2")"
mv "$WORK/shape.ri.away" "$WORK/mods/geo/shape.ri"
(cd "$WORK/mods" && "$RIS" mod context main.ri >"$WORK/surface.txt" 2>&1) || true
grep -q '^extend Geo::Box::Box with Shape$' "$WORK/surface.txt" ||
  fail "surface: $(grep -n 'extend\|impl' "$WORK/surface.txt" | head -3)"

# `impl M for X` is refused naming `extend X with M`, and `ris check
# types --fix` rewrites it.
cat >"$WORK/old.ri" <<'EOF'
module Show
  expect def show -> String
end

module Hop
  expect def size -> Int32
end

impl Show for Int32
  def show -> String
    "i"
  end
end

impl Hop for String
end

impl Show for Array(T) forall T
  def show -> String
    "a"
  end
end

puts 1.show
EOF
log=$("$RIS" build -o "$WORK/old" "$WORK/old.ri" 2>&1) &&
  fail "impl built: $log"
grep -qF '`impl` is gone; write `extend Int32 with Show`' <<<"$log" ||
  fail "impl not refused by name: $log"
"$RIS" check types --fix --rewrite-only "$WORK/old.ri" >/dev/null 2>&1 ||
  fail "fix failed"
cat >"$WORK/want.ri" <<'EOF'
module Show
  expect def show -> String
end

module Hop
  expect def size -> Int32
end

extend Int32 with Show
  def show -> String
    "i"
  end
end

extend String with Hop

extend Array(T) with Show
  def show -> String
    "a"
  end
end

puts 1.show
EOF
cmp -s "$WORK/want.ri" "$WORK/old.ri" ||
  fail "fix wrote: $(diff "$WORK/want.ri" "$WORK/old.ri")"
log=$("$RIS" build -o "$WORK/old" "$WORK/old.ri" 2>&1) || fail "fixed: $log"
grep -qF '`impl` is gone' <<<"$log" && fail "fixed still warns: $log"

# An own type's `impl` is refused naming `include M`.
cat >"$WORK/own.ri" <<'EOF'
module Show
  expect def show -> String
end

struct Dot
  def show -> String
    "."
  end
end

impl Show for Dot
end

puts Dot.new.show
EOF
log=$("$RIS" build -o "$WORK/own" "$WORK/own.ri" 2>&1) &&
  fail "own impl built: $log"
grep -qF 'write `include Show` in Dot' <<<"$log" ||
  fail "own impl not refused by include: $log"

# A derive's `include M` stands as if written in the body.
cat >"$WORK/derive.ri" <<'EOF'
import std/json::{JSON, ToJSON, serializable}

@[OnTape]
struct Pt
  getter x: Int32

  def initialize(@x: Int32)
  end

  derive serializable
end

def show(value: ToJSON) -> String
  JSON.to_json(value)
end

puts show(Pt.new(1))
EOF
log=$("$RIS" build -o "$WORK/derive" "$WORK/derive.ri" 2>&1) ||
  fail "derive include: $log"
[ "$("$WORK/derive")" = '{"x":1}' ] || fail "derive ran: $("$WORK/derive")"

# No `impl X for` is left in src/ or samples/, comments included.
left=$(grep -rnE '(^|[^a-z_])impl [A-Z:][A-Za-z0-9_:()*, ]* for ' \
  "$REPO/src/std" "$REPO/src/ris" "$REPO/samples" --include='*.ri' |
  grep -v '`impl` is gone' || true)
[ -z "$left" ] || fail "impl left: $(head -3 <<<"$left")"

echo "PASS     extend X with M: each rule, impl refused, fix, derive, .rimod"
