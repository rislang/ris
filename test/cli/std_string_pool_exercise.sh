#!/usr/bin/env bash
# Exercises `std/string_pool`: interned strings: the same bytes become one
# object.
#
#     bash test/cli/std_string_pool_exercise.sh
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
export RIS_PATH="$REPO/src${PSEP}$REPO/samples/ris"

. "$REPO/test/cli/lib/shared_program.sh"

build_and_run() {
  local label="$1" name="$2"
  shift 2
  exercise_reuse "$name" && return 0
  if ! "$RIS" build ${RIS_SHARED_PROGRAM_FLAG:+--release} "$@" -o "$WORK/$name" "$REPO/test/cli/std_string_pool_exercise.ri" \
       >"$WORK/$name.build.log" 2>&1; then
    echo "$label: build failed"
    tail -12 "$WORK/$name.build.log"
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
  exercise_remember "$name" || { status=1; return 1; }
  return 0
}

echo "== the std/string_pool exercise, program build"
build_and_run "plain" string_pool-plain
if ! grep -q "ALL CHECKS PASSED" "$WORK/string_pool-plain.out" 2>/dev/null; then
  echo "plain: missing pass sentinel"
  status=1
fi

echo
echo "== every string_pool section reported"
for phrase in "== intern"; do
  if ! grep -q "$phrase" "$WORK/string_pool-plain.out" 2>/dev/null; then
    echo "  missing section: $phrase"
    status=1
  fi
done
[ "$status" -eq 0 ] && echo "  sections reported"

echo
echo "== the release program"
build_and_run "release" string_pool-release --release >/dev/null
if ! grep -q "ALL CHECKS PASSED" "$WORK/string_pool-release.out" 2>/dev/null; then
  echo "release: missing pass sentinel"
  status=1
fi

echo
echo "== proving the checks can fail when the module is broken"
if [ -z "$PY" ]; then
  echo "  skipped: no working python3, so the broken copy could not be made"
else
  mkdir -p "$WORK/patched/std"
  "$PY" - <<PY
from pathlib import Path
src = Path("$REPO/src/std/string_pool.ri").read_text()
old = '  def size -> Int32\n    @values.size'
if old not in src:
    raise SystemExit("patch site missing")
Path("$WORK/patched/std/string_pool.ri").write_text(src.replace(old, '  def size -> Int32\n    @values.empty? ? 0 : @values.size - 1', 1))
PY
  if [ $? -ne 0 ]; then
    echo "  the patch did not apply"
    status=1
  elif RIS_PATH="$WORK/patched${PSEP}$REPO/src${PSEP}$REPO/samples/ris" "$RIS" run "$REPO/test/cli/std_string_pool_exercise.ri" >"$WORK/mut.out" 2>&1; then
    echo "  the exercise PASSED on a broken module"
    status=1
  else
    echo "  a broken string_pool is caught"
  fi
fi

echo
if [ "$status" -eq 0 ]; then
  echo "the std/string_pool exercise holds"
else
  echo "the std/string_pool exercise did not hold"
fi
exit $status
