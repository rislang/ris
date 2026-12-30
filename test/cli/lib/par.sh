# Runs an exercise's independent steps (mutations, variants) at once.
# Source it after `status` and `WORK` are set:
#
#   par broken "label" "needle" ...   # starts the step in the background
#   par_wait                          # prints each output in start order
#
# A step runs in a subshell with its own WORK (a fresh directory holding
# links to everything WORK held when it started), so the fixed scratch
# names a helper writes cannot collide: a file is copied, a binary or
# directory linked. A step fails when it sets
# status=1 or exits non-zero; par_wait then sets status=1. PAR_JOBS
# steps run at once (default 4); exercises.sh runs several scripts too.
# Each step also gets a private compiler cache seeded with the program's
# own directory (seed_cache.sh): steps building patched copies of one
# program would otherwise take turns on its directory's lock.
. "$(dirname "${BASH_SOURCE[0]}")/seed_cache.sh"
PAR_N=0
PAR_DONE=0
PAR_PIDS=()
PAR_DIR=""

par_running() {
  local pid n=0
  for pid in "${PAR_PIDS[@]}"; do
    kill -0 "$pid" 2>/dev/null && n=$((n + 1))
  done
  echo "$n"
}

par() {
  # A step that is a mutation proof only writes its job down under
  # exercises.sh (proof_jobs.sh): no worker, links or cache for that.
  # A wrapper before it (cache_step) is skipped: the job seeds its own.
  # Not under PROOFS_INLINE: there the proof runs as a step.
  if [ -n "${RIS_SKIP_PROOFS:-}" ] ||
     { [ -n "${RIS_PROOF_JOBS:-}" ] && [ -z "${PROOFS_INLINE:-}" ]; }; then
    local i
    for ((i = 1; i <= $# && i <= 3; i++)); do
      if declare -f "${!i}" 2>/dev/null | sed -n 3p |
         grep -q '^ *proof_defer '; then
        "${@:i}"
        return 0
      fi
    done
  fi
  if [ -z "$PAR_DIR" ]; then
    PAR_DIR="$(mktemp -d "$WORK/par.XXXXXX")" || return 1
  fi
  while [ "$(par_running)" -ge "${PAR_JOBS:-4}" ]; do
    # Waiting does not occupy a CPU. In a full pool our children need
    # this slot before they can finish and make room for the next step.
    declare -F worker_give >/dev/null && worker_give
    wait -n 2>/dev/null || true
    declare -F worker_take >/dev/null && worker_take
  done
  PAR_N=$((PAR_N + 1))
  local n=$PAR_N
  (
    if declare -F worker_take >/dev/null; then
      RIS_WORKER_SLOT=""
      worker_take
      trap worker_give EXIT
    fi
    local own="$PAR_DIR/w$n"
    mkdir -p "$own"
    local entry
    for entry in "$WORK"/* "$WORK"/.[!.]*; do
      [ -e "$entry" ] || continue
      [ "$entry" = "$PAR_DIR" ] && continue
      if [ -n "${PAR_COPY:-}" ]; then
        cp -RL "$entry" "$own/" || exit 1
      elif [ -f "$entry" ] && [ ! -x "$entry" ]; then
        # A file a step may rewrite with `>` (edge.out, mut.out): a link
        # wrote through to the one all steps shared, and two steps raced
        # on it (std_complex's cis and zero proofs on macOS).
        cp "$entry" "$own/" || exit 1
      else
        ln -s "$entry" "$own/"
      fi
    done
    WORK="$own"
    seed_cache "$own/.cache" || exit 1
    export RIS_CACHE_DIR="$own/.cache"
    status=0
    "$@"
    exit "$status"
  ) >"$PAR_DIR/$n.out" 2>&1 &
  PAR_PIDS[$n]=$!
}

par_wait() {
  local n
  declare -F worker_give >/dev/null && worker_give
  for ((n = 1; n <= PAR_N; n++)); do
    wait "${PAR_PIDS[$n]}" || status=1
    cat "$PAR_DIR/$n.out"
  done
  rm -rf "$PAR_DIR"
  PAR_DONE=$PAR_N
  PAR_N=0
  PAR_PIDS=()
  PAR_DIR=""
  if declare -F worker_take >/dev/null; then worker_take; fi
}

# A mutation proof: under exercises.sh a job of its own
# (lib/proof_jobs.sh), skipped for an unchanged module in the quick gate,
# else a step here.
par_proof() {
  proof_defer "$@" 2>/dev/null && return 0
  par "$@"
}
