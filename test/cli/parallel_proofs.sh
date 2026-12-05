# Independent exercise proofs, including builds of broken library copies,
# run PROOF_JOBS at once (4 by default). Reports retain their input order.
#
#   proof <function> [args...]   runs one proof in the background;
#                                the function reads $PROOF_ID and sets
#                                status=1 on a failure
#   proofs_done                  waits, prints, folds each status in
#
# Needs $WORK and $status from the exercise.
PROOF_JOBS="${PROOF_JOBS:-4}"
case "$PROOF_JOBS" in
  [1-8]) ;;
  *) echo "PROOF_JOBS must be between 1 and 8" >&2; exit 2 ;;
esac
proof_cache_base="${RIS_CACHE_DIR:-}"
. "$(dirname "${BASH_SOURCE[0]}")/lib/seed_cache.sh"
proof_n=0
proof_pids=()

# The proofs still running; a server the exercise keeps is not one.
proofs_running() {
  local pid n=0
  for pid in "${proof_pids[@]}"; do
    kill -0 "$pid" 2>/dev/null && n=$((n + 1))
  done
  echo "$n"
}

proof() {
  proof_n=$((proof_n + 1))
  while [ "$(proofs_running)" -ge "$PROOF_JOBS" ]; do sleep 0.2; done
  (
    status=0
    PROOF_ID=$proof_n
    # Concurrent compilers must not rename each other's temporary objects.
    # Seed each private cache with the baseline's reusable objects.
    export RIS_CACHE_DIR="$WORK/proof-cache.$PROOF_ID"
    mkdir -p "$RIS_CACHE_DIR"
    if [ -n "$proof_cache_base" ]; then
      seed_cache "$RIS_CACHE_DIR" || exit 1
    fi
    started=$SECONDS
    "$@"
    echo "  proof $PROOF_ID: $((SECONDS - started))s"
    rm -rf "$RIS_CACHE_DIR"
    echo "$status" >"$WORK/proof.$PROOF_ID.rc"
  ) >"$WORK/proof.$proof_n.log" 2>&1 &
  proof_pids+=($!)
}

proofs_done() {
  local n pid
  for pid in "${proof_pids[@]}"; do wait "$pid"; done
  proof_pids=()
  for ((n = 1; n <= proof_n; n++)); do
    cat "$WORK/proof.$n.log"
    [ "$(cat "$WORK/proof.$n.rc" 2>/dev/null)" = 0 ] || status=1
  done
  proof_n=0
}
