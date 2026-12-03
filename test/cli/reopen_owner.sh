#!/usr/bin/env bash
# Owner checks use resolved identities and keep stage 1 warning-only.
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
"$RIS" build "$WORK/main.ri" -o "$WORK/main" > "$WORK/log" 2>&1 ||
  fail "warning must allow build: $(tail -10 "$WORK/log")"
for name in Value Box Space; do
  grep -F "Cannot reopen Owner::$name here; it belongs to owner" \
    "$WORK/log" >/dev/null || fail "missing $name warning"
done
grep -F 'taking Owner::Value as an argument' "$WORK/log" >/dev/null ||
  fail 'warning must name safe form'
sed '/^struct Owner/i\@[Reopen("reviewed value extension")]' \
  "$WORK/main.ri" | sed '/^class Owner/i\@[Reopen("reviewed box extension")]' |
  sed '/^module Owner/i\@[Reopen("reviewed namespace extension")]' \
  > "$WORK/marked.ri"
# Keep the module path and source filename in agreement.
cp "$WORK/marked.ri" "$WORK/main.ri"
"$RIS" build "$WORK/main.ri" -o "$WORK/main" > "$WORK/log" 2>&1 ||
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
  if "$RIS" build "$WORK/main.ri" -o "$WORK/main" > "$WORK/log" 2>&1; then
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
"$RIS" build "$WORK/main.ri" -o "$WORK/main" > "$WORK/log" 2>&1 ||
  fail "prelude reopening: $(tail -10 "$WORK/log")"
for name in Int32 Object IyiFloatText; do
  grep -F "Cannot reopen $name here; it belongs to prelude" \
    "$WORK/log" >/dev/null || fail "missing prelude warning for $name"
done
# Importing unmigrated std declarations must not warn in stage 1.
cat > "$WORK/main.ri" <<'RI'
module main
import std/big
puts 1
RI
"$RIS" build "$WORK/main.ri" -o "$WORK/main" > "$WORK/log" 2>&1 ||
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
"$RIS" build "$WORK/main.ri" -o "$WORK/main" > "$WORK/log" 2>&1 ||
  fail "owner build: $(tail -10 "$WORK/log")"
if grep -F 'Cannot reopen' "$WORK/log"; then fail 'owner warning'; fi
cat > "$WORK/main.ri" <<'RI'
module main
@[Reopen("wrong placement")]
def number -> Int32
  1
end
RI
if "$RIS" build "$WORK/main.ri" -o "$WORK/main" > "$WORK/log" 2>&1; then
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
"$RIS" build "$WORK/main.ri" -o "$WORK/main" > "$WORK/log" 2>&1 ||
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
"$RIS" build "$WORK/main.ri" -o "$WORK/main" > "$WORK/log" 2>&1 ||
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
"$RIS" build --emit-rimod "$WORK/mods" "$WORK/main.ri" \
  -o "$WORK/main" > "$WORK/log" 2>&1 ||
  fail "artifact emit: $(tail -10 "$WORK/log")"
mv "$WORK/owner.ri" "$WORK/owner.source"
RIS_PATH="$WORK/mods:$REPO/src" "$RIS" build "$WORK/main.ri" \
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
"$RIS" build "$WORK/main.ri" -o "$WORK/main" > "$WORK/log" 2>&1 ||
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
echo 'checks   reopen owner warnings and marks'
