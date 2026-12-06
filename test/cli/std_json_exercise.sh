#!/usr/bin/env bash
# Exercises `std/json`: parse, Any, PullParser, Builder, to_json / from_json.
#
#     bash test/cli/std_json_exercise.sh
#
# Proves the exercise holds plain and --release, the compact corpus round-trips
# through python3's json, what the reader refuses is refused in the program,
# what the pull parser, the builder and from_json refuse by panic is refused
# in a small program each, a union from_json cannot read without guessing is
# refused when it is compiled, and a copy that stops treating a repeated
# object key as a mistake is caught, in the parser and in the pull parser, as
# is a copy that drops a union member's branch, writing or reading.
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

# The negative proofs are patched by python, and a machine can answer
# `python3` with a store stub that prints a refusal instead of running, so
# the interpreter is resolved once and proven to run before it is trusted.
PY=""
for candidate in python3 python; do
  if command -v "$candidate" >/dev/null 2>&1 && "$candidate" -c 'import sys' >/dev/null 2>&1; then
    PY="$candidate"
    break
  fi
done

status=0
. "$REPO/test/cli/lib/par.sh"
export RIS_PATH="$REPO/src${PSEP}$REPO/samples/ris"

. "$REPO/test/cli/lib/shared_program.sh"

build_and_run() {
  local label="$1" name="$2"
  shift 2
  exercise_reuse "$name" && return 0
  if ! "$RIS" build ${RIS_SHARED_PROGRAM_FLAG:+--release} "$@" -o "$WORK/$name" "$REPO/test/cli/std_json_exercise.ri" \
       >"$WORK/$name.build.log" 2>&1; then
    echo "$label: build failed"
    tail -12 "$WORK/$name.build.log"
    status=1
    return 1
  fi
  "$WORK/$name" >"$WORK/$name.out" 2>&1
  local exit_code=$?
  grep -av '^[{["0-9tfn-]' "$WORK/$name.out" | grep -av '^  ' | sed 's/^/  /' || true
  if [ "$exit_code" -ne 0 ]; then
    echo "$label: exited $exit_code"
    tail -8 "$WORK/$name.out"
    status=1
    return 1
  fi
  exercise_remember "$name" || { status=1; return 1; }
  return 0
}

echo "== the std/json exercise, program build"
build_and_run "plain" json-plain
if ! grep -aq "ALL CHECKS PASSED" "$WORK/json-plain.out" 2>/dev/null; then
  echo "plain: missing pass sentinel"
  status=1
fi

echo
echo "== every json section reported"
for phrase in "== parse corpus" "== to_json and to_pretty_json" "== pull parser walk" "== builder" "== equality and hash" "== to_json and from_json" "== derive serializable" "== unions" "== what the reader refuses" "== differential corpus"; do
  if ! grep -aq "$phrase" "$WORK/json-plain.out" 2>/dev/null; then
    echo "  missing section: $phrase"
    status=1
  fi
done
[ "$status" -eq 0 ] && echo "  parse, print, pull, builder, hash, from_json, unions, refusals and the corpus all reported"

echo
echo "== compact corpus against python3 json"
grep -a '^oracle json' "$WORK/json-plain.out" | cut -f2- > "$WORK/compact.ri.txt"
if [ "$(wc -l < "$WORK/compact.ri.txt")" -lt 20 ]; then
  echo "  the corpus shrank ($(wc -l < "$WORK/compact.ri.txt") compact lines)"
  status=1
elif [ -z "$PY" ]; then
  echo "  skipped: no working python3, so the compact corpus was not read back as JSON"
else
  "$PY" - "$WORK/compact.ri.txt" <<'PY'
import json, sys
n = 0
for i, line in enumerate(open(sys.argv[1]), 1):
    line = line.rstrip("\n")
    if not line:
        continue
    try:
        json.loads(line)
    except Exception as e:
        print(f"  line {i} is not JSON python3 accepts: {e}")
        print(f"    {line[:120]}")
        sys.exit(1)
    n += 1
print(f"  {n} compact documents are JSON python3 accepts")
PY
  if [ $? -ne 0 ]; then
    status=1
  fi
fi

echo
echo "== the release program"
build_and_run "release" json-release --release >/dev/null
if ! grep -aq "ALL CHECKS PASSED" "$WORK/json-release.out" 2>/dev/null; then
  echo "release: missing pass sentinel"
  status=1
fi

echo
echo "== what the pull parser, the builder and from_json refuse, by name"
refuses() { # refuses <label> <name> <phrase> <statements>
  local label="$1" name="$2" phrase="$3" statements="$4"
  printf 'module main\n\nimport std/json::{JSON, Any, PullParser, Builder}\n\n\n%s\n' \
    "$statements" > "$WORK/$name.ri"
  if ! "$RIS" build -o "$WORK/$name" "$WORK/$name.ri" > "$WORK/$name.build" 2>&1; then
    echo "  $label: the program did not build"
    sed -n '1,8p' "$WORK/$name.build"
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
    tail -2 "$WORK/$name.out"
    status=1
    return
  fi
  printf '  %s: exits %s at "%s"\n' "$label" "$code" \
    "$(grep -m1 -o "$phrase.*" "$WORK/$name.out")"
}
par refuses "one past UInt64 max" u64_over "expected Int, not Float" \
  'puts JSON.from_json("18446744073709551616", UInt64)'
par refuses "a negative integer past Int64 into UInt64" u64_neg_big "expected Int, not Float" \
  'puts JSON.from_json("-9223372036854775809", UInt64)'
par refuses "a negative integer into UInt64" u64_neg "integer -1 out of UInt64 range" \
  'puts JSON.from_json("-1", UInt64)'
par refuses "a fraction into UInt64" u64_frac "expected Int, not Float" \
  'puts JSON.from_json("1.5", UInt64)'
par refuses "an exponent into UInt64" u64_exp "expected Int, not Float" \
  'puts JSON.from_json("1e3", UInt64)'
refuses "a repeated key in read_object" pull_dup "duplicate key 'a' at line 1, column 8" \
  'p = PullParser.new("{\"a\":1,\"a\":2}"); p.read_object { |k| p.skip }; puts p.kind'
par refuses "a repeated key past the thirty-second" wide_dup "duplicate key 'k3' at line 1, column 342" \
  'p = PullParser.new("{" + (0...40).map { |i| "\"k#{i}\":#{i}" }.join(",") + ",\"k3\":0}"); p.read_object { |k| p.read_int }'
par refuses "a repeated key in on_key" onkey_dup "duplicate key 'a' at line 1, column 8" \
  'p = PullParser.new("{\"a\":1,\"a\":2}"); p.on_key("b") { p.skip }; puts p.kind'
par refuses "a repeated key skipped over" skip_dup "duplicate key 'a' at line 1, column 10" \
  'p = PullParser.new("[{\"a\":{},\"a\":2}]"); p.skip; puts p.kind'
par refuses "a repeated key in a document" hash_dup "duplicate key 'a' at line 1, column 8" \
  'puts JSON.parse("{\"a\":1,\"a\":2}").size'
par refuses "to_s with an array still open" open_array "to_s with an array still open" \
  'b = Builder.new; b.start_array; b.number(1); puts b.to_s'
par refuses "to_s with an object still open" open_object "to_s with an object still open" \
  'b = Builder.new; b.start_object; b.field("k"); puts b.to_s'
par refuses "to_s with no value written" no_value "to_s with no value written" \
  'b = Builder.new; puts b.to_s'
par refuses "a build that wrote nothing" build_empty "build wrote no value" \
  'puts JSON.build { |b| }'
par refuses "a build that left an array open" build_open "to_s with an array still open" \
  'puts JSON.build { |b| b.start_array }'
par refuses "a float into Int32 | String" union_float "expected (Int32 | String), not Float" \
  'puts JSON.from_json("1.5", Int32 | String)'
par refuses "an integer past Int32 into Int32 | String" union_range "integer 5000000000 out of (Int32 | String) range" \
  'puts JSON.from_json("5000000000", Int32 | String)'

echo
echo "== what derive serializable refuses when the type is compiled, by name"
compile_refuses() { # compile_refuses <label> <name> <phrase> <fields>
  local label="$1" name="$2" phrase="$3" fields="$4"
  printf 'module main\n\nimport std/json::{JSON, serializable}\n\nstruct Typed\n%s\n  derive serializable\nend\n\nputs Typed.from_json(%%({"a": 1, "b": 2})).to_json\n' \
    "$fields" > "$WORK/$name.ri"
  if "$RIS" build -o "$WORK/$name" "$WORK/$name.ri" > "$WORK/$name.build" 2>&1; then
    echo "  $label: it built"
    status=1
  elif ! grep -q "$phrase" "$WORK/$name.build"; then
    echo "  $label: refused, but not with '$phrase'"
    grep -m2 'Error' "$WORK/$name.build"
    status=1
  else
    echo "  $label: $(grep -m1 -o "$phrase.*" "$WORK/$name.build")"
  fi
}
par compile_refuses "an option JSON::Field does not have" unknown_option "a: name is not an option" \
  '  @[JSON::Field(name: "x")]
  getter a: Int32'
par compile_refuses "a key that is not a string" number_key "a: key: is a string, not 5" \
  '  @[JSON::Field(key: 5)]
  getter a: Int32'
par compile_refuses "two fields under one key" one_key "two fields from the key \"b\"" \
  '  @[JSON::Field(key: "b")]
  getter a: Int32
  getter b: Int32'
par compile_refuses "a field never read with neither a default nor nil" unread "a: a field that is not read needs a default, or a type that admits nil" \
  '  @[JSON::Field(ignore: true)]
  getter a: Int32'
par compile_refuses "a union whose array member would be a guess" two_arrays "JSON cannot read (Array(Int32) | Array(String)): which of Array(Int32) and Array(String) a value is read into would be a guess" \
  '  getter a: Array(Int32) | Array(String)'
par_wait
echo
echo "== proving the checks can fail when a repeated key is accepted"
if [ -z "$PY" ]; then
  echo "  skipped: no working python3, so the broken copy could not be made"
else
  mkdir -p "$WORK/patched_dup/std"
  "$PY" - <<PY
src = open("$REPO/src/std/json.ri").read()
old = 'bail("duplicate key \\'#{key_s(name_at, name_size, name_flags)}\\'")'
if src.count(old) != 2:
    raise SystemExit("patch site missing")
open("$WORK/patched_dup/std/json.ri", "w").write(src.replace(old, "nil"))
PY
  if [ $? -ne 0 ]; then
    echo "  the patch did not apply"
    status=1
  elif RIS_PATH="$WORK/patched_dup${PSEP}$REPO/src${PSEP}$REPO/samples/ris" "$RIS" run "$REPO/test/cli/std_json_exercise.ri" >"$WORK/dup.out" 2>&1; then
    echo "  the exercise PASSED with duplicate keys accepted"
    status=1
  elif ! grep -aq "duplicate key" "$WORK/dup.out"; then
    echo "  failed, but not at the duplicate-key check:"
    grep -am1 panic "$WORK/dup.out" || sed -n '1,8p' "$WORK/dup.out"
    status=1
  else
    echo "  a repeated object key is caught"
  fi
fi

echo
echo "== proving the pull parser's own check is what refuses a repeated key"
if [ -z "$PY" ]; then
  echo "  skipped: no working python3, so the broken copy could not be made"
else
  mkdir -p "$WORK/patched_pull/std"
  "$PY" - <<PY
src = open("$REPO/src/std/json.ri").read()
for old in ["parse_error(\\"duplicate key '#{key}'\\") if @keys[i] == key"]:
    if src.count(old) != 1:
        raise SystemExit("patch site missing: " + old)
    src = src.replace(old, "nil", 1)
open("$WORK/patched_pull/std/json.ri", "w").write(src)
PY
  if [ $? -ne 0 ]; then
    echo "  the patch did not apply"
    status=1
  elif ! RIS_PATH="$WORK/patched_pull${PSEP}$REPO/src${PSEP}$REPO/samples/ris" "$RIS" run "$WORK/pull_dup.ri" >"$WORK/pull_dup.patched.out" 2>&1; then
    echo "  read_object still refused the repeated key with its check removed:"
    grep -m1 panic "$WORK/pull_dup.patched.out" || sed -n '1,4p' "$WORK/pull_dup.patched.out"
    status=1
  else
    echo "  with the check removed read_object yields the repeated key, so the check is what refuses it"
  fi
fi

echo
echo "== proving the checks can fail when the reader's shape is broken"
broken() { # broken <label> <phrase> <old> <new>
  proof_defer "${FUNCNAME[0]}" "$@" 2>/dev/null && return 0 # proof_jobs.sh
  if [ -z "$PY" ]; then
    echo "  $1: skipped, no working python3 to make the broken copy with"
    return
  fi
  rm -rf "$WORK/broken"
  mkdir -p "$WORK/broken/std"
  if ! { OLD="$3" NEW="$4" "$PY" - <<PY
import os
src = open("$REPO/src/std/json.ri").read()
if src.count(os.environ["OLD"]) < 1:
    raise SystemExit("patch site missing")
open("$WORK/broken/std/json.ri", "w").write(src.replace(os.environ["OLD"], os.environ["NEW"], 1))
PY
  }; then
    echo "  $1: the patch did not apply"
    status=1
  elif RIS_PATH="$WORK/broken${PSEP}$REPO/src${PSEP}$REPO/samples/ris" "$RIS" run "$REPO/test/cli/std_json_exercise.ri" >"$WORK/broken.out" 2>&1; then
    echo "  $1: the exercise PASSED on a broken module"
    status=1
  elif ! grep -aq "$2" "$WORK/broken.out"; then
    echo "  $1: failed, but not at the check:"
    grep -am1 panic "$WORK/broken.out" || sed -n '1,4p' "$WORK/broken.out"
    status=1
  else
    echo "  $1: caught"
  fi
}
# The walk check's own mutations (a hash for every object's keys, a
# substring for every key or number) are gone with the code they broke:
# keys are compared in the parser's own text and numbers read in place.
par_proof broken "a number scaled by the wrong power" "ASSERTION FAILED" \
  'f = mantissa.to_f64 / POW10[0 - power]' 'f = mantissa.to_f64 / POW10[1 - power]'
par_proof broken "a derive that refuses a missing key without its name" "a missing field refused by name" \
  'has no key #{ \{{ json_key_{{ field[:name][1..].id }} }}.inspect }' 'is missing a key'
par_proof broken "a derive that reads a null into the other type" "ASSERTION FAILED\|expected" \
  '              unless json_doc.null?(json_at_{{ field[:name][1..].id }})
                {{ field[:name].id }} = typeof({{ field[:name].id }} || raise(""))' '              unless false
                {{ field[:name].id }} = typeof({{ field[:name].id }} || raise(""))'
par_proof broken "a repeat past the scanned keys let through" "a repeat past the scanned keys" \
  'repeated_key(key, mark) if @key_hashes.has_key?(hash)' 'nil'
par_proof broken "bytes that are not UTF-8 written through by to_json" "writes bytes that are not a code point as U+FFFD\|invalid UTF-8 byte" \
  'length = utf8_sequence_at(bytes, i)
        if length < 0
          if ascii_only' 'length = ascii_only ? utf8_sequence_at(bytes, i) : 1
        if length < 0
          if ascii_only'
par_proof broken "a null refused for a field with a default" "a null for a field with a default its type does not admit keeps the default" \
  'if json_at_{{ field[:name][1..].id }} >= 0 && !json_doc.null?(json_at_{{ field[:name][1..].id }})' 'if json_at_{{ field[:name][1..].id }} >= 0'
# JSON::Field's options and the enums, each broken where it is applied.
par_proof broken "a JSON::Field key ignored when written" "renamed, ignored, emit_null: false, converted and enums written" \
  "          \{% json_key = json_ann && json_ann[:key] ? json_ann[:key] : {{ field[:name][1..] }} %}" \
  "          \{% json_key = {{ field[:name][1..] }} %}"
par_proof broken "emit_null: false ignored" "renamed, ignored, emit_null: false, converted and enums written" \
  "= json_ann && json_ann[:emit_null] == false %}" "= false %}"
par_proof broken "a converter passed over when written" "renamed, ignored, emit_null: false, converted and enums written" \
  '\{{ json_converter_{{ field[:name][1..].id }} }}.to_json({{ field[:name].id }}, json)' '::Std::Json::JSON.write_value({{ field[:name].id }}, json)'
par_proof broken "an ignored field read anyway" "an ignored field keeps its default" \
  '        \{% json_read = !(json_ann && (json_ann[:ignore] || json_ann[:ignore_deserialize])) %}' '        \{% json_read = !(json_ann && json_ann[:ignore_deserialize]) %}'
par_proof broken "an enum written by its own name" "renamed, ignored, emit_null: false, converted and enums written" \
  'if member = T.from_value?(val.value)
        b.string(underscore(member.to_s))' 'if member = T.from_value?(val.value)
        b.string(member.to_s)'
par_proof broken "an enum name matched as written" "is no Bench::StdJsonExercise::Shade member\|ASSERTION FAILED" \
  '    wanted = enum_key(text)' '    wanted = text'
# A union: written as one type, which is issue #135 back; a member's branch
# dropped where it is written and where it is read. The written member is
# an enum because an `Int32` member never reaches `Object#__json_write`:
# its own `write_value` overload takes it when the program runs, and a copy
# that dropped `Int32` there passed.
par_proof broken "a union written as one type, as before #135" "undefined method 'to_json' for Int32" \
  'val.__json_write(b)' 'val.to_json(b)'
par_proof broken "a union written without its enum members" "a derived type and an Any as members" \
  '::Std::Json::JSON.write_value(self, json)' '::Std::Json::JSON.write_value(self, json) unless self.is_a?(::Enum)'
par_proof broken "a union read without its Int32 member" "an integer into the first integer member that holds it" \
  'return int.to_i32 if int >= -2147483648_i64 && int <= 2147483647_i64' 'nil'

par_wait
echo
if [ "$status" -eq 0 ]; then
  echo "the std/json exercise holds"
else
  echo "the std/json exercise did not hold"
fi
exit $status
