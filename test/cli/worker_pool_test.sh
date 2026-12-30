#!/usr/bin/env bash
set -euo pipefail
repo=$(cd "$(dirname "$0")/../.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/pool" "$work/ready"
cat > "$work/run" <<'RUN'
set -u
repo=$1 work=$2
export RIS_WORKER_POOL="$work/pool" RIS_WORKER_SLOTS=2
export PAR_JOBS=1
. "$repo/test/cli/lib/worker_pool.sh"
. "$repo/test/cli/lib/par.sh"
seed_cache() { mkdir -p "$1"; }
step() {
  local owner pid
  read -r owner pid < "$RIS_WORKER_SLOT"
  if [ "$pid" != "$BASHPID" ]; then
    echo 'FAIL: a par child did not acquire its own CPU slot'
    status=1
    return
  fi
  touch "$work/ready/$RIS_WORKER_JOB"
  while [ "$(find "$work/ready" -type f | wc -l)" -lt 2 ]; do
    sleep 0.02
  done
}
coordinator() {
  export RIS_WORKER_JOB=$1 RIS_WORKER_SLOT=""
  WORK="$work/$1"; mkdir -p "$WORK"
  status=0
  worker_take
  sleep 20 & server=$!
  par step
  par_wait
  kill "$server" 2>/dev/null || true
  wait "$server" 2>/dev/null || true
  worker_give
  return "$status"
}
coordinator one & a=$!
coordinator two & b=$!
rc=0
wait "$a" || rc=1
wait "$b" || rc=1
[ -z "$(ls -A "$RIS_WORKER_POOL")" ] || rc=1
exit "$rc"
RUN
if ! timeout 5 bash "$work/run" "$repo" "$work"; then
  echo 'FAIL: par steps must share CPU slots and waiting parents yield them'
  exit 1
fi
echo 'PASS: par steps share CPU slots and waiting parents yield them'
