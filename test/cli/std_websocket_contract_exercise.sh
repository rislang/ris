#!/usr/bin/env bash
# WebSocket caller refusals, documentation and formatting.
# Kept separate from interop so each workload has its own 60 s limit.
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

# The peers and the patches are python, and a machine can answer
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
. "$REPO/test/cli/lib/par.sh"
export RIS_PATH="$REPO/src${PSEP}$REPO/samples/ris"

echo
echo "== what a program is refused"
# Each is a panic with its sentence, before anything is written: the
# program did something wrong, not the peer.
. "$REPO/test/cli/lib/panics.sh"
PANIC_IMPORTS='import std/websocket::{WebSocket}
import std/socket::{IyiSocket}'
refuses() {
  panic_case "$1" "$2" "$3" 'l = IyiSocket.listen("127.0.0.1", 0)
c = IyiSocket.connect("127.0.0.1", l.local_port).or_panic
ws = WebSocket.new(l.accept.or_panic, "", false)
'"$4"
}
refuses "text that is not UTF-8" text_bytes "WebSocket: send's text is not UTF-8; send_binary sends bytes" \
  'ws.send("\xFF")'
refuses "a ping past 125 bytes" ping_long "WebSocket: a ping carries at most 125 bytes, not 200" \
  'ws.ping(String.new(200) { |p| 200.times { |i| p[i] = 97_u8 } })'
refuses "close 1006" close_1006 "WebSocket: close code 1006 is not one an endpoint sends: 1000-1003, 1007-1014 or 3000-4999" \
  'ws.close(1006)'
refuses "close 5000" close_5000 "WebSocket: close code 5000 is not one an endpoint sends" \
  'ws.close(5000)'
refuses "a close reason past 123 bytes" reason_long "WebSocket: a close reason is at most 123 bytes, not 124" \
  'ws.close(1000, String.new(124) { |p| 124.times { |i| p[i] = 97_u8 } })'
refuses "a caller's Upgrade" own_upgrade "WebSocket: Upgrade is the handshake's own header" \
  'client = WebSocket.new
client.connect("ws://127.0.0.1:#{l.local_port}/", {"Upgrade" => "h2c"})'
refuses "a negative limit" limit_negative "WebSocket: max_message is a count of bytes, not -1" \
  'bad = WebSocket.new(c, "", true, nil, -1)'
panic_check

if grep -nE '^\s*(lib|fun) |File\.|Dir\.|ENV' "$REPO/src/std/websocket.ri"; then
  echo "  the module reaches outside itself"
  status=1
else
  echo "  no file, environment or C binding in the module"
fi

echo
echo "== the exercise's artifacts and other platforms"
# Built from the modules' artifacts, the exercise must print what it
# printed from source; and it typechecks for the four other platforms std
# is held to.
# Artifact round trips and target checks: test/full/std_artifacts.sh.
if "$RIS" doc "$REPO/src/std/websocket.ri" > "$WORK/doc.out" 2>&1 && grep -q "deflate: Bool = true" "$WORK/doc.out" && grep -q "PerMessageDeflate" "$WORK/doc.out"; then
  echo "  iyi doc reads the module, permessage-deflate and all"
else
  echo "  FAIL: iyi doc src/std/websocket.ri"
  status=1
fi
if "$RIS" check format "$REPO/src/std/websocket.ri" "$REPO/test/cli/std_websocket_exercise.ri" "$REPO/test/cli/std_websocket_peers_exercise.ri" > "$WORK/format.log" 2>&1; then
  echo "  the module and its exercise are formatted"
else
  echo "  not formatted: $(grep -m1 produced "$WORK/format.log")"
  status=1
fi


exit "$status"
