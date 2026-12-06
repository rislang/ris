#!/usr/bin/env bash
# Owner checks use resolved identities and keep the rollout warning-only.
set -euo pipefail
REPO="$(cd "$(dirname "$0")/../.." && pwd)"
RIS="${RIS:-$REPO/bin/ris}"
case $RIS in /*) ;; *) RIS="$REPO/${RIS#./}" ;; esac
mkdir -p "$REPO/test/cli/.work"
WORK=$(mktemp -d "$REPO/test/cli/.work/reopen.XXXXXX")
trap 'rm -rf "$WORK"' EXIT
fail() {
  echo "FAILED reopen owner: $*" >&2
  tail -20 "$WORK/log" >&2
  exit 1
}
cat > "$WORK/owner.ri" <<'RI'
module owner
pub struct Value
end
pub class Box
end
pub module Space
  expect def number -> Int32
end
RI
cat > "$WORK/main.ri" <<'RI'
module main
import owner
struct Owner::Value
end
class Owner::Box
end
module Owner::Space
end
RI
"$RIS" build --no-codegen "$WORK/main.ri" -o "$WORK/main" > "$WORK/log" 2>&1 ||
  fail "warning must allow build: $(tail -10 "$WORK/log")"
for name in Value Box Space; do
  grep -F "Cannot reopen Owner::$name here; it belongs to owner" \
    "$WORK/log" >/dev/null || fail "missing $name warning"
done
grep -F 'taking Owner::Value as an argument' "$WORK/log" >/dev/null ||
  fail 'warning must name safe form'
# awk, not `sed i\`: BSD sed refuses its one-line form.
awk '/^struct Owner/ { print "@[Reopen(\"reviewed value extension\")]" }
  /^class Owner/ { print "@[Reopen(\"reviewed box extension\")]" }
  /^module Owner/ { print "@[Reopen(\"reviewed namespace extension\")]" }
  { print }' "$WORK/main.ri" > "$WORK/marked.ri"
# Keep the module path and source filename in agreement.
cp "$WORK/marked.ri" "$WORK/main.ri"
"$RIS" build --no-codegen "$WORK/main.ri" -o "$WORK/main" > "$WORK/log" 2>&1 ||
  fail "marked build: $(tail -10 "$WORK/log")"
if grep -F 'Cannot reopen Owner::' "$WORK/log"; then
  fail 'mark did not silence warning'
fi
"$RIS" unsafe "$WORK/main.ri" > "$WORK/unsafe"
grep -F '@[Reopen] reviewed value extension' "$WORK/unsafe" >/dev/null ||
  fail 'unsafe must list reason'
for mark in '@[Reopen]' '@[Reopen("")]' '@[Reopen(1)]' '@[Reopen("a", "b")]' \
  '@[Reopen(reason: "a")]' '@[Reopen("   ")]'; do
  sed "s/@\[Reopen(\"reviewed value extension\")\]/$mark/" \
    "$WORK/marked.ri" > "$WORK/main.ri"
  if "$RIS" build --no-codegen "$WORK/main.ri" -o "$WORK/main" > "$WORK/log" 2>&1; then
    fail "accepted invalid mark $mark"
  fi
  grep -F '@[Reopen] requires one nonblank reason string' \
    "$WORK/log" >/dev/null || fail "missing reason diagnostic for $mark"
done
cat > "$WORK/main.ri" <<'RI'
module main
struct ::Int32
end
class ::Object
end
module ::IyiFloatText
end
RI
"$RIS" build --no-codegen "$WORK/main.ri" -o "$WORK/main" > "$WORK/log" 2>&1 ||
  fail "prelude reopening: $(tail -10 "$WORK/log")"
for name in Int32 Object IyiFloatText; do
  grep -F "Cannot reopen $name here; it belongs to prelude" \
    "$WORK/log" >/dev/null || fail "missing prelude warning for $name"
done
# Importing migrated std declarations must not warn.
cat > "$WORK/main.ri" <<'RI'
module main
import std/big
puts 1
RI
"$RIS" build --no-codegen "$WORK/main.ri" -o "$WORK/main" > "$WORK/log" 2>&1 ||
  fail "std import build: $(tail -10 "$WORK/log")"
if grep -F 'Cannot reopen' "$WORK/log"; then
  fail 'std import emitted a reopening warning'
fi

# Same-owner fragments stay quiet, and new local marks are valid.
cat > "$WORK/main.ri" <<'RI'
module main
@[Reopen("local declaration")]
struct Local
end
struct Local
  VALUE = 1
end
RI
"$RIS" build --no-codegen "$WORK/main.ri" -o "$WORK/main" > "$WORK/log" 2>&1 ||
  fail "owner build: $(tail -10 "$WORK/log")"
if grep -F 'Cannot reopen' "$WORK/log"; then fail 'owner warning'; fi
cat > "$WORK/main.ri" <<'RI'
module main
@[Reopen("wrong placement")]
def number -> Int32
  1
end
RI
if "$RIS" build --no-codegen "$WORK/main.ri" -o "$WORK/main" > "$WORK/log" 2>&1; then
  fail 'accepted mark on def'
fi
grep -F '@[Reopen] marks a class, struct or module' "$WORK/log" >/dev/null ||
  fail 'missing placement diagnostic'

# An alias warns using its resolved target, also inside macro output.
cat > "$WORK/main.ri" <<'RI'
module main
alias Root = ::Object
macro extend_root
  class ::Object
    ALIAS_PROBE = 1
  end
end
extend_root
class Root
end
RI
"$RIS" build --no-codegen "$WORK/main.ri" -o "$WORK/main" > "$WORK/log" 2>&1 ||
  fail "alias/macro build: $(tail -10 "$WORK/log")"
[ "$(grep -c 'Cannot reopen Object here' "$WORK/log")" -eq 2 ] ||
  fail 'alias and macro must each warn'

# Suppression is declaration-local; nesting must not inherit the mark.
cat > "$WORK/main.ri" <<'RI'
module main
@[Reopen("outer only")]
class ::Object
  struct ::Int32
  end
end
RI
"$RIS" build --no-codegen "$WORK/main.ri" -o "$WORK/main" > "$WORK/log" 2>&1 ||
  fail "nested build: $(tail -10 "$WORK/log")"
grep -F 'Cannot reopen Int32 here' "$WORK/log" >/dev/null ||
  fail 'outer mark suppressed nested declaration'
if grep -F 'Cannot reopen Object here' "$WORK/log"; then
  fail 'outer mark did not silence its declaration'
fi

# Preserve identity with the provider source unavailable.
cat > "$WORK/main.ri" <<'RI'
module main
import owner
struct Owner::Value
  @number = 1
end
RI
"$RIS" build --no-codegen --emit-rimod "$WORK/mods" "$WORK/main.ri" \
  -o "$WORK/main" > "$WORK/log" 2>&1 ||
  fail "artifact emit: $(tail -10 "$WORK/log")"
mv "$WORK/owner.ri" "$WORK/owner.source"
RIS_PATH="$WORK/mods:$REPO/src" "$RIS" build --no-codegen "$WORK/main.ri" \
  -o "$WORK/main" > "$WORK/log" 2>&1 ||
  fail "artifact build: $(tail -15 "$WORK/log")"
grep -F 'Cannot reopen Owner::Value here; it belongs to owner' \
  "$WORK/log" >/dev/null || fail 'missing source-free warning'
# Colorize's nested Object is its wrapper, not the prelude identity.
cat > "$WORK/main.ri" <<'RI'
module main
import std/colorize
import std/colorize::{Colorize}
puts Colorize::Object(Int32).new(1).to_s
RI
"$RIS" build --no-codegen "$WORK/main.ri" -o "$WORK/main" > "$WORK/log" 2>&1 ||
  fail "Colorize wrapper: $(tail -10 "$WORK/log")"
if grep -F 'Cannot reopen Object here' "$WORK/log"; then
  fail 'marked Colorize root Object warned'
fi
if grep -F 'Cannot reopen Std::Colorize::Colorize::Object' "$WORK/log"; then
  fail 'local Colorize wrapper warned'
fi
for library in json colorize; do
  "$RIS" unsafe "$REPO/src/std/$library.ri" > "$WORK/unsafe"
  case $library in
    json) reason='JSON dispatches union values through the held member' ;;
    colorize) reason='Colorize keeps the optional receiver styling API' ;;
  esac
  grep -F "@[Reopen] $reason" "$WORK/unsafe" >/dev/null ||
    fail "missing $library exception"
done
# Stage 2: constructors, library functions and the owner-side shuffle.
cat > "$WORK/main.ri" <<'RI'
module main
import std/big::{BigInt, BigDecimal, BigRational}
import std/complex::{Complex}
import std/format::{sprintf}
import std/number_format::{NumberText}
import std/random::{Random}
import std/regex::{Regex}
import std/unicode::{Unicode}
import std/static_array

raise "integer constructor" unless BigInt.new(42_i64).to_i32 == 42
raise "text constructor" unless BigInt.new("42").to_i32 == 42
raise "decimal constructor" unless BigDecimal.new("1.5").to_s == "1.5"
raise "rational constructor" unless BigRational.new("1/2").to_s == "1/2"
raise "big reverse op" unless Std::Big.subtract(10, BigInt.new(3)) == 7
raise "complex function" unless Std::Complex.i(2) == Complex.new(0, 2)
raise "reverse divide" unless Std::Complex.divide(3, Complex.new(1, 2)) ==
  Complex.new(0.6000000000000001, -1.2000000000000002)
raise "format function" unless sprintf("%s:%02d", {"x", 3}) == "x:03"
raise "number text" unless NumberText.format(1234) == "1,234"
raise "humanize" unless NumberText.humanize(1234) == "1.23k"
raise "bytes" unless NumberText.humanize_bytes(1536) == "1.5KiB"
values = [1, 2, 3, 4, 5]
raise "array shuffle" unless Random.shuffle(values, Random.new(3)) ==
  [2, 3, 4, 1, 5]
raise "source preserved" unless values == [1, 2, 3, 4, 5]
raise "sample" unless Random.sample(values, Random.new(3)) == 5
# An owner method must work without importing Random in its owning module.
struct Draw
  def rand(bound: Int32) -> Int32
    0
  end
end
fixed = StaticArray(Int32, 3).new { |i| i + 1 }
fixed.shuffle_in_place(Draw.new)
raise "owner shuffle" unless fixed.to_a == [2, 3, 1]
pattern = Regex.compile("(b)")
raise "pattern method" unless pattern.byte_index("abc") == 1
raise "replacement" unless Std::Regex.sub("abc", pattern, "<\\1>") ==
  "a<b>c"
raise "regex function" unless Std::Regex.gsub("bcb", pattern, "x") == "xcx"
raise "unicode function" unless Unicode.grapheme_size("e\u0301x") == 2
puts "migrated library APIs"
RI
"$RIS" build "$WORK/main.ri" -o "$WORK/main" > "$WORK/log" 2>&1 ||
  fail "migrated API build"
if grep -F 'Cannot reopen' "$WORK/log"; then
  fail 'migrated imports warned'
fi
"$WORK/main" > "$WORK/log" 2>&1 || fail 'migrated API behaviour'
grep -Fx 'migrated library APIs' "$WORK/log" >/dev/null ||
  fail 'migrated API output'

# Imports no longer add the migrated members to foreign receivers.
sed '/^raise /,$d' "$WORK/main.ri" > "$WORK/imports"
for expression in '1.to_big' '1.cis' 'String.format("%d", 1)' \
  '1.humanize' '[1, 2].shuffle' '"x".match(Regex.compile("x"))' \
  '"x".graphemes'; do
  cat "$WORK/imports" > "$WORK/main.ri"
  printf '%s\n' "$expression" >> "$WORK/main.ri"
  if "$RIS" build --no-codegen "$WORK/main.ri" -o "$WORK/main" > "$WORK/log" 2>&1; then
    fail "import still adds a foreign member: $expression"
  fi
  grep -F 'undefined method' "$WORK/log" >/dev/null ||
    fail "unrelated refusal for $expression"
done

# Std library sources get the user warning too. A synthetic std tree has
# the prelude beside it, just as the real one does; no repository mutation.
mkdir -p "$WORK/lib/std"
cp -R "$REPO/src/ris" "$WORK/lib/ris"
for library in big complex format number_format random regex unicode; do
  cp "$REPO/src/std/$library.ri" "$WORK/lib/std/$library.ri"
  python3 - "$WORK/lib/std/$library.ri" <<'PYTHON'
from pathlib import Path
import sys
path = Path(sys.argv[1])
source = path.read_text()
where = source.find("\nspec ")
if where < 0:
    where = len(source)
source = source[:where] + "\nclass ::Object\nend\n" + source[where:]
path.write_text(source)
PYTHON
  cat > "$WORK/main.ri" <<RI
module main
import std/$library
puts 1
RI
  RIS_PATH="$WORK/lib:$REPO/src" "$RIS" build --no-codegen "$WORK/main.ri" \
    -o "$WORK/main" > "$WORK/log" 2>&1 || fail "$library warning build"
  grep -F 'Cannot reopen Object here; it belongs to prelude' \
    "$WORK/log" >/dev/null || fail "$library kept std's quiet exemption"
  rm "$WORK/lib/std/$library.ri"
done

echo 'checks   reopen owner warnings, marks and library migration'
