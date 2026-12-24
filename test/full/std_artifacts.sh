#!/usr/bin/env bash
# Every std module from its artifact (moved out of std_exercise.sh, which
# the quick gate runs: this rebuilds every exercise twice, so it belongs
# to the full gate, test/ris/full.sh).
#
#   bash test/full/std_artifacts.sh
#
# * every module under src/std compiles alone and writes its artifact
#   (`ris doc FILE`, where R-2 asks every exported signature for types);
# * every std exercise built with --emit-rimod and again with --use-rimod
#   answers the same (R-1, the consumer side): the output is compared, not
#   only the exit status, since a program linked against the wrong body
#   runs fine and answers differently;
# * a panic std raises names no site from its artifact either;
# * the front end reads every exercise's artifacts for Linux aarch64 and
#   x86_64 musl (a module's flag?(:darwin) branch declares other funs).
#
# The work runs ARTIFACT_JOBS at once (20 by default): about 440 jobs of
# 1-8 s each, some 2000 CPU seconds, so 8 took 270 s and 20 take ~100 s
# on minitest; the http scripts beside it in full.sh use little CPU. Exits non-zero if
# any check fails.
set -u
REPO="$(cd "$(dirname "$0")/../.." && pwd)"
export RIS="${RIS:-$REPO/bin/ris}"
# Each build gets two threads: by default an --emit-rimod build spins
# some 90 CPU s on futexes for 13 s of wall time, and 20 such jobs at
# once pushed std_http_exercise's job past its 60 s limit. Two threads
# build as fast alone and use a quarter of the CPU.
export RIS_BUILD_THREADS="${RIS_BUILD_THREADS:-2}"
mkdir -p "$REPO/test/cli/.work"
WORK="$(mktemp -d "$REPO/test/cli/.work/XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
export REPO WORK
JOBS="${ARTIFACT_JOBS:-20}"
status=0
# Every build below must cap its threads (see RIS_BUILD_THREADS).
if grep -n '"$RIS"'' build' "$0" | grep -v -e '--threads' -e "grep -n"; then
  echo "FAIL: a build above runs without --threads"
  status=1
fi

# Runs an r1 job's two programs and compares what they print.
run_r1() {
  local name="$1" work="$WORK/r1/$1"
  local s a
  if [ "$name" = std_http_exercise ]; then
    "$work/from-source" >"$work/source.out" 2>&1 &
    local pid=$!
    "$work/from-artifact" >"$work/artifact.out" 2>&1
    a=$?
    wait "$pid"
    s=$?
  else
    "$work/from-source" >"$work/source.out" 2>&1
    s=$?
    "$work/from-artifact" >"$work/artifact.out" 2>&1
    a=$?
  fi
  if [ "$s" -ne "$a" ]; then
    local out="$work/source.out"
    [ "$a" -ne 0 ] && out="$work/artifact.out"
    echo "unconsumable $name: exits $a from its artifacts and $s" \
      "from source; it ended: $(tail -n 3 "$out" | tr '\n' ' ' |
      cut -c1-200)"
    return
  fi
  # std_big prints timings and std_time the clock: for them the exit
  # status is the whole promise (each raises on its own assertions).
  case "$name" in std_big_exercise | std_time_exercise) return ;; esac
  if ! cmp -s "$work/source.out" "$work/artifact.out"; then
    echo "unconsumable $name: runs differently from its artifacts:" \
      "$(diff "$work/source.out" "$work/artifact.out" | sed -n 2p |
      cut -c1-140)"
  fi
}
export -f run_r1

# One unit of work, run by xargs: prints one line per failure only.
# doc NAME | r1 NAME | cross TARGET NAME
one() {
  local kind="$1"
  case "$kind" in
    doc)
      local name="$2" log="$WORK/doc_$2.txt"
      if [ "$name" = gc ]; then
        if "$RIS" doc "$REPO/src/std/gc.ri" >"$log" 2>&1 ||
            ! grep -qF "ris programs have no collector" "$log"; then
          echo "unpackaged gc: missing the tape migration refusal"
        fi
      elif ! "$RIS" doc "$REPO/src/std/$name.ri" >"$log" 2>&1; then
        echo "unpackaged $name: $(grep -m1 -E 'Error|BUG' "$log" |
          cut -c1-140)"
      fi ;;
    r1)
      local name="$2" source="$REPO/test/cli/$2.ri" work="$WORK/r1/$2"
      # Number crunchers run 30-40 s each unoptimised, twice past the
      # 60 s limit; a release build runs them in 7 (std_big_exercise.sh
      # builds release too).
      local mode=()
      case "$name" in
        std_big_exercise | std_bzip2_exercise | std_tar_exercise) mode=(--release) ;;
      esac
      mkdir -p "$work/mods"
      if ! (cd "$work" &&
          "$RIS" build --threads "$RIS_BUILD_THREADS" "${mode[@]}" --emit-rimod mods -o from-source "$source") \
          >"$work/emit.log" 2>&1; then
        local why
        why="$(grep -m1 -E 'Error|BUG' "$work/emit.log" | cut -c1-140)"
        [ -n "$why" ] || why="no Error line; it ended: $(tail -3 \
          "$work/emit.log" | tr '\n' ' ' | cut -c1-200)"
        echo "unconsumable $name: cannot write its artifacts: $why"
        return
      fi
      (cd "$work" && "$RIS" build --threads "$RIS_BUILD_THREADS" "${mode[@]}" --use-rimod mods -o from-artifact \
        "$source") >"$work/use.log" 2>&1
      local use=$?
      if [ "$use" -ne 0 ]; then
        local said
        said="$(grep -m1 -E 'Error|BUG|undefined' "$work/use.log")"
        [ -n "$said" ] || said="exits $use: $(tail -n 1 "$work/use.log")"
        echo "unconsumable $name: $(printf '%s' "$said" | cut -c1-140)"
        return
      fi
      # std_http waits on real timeouts, some 17 s a run, and std_acme
      # builds for 20 s: the two builds of each ($STAGED)
      # are one job (stage "build") and its two runs, side by side (its
      # servers take free ports), another after the queue (stage "run"),
      # or one job passes the 60 s limit under the gate's load.
      [ "${3:-}" = build ] && return
      run_r1 "$name"
    ;;
    r1run)
      run_r1 "$2" ;;
    cross)
      local target="$2" name="$3" source="$REPO/test/cli/$3.ri"
      local work="$WORK/cross/$2/$3"
      mkdir -p "$work/mods"
      if ! (cd "$work" && "$RIS" build --threads "$RIS_BUILD_THREADS" --no-codegen --target "$target" \
          --emit-rimod mods -o out "$source") >"$work/emit.log" 2>&1; then
        echo "unportable $target/$name: cannot write its artifacts:" \
          "$(grep -m1 -E 'Error|BUG' "$work/emit.log" | cut -c1-120)"
      elif ! (cd "$work" && "$RIS" build --threads "$RIS_BUILD_THREADS" --no-codegen --target "$target" \
          --use-rimod mods -o out2 "$source") >"$work/use.log" 2>&1; then
        echo "unportable $target/$name: $(grep -m1 -E 'Error|BUG' \
          "$work/use.log" | cut -c1-120)"
      fi ;;
  esac
}
export -f one

# Exercises whose builds and runs are two jobs.
STAGED="std_http_exercise std_acme_exercise"
# An exercise on exercises.sh's BROKEN list fails from source too: its
# artifacts prove nothing until it is fixed and taken off that list.
broken=" $(sed -n '/^declare -A BROKEN=(/,/^)/s/^ *\[\([a-z0-9_]*\)\.sh\].*/\1/p' \
  "$REPO/test/cli/exercises.sh" | tr '\n' ' ')"
{
  # The longest jobs (two builds, then real waits: 17 s in http, 5 in
  # acme) start first, before the queue fills the machine.
  for name in $STAGED; do echo "r1 $name build"; done
  for m in "$REPO"/src/std/*.ri; do echo "doc $(basename "$m" .ri)"; done
  for s in "$REPO"/test/cli/std_*_exercise.ri; do
    case "$broken" in *" $(basename "$s" .ri) "*) continue ;; esac
    case " $STAGED " in
      *" $(basename "$s" .ri) "*) ;;
      *) echo "r1 $(basename "$s" .ri)" ;;
    esac
    for t in aarch64-linux-gnu x86_64-linux-musl; do
      echo "cross $t $(basename "$s" .ri)"
    done
  done
# Keep diagnostics visible even if a worker outlasts the gate's limit.
} | xargs -P "$JOBS" -L1 bash -c '
  timeout -k 2 60 bash -c "one \"\$@\"" _ "$@"
  rc=$?
  if [ "$rc" -ne 0 ]; then
    echo "unconsumable $*: worker exited $rc (60 s limit)"
  fi
' _ | tee "$WORK/failures"
for name in $STAGED; do
  [ -x "$WORK/r1/$name/from-artifact" ] || continue
  timeout -k 2 60 bash -c 'one r1run "$1"' _ "$name" ||
    echo "unconsumable r1run $name: exited $? (60 s limit)" &
done | tee -a "$WORK/failures"

for kind in unpackaged unconsumable unportable; do
  grep "^$kind " "$WORK/failures" | sed 's/^[a-z]* /  /'
done
if [ -s "$WORK/failures" ]; then
  echo "FAIL: $(wc -l <"$WORK/failures") modules or exercises fail" \
    "from their artifacts"
  status=1
else
  echo "  every std module writes its artifact; every exercise answers"
  echo "  the same from its artifacts, also on Linux aarch64 and musl"
fi

# A panic the library raises prints no site, and from artifacts
# `Deque#pop` of an empty deque once printed `at mods/std/deque.rimod:297`.
site="$WORK/panic_site"
mkdir -p "$site/mods"
printf 'import std/deque::{Deque}\n\nvalues = Deque(Int32).new\nvalues.pop\n' >"$site/pop.ri"
if (cd "$site" && "$RIS" build --threads "$RIS_BUILD_THREADS" --emit-rimod mods -o from-source pop.ri &&
    "$RIS" build --threads "$RIS_BUILD_THREADS" --use-rimod mods -o from-artifact pop.ri) \
    >"$site/build.log" 2>&1; then
  "$site/from-source" >"$site/source.out" 2>&1
  "$site/from-artifact" >"$site/artifact.out" 2>&1
  if [ "$(head -1 "$site/source.out")" != \
      "$(head -1 "$site/artifact.out")" ] ||
      grep -q '^  at ' "$site/artifact.out"; then
    echo "  FAIL: from artifacts the panic reads"
    sed -n '1,4p' "$site/artifact.out" | sed 's/^/    /'
    status=1
  else
    echo "  a panic prints the same from artifacts:" \
      "$(head -1 "$site/artifact.out")"
  fi
else
  echo "  FAIL: panic site did not build: $(grep -m1 -E 'Error|BUG' \
    "$site/build.log" | cut -c1-140)"
  status=1
fi
exit $status
