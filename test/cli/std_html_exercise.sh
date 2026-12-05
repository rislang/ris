#!/usr/bin/env bash
# Exercises `std/html`: escape and unescape.
#
#     bash test/cli/std_html_exercise.sh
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
  if ! "$RIS" build ${RIS_SHARED_PROGRAM_FLAG:+--release} "$@" -o "$WORK/$name" "$REPO/test/cli/std_html_exercise.ri" \
       >"$WORK/$name.build.log" 2>&1; then
    echo "$label: build failed"
    tail -12 "$WORK/$name.build.log"
    status=1
    return 1
  fi
  "$WORK/$name" "$WORK" >"$WORK/$name.out" 2>&1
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

echo "== the std/html exercise, program build"
build_and_run "plain" html-plain
if ! grep -q "ALL CHECKS PASSED" "$WORK/html-plain.out" 2>/dev/null; then
  echo "plain: missing pass sentinel"
  status=1
fi

echo
echo "== every html section reported"
for phrase in "== escape" "== unescape"; do
  if ! grep -q "$phrase" "$WORK/html-plain.out" 2>/dev/null; then
    echo "  missing section: $phrase"
    status=1
  fi
done
[ "$status" -eq 0 ] && echo "  escape and unescape reported"

echo
echo "== the release program"
build_and_run "release" html-release --release >/dev/null
if ! grep -q "ALL CHECKS PASSED" "$WORK/html-release.out" 2>/dev/null; then
  echo "release: missing pass sentinel"
  status=1
fi

echo
echo "== proving the checks can fail when & is not escaped"
if [ -z "$PY" ]; then
  echo "  skipped: no working python3, so the broken copy could not be made"
else
  mkdir -p "$WORK/patched_amp/std"
  "$PY" - <<PY
src = open("$REPO/src/std/html.ri").read()
old = 'writer.append_html_escaped(string)'
if old not in src:
    raise SystemExit("patch site missing")
open("$WORK/patched_amp/std/html.ri", "w").write(src.replace(old, 'writer.append(string)', 1))
PY
  if [ $? -ne 0 ]; then
    echo "  the patch did not apply"
    status=1
  elif RIS_PATH="$WORK/patched_amp${PSEP}$REPO/src${PSEP}$REPO/samples/ris" "$RIS" run "$REPO/test/cli/std_html_exercise.ri" -- "$WORK" >"$WORK/amp.out" 2>&1; then
    echo "  the exercise PASSED with & left raw"
    status=1
  else
    echo "  an escape that leaves & raw is caught"
  fi
fi

echo
echo "== proving the checks can fail when the module is broken"
mutate() { # mutate <label> <old> <new> <phrase> [file under src/]
  proof_defer "${FUNCNAME[0]}" "$@" 2>/dev/null && return 0 # proof_jobs.sh
  local label="$1" old="$2" new="$3" phrase="$4" file="${5:-std/html.ri}"
  if [ -z "$PY" ]; then
    echo "  $label: skipped, no working python3 to make the broken copy with"
    return 0
  fi
  rm -rf "$WORK/patched"
  mkdir -p "$WORK/patched/std"
  # A prelude file is patched in a copy of the whole prelude, which the
  # search path then finds before the checkout's.
  case "$file" in ris/*) cp -R "$REPO/src/ris" "$WORK/patched/ris" ;; esac
  OLD="$old" NEW="$new" "$PY" - <<PY
import os
from pathlib import Path
src = Path("$REPO/src/$file").read_text()
old = os.environ["OLD"]
if old not in src:
    raise SystemExit("patch site missing: " + old)
Path("$WORK/patched/$file").write_text(src.replace(old, os.environ["NEW"], 1))
PY
  if [ $? -ne 0 ]; then
    echo "  $label: the patch did not apply"
    status=1
  elif RIS_PATH="$WORK/patched${PSEP}$REPO/src${PSEP}$REPO/samples/ris" "$RIS" run "$REPO/test/cli/std_html_exercise.ri" -- "$WORK" >"$WORK/mut.out" 2>&1; then
    echo "  $label: the exercise PASSED on a broken module"
    status=1
  elif ! grep -q "$phrase" "$WORK/mut.out"; then
    echo "  $label: failed, but not at its own check:"
    grep -m1 panic "$WORK/mut.out" || sed -n '1,8p' "$WORK/mut.out"
    status=1
  else
    echo "  $label: caught"
  fi
}
mutate "only the whole alphanumeric run looked up" \
  '              n = n - 1 if cp < 0' '              n = 1 if cp < 0' 'the longest name that is an entity'
mutate "escape to an IO drops the bytes after the last reference" \
  '    append(bytes + start, size - start) if size > start' '    nil' 'nothing to escape' ris/tape.ri
mutate "every name read without its ;" \
  'if cp >= 0 && !legacy_name?(cp) &&' 'if cp >= 0 && false &&' 'only a legacy name goes without its'

echo
if [ "$status" -eq 0 ]; then
  echo "the std/html exercise holds"
else
  echo "the std/html exercise did not hold"
fi
exit $status
