# Mutation proofs as jobs of their own (AGENTS.md, Time budget).
#
# A proof helper's first line is
#
#   proof_defer "${FUNCNAME[0]}" "$@" && return 0
#
# and par.sh's par_proof does the same for its step. Under
# test/cli/exercises.sh (RIS_PROOF_JOBS set) the call is not run here: it
# is written down as a job - the script's variables and functions, its
# directory, a copy of WORK as it is now, and the call - and the runner
# runs every job of every script at once over its cores, each with its own
# 60 s limit. RIS_SKIP_PROOFS (the quick gate, module unchanged) skips the
# call; run alone, a script runs its proofs itself, as before.
#
# exercises.sh exports these functions, so a script needs no source line.

proof_defer() {
  [ -n "${RIS_SKIP_PROOFS:-}" ] && return 0
  [ -n "${RIS_PROOF_JOBS:-}" ] || return 1
  # A script whose proofs need its own WORK where it is (a path built
  # into a program, a server it started) sets PROOFS_INLINE="reason".
  [ -z "${PROOFS_INLINE:-}" ] || return 1
  [ -n "${WORK:-}" ] && [ -d "$WORK" ] || return 1
  local _pd_dir _pd_name _pd_state _pd_w _pd_p
  _pd_name="${0##*/}"
  mkdir -p "$RIS_PROOF_JOBS" || return 1
  _pd_dir=$(mktemp -d "$RIS_PROOF_JOBS/${_pd_name%.sh}.XXXXXX") || return 1
  # WORK as it is now, beside it under a name as long, so a path a proof
  # makes is as long as the script's (a unix socket's is at most 108
  # bytes): hard links (cheap), symlinks followed, so a par step's WORK of
  # links copies too; small files copied, so a job that writes over a
  # fixed name writes its own.
  # A par step's WORK is inside the par directory par_wait removes: its
  # copy goes beside the jobs, its name padded to WORK's length.
  _pd_p=$(dirname "$WORK")
  if [[ "$WORK" == */par.*/* ]]; then
    _pd_p=$(dirname "$RIS_PROOF_JOBS")
    _pd_w=$(( ${#WORK} - ${#_pd_p} - 1 ))
  else
    _pd_w=${WORK##*/}
    _pd_w=${#_pd_w}
  fi
  [ "$_pd_w" -ge 6 ] || _pd_w=6
  _pd_w=$(printf 'X%.0s' $(seq 1 "$_pd_w"))
  _pd_w=$(mktemp -d "$_pd_p/$_pd_w") || return 1
  printf '%s\n' "$_pd_w" >"$_pd_dir/work"
  # Not a private compiler cache (the job seeds its own), nor the par
  # steps running beside this one.
  for _pd_p in "$WORK"/* "$WORK"/.[!.]*; do
    [ -e "$_pd_p" ] || continue
    case "${_pd_p##*/}" in .cache|par.*) continue ;; esac
    # A failed try leaves its part behind, which the next would meet as
    # "the same file": cleared first. A dangling symlink (a tar tree's
    # long link) cannot be followed: the last try keeps links as links.
    cp -RlL "$_pd_p" "$_pd_w/" 2>/dev/null || {
      rm -rf "$_pd_w/${_pd_p##*/}"
      cp -RL "$_pd_p" "$_pd_w/" 2>/dev/null
    } || {
      rm -rf "$_pd_w/${_pd_p##*/}"
      cp -RP "$_pd_p" "$_pd_w/"
    } || return 1
  done
  # A file of 1 MiB or more stays a link shared by every job: a proof
  # that writes over such a name removes it first (rm -f), or jobs
  # running at once write into one file (std_mail's codec_got.txt).
  # One process, not a cp and an mv per file: std_compress's 368
  # fixtures and its caches' files cost seconds a proof that way.
  find "$_pd_w" -type f -links +1 -size -1024k -print0 |
    python3 -c '
import os, shutil, sys
for f in sys.stdin.buffer.read().split(b"\0"):
    if f:
        shutil.copy2(f, f + b".pd")
        os.replace(f + b".pd", f)
' 2>/dev/null ||
    find "$_pd_w" -type f -links +1 -size -1024k -exec sh -c \
      'for f; do cp -p "$f" "$f.pd" && mv -f "$f.pd" "$f"; done' _ {} +
  {
    # Every variable in one go; what bash keeps read-only fails to
    # assign when the job reads it back, quietly (proof_job).
    declare -p
    declare -f
    set +o | grep -v 'xtrace\|errexit'
  } >"$_pd_dir/state.tmp"
  _pd_state=$(<"$_pd_dir/state.tmp")
  printf '%s\n' "${_pd_state//"$WORK"/"$_pd_w"}" >"$_pd_dir/state.sh"
  rm -f "$_pd_dir/state.tmp"
  printf '%s\n' "$0" >"$_pd_dir/script"
  _pd_p=$PWD
  printf '%s\n' "${_pd_p//"$WORK"/"$_pd_w"}" >"$_pd_dir/cwd"
  printf '%q ' "$@" >"$_pd_dir/call"
  # The label: a helper's first argument, else its second (par_proof's).
  printf '%s\n' "${2:-$1}" >"$_pd_dir/label"
  return 0
}

# Runs one job written by proof_defer: proof_job <dir>. Fails when the
# proof sets status=1, as a par.sh step does; its output on stdout.
proof_job() {
  local dir="$1"
  bash -c '
    dir="$1"
    _pj_slot="${RIS_WORKER_SLOT:-}" _pj_job="${RIS_WORKER_JOB:-}"
    cd "$(<"$dir/cwd")" 2>/dev/null || cd "$(dirname "$0")/../.." || exit 2
    . "$dir/state.sh" 2>/dev/null
    # Captured script state names its coordinator slot. This proof owns
    # a different slot, acquired by run_proof, and must keep that one.
    export RIS_WORKER_SLOT="$_pj_slot" RIS_WORKER_JOB="$_pj_job"
    unset RIS_PROOF_JOBS
    # A private cache seeded from the shared one (seed_cache.sh), as
    # par.sh gives each step: patched builds of one program would take
    # turns on its directory lock.
    if declare -F seed_cache >/dev/null; then
      seed_cache_program="${seed_cache_program:-$(basename "$0" .sh).ri}"
      seed_cache "$dir/cache" && export RIS_CACHE_DIR="$dir/cache"
    fi
    status=0
    # As a par.sh step: the helper fails its proof by setting status.
    eval "$(<"$dir/call")"
    # A helper that starts its work in the background (std_http'"'"'s
    # mutate) returned at once: the job ended, its WORK was removed under
    # builds still writing ("rm: ... Directory not empty"), the builds
    # piled up past a 4-CPU runner'"'"'s memory, and nothing judged them.
    # The script'"'"'s proof_job_end waits for and judges its own; a job
    # that leaves work running without one fails.
    if declare -F proof_job_end >/dev/null; then
      proof_job_end
    elif [ -n "$(jobs -p)" ]; then
      echo "proof_jobs: the proof left work running; the script needs" \
        "a proof_job_end that waits for and judges it"
      status=1
    fi
    wait
    [ "$status" -eq 0 ]
  ' "$(<"$dir/script")" "$dir"
  local rc=$?
  chmod -R u+rwx "$(<"$dir/work")" 2>/dev/null
  rm -rf "$(<"$dir/work")"
  # Its private cache too: kept to the run's end, std_http's 130 jobs
  # held 8 GB of a runner's disk.
  rm -rf "$dir/cache"
  return $rc
}
