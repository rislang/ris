#!/usr/bin/env bash
# Runs every test/cli/*_exercise.sh, at most JOBS at once (one per two CPUs),
# and fails if any fails. A script on BROKEN still runs: its failure is
# reported as known-broken, and its pass fails the gate until it is taken
# off the list.
#
#   test/cli/exercises.sh [name_exercise.sh ...]
set -u
REPO="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$REPO" || exit 2
cpus=$(nproc 2>/dev/null || getconf _NPROCESSORS_ONLN 2>/dev/null ||
  sysctl -n hw.ncpu 2>/dev/null || echo 4)
[ "$cpus" -gt 32 ] && cpus=32
JOBS="${JOBS:-$(((cpus + 1) / 2))}"
# Every exercise gets the same 60 s (AGENTS.md, Time budget): one over it
# fails with its name and time. A slow exercise is a bug to fix, never a
# longer limit; EXERCISE_TIMEOUT may only lower it (the runner's test).
LIMIT="${EXERCISE_TIMEOUT:-60}"
# The whole run's bound: past it the runner names the scripts and proofs
# still running, stops them and fails, so a hang never eats a CI job's
# limit silently. 0 turns it off.
TOTAL="${EXERCISES_TOTAL:-1500}"

# Exercises failing on a real std bug, each with its TODO.md reason
# (item "test/cli/exercises.sh runs every exercise").
T="TODO.md 1, exercises.sh item"
declare -A BROKEN=(
  [std_autocert_exercise.sh]="$T: autocert_view returns scratch"
  [std_exercise.sh]="$T: LibPipe in std/io, gc artifact, list mutations"
  [std_fuzz_exercise.sh]="$T: rotted program"
  [std_iterator_exercise.sh]="$T: checker refuses iterator.ri:231"
  [std_router_exercise.sh]="$T: opaque handler Proc"
  [std_tls_exercise.sh]="$T: program keeps growing values"
  [std_uri_exercise.sh]="$T: URI#user= stores setter text"
  [std_zip_exercise.sh]="$T: checker refuses zip.ri:535"
)
# Known broken scripts whose failure takes the machine with it on
# darwin: not run there, reported as broken until their TODO item is
# fixed. std_text_scale was one (233,016 Arrays of 128 MiB each stalled
# a 3-CPU shard past 300 s); it now keeps 3,641 and bounds its mappings.
declare -A DARWIN_HOG=()
case "$JOBS" in
  [1-9]|1[0-6]) ;;
  *) echo "exercises: JOBS must be between 1 and 16" >&2; exit 2 ;;
esac
if ! [[ "$LIMIT" =~ ^[1-9][0-9]*$ ]] || [ "$LIMIT" -gt 60 ]; then
  echo "exercises: EXERCISE_TIMEOUT must be 1 to 60 seconds" >&2
  exit 2
fi
case "${RIS:-}" in ""|/*|[A-Za-z]:/*) ;; *) RIS="$REPO/$RIS" ;; esac
export RIS="${RIS:-$REPO/bin/ris}"
# An unoptimised compiler runs the tape checks ten times slower, and
# some exercises may run past their limit: say so up front.
if "$RIS" --version 2>&1 | grep -q "not built in release mode"; then
  echo "exercises: note: $RIS is not a release build (make ris release=1)"
fi
LOGS="${EXERCISE_LOGS:-$(mktemp -d)}"
mkdir -p "$LOGS" || exit 2
LOGS="$(cd "$LOGS" && pwd)"

# A build borrows a second CPU for codegen only if a slot is free.
# Otherwise each build asks for eight threads outside the CPU budget.
# Other verbs and the caller's explicit --threads argument pass through.
compiler=$RIS
RIS="$LOGS/ris-worker"
{
  printf '#!/usr/bin/env bash\ncompiler=%q\n' "$compiler"
  cat <<'SH'
case "${1:-}" in
  build|run)
    verb=$1; shift
    threads=1
    RIS_WORKER_SLOT=""
    if declare -F worker_try_take >/dev/null && worker_try_take; then
      threads=2
      trap worker_give EXIT
    fi
    "$compiler" "$verb" --threads "$threads" "$@"
    exit $? ;;
  *) exec "$compiler" "$@" ;;
esac
SH
} > "$RIS"
chmod +x "$RIS" || exit 2
export RIS

if [ $# -gt 0 ]; then
  scripts=("$@")
else
  scripts=()
  for f in test/cli/*_exercise.sh; do scripts+=("$(basename "$f")"); done
fi
# RIS_EXERCISES_SHARD=k/n keeps every n-th script from the k-th: a CI
# shard of check.sh runs its part (check_parallel.py).
if [ -n "${RIS_EXERCISES_SHARD:-}" ]; then
  if ! [[ "$RIS_EXERCISES_SHARD" =~ ^([1-9][0-9]*)/([1-9][0-9]*)$ ]] ||
      [ "${BASH_REMATCH[1]}" -gt "${BASH_REMATCH[2]}" ]; then
    echo "exercises: RIS_EXERCISES_SHARD must be k/n, 1 <= k <= n" >&2
    exit 2
  fi
  k=${BASH_REMATCH[1]} n=${BASH_REMATCH[2]} part=()
  for i in "${!scripts[@]}"; do
    [ $((i % n)) -eq $((k - 1)) ] && part+=("${scripts[$i]}")
  done
  scripts=("${part[@]}")
fi
for s in "${scripts[@]}"; do
  if [[ "$s" == */* || "$s" != *_exercise.sh || ! -f "test/cli/$s" ]]; then
    echo "exercises: unknown exercise: $s" >&2
    exit 2
  fi
  rm -f "$LOGS/$s.rc"
done

# One compiler cache for every script: a build reuses what another script
# built (macro helpers, link templates). The compiler locks a directory
# while it builds there, so scripts can share it.
# check.sh passes its own shared cache; alone, the runner keeps one.
CACHE="${RIS_CACHE_DIR:-$REPO/.build/check-cache}"
mkdir -p "$CACHE" || exit 2
case "$(uname -s)" in
  MINGW*|MSYS*|CYGWIN*|Windows_NT) export RIS_CACHE_DIR="$(cygpath -m "$CACHE")" ;;
  *) export RIS_CACHE_DIR="$CACHE" ;;
esac
# Keep every program's directory: at the default ten, builds evict
# each other and compile cold.
export RIS_CACHE_KEEP="${RIS_CACHE_KEEP:-1000}"
# A --release build codegens one unit per type on every thread, and the
# cache's object store hands each program the std objects another one
# optimised (Compiler#object_store): one module per program took 43 s of
# a cold 4-core CI shard's 60 s for std_acme and std_websocket.
export RIS_RELEASE_SPLIT="${RIS_RELEASE_SPLIT:-1}"
# A script can use two independent steps; only active work takes slots.
export PAR_JOBS="${PAR_JOBS:-2}"
# std_exercise.sh would run every std exercise again (std_siblings.sh):
# this runner already runs each of them.
export STD_SIBLINGS=0
export RIS_SHARE_EXERCISE=1

# Mutation proofs (a broken copy of a module must fail its exercise):
# RIS_PROOFS=all runs every one (full.sh, and this runner alone);
# RIS_PROOFS=changed, the quick gate's, runs only those of an exercise
# whose script or module differs from main (git diff main, untracked too).
# The others export RIS_SKIP_PROOFS=1, which their proof helpers obey.
# RIS_PROOFS=unchanged runs, with their proofs, just the exercises the
# quick gate ran without them (full.sh). RIS_PROOFS=none runs none: CI's
# check shards, whose proofs the proofs jobs run, so a shard's time does
# not depend on what a push touched.
PROOFS="${RIS_PROOFS:-all}"
case "$PROOFS" in
  all|changed|unchanged|none) ;;
  *) echo "exercises: RIS_PROOFS must be all, changed, unchanged or none" >&2
     exit 2 ;;
esac
# RIS_PROOFS_BASE names another base than main (a mirror whose main
# lags, say).
BASE="${RIS_PROOFS_BASE:-main}"
changed=""
if [ "$PROOFS" = changed ] || [ "$PROOFS" = unchanged ]; then
  if ! changed=$( { git diff --name-only "$BASE" -- &&
      git ls-files --others --exclude-standard; } 2>/dev/null); then
    echo "exercises: no git diff against $BASE; running every proof"
    PROOFS=all
  fi
fi
# proofs_needed <script>: does a file the exercise proves differ from main?
# Its own files, its std module (std_X: src/std/X.ri and src/std/X/), and
# every src/ris or src/std path its script names; a script that patches
# src/ris through a variable depends on all of src/ris. A bare src/std/
# (a RIS_PATH beside a patched copy) names no module: 17 scripts write it,
# and one std change ran all their proofs.
proofs_needed() {
  local s="$1" stem="${1%_exercise.sh}" deps f d
  [ "$PROOFS" = all ] && return 0
  deps=$(grep -oE 'src/(ris|std)/[A-Za-z0-9_/]*(\.ri)?' "test/cli/$s" |
    sort -u)
  deps+=$'\n'"test/cli/${stem}_exercise."
  case "$stem" in
    std_*) deps+=$'\n'"src/std/${stem#std_}.ri"$'\n'"src/std/${stem#std_}/" ;;
  esac
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    while IFS= read -r d; do
      case "$d" in ""|src/std/) continue ;; esac
      case "$f" in "$d"*) return 0 ;; esac
    done <<<"$deps"
  done <<<"$changed"
  return 1
}

if [ "$PROOFS" = unchanged ]; then
  kept=()
  for s in "${scripts[@]}"; do
    proofs_needed "$s" || kept+=("$s")
  done
  scripts=("${kept[@]}")
  [ ${#scripts[@]} -gt 0 ] || { echo "PASS: no unchanged exercises"; exit 0; }
fi

# Longest first, by the last run's times (unknown ones first of all):
# in name order the slow std_w*/std_x* scripts started last and ran
# alone at the end.
TIMES="$CACHE/exercise-times"
if [ -f "$TIMES" ]; then
  ordered=()
  while read -r _ s; do ordered+=("$s"); done < <(
    for s in "${scripts[@]}"; do
      t=$(awk -v s="$s" '$2 == s { print $1 }' "$TIMES")
      echo "${t:-999} $s"
    done | sort -rn)
  scripts=("${ordered[@]}")
fi

# Each mutation proof is a job of its own (lib/proof_jobs.sh): a script
# writes its proofs down, and they run after it, each with the same
# limit, on PROOF_JOBS cores (CPUs, at most 32) shared with the scripts.
. "$REPO/test/cli/lib/proof_jobs.sh"
export -f proof_defer proof_job
. "$REPO/test/cli/lib/worker_pool.sh"
export -f worker_take worker_try_take worker_give worker_cleanup
# The default is the machine's CPUs, at most 32: on a 4-CPU runner 16
# overcommitted it fourfold and sound scripts ran past their 60 s.
[ "$cpus" -lt "$PAR_JOBS" ] && cpus=$PAR_JOBS
PROOF_JOBS="${PROOF_JOBS:-$cpus}"
if ! [[ "$PROOF_JOBS" =~ ^[1-9][0-9]*$ ]] || [ "$PROOF_JOBS" -gt 32 ]; then
  echo "exercises: PROOF_JOBS must be between 1 and 32" >&2
  exit 2
fi
# Beside the scripts' WORK (test/cli/.work), so a job's copy of it is
# hard links.
mkdir -p "$REPO/test/cli/.work" || exit 2
JOBDIR="$(mktemp -d "$REPO/test/cli/.work/proofs.XXXXXX")" || exit 2
export JOBDIR
export RIS_WORKER_POOL="$JOBDIR/workers" RIS_WORKER_SLOTS="$PROOF_JOBS"
mkdir -p "$RIS_WORKER_POOL" || exit 2
trap 'rm -rf "$JOBDIR"' EXIT

# A script's own `timeout` (`timeout 300 "$RIS" build ...`) would make a
# process group of its own, out of reach of the job's timeout below: a
# job killed at its limit left that build running, writing into the WORK
# its trap was deleting ("rm: ... Directory not empty") and taking a core
# from the jobs after it. Inside a job every timeout stays in the job's
# group (--foreground), so the job's limit ends all of it.
timeout() { command timeout --foreground "$@"; }
export -f timeout

# One scheduler for both: a script takes PAR_JOBS cores, a proof job one,
# PROOF_JOBS cores in all and at most JOBS scripts at once. Scripts go
# first, longest first; a script's proofs join the queue when it ends, so
# the cores stay busy while the last scripts run.
run_script() { # run_script <script> <skip>
  local s="$1"
  RIS_SKIP_PROOFS=""; [ "$2" = 1 ] && RIS_SKIP_PROOFS=1
  export RIS_SKIP_PROOFS
  export RIS_PROOF_JOBS="$JOBDIR/${s%.sh}"
  export RIS_WORKER_JOB="script-$BASHPID" RIS_WORKER_SLOT=""
  worker_take
  local t0=$(date +%s)
  if [ "$(uname -s)" = Darwin ] && [ -n "${DARWIN_HOG[$s]:-}" ] &&
     [ -n "${BROKEN[$s]:-}" ]; then
    echo "not run on darwin: its known failure stalls the machine" >"$LOGS/$s.log"
    echo "125 0" >"$LOGS/$s.rc"
    worker_cleanup
    return
  fi
  run_limited bash "test/cli/$s" >"$LOGS/$s.log" 2>&1
  local rc=$?
  echo "$rc $(( $(date +%s) - t0 ))" >"$LOGS/$s.rc"
}
run_proof() { # run_proof <job dir>
  export RIS_WORKER_JOB="proof-$BASHPID" RIS_WORKER_SLOT=""
  worker_take
  local j="$1" t0=$(date +%s)
  run_limited bash -c 'proof_job "$1"' _ "$j" >"$j.log" 2>&1
  local rc=$?
  echo "$rc $(( $(date +%s) - t0 ))" >"$j.rc"
  # A job past its limit leaves its copy of WORK behind.
  if [ -f "$j/work" ]; then
    chmod -R u+rwx "$(<"$j/work")" 2>/dev/null
    rm -rf "$(<"$j/work")"
  fi
  rm -rf "$j/cache"
}
run_limited() {
  command timeout -k 10 "$LIMIT" "$@" &
  local pid=$! rc
  wait "$pid"; rc=$?
  # The monitored shell can exit on TERM before a child does. End the
  # whole group even then, before returning its CPU slots to the pool.
  kill -KILL -- "-$pid" 2>/dev/null || true
  worker_cleanup
  return "$rc"
}
start=$(date +%s)
# Killed at the gate's limit (check_parallel.py sends TERM first): the
# scripts and proofs still running, by name, or a CI log shows only that
# the whole runner timed out.
report_running() {
  local f
  echo "    exercises: stopped after $(( $(date +%s) - start ))s; finished:"
  for f in "$LOGS"/*.rc; do
    [ -f "$f" ] || continue
    read -r _ secs <"$f" && echo "      ${secs}s ${f##*/}"
  done | sort -k1,1nr | sed 's/\.rc$//'
  echo "    still running:"
  local pid kind what
  for pid in "${!running[@]}"; do
    read -r kind what <<<"${running[$pid]}"
    if [ "$kind" = s ]; then
      echo "    $what"; tail -3 "$LOGS/$what.log" 2>/dev/null | sed 's/^/      /'
    else
      echo "    proof $(cat "$what/label" 2>/dev/null) ($what)"
      tail -3 "$what.log" 2>/dev/null | sed 's/^/      /'
    fi
  done
}
kill_tree() { # kill_tree <pid>: the process and all below it
  local c
  for c in $(pgrep -P "$1" 2>/dev/null); do kill_tree "$c"; done
  kill -KILL "$1" 2>/dev/null
}
stop_running() {
  local pid
  for pid in "${!running[@]}"; do kill_tree "$pid"; done
}
on_term() { report_running; stop_running; exit 143; }
trap on_term TERM
queue=("${scripts[@]}")
jobs=()
pending=()
declare -A running=()
used=0
scripts_running=0
scripts_left=${#scripts[@]}
scripts_took=0
while [ ${#queue[@]} -gt 0 ] || [ ${#pending[@]} -gt 0 ] ||
      [ ${#running[@]} -gt 0 ]; do
  while true; do
    # A script starts while a core is free: on macOS's 3 CPUs "all
    # PAR_JOBS cores free" ran one script at a time, and a shard's
    # scripts took past the block's 300 s (run 47872645302).
    if [ ${#queue[@]} -gt 0 ] && [ "$scripts_running" -lt "$JOBS" ] &&
       [ "$used" -lt "$PROOF_JOBS" ]; then
      s="${queue[0]}"; queue=("${queue[@]:1}")
      skip=0
      [ "$PROOFS" = changed ] && ! proofs_needed "$s" && skip=1
      [ "$PROOFS" = none ] && skip=1
      run_script "$s" "$skip" &
      running[$!]="s $s"
      used=$((used + PAR_JOBS)); scripts_running=$((scripts_running + 1))
    elif [ ${#pending[@]} -gt 0 ] && [ "$used" -lt "$PROOF_JOBS" ] &&
         { [ ${#queue[@]} -eq 0 ] || [ "$scripts_running" -ge "$JOBS" ]; }; then
      j="${pending[0]}"; pending=("${pending[@]:1}")
      run_proof "$j" &
      running[$!]="j $j"
      used=$((used + 1))
    else
      break
    fi
  done
  sleep 0.2
  if [ "$TOTAL" -gt 0 ] && [ $(( $(date +%s) - start )) -ge "$TOTAL" ]; then
    echo "FAILED   the run, over its ${TOTAL}s bound (EXERCISES_TOTAL)"
    report_running; stop_running; exit 124
  fi
  for pid in "${!running[@]}"; do
    kill -0 "$pid" 2>/dev/null && continue
    wait "$pid" 2>/dev/null
    read -r kind what <<<"${running[$pid]}"
    unset "running[$pid]"
    if [ "$kind" = s ]; then
      used=$((used - PAR_JOBS)); scripts_running=$((scripts_running - 1))
      scripts_left=$((scripts_left - 1))
      [ "$scripts_left" -gt 0 ] || scripts_took=$(( $(date +%s) - start ))
      for j in "$JOBDIR/${what%.sh}"/*/; do
        [ -f "$j/call" ] || continue
        jobs+=("${j%/}"); pending+=("${j%/}")
      done
    else
      used=$((used - 1))
    fi
  done
done

status=0
# A failed script's first FAIL lines, then its tail: the tail alone can
# be all passing lines (a CI log keeps no more), which hid the failure.
# A panic line is often a refusal the script expects: the lines that say
# a check failed come first, panics only when there are none.
show_failure() {
  { grep -m8 -E 'FAIL|ASSERTION|did not|MISSING|[Mm]issing|PASSED|not formatted|exited [1-9]|expected|Error|disagree|no python3|otherwise|but not|was accepted|without saying|build failed' "$1" ||
      grep -m6 -E 'panic:' "$1"; } | grep -v '^ *ok ' |
    sed 's/^/    first: /' | cut -c1-240
  # What a disagreement or a diff names (std_toml's records, a release
  # build printing otherwise, std_mail's messages Python reads otherwise):
  # the count alone did not say which.
  { grep -m6 -E '^    [<>] ' "$1"; grep -m6 -E '^ *record [0-9]' "$1"
    grep -m9 -E '^  message [0-9]+:|^    (python|iyi) |of [0-9]+ messages' "$1"
    grep -A14 -m1 -E '^  python [0-9.]+, message [0-9]+ head:' "$1"; } | sed 's/^/    which: /' | cut -c1-240
  tail -15 "$1" | sed 's/^/    /'
}

passed=0
failed=0
known=0
for s in "${scripts[@]}"; do
  read -r rc secs <"$LOGS/$s.rc" || { rc=255; secs=0; }
  if [ "$rc" -eq 124 ] || [ "$rc" -eq 137 ]; then
    failed=$((failed + 1))
    echo "FAILED   $s (timed out, ${secs}s): $LOGS/$s.log"
    show_failure "$LOGS/$s.log"
    status=1
  elif [ -n "${BROKEN[$s]:-}" ]; then
    if [ "$rc" -eq 0 ]; then
      failed=$((failed + 1))
      echo "FAILED   $s passes now: remove it from BROKEN"
      status=1
    else
      known=$((known + 1))
      echo "broken   $s (exit $rc, ${secs}s): ${BROKEN[$s]}"
    fi
  elif [ "$rc" -eq 0 ]; then
    passed=$((passed + 1))
    echo "ok       $s (${secs}s)"
  else
    failed=$((failed + 1))
    [ "$rc" -eq 124 ] && why="timed out" || why="exit $rc"
    echo "FAILED   $s ($why, ${secs}s): $LOGS/$s.log"
    show_failure "$LOGS/$s.log"
    status=1
  fi
done
proofs=0
proofs_failed=0
for j in "${jobs[@]}"; do
  proofs=$((proofs + 1))
  read -r rc secs <"$j.rc" || { rc=255; secs=0; }
  [ "$rc" -eq 0 ] && continue
  s="$(basename "$(dirname "$j")").sh"
  label="$(<"$j/label")"
  [ "$rc" -eq 124 ] || [ "$rc" -eq 137 ] && why="timed out" || why="exit $rc"
  if [ -n "${BROKEN[$s]:-}" ]; then
    echo "broken   $s proof \"$label\" ($why, ${secs}s): ${BROKEN[$s]}"
    continue
  fi
  proofs_failed=$((proofs_failed + 1))
  mkdir -p "$LOGS/proofs"
  cp "$j.log" "$LOGS/proofs/${s%.sh}.$(basename "$j").log"
  echo "FAILED   $s proof \"$label\" ($why, ${secs}s):" \
    "$LOGS/proofs/${s%.sh}.$(basename "$j").log"
  tail -5 "$j.log" | sed 's/^/    /'
  status=1
done
for j in "${jobs[@]}"; do
  read -r rc secs <"$j.rc" &&
    echo "$secs $(basename "$(dirname "$j")") \"$(<"$j/label")\""
done | sort -rn | head -3 | while read -r secs rest; do
  echo "slowest  proof $rest ${secs}s"
done
for s in "${scripts[@]}"; do
  read -r rc secs <"$LOGS/$s.rc" && echo "$secs $s"
done | sort -rn | head -5 | while read -r secs s; do
  echo "slowest  $s ${secs}s"
done
# Every proof's time, slowest first, for the one who shortens them.
for j in "${jobs[@]}"; do
  read -r rc secs <"$j.rc" &&
    echo "$secs $(basename "$(dirname "$j")") $(<"$j/label")"
done | sort -rn >"$CACHE/proof-times" 2>/dev/null
# Keep this run's times for the next run's order (other scripts' too).
{
  for s in "${scripts[@]}"; do
    read -r rc secs <"$LOGS/$s.rc" && echo "$secs $s"
  done
  [ ! -f "$TIMES" ] || grep -v -F -f <(printf ' %s\n' "${scripts[@]}") "$TIMES"
} >"$TIMES.new" 2>/dev/null && mv "$TIMES.new" "$TIMES"
echo "exercises: ${#scripts[@]} scripts in ${scripts_took}s" \
  "($passed passed, $known known-broken, $failed failed)," \
  "$proofs proofs ($proofs_failed failed), $(( $(date +%s) - start ))s in all"
exit $status
