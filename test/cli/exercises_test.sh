#!/usr/bin/env bash
# Runner regressions use tiny scripts, without invoking the compiler.
set -euo pipefail
# The runner's own settings must not leak in from a gate run.
unset RIS_PROOFS RIS_PROOFS_BASE RIS_CACHE_DIR RIS_EXERCISES_SHARD \
  RIS_CHECK_SHARD EXERCISE_TIMEOUT JOBS PROOF_JOBS
repo=$(cd "$(dirname "$0")/../.." && pwd)
bash "$repo/test/cli/worker_pool_test.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/test/cli" "$work/bin"
cp "$repo/test/cli/exercises.sh" "$work/test/cli/"
mkdir -p "$work/test/cli/lib"
cp "$repo/test/cli/lib/proof_jobs.sh" "$work/test/cli/lib/"
cp "$repo/test/cli/lib/worker_pool.sh" "$work/test/cli/lib/"
printf '#!/bin/sh\necho ris-test\n' > "$work/bin/ris"
chmod +x "$work/bin/ris"
printf '#!/bin/sh\nsleep 2\nexit 1\n' \
  > "$work/test/cli/std_big_exercise.sh"
if RIS="$work/bin/ris" EXERCISE_LOGS="$work/logs" \
    EXERCISE_TIMEOUT=1 bash "$work/test/cli/exercises.sh" \
    std_big_exercise.sh > "$work/out" 2>&1; then
  echo 'FAILED: a known-broken exercise timeout passed the gate'
  exit 1
fi
grep -Eq '^FAILED +std_big_exercise.sh \(timed out, [1-9][0-9]*s\)' \
  "$work/out"

# A job past its limit ends with all it started: a script's own timeout
# (`timeout 300 ris build`) used to make a process group the job's
# timeout did not reach, and the build ran on, writing into the WORK
# being deleted. The marker file names the orphan if one outlives the job.
{
  printf '#!/usr/bin/env bash\ntimeout 30 bash -c '
  printf '%q\n' "trap '' TERM; sleep 3; touch \"$work/orphan\""
} > "$work/test/cli/std_big_exercise.sh"
RIS="$work/bin/ris" EXERCISE_LOGS="$work/logs" EXERCISE_TIMEOUT=1 \
  bash "$work/test/cli/exercises.sh" std_big_exercise.sh >/dev/null 2>&1 || true
sleep 4
if [ -e "$work/orphan" ]; then
  echo "FAILED: a timed-out job's inner timeout outlived the job"
  exit 1
fi

# Proof selection: the quick gate (RIS_PROOFS=changed) skips the proofs
# of an exercise whose module equals main's; full.sh's pass
# (RIS_PROOFS=unchanged) runs just those, with proofs.
rm -f "$work/test/cli/std_big_exercise.sh"
mkdir -p "$work/src/std"
for m in aaa bbb; do
  echo "# $m" > "$work/src/std/$m.ri"
  printf '#!/bin/sh\necho "skip=${RIS_SKIP_PROOFS:-}"\n' \
    > "$work/test/cli/std_${m}_exercise.sh"
done
git -C "$work" init -q -b main
git -C "$work" add -A
git -C "$work" -c user.name=t -c user.email=t@t commit -qm base
echo "# changed" >> "$work/src/std/aaa.ri"
RIS="$work/bin/ris" EXERCISE_LOGS="$work/logs2" RIS_PROOFS=changed \
  bash "$work/test/cli/exercises.sh" > "$work/out2" 2>&1 || { cat "$work/out2"; exit 1; }
grep -qx 'skip=' "$work/logs2/std_aaa_exercise.sh.log" ||
  { echo 'FAILED: a changed module lost its proofs'; exit 1; }
grep -qx 'skip=1' "$work/logs2/std_bbb_exercise.sh.log" ||
  { echo 'FAILED: an unchanged module ran its proofs'
    head -5 "$work/out2"; git -C "$work" status --short | head; exit 1; }
RIS="$work/bin/ris" EXERCISE_LOGS="$work/logs3" RIS_PROOFS=unchanged \
  bash "$work/test/cli/exercises.sh" > "$work/out3" 2>&1
[ ! -e "$work/logs3/std_aaa_exercise.sh.log" ] &&
  grep -qx 'skip=' "$work/logs3/std_bbb_exercise.sh.log" ||
  { echo 'FAILED: RIS_PROOFS=unchanged ran the wrong proofs'; exit 1; }
# Order: the last run's slowest script starts first, and the run
# writes its times for the next.
mkdir -p "$work/.build/check-cache"
printf '1 std_aaa_exercise.sh\n5 std_bbb_exercise.sh\n' \
  > "$work/.build/check-cache/exercise-times"
RIS="$work/bin/ris" EXERCISE_LOGS="$work/logs4" JOBS=1 \
  bash "$work/test/cli/exercises.sh" > "$work/out4" 2>&1
grep -E '^ok ' "$work/out4" | awk '{ print $2 }' | tr '\n' ' ' |
  grep -qx 'std_bbb_exercise.sh std_aaa_exercise.sh ' ||
  { echo 'FAILED: the slowest exercise did not start first'; exit 1; }
grep -q ' std_aaa_exercise.sh$' "$work/.build/check-cache/exercise-times" ||
  { echo 'FAILED: the run kept no times'; exit 1; }

# Proof jobs (lib/proof_jobs.sh): each proof runs after the script, on
# the variables and WORK the script had when it asked, with a limit of
# its own; one that fails, or runs past the limit, fails the run by name.
rm -f "$work/test/cli/std_aaa_exercise.sh" "$work/test/cli/std_bbb_exercise.sh"
cat > "$work/test/cli/std_ccc_exercise.sh" <<'SH'
#!/usr/bin/env bash
set -u
WORK=$(mktemp -d "$(dirname "$0")/.work/XXXXXX")
trap 'rm -rf "$WORK"' EXIT
status=0
seen=before
echo before > "$WORK/state"
broken() {
  proof_defer "${FUNCNAME[0]}" "$@" 2>/dev/null && return 0 # proof_jobs.sh
  local label="$1" how="$2"
  local owner pid
  read -r owner pid < "$RIS_WORKER_SLOT"
  if [[ "$RIS_WORKER_JOB" != proof-* ]] ||
      [ "$owner" != "$RIS_WORKER_JOB" ]; then
    echo "$label: lost its proof CPU slot: $RIS_WORKER_JOB ($owner)"
    status=1; return
  fi
  if [ "$(cat "$WORK/state")" != before ] || [ "$seen" != before ]; then
    echo "$label: lost its state"; status=1; return
  fi
  echo after > "$WORK/state"
  case "$how" in
    fail) echo "$label: the exercise PASSED on a broken module"; status=1 ;;
    slow) sleep 5 ;;
    # Work left running, unjudged (std_http's mutate before
    # proof_job_end): the job fails instead of passing at once.
    background) ( sleep 1; echo late > "$WORK/late" ) & ;;
    *) echo "$label: caught" ;;
  esac
}
broken "one" ok
broken "two" fail
broken "three" slow
broken "four" ok
broken "five" background
seen=after
echo after > "$WORK/state"
SH
t0=$(date +%s)
if RIS="$work/bin/ris" EXERCISE_LOGS="$work/logs5" EXERCISE_TIMEOUT=2 \
    bash "$work/test/cli/exercises.sh" std_ccc_exercise.sh \
    > "$work/out5" 2>&1; then
  cat "$work/out5"; echo 'FAILED: failing proof jobs passed the run'; exit 1
fi
grep -q '^ok  *std_ccc_exercise.sh' "$work/out5" &&
  grep -q '^FAILED  *std_ccc_exercise.sh proof "two" (exit' "$work/out5" &&
  grep -q '^FAILED  *std_ccc_exercise.sh proof "three" (timed out' \
    "$work/out5" &&
  grep -q '^FAILED  *std_ccc_exercise.sh proof "five" (exit' "$work/out5" &&
  grep -q 'proof left work running' "$work/out5" &&
  ! grep -q 'proof "one"\|proof "four"\|lost its state' "$work/out5" &&
  grep -q '5 proofs (3 failed)' "$work/out5" ||
  { cat "$work/out5"; echo 'FAILED: proof jobs misreported'; exit 1; }
[ $(( $(date +%s) - t0 )) -lt 15 ] ||
  { echo 'FAILED: proof jobs did not run at once'; exit 1; }
[ -z "$(ls -A "$work/test/cli/.work" 2>/dev/null)" ] ||
  { echo 'FAILED: proof jobs left their copies'; exit 1; }
# A finished job's private cache (seed_cache) goes when it ends: kept to
# the run's end, std_http's 130 jobs held 8 GB of a runner's disk.
cat > "$work/test/cli/std_fff_exercise.sh" <<'SH'
#!/usr/bin/env bash
set -u
WORK=$(mktemp -d "$(dirname "$0")/.work/XXXXXX")
trap 'rm -rf "$WORK"' EXIT
status=0
seed_cache() { mkdir -p "$1" && echo object > "$1/o"; }
cached() {
  proof_defer "${FUNCNAME[0]}" "$@" 2>/dev/null && return 0 # proof_jobs.sh
  local n
  n=$(find "$JOBDIR" -type d -name cache | wc -l)
  [ "$n" -eq 1 ] || { echo "$1: $n caches held"; status=1; }
}
cached one
cached two
cached three
SH
RIS="$work/bin/ris" EXERCISE_LOGS="$work/logs7" PROOF_JOBS=1 \
  bash "$work/test/cli/exercises.sh" std_fff_exercise.sh \
  > "$work/out7" 2>&1 ||
  { cat "$work/out7"; echo 'FAILED: finished jobs kept their caches'; exit 1; }
rm -f "$work/test/cli/std_fff_exercise.sh"
# On 3 CPUs (macOS's runner) two scripts of PAR_JOBS=2 run at once: the
# runner used to wait for both cores and ran a shard's scripts one by one.
rm -f "$work/test/cli/std_ccc_exercise.sh"
for m in ddd eee; do
  printf '#!/bin/sh\nsleep 2\n' > "$work/test/cli/std_${m}_exercise.sh"
done
t0=$(date +%s)
RIS="$work/bin/ris" EXERCISE_LOGS="$work/logs6" PROOF_JOBS=3 \
  bash "$work/test/cli/exercises.sh" std_ddd_exercise.sh std_eee_exercise.sh \
  > "$work/out6" 2>&1 || { cat "$work/out6"; exit 1; }
[ $(( $(date +%s) - t0 )) -lt 4 ] ||
  { echo 'FAILED: on 3 cores scripts ran one at a time'; exit 1; }

# The run's own bound (EXERCISES_TOTAL): past it the runner names what
# still runs, ends it and fails, so a hang never waits out a CI job.
printf '#!/bin/sh\necho stuck here\nsleep 30\n' \
  > "$work/test/cli/std_ddd_exercise.sh"
t0=$(date +%s)
if RIS="$work/bin/ris" EXERCISE_LOGS="$work/logs7" EXERCISES_TOTAL=2 \
    bash "$work/test/cli/exercises.sh" std_ddd_exercise.sh std_eee_exercise.sh \
    > "$work/out7" 2>&1; then
  cat "$work/out7"; echo 'FAILED: a run past its bound passed'; exit 1
fi
[ $(( $(date +%s) - t0 )) -lt 8 ] &&
  grep -q "over its 2s bound" "$work/out7" &&
  grep -A3 'still running:' "$work/out7" | grep -q 'std_ddd_exercise.sh' &&
  grep -q 'stuck here' "$work/out7" ||
  { cat "$work/out7"; echo 'FAILED: the run bound did not name the hang'
    exit 1; }
rm -f "$work/test/cli/std_ddd_exercise.sh" "$work/test/cli/std_eee_exercise.sh"
# bash 5.2's declare -f, which proof_defer writes a job's functions
# with, moves a `then` into the heredoc of an if/elif/while condition
# when the condition is not a function's first command. Such a
# condition is braced: `if ! { cmd <<X` ... `X` `}; then`.
# Each condition line is read with its continuation lines.
bad=$(awk '
  /^[ \t]*(if|elif|while|until) / &&
      !/^[ \t]*(if|elif|while|until) (! )?\{/ {
    c = $0; l = FNR
    while (c ~ /\\$/ && (getline nx) > 0) c = c "\n" nx
    t = c; gsub(/<<</, "", t)
    if (t ~ /<<-?[\047"]?[A-Za-z_]/ && t !~ /<< /)
      print FILENAME ":" l ": " c
  }' "$repo"/test/cli/*.sh "$repo"/test/cli/lib/*.sh)
if [ -n "$bad" ]; then
  echo "FAILED: a heredoc in a condition needs braces: if ! { cmd <<X"
  echo "$bad"
  exit 1
fi
# Two par steps writing one scratch name that WORK held before them
# each write their own copy: a link wrote through to the shared file,
# and std_complex's cis and zero proofs read each other's output.
(
  WORK="$(mktemp -d)"; status=0
  echo before >"$WORK/edge.out"
  . "$repo/test/cli/lib/par.sh"
  seed_cache() { mkdir -p "$1"; }
  step() { echo "$1" >"$WORK/edge.out"; sleep 0.3
           [ "$(cat "$WORK/edge.out")" = "$1" ] || echo "raced: $1"; }
  par step one; par step two; par_wait
  [ "$(cat "$WORK/edge.out")" = before ] || echo "raced: shared file"
  rm -rf "$WORK"
) >"$work/out_par" 2>&1
if grep -q raced "$work/out_par"; then
  cat "$work/out_par"; echo 'FAILED: par steps share a scratch file'; exit 1
fi
# A coordinator spends much of its life with no parallel steps running.
# Size the script queue from the CPU pool. Twelve independent scripts
# must reach a barrier on 32 CPUs;
# the old fixed eight-script queue times out before reaching it.
rm -f "$work"/test/cli/*_exercise.sh
printf '#!/bin/sh\necho 32\n' > "$work/bin/nproc"
chmod +x "$work/bin/nproc"
mkdir -p "$work/started" "$work/args"
printf '#!/bin/sh\nprintf "%%s\\n" "$@"\n' > "$work/bin/ris"
for i in $(seq 1 12); do
  cat > "$work/test/cli/pool_${i}_exercise.sh" <<'SH'
#!/usr/bin/env bash
"$RIS" build 'source with spaces.ri' > "$POOL_ARGS/${0##*/}.build"
"$RIS" run source.ri -- --arg > "$POOL_ARGS/${0##*/}.run"
"$RIS" env RIS_PATH > "$POOL_ARGS/${0##*/}.env"
touch "$POOL_STARTED/${0##*/}"
while [ "$(find "$POOL_STARTED" -type f | wc -l)" -lt 12 ]; do
  sleep 0.02
done
SH
done
if ! env -u JOBS -u PAR_JOBS -u PROOF_JOBS \
    PATH="$work/bin:$PATH" POOL_STARTED="$work/started" \
    POOL_ARGS="$work/args" \
    RIS="$work/bin/ris" EXERCISE_LOGS="$work/logs_pool" \
    EXERCISE_TIMEOUT=3 bash "$work/test/cli/exercises.sh" \
    > "$work/out_pool" 2>&1; then
  tail -8 "$work/out_pool"
  echo 'FAILED: idle parallel-step slots blocked independent scripts'
  exit 1
fi
for verb in build run env; do
  case "$verb" in
    build) set -- build --threads 2 'source with spaces.ri' ;;
    run) set -- run --threads 2 source.ri -- --arg ;;
    env) set -- env RIS_PATH ;;
  esac
  printf '%s\n' "$@" > "$work/want_args"
  cmp "$work/want_args" "$work/args/pool_1_exercise.sh.$verb" || {
    echo "FAILED: the worker compiler changed $verb arguments"; exit 1;
  }
done
echo 'exercises runner: PASS'
