#!/usr/bin/env bash
# Text processing standard library exercise driver.
# Runs the text exercise in plain and release mode, checks every section
# reported, and proves the checks can fail by patching copies of std/text.ri.
#
#     bash test/cli/std_text_exercise.sh
#
# A check that cannot fail is not a check. This script proves failure across
# character inspection, case conversion, base conversion, chomp line-ending
# removal, string splitting, substitution, UTF-8 reverse preservation, and
# multi-byte character encoding.
#
# Exits non-zero if any check fails.

set -u

REPO="$(cd "$(dirname "$0")/../.." && pwd)"
# The gate runs the compiler the caller names; bin/ris is a POSIX shell
# wrapper a Windows build cannot run.
RIS="${RIS:-$REPO/bin/ris}"
mkdir -p "$REPO/test/cli/.work"
WORK="$(mktemp -d "$REPO/test/cli/.work/XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

# A native compiler cannot resolve this shell's own path mapping: a search
# path built from the shell's `pwd` finds no prelude at all, and a scratch
# directory named `/tmp/tmp.X` is silently ignored on that path, so the
# patched copy is never read and the proof that a check can fail quietly
# stops proving it.
case "$(uname -s)" in
  MINGW* | MSYS* | CYGWIN* | Windows_NT)
    REPO="$(cygpath -m "$REPO")"
    WORK="$(cygpath -m "$WORK")"
    ;;
esac

# The search path is a list, and the byte between its entries is the
# platform's: `;` where a drive letter already owns the colon.
case "$(uname -s)" in
  MINGW* | MSYS* | CYGWIN* | Windows_NT) PSEP=';' ;;
  *) PSEP=':' ;;
esac

status=0
. "$REPO/test/cli/lib/par.sh"
# Keep compiler directory locks private to each parallel step.
cache_step() {
  local base="${RIS_CACHE_DIR:-${XDG_CACHE_HOME:-$HOME/.cache}/ris}"
  export RIS_CACHE_DIR="$WORK/compiler-cache"
  mkdir -p "$RIS_CACHE_DIR"
  local program="${0##*/}" entry
  program="${program%.sh}.ri"
  for entry in "$base"/*; do
    [ -e "$entry" ] || continue
    if [ -f "$entry" ] || [[ "$entry" == *"$program" ]]; then
      cp -R "$entry" "$RIS_CACHE_DIR/" || { status=1; return; }
    fi
  done
  "$@"
}

run_case() {
  local label="$1" name="$2"
  shift 2
  if ! "$RIS" build "$@" -o "$WORK/$name" "$REPO/test/cli/std_text_exercise.ri" \
       >"$WORK/$name.build.log" 2>&1; then
    echo "$label: build failed"
    sed -n '1,12p' "$WORK/$name.build.log"
    status=1
    return 1
  fi
  "$WORK/$name" >"$WORK/$name.out" 2>&1
  local exit_code=$?
  sed 's/^/  /' "$WORK/$name.out"
  if [ "$exit_code" -ne 0 ]; then
    echo "$label: exited $exit_code"
    status=1
    return 1
  fi
  return 0
}

echo "== the text exercise, plain build"
run_case "plain" text-plain
if ! grep -q "all std/text checks passed" "$WORK/text-plain.out" 2>/dev/null; then
  echo "  MISSING: plain build did not reach the end"
  status=1
fi

echo
echo "== every text section reported"
for phrase in "char inspection:" "case conversion:" "base conversion:" "strip and chomp:" "split and partition:" "search and index:" "substitution:" "transformations:" "utf8 awareness:"; do
  grep -q "$phrase" "$WORK/text-plain.out" 2>/dev/null || {
    echo "  MISSING: nothing reported for $phrase"
    status=1
  }
done
[ "$status" -eq 0 ] && echo "  char inspection, case, base, strip/chomp, split/partition, search/index, substitution, transformations, and utf8 all reported"

echo
echo "== the same program with optimisation on (--release)"
run_case "release" text-release --release
if ! grep -q "all std/text checks passed" "$WORK/text-release.out" 2>/dev/null; then
  echo "  MISSING: release build did not reach the end"
  status=1
fi

echo
echo "== proving the checks can fail when text operations are broken"

prove_fails() {
  proof_defer "${FUNCNAME[0]}" "$@" 2>/dev/null && return 0 # proof_jobs.sh
  local label="$1" dir="$2" phrase="$3" sed_script="$4"
  # Text and Char now live in the tape runtime, split across its files.
  mkdir -p "$WORK/$dir/std" "$WORK/$dir/ris"
  cp -R "$REPO/src/ris/." "$WORK/$dir/ris/"
  local changed=0 file target
  for file in "$REPO"/src/ris/*.ri "$REPO/src/std/text.ri"; do
    case "$file" in
      */std/*) target="$WORK/$dir/std/text.ri" ;;
      *) target="$WORK/$dir/ris/$(basename "$file")" ;;
    esac
    sed -e "$sed_script" "$file" > "$target"
    cmp -s "$file" "$target" || changed=1
  done
  if [ "$changed" -eq 0 ]; then
    echo "  $label: the patch changed nothing"
    status=1
    return
  fi
  if ! RIS_PATH="$WORK/$dir${PSEP}$REPO/src" "$RIS" build \
       -o "$WORK/$dir/program" "$REPO/test/cli/std_text_exercise.ri" \
       >"$WORK/$dir/build.log" 2>&1; then
    echo "  $label: the patched text library did not build"
    sed -n '1,12p' "$WORK/$dir/build.log"
    status=1
    return
  fi
  "$WORK/$dir/program" >"$WORK/$dir/out" 2>&1
  local exit_code=$?
  if [ "$exit_code" -eq 0 ]; then
    echo "  $label: the exercise still passed, so it does not test this"
    status=1
    return
  fi
  if ! grep -q "$phrase" "$WORK/$dir/out"; then
    echo "  $label: failed, but not at expected check (expected '$phrase')"
    tail -n 2 "$WORK/$dir/out"
    status=1
    return
  fi
  printf '  %s: exits %s at "%s"\n' "$label" "$exit_code" \
    "$(grep -m1 "$phrase" "$WORK/$dir/out" | sed 's/^ris: panic: //')"
}

# 1. ASCII letter predicate broken
par cache_step prove_fails "to_u64 overflow unchecked" u64_wrap "arithmetic overflow" \
  's/^      return nil if value > (18446744073709551615_u64 - digit).unsafe_div(radix)$/      value = value \&* 1_u64/'

par cache_step prove_fails "a range keeps its end" range_end "string: range" \
  's/^    last = last - 1 if range.exclusive?$/    last = last + 0 if range.exclusive?/'

par cache_step prove_fails "ascii letter predicate broken" no_letter "char: ascii_letter lowercase" \
  's/def ascii_letter? -> Bool/def ascii_letter? -> Bool; return false/'

# 2. String capitalize broken
par cache_step prove_fails "string capitalize broken" no_capitalize "string: capitalize standard" \
  's/^        if i == 0$/        if false/'

# 3. Base parsing broken (every digit read as zero). The parser accumulates
#    a negative magnitude, so `Int32::MIN` reads back; the line moved with
#    that fix and this proof moved with it.
par cache_step prove_fails "base parsing broken" no_base "string: to_i base 16" \
  's/^      value = value \* base - digit$/      value = 0/;s/^      value = value \* radix - digit$/      value = 0_i64/'

# 4. Chomp CRLF broken
par cache_step prove_fails "chomp crlf broken" no_chomp "string: chomp crlf" \
  's/return self\[0, bytesize - 2\]/return self/'

# Characters, not bytes: a wide character in the set stripped whatever
# wide character was there; "\n" to chomp only a newline; \v and \f not
# separators; the limit ignored with an empty separator; a squeezed run
# written one byte of its character; a final \r dropped.
par cache_step prove_fails "strip chars takes any wide character" strip_wide "string: rstrip chars shares a byte" \
  's/^    !chars.index(byte_slice(at, width)).nil?$/    true/'
par cache_step prove_fails "chomp of a newline only a newline" chomp_nl "string: chomp newline" \
  '/^    return chomp if suffix == "\\n"$/d'
# (Blind as the prelude's `whitespace?` was before it took \v and \f, which
# it now does, so that set is written out rather than named.)
par cache_step prove_fails "split blind to vertical tab" split_vt "string: split vertical tab and form feed" \
  's/if point >= 0 \&\& point.unsafe_chr.whitespace?/if point >= 0 \&\& (point == 32 || point == 9 || point == 10 || point == 13)/'
par cache_step prove_fails "empty separator ignores the limit" split_limit "string: split empty separator limit" \
  '/^        return pieces << byte_slice(at, bytesize - at) if limit > 1 \&\& pieces.size == limit - 1$/d'
par cache_step prove_fails "squeeze writes a byte of each character" squeeze_byte "string: squeeze" \
  's/^        io << point.unsafe_chr unless point == previous$/        io.write_byte(point.to_u8) unless point == previous/'
par cache_step prove_fails "squeeze writes no U+FFFD for a byte that begins no character" squeeze_lone "utf8: tr and squeeze write U+FFFD" \
  's/^        point = 0xFFFD if point < 0$/        point = 0x3F if point < 0/'
par cache_step prove_fails "each_line drops a final cr" line_cr "prelude: lines keeps a last cr" \
  's/yield String.new(@ptr + start, @bytesize - start)/yield String.new(@ptr + start, @bytesize - start - 1)/'
# An offset or a range end near a limit of `Int32` added to again, which
# panicked with "arithmetic overflow" where the answer is nil or the rest.
par cache_step prove_fails "index offset added to its needle" index_far "arithmetic overflow" \
  '/^  def byte_index(search: String/,/^  end$/{s/return nil if offset < 0 || offset > bytesize/return nil if offset < 0/;s/^    return nil if search.bytesize > bytesize - offset$/    return nil if offset + search.bytesize > bytesize/;}'
par cache_step prove_fails "range counted in Int32" range_far "arithmetic overflow" \
  's/^    first = (range.begin < 0 ? bytesize + range.begin : range.begin).to_i64$/    first = range.begin < 0 ? bytesize + range.begin : range.begin/; s/^    last = (range.end < 0 ? bytesize + range.end : range.end).to_i64$/    last = range.end < 0 ? bytesize + range.end : range.end/'
# Characters found by their `10xxxxxx` bytes again rather than by the rule
# `each_char` decodes with, a set blind to a byte that begins no
# character, the byte table keeping one, and a run through the surrogates.
par cache_step prove_fails "reverse groups continuation bytes" reverse_cont "utf8: reverse by each_char's characters" \
  's/^        start = char_start(stop)$/        start = stop - 1\n        while start > 0 \&\& (self[start] \& 0xC0_u8) == 0x80_u8\n          start = start - 1\n        end/'
par cache_step prove_fails "chop groups continuation bytes" chop_cont "utf8: chop by each_char's characters" \
  's/^    cut = char_start(bytesize)$/    cut = bytesize - 1\n    while cut > 0 \&\& (to_unsafe[cut] \& 0xC0_u8) == 0x80_u8\n      cut = cut - 1\n    end/'
par cache_step prove_fails "a set blind to a byte that begins no character" strip_lone "utf8: a set names a byte that begins no character" \
  '/^    return chars.chars.includes?(.\\uFFFD.) if width == 1/d'
par cache_step prove_fails "lstrip groups continuation bytes" lstrip_cont "utf8: lstrip a set by each_char's characters" \
  '/^  def lstrip(chars: String)/,/^  end$/{s/^      width = point_width(at)$/      width = 1\n      while at + width < bytesize \&\& (to_unsafe[at + width] \& 0xC0_u8) == 0x80_u8\n        width = width + 1\n      end/;}'
par cache_step prove_fails "rstrip groups continuation bytes" rstrip_cont "utf8: rstrip a set by each_char's characters" \
  's/^      start = char_start(last)$/      start = last - 1\n      while start > 0 \&\& (to_unsafe[start] \& 0xC0_u8) == 0x80_u8\n        start = start - 1\n      end/'
par cache_step prove_fails "the byte table keeps a byte that begins no character" tr_lone "utf8: an ascii tr writes U+FFFD too" \
  's/ \&\& well_formed?$//'
par cache_step prove_fails "a tr run through the surrogates" tr_surrogate "utf8: a tr run has no surrogates" \
  's/^          named << cp.unsafe_chr unless cp >= 0xD800 \&\& cp < 0xE000$/          named << cp.unsafe_chr/'

# 5. String split broken
par cache_step prove_fails "string split broken" no_split "string: split str" \
  '/^  def split(separator: String) -> Array(String)/,/^  end$/{s/pieces << self\[start, at - start\]/pieces << "broken"/;}'

# 6. String substitution broken
par cache_step prove_fails "string substitution broken" no_sub "string: sub str" \
  's/^      w.append(replacement)$/      w.append("wrong")/'

# 7. UTF-8 reverse broken
par cache_step prove_fails "utf8 reverse broken" no_reverse "utf8: reverse content" \
  's/def reverse -> String/def reverse -> String; return "broken"/'

par cache_step prove_fails "reverse replaces ill-formed bytes" reverse_invalid "utf8: reverse by each_char's characters" \
  's/writer.append(self\[start, stop - start\])/writer << (point_at(start, stop - start) < 0 ? 0xFFFD : point_at(start, stop - start)).unsafe_chr/'
par cache_step prove_fails "empty gsub leaves its input" empty_gsub "string: gsub empty at every character" \
  's/return gsub(search) { replacement } if search.empty?/return self if search.empty?/'

# 12. The block forms narrowing a character to one byte again
par cache_step prove_fails "sub char block narrowed" no_sub_block "utf8: sub char block" \
  's/idx + text.bytesize, bytesize - idx - text.bytesize/idx + 1, bytesize - idx - 1/'
par cache_step prove_fails "gsub char block narrowed" no_gsub_block "utf8: gsub char block" \
  's/^    s_len = text.bytesize$/    s_len = 1/'

# 13. tr with `a-z` as three plain characters
par cache_step prove_fails "tr range not expanded" no_tr_range "string: tr range" \
  's/^      if chars\[i\] == .-. \&\& i > 0 \&\& i + 1 < chars.size$/      if false/'

# The two the prelude owns: `Char#to_s` encodes and `String#each_char`
# decodes. String#size counts bytes; each_char still decodes code points.
prove_fails_prelude() { prove_fails "$@"; } # no proof_defer: prove_fails defers

# 8. Multi-byte char to_s encoding broken, in the prelude
# String#size counts bytes, including text made by the runtime.
par cache_step prove_fails_prelude "String size ignores its bytes" no_count "utf8: size counts bytes" \
  '/^  def size -> Int32$/{n;s/^    bytesize$/    0/;}'

# `Char#to_s` and `String::Builder#<<` share the encoder now, and the
# `squeeze` check, which builds an `é`, comes before the `to_s` ones.
par cache_step prove_fails_prelude "char utf8 encoding broken" no_encode "utf8: ends_with char" \
  's/yield (0x80 | (point \& 0x3F)).to_u8/yield 0_u8/'

# 9. And the decoder `size`, `each_char` and `squeeze` share, which a run
# of `é` is the first check to read
par cache_step prove_fails_prelude "utf8 decoding broken" no_decode "text: set range" \
  's/^      i += valid ? width : 1$/      i += 1/'

# 9b. A byte that starts no well-formed sequence counted as the start of
#     one again: a lead byte taking the next bytes whatever they were (C3
#     41 was one character), or an overlong form, a surrogate or a value
#     past U+10FFFF decoded whole. Either makes a built string disagree
#     with its literal.
par cache_step prove_fails_prelude "a lead byte takes any byte after it" no_continuation "utf8: an invalid byte is one character" \
  's/^        valid = byte >= 0x80 \&\& byte <= 0xBF$/        valid = true/'
par cache_step prove_fails_prelude "a lead byte read as a sequence" lenient_lead "utf8: tr and squeeze write U+FFFD" \
  's/^      return 1 unless (byte \& 0xC0) == 0x80$/      nil/'

# 9c. `whitespace?` without \v and \f - which `blank?`, `lstrip` and
#     `rstrip` ask too, `blank?` first - `chomp('\n')` blind to the `\r`
#     before it, and `lines` cutting a `\r` that ends no line.
par cache_step prove_fails_prelude "whitespace blind to vertical tab" strip_vt "string: blank? vertical tab and form feed" \
  's/ || (self >= .\\t. \&\& self <= .\\r.)$/ || self == 9.unsafe_chr || self == 10.unsafe_chr || self == 13.unsafe_chr/'
# And whitespace above ASCII, which `strip` and its byte loops never saw.
par cache_step prove_fails_prelude "strip blind to unicode spaces" strip_unicode "prelude: strip unicode whitespace" \
  '/^    return ord.in?(0xA0, /d'
par cache_step prove_fails_prelude "trailing space read from its last byte" strip_tail "prelude: strip unicode whitespace" \
  's/^      at = char_start(stop)$/      at = stop - 1/'
par cache_step prove_fails_prelude "chomp of a newline only a newline" chomp_char_nl "prelude: chomp newline takes the cr" \
  '/^    return chomp if char == .\\n.$/d'
par cache_step prove_fails_prelude "lines cuts every cr" lines_cr "prelude: lines keeps a last cr" \
  's/^    each_line { |line| result << line }$/    each_line { |line| result << line.chomp(13.unsafe_chr) }/'

# 10. Padding measured in bytes again, which is what it did
par cache_step prove_fails_prelude "padding width in bytes" no_width "utf8: ljust width" \
  's/^    count = character_count$/    count = bytesize/'

# 11. And the pad written as one byte, which cut a multi-byte one in half
par cache_step prove_fails_prelude "wide pad truncated" no_wide "utf8: wide pad bytes" \
  's/(width - count).times { w << pad }/(width - count).times { w.push(pad.ord.unsafe_to_u8) }/'

par_wait
echo
echo "== the prelude's own String at its edges, which is a panic with a name"
# `[](start, count)` has said for a long time that a negative count "is not
# a wrap, it is a mistake"; `*` did not, and `"ab" * -3` answered `""` where
# Crystal raises. `"abcd" * 600_000_000` answered "arithmetic overflow",
# which names the machine's adder rather than the string that does not fit.
# Driven here rather than asserted in the exercise: a panicking program has
# no next line to check.
panics_with() { # panics_with <label> <name> <phrase> <expression>
  local label="$1" name="$2" phrase="$3" expression="$4"
  printf 'module main\n\nputs (%s).to_s\n' "$expression" > "$WORK/$name.ri"
  if ! "$RIS" build -o "$WORK/$name" "$WORK/$name.ri" > "$WORK/$name.build" 2>&1; then
    echo "  $label: the program did not build"
    sed -n '1,10p' "$WORK/$name.build"
    status=1
    return
  fi
  "$WORK/$name" > "$WORK/$name.out" 2>&1
  local code=$?
  if [ "$code" -eq 0 ]; then
    echo "  $label: it answered instead of panicking"
    status=1
    return
  fi
  if [ "$code" -ne 1 ]; then
    echo "  $label: died with exit $code rather than a panic"
    status=1
    return
  fi
  if ! grep -q "$phrase" "$WORK/$name.out"; then
    echo "  $label: panicked, but not with '$phrase'"
    sed -n '1,3p' "$WORK/$name.out"
    status=1
    return
  fi
  printf '  %s: exits 1 at "%s"\n' "$label" \
    "$(sed -n '1p' "$WORK/$name.out" | sed 's/^ris: panic: //')"
}

par cache_step panics_with "a negative repeat" mul_negative "ris: tape bad size: -3" '"ab" * -3'
par cache_step panics_with "a repeat that does not fit" mul_overflow \
  "ris: tape size exceeds 2147483647" '"abcd" * 600_000_000'
par cache_step panics_with "a negative slice count" slice_negative "negative count: -1" '"abc"[0, -1]'
par cache_step panics_with "an index past the end" index_past \
  "index 9 out of range for 3 bytes" '"abc"[9]'
# The known input sizes its writer up front, as tape builders require.
# A writer past Int32 is refused by the same size bound as repetition.
par cache_step panics_with "a build that does not fit" build_overflow \
  "ris: tape size exceeds 2147483647" \
  'String.build { |io| io.reserve(2147483648_i64) }'
printf 'module main\n\nbig = ("a" * 1025) * 1047553\nio = String::Builder.new(big.bytesize + 1)\nio << big << "b"\nputs io.bytesize\n' > "$WORK/build_gib.ri"
if "$RIS" build -o "$WORK/build_gib" "$WORK/build_gib.ri" > "$WORK/build_gib.build" 2>&1; then
  gib="$("$WORK/build_gib" 2>&1 | sed -n '1p')"
  if [ "$gib" = "1073741826" ]; then
    echo "  a build past 1 GiB: 1073741826 bytes"
  else
    echo "  a build past 1 GiB: answered '$gib', not 1073741826"
    status=1
  fi
else
  echo "  a build past 1 GiB: the program did not build"
  sed -n '1,10p' "$WORK/build_gib.build"
  status=1
fi

par_wait
echo
echo "== what std/text refuses, which is a panic with its own sentence"
refuses() { # refuses <label> <name> <phrase> <expression>
  local label="$1" name="$2" phrase="$3" expression="$4"
  printf 'module main\n\nimport std/text\n\nputs (%s).to_s\n' "$expression" > "$WORK/$name.ri"
  if ! "$RIS" build -o "$WORK/$name" "$WORK/$name.ri" > "$WORK/$name.build" 2>&1; then
    echo "  $label: the program did not build"
    sed -n '1,10p' "$WORK/$name.build"
    status=1
    return
  fi
  "$WORK/$name" > "$WORK/$name.out" 2>&1
  local code=$?
  if [ "$code" -eq 0 ]; then
    echo "  $label: it answered instead of refusing"
    status=1
    return
  fi
  if ! grep -q "$phrase" "$WORK/$name.out"; then
    echo "  $label: refused, but not with '$phrase'"
    sed -n '1,3p' "$WORK/$name.out"
    status=1
    return
  fi
  printf '  %s: exits %s at "%s"\n' "$label" "$code" \
    "$(sed -n '1p' "$WORK/$name.out" | sed 's/^ris: panic: //')"
}

par cache_step refuses "a tr range that runs backwards" tr_backwards \
  "text: tr range c-a runs backwards" '"abc".tr("c-a", "x")'
par_wait
echo
if [ "$status" -eq 0 ]; then
  echo "Text standard library: inspection, cases, conversions, strip, chomp, split,"
  echo "search, sub, transformations, and UTF-8 handling all pass plain and optimised,"
  echo "and each check is proven to fail when its mechanism is broken."
else
  echo "Text standard library: something above failed."
fi
exit "$status"
