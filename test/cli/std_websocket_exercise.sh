#!/usr/bin/env bash
# Exercises `std/websocket`.
#
#     bash test/cli/std_websocket_exercise.sh
#
# The protocol checks, one release build. Independent Python and Node
# peers are std_websocket_peers_exercise.sh's, each its own 60 s job.
# Panic, documentation and format checks have their own 60 s job in
# std_websocket_contract_exercise.sh. Artifact and target checks live in
# test/full/std_artifacts.sh.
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

build_and_run() {
  local label="$1" name="$2"
  shift 2
  if [ -f "$WORK/PROGRAM_READY" ]; then
    cp "$WORK/PROGRAM_READY" "$WORK/$name"
    cp "$WORK/PROGRAM_READY.out" "$WORK/$name.out"
    [ ! -f "$WORK/PROGRAM_READY.err" ] || cp "$WORK/PROGRAM_READY.err" "$WORK/$name.err"
    return 0
  fi
  if ! "$RIS" build --release "$@" -o "$WORK/$name" "$REPO/test/cli/std_websocket_exercise.ri" \
       >"$WORK/$name.build.log" 2>&1; then
    echo "$label: build failed"
    tail -12 "$WORK/$name.build.log"
    status=1
    return 1
  fi
  timeout -k 5 300 "$WORK/$name" >"$WORK/$name.out" 2>&1
  local exit_code=$?
  # The refusals the exercise provokes on purpose print their panics as
  # they are caught; the section that checks them says which they were.
  grep -v -E '^ris: panic: (WebSocket|Inflater): ' "$WORK/$name.out" | sed 's/^/  /'
  if [ "$exit_code" -ne 0 ]; then
    echo "$label: exited $exit_code"
    status=1
    return 1
  fi
  cp "$WORK/$name" "$WORK/PROGRAM_READY"
  cp "$WORK/$name.out" "$WORK/PROGRAM_READY.out"
  [ ! -f "$WORK/$name.err" ] || cp "$WORK/$name.err" "$WORK/PROGRAM_READY.err"
  return 0
}

echo "== the std/websocket exercise, shared release build"
build_and_run "plain" ws-plain || exit 1
# Interop needs an executable; a build failure produced no run output.
[ -f "$WORK/ws-plain.out" ] || exit 1
if ! grep -q "ALL CHECKS PASSED" "$WORK/ws-plain.out" 2>/dev/null; then
  echo "plain: missing pass sentinel"
  status=1
fi

echo
echo "== every websocket section reported"
for phrase in "== handshake" "== frames a server reads" "== frames a server writes" \
              "== frames a client writes" "== what a server refuses" "== what a client refuses" \
              "== what a client's handshake refuses" "== permessage-deflate: the handshake" \
              "== permessage-deflate: RFC 7692's examples" "== permessage-deflate: what is refused" "== close handshake" \
              "== what a program is refused" "== client and server over std/http" "== through a proxy"; do
  if ! grep -q "$phrase" "$WORK/ws-plain.out" 2>/dev/null; then
    echo "  missing section: $phrase"
    status=1
  fi
done
[ "$status" -eq 0 ] && echo "  sections reported"

echo
echo "== the shared release program passed"
build_and_run "release" ws-release --release >/dev/null
if ! grep -q "ALL CHECKS PASSED" "$WORK/ws-release.out" 2>/dev/null; then
  echo "release: missing pass sentinel"
  status=1
fi

echo "== proving the checks can fail when the module is broken"
# prove_broken <label> <phrase> <old> <new> [<other phrase>]: the exercise
# must fail on a copy of the module with <old> replaced, at the check that
# names <phrase> - or <other phrase>, where the platform decides which of
# two checks a break meets first. The module is std/websocket, or the
# std module MUTATE names.
mutations=0
prove_broken() {
  proof_defer "${FUNCNAME[0]}" "$@" 2>/dev/null && return 0 # proof_jobs.sh
  mutations=$((mutations + 1))
  local label="$1" phrase="$2" other="${5:-}"
  if [ -z "$PY" ]; then
    echo "  no python3 on this machine, so the $label proof is unmeasured"
    return
  fi
  rm -rf "$WORK/patched"
  mkdir -p "$WORK/patched/std"
  if [ -n "$other" ]; then
    cp "$REPO/test/cli/std_websocket_exercise.ri" "$WORK/proof.ri"
  elif ! "$PY" "$REPO/test/cli/lib/websocket_proof.py" \
      "$REPO/test/cli/std_websocket_exercise.ri" "$phrase" "$WORK/proof.ri"; then
    status=1
    return
  fi
  if ! { OLD="$3" NEW="$4" "$PY" - <<PY
import os
from pathlib import Path
src = Path("$REPO/src/std/${MUTATE:-websocket.ri}").read_text()
if os.environ["OLD"] not in src:
    raise SystemExit("patch site missing")
Path("$WORK/patched/std/${MUTATE:-websocket.ri}").write_text(src.replace(os.environ["OLD"], os.environ["NEW"], 1))
PY
  }; then
    echo "  the $label patch did not apply"
    status=1
  # Built first, then run: a patch that does not compile would also fail,
  # and that proves nothing about whether the exercise catches the break.
  elif ! RIS_PATH="$WORK/patched${PSEP}$REPO/src${PSEP}$REPO/samples/ris" "$RIS" build -o "$WORK/mut-$mutations" "$WORK/proof.ri" >"$WORK/mut.out" 2>&1; then
    echo "  the $label copy did not compile"
    sed -n '1,6p' "$WORK/mut.out"
    status=1
  elif timeout -k 5 120 "$WORK/mut-$mutations" >"$WORK/mut.out" 2>&1; then
    echo "  the exercise PASSED on $label"
    status=1
  elif grep -qF -- "$phrase" "$WORK/mut.out" || { [ -n "$other" ] && grep -qF -- "$other" "$WORK/mut.out"; }; then
    echo "  $label is caught"
  else
    echo "  $label failed, but not where it should have:"
    # The panic that ended it, not the run's last lines: on darwin those
    # are the frames printed after the message.
    grep -v '^ris: panic: WebSocket: ' "$WORK/mut.out" | grep -m3 -E '^ris: panic|ASSERTION' | sed 's/^/    /'
    status=1
  fi
}
par_proof prove_broken "a GUID with one digit wrong" "the accept value of §1.3's key" \
  'GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"' 'GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B12"'
par_proof prove_broken "a server that does not check the client's version" "version 8 is 426 naming 13" \
  'unless HTTP.trim(version) == "13"' 'if false'
par_proof prove_broken "a client that takes any accept value" "a wrong accept" \
  ' unless HTTP.trim(accepted) == accept(key)' ' if false'
par_proof prove_broken "a client that drops what came with the 101" "a frame that came with the 101" \
  '    @in_stop = up.leftover.bytesize' '    @in_stop = 0'
par_proof prove_broken "a server that drops what came after the handshake" "a frame in the leftover" \
  '    @in_stop = leftover.bytesize' '    @in_stop = 0'
par_proof prove_broken "a client that does not mask" "a client's 1 bytes, unmasked by the reader" \
  '        w.push(data[i] ^ byte)' '        w.push(data[i])'
par_proof prove_broken "a server that takes unmasked frames" "an unmasked client frame" \
  '      return bail(1002, "a client'"'"'s frame is not masked") unless masked' ''
par_proof prove_broken "a client that takes masked frames" "a masked server frame" \
  '      return bail(1002, "a server'"'"'s frame is masked") if masked' ''
par_proof prove_broken "reserved bits read past" "RSV1" \
  'if (b0 & 112) != 0' 'if (b0 & 0) != 0'
par_proof prove_broken "a control frame past 125 bytes" "a ping of 126 bytes" \
  '      return bail(1002, "a control frame claims more than 125 bytes") if short > 125' ''
par_proof prove_broken "a new message inside a fragmented one" "a text inside a text" \
  '      return bail(1002, "a new message before the last one'"'"'s final frame") if @parts_op != 0' ''
par_proof prove_broken "a 64-bit length with its high bit read as a length" "a 64-bit length with its high bit set" \
  '      return bail(1002, "a 64-bit length with its high bit set") if (@in[at + 2] & 128_u8) != 0_u8' ''
par_proof prove_broken "a UTF-8 check that starts again at each fragment" "é split between two fragments" \
  '@utf8 = WebSocket.utf8_scan(@parts, from, n, @utf8)' '@utf8 = WebSocket.utf8_scan(@parts, from, n, 0)'
par_proof prove_broken "overlong two-byte forms taken" "c0 80 as text" \
  'elsif b >= 0xC2 && b <= 0xDF' 'elsif b >= 0xC0 && b <= 0xDF'
par_proof prove_broken "surrogates taken" "ed a0 80 as text" \
  'high = 0x9F' 'high = 0xBF'
par_proof prove_broken "a limit only past Int32" "1001 declared bytes past 1000" \
  'if total > @max_message.to_u64' 'if total > 2147483647_u64'
par_proof prove_broken "a ping left unanswered" "7 bytes were expected and 0 came" \
  '      write_frame(OP_PONG, payload)! unless @sent_close' ''
par_proof prove_broken "close codes taken whatever they are" "close code 0" \
  'unless WebSocket.close_code?(code)
      reason' 'if false
      reason'
par_proof prove_broken "a close echoed without its code" "is echoed with its code" \
  'write_frame(OP_CLOSE, count >= 2 ? payload[0, 2] : "")' 'write_frame(OP_CLOSE, "")'
par_proof prove_broken "a close reason that need not be UTF-8" "a close reason that is not UTF-8" \
  '      return bail(1007, "a close reason that is not UTF-8") unless WebSocket.utf8_scan(reason, 0, reason.bytesize, 0) == 0' ''
# Two tasks writing at once is no longer provable here: one task owns a
# WebSocket's socket (SPEC 5.1), so no second task can reach write_frame.
par_proof prove_broken "a client that goes direct past its proxy" "the handshake through the proxy's tunnel" \
  'up.connect(target, "websocket", sent, proxy: proxy, client: client)' 'up.connect(target, "websocket", sent, client: client)'
par_proof prove_broken "a compressed message sent with its 00 00 ff ff" "§7.2.3.1's Hello frame, byte for byte" \
  '    bytes[0, bytes.bytesize - 4]' '    bytes[0, bytes.bytesize - 0]'
par_proof prove_broken "a compressed message sent without RSV1" "§7.2.3.1's Hello frame, byte for byte" \
  '(128 | (compressed ? 64 : 0) | opcode)' '(128 | opcode)'
par_proof prove_broken "the window carried over under server_no_context_takeover" "under server_no_context_takeover the second Hello is the first's bytes" \
  '    deflater.reset if fresh' '    deflater.reset if false'
par_proof prove_broken "a decoder that forgets the window between messages" "§7.2.3.2's shared window: Hello again in 5 bytes" \
  '    inflater.reset if fresh' '    inflater.reset if true'
par_proof prove_broken "RSV1 taken on a continuation" "RSV1 on a continuation" \
  '      return bail(1002, "RSV1 set on a continuation frame; it marks a compressed message on its first frame alone") if rsv1' ''
par_proof prove_broken "RSV1 taken on a control frame" "RSV1 on a ping" \
  '      return bail(1002, "RSV1 set on a control frame; permessage-deflate compresses messages alone") if rsv1' ''
par_proof prove_broken "a deflate bomb inflated whole" "a deflate bomb" \
  'inflater.inflate(tailed, @max_message)' 'inflater.inflate(tailed)'
par_proof prove_broken "control frames compressed" "a pong, never compressed" \
  'compressed = !@deflate.nil? && (opcode == OP_TEXT || opcode == OP_BINARY)' 'compressed = !@deflate.nil?' "a ping, never compressed"
par_proof prove_broken "compressed fragments checked as text" "§7.2.3.1's Hello in fragments of 3 and 4" \
  '    if kind == OP_TEXT && !compressed' '    if kind == OP_TEXT'
par_proof prove_broken "a compressor that ignores max_window_bits" "a window of 2^8 holds every match to 256 back" \
  'terms ? (@client ? terms.client_max_window_bits : terms.server_max_window_bits) : 15)' 'terms ? 15 : 15)'
par_proof prove_broken "the deflate level ignored" "at level 0 the Hello is §7.2.3.3's stored block" \
  'Deflater.new(Envelope::Raw, terms ? terms.level : 1,' 'Deflater.new(Envelope::Raw, terms ? 6 : 1,'
par_proof prove_broken "an offer's unknown parameter read past" "another extension and an offer it cannot keep passed over" \
  'return "#{param[0]} is not a parameter of permessage-deflate"' 'next' '"permessage-deflate; foo" is declined'
par_proof prove_broken "an offer's parameter taken twice" '"permessage-deflate; client_no_context_takeover; client_no_context_takeover" is declined' \
  'return "#{param[0]} is named twice" if seen.any? { |prior| HTTP.same_name?(prior, name) }' 'seen.size'
par_proof prove_broken "an answer's client_max_window_bits taken without a value" 'an answer of "permessage-deflate; client_max_window_bits"' \
  'elsif answer || name == "server_max_window_bits"' 'elsif name == "server_max_window_bits"'
par_proof prove_broken "server_no_context_takeover accepted and not named back" "both no_context_takeovers named back" \
  '    writer << "; server_no_context_takeover" if terms.server_no_context_takeover' '    writer << "" if terms.server_no_context_takeover'
MUTATE=compress.ri par_proof prove_broken "a chain's head taken past a smaller window" "a window of 2^8 holds every match to 256 back" \
  's - old > @reach ? 0 : old' 's - old > WSIZE ? 0 : old'
MUTATE=compress.ri par_proof prove_broken "a final block that ends the stream by pieces" "the window kept past a final block" \
  '@state = @pieces ? BLOCK : DONE' '@state = DONE'

echo

par_wait
if [ "$status" -eq 0 ]; then
  echo "the std/websocket exercise holds"
else
  echo "the std/websocket exercise did not hold"
fi
exit $status
