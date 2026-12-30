# CPU slots shared by exercise coordinators, par steps and proof jobs.
# noclobber opens a slot exclusively; the busy path uses shell tests.
worker_try_take() {
  [ -n "${RIS_WORKER_POOL:-}" ] || return 1
  [ -z "${RIS_WORKER_SLOT:-}" ] || return 0
  local i slot pid=$BASHPID
  for ((i = 0; i < RIS_WORKER_SLOTS; i++)); do
    slot="$RIS_WORKER_POOL/$i"
    [ ! -e "$slot" ] || continue
    if (set -o noclobber
        printf '%s %s\n' "$RIS_WORKER_JOB" "$pid" > "$slot") 2>/dev/null
    then
      export RIS_WORKER_SLOT="$slot"
      return 0
    fi
  done
  return 1
}

worker_take() {
  [ -n "${RIS_WORKER_POOL:-}" ] || return 0
  while ! worker_try_take; do sleep 0.02; done
}

worker_give() {
  [ -n "${RIS_WORKER_SLOT:-}" ] || return 0
  rm -f "$RIS_WORKER_SLOT"
  RIS_WORKER_SLOT=""
}

# A timed-out job may leave slots owned by its killed par children.
worker_cleanup() {
  local slot owner pid
  for slot in "$RIS_WORKER_POOL"/*; do
    [ -f "$slot" ] || continue
    read -r owner pid < "$slot" || continue
    [ "$owner" = "$RIS_WORKER_JOB" ] || continue
    rm -f "$slot"
  done
  RIS_WORKER_SLOT=""
}
