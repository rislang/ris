#!/usr/bin/env bash
# HTTP integration: close.
. "$(dirname "$0")/../cli/lib/http_setup.sh"
. "$REPO/test/cli/lib/http_h2.sh"
. "$REPO/test/cli/lib/http_certs.sh"
echo "== a close while the client still sends (RFC 9112 section 9.6)"
# http2_exercise's serve-close: `/ignore?n=1000000` answers a megabyte
# without reading the request's 8 MiB body, and closes - on its
# `Connection: close`, or past the 1 MiB a kept connection reads past
# (`Server::MAX_DRAIN`). A close with the body's bytes unread is a reset,
# which on Linux throws away what the server had yet to send and on
# Windows what the client had yet to read. Closed at once, 50 runs of
# each case on Linux: Python's http.client lost the answer in every run,
# plain and over TLS (its send was reset before it read); under
# `Connection: close`, a client reading as it sent lost the end of the
# answer in every run, and so did curl and the first of 200 pipelined
# requests; past MAX_DRAIN, every curl run ended in a reset (exit 55 or
# 56), and a client reading as it sent was cut short or reset in 45 runs
# plain and 4 over TLS. Lingering, the server shuts its sending half,
# reads past the rest, and closes once the client has.
# Each case RUNS times, plain and over std/tls: the whole answer read by
# Python - as it sends (one thread, select), after it sent all
# (http.client), with 200 requests pipelined behind one that says
# `Connection: close` - and by curl, with no reset anywhere, and the end
# of the stream (a FIN; over TLS a close_notify first, which Python is
# told to insist on) within half a second of the answer's last byte, not
# the second a server that never shuts its half lingers for.
cat >"$WORK/close.py" <<'PY'
import http.client, os, select, shutil, socket, ssl, subprocess, sys, time

# close.py PORT RUNS ROOT|- [CASE...]
port, runs = int(sys.argv[1]), int(sys.argv[2])
root = None if sys.argv[3] == "-" else sys.argv[3]
N, UP = 1000000, 8 * 1024 * 1024
want = bytes((i * 31 + 7) & 255 for i in range(N))
# How long any one wait of a client here may stall before the case fails:
# a server lingers on a client that keeps sending, and a read of its
# waits a second at most for more, so a stall of five is a failure - and
# a failing case costs five seconds, not the twenty a run once did.
STALL = 5
ctx = ssl.create_default_context(cafile=root) if root else None
host = "localhost" if root else "127.0.0.1"
here = os.path.dirname(os.path.abspath(__file__))


def connect():
    raw = socket.create_connection(("127.0.0.1", port), timeout=STALL)
    # An end with no close_notify raises SSLEOFError rather than reading
    # as an end.
    return ctx.wrap_socket(raw, server_hostname="localhost", suppress_ragged_eofs=False) if ctx else raw


def judged(data):
    head, sep, body = data.partition(b"\r\n\r\n")
    if not sep:
        return "no head in %d bytes" % len(data)
    lines = head.split(b"\r\n")
    if not lines[0].startswith(b"HTTP/1.1 200"):
        return "answered %r" % lines[0]
    length = [int(v) for k, _, v in (line.partition(b":") for line in lines[1:]) if k.strip().lower() == b"content-length"]
    if not length or len(body) < length[0]:
        return "%d bytes of the answer's %s" % (len(body), length[0] if length else "unknown length")
    return None if body[:length[0]] == want else "the answer's bytes differ"


# Reads to the end while *out* is sent, in one thread: an SSL object is
# not to be used from two at once. Whether the answer came whole, and how
# long after its last byte the end came; given up once nothing has moved
# either way for STALL seconds.
def exchange(s, out, pause=None):
    out = memoryview(out)
    s.setblocking(False)
    data, at, broke, last, ended = b"", 0, None, None, None
    started = moved = time.monotonic()
    while time.monotonic() < moved + STALL:
        if pause and at >= pause[0] and time.monotonic() < started + pause[1]:
            sending = False
        else:
            sending = at < len(out) and broke is None
        r, w, _ = select.select([s], [s] if sending else [], [], 0.05)
        if r or (ctx and s.pending()):
            try:
                more = s.recv(65536)
                if not more:
                    ended = time.monotonic()
                    break
                data += more
                last = moved = time.monotonic()
            except (ssl.SSLWantReadError, ssl.SSLWantWriteError, BlockingIOError):
                pass
            except OSError as e:
                s.close()
                return "%s reading (%s)" % (type(e).__name__, judged(data) or "the answer whole")
        if w and sending:
            try:
                at += s.send(out[at:at + 65536])
                moved = time.monotonic()
            except (ssl.SSLWantReadError, ssl.SSLWantWriteError, BlockingIOError):
                pass
            except OSError as e:
                broke = type(e).__name__
    s.close()
    bad = judged(data)
    if bad:
        return bad + (", nothing for %d s" % STALL if ended is None else "")
    if broke:
        return "the answer whole, but the send was refused: " + broke
    if ended is None:
        return "the answer whole, and nothing for %d s" % STALL
    if last is not None and ended - last > 0.5:
        return "the end %.2f s after the answer" % (ended - last)
    return None


def as_sent(close):
    head = "POST /ignore?n=%d%s HTTP/1.1\r\nHost: %s\r\nContent-Length: %d\r\n\r\n" % (N, "&close=1" if close else "", host, UP)
    return exchange(connect(), head.encode() + b"u" * UP)


def pipelined():
    first = ("GET /ignore?n=%d&close=1 HTTP/1.1\r\nHost: %s\r\n\r\n" % (N, host)).encode()
    rest = ("GET /echo HTTP/1.1\r\nHost: %s\r\n\r\n" % host).encode() * 200
    # The rest held back 20 ms, so it arrives after the server has read
    # the first and is answering it.
    return exchange(connect(), first + rest, pause=(len(first), 0.02))


# http.client sends its whole body before it reads a byte, and the server
# writes its answer before it reads past the body, so the answer here is
# SMALL: one past what the sockets' buffers hold leaves each end waiting
# for the other to read, whatever the close does. Windows' loopback held
# less than the megabyte the other cases answer - http.client's send
# stalled with 768 KiB of 8 MiB sent, plain and over TLS, the server
# still writing its answer (CI job 118970480233) - and Linux's does at 16
# MB, the same stall with 1.75 MiB sent. The reset this case is for comes
# at any size. The body goes 256 KiB at a time, each piece's handing-over
# timed: a failure says how much of it the server took, and when.
SMALL = 8192
small = want[:SMALL]


def sent_first(close):
    if ctx:
        c = http.client.HTTPSConnection("localhost", port, context=ctx, timeout=STALL)
    else:
        c = http.client.HTTPConnection("127.0.0.1", port, timeout=STALL)
    began = time.monotonic()
    sent = [0, began]
    piece = b"u" * 262144

    def body():
        while sent[0] < UP:
            yield piece
            sent[0] += len(piece)
            sent[1] = time.monotonic()

    try:
        c.request("POST", "/ignore?n=%d%s" % (SMALL, "&close=1" if close else ""), body=body(), headers={"Content-Length": str(UP)})
        r = c.getresponse()
        got = r.read()
    except OSError as e:
        return "%s from http.client, %d of %d bytes sent, the last %.2f s in, %.2f s before the error" % (
            type(e).__name__, sent[0], UP, sent[1] - began, time.monotonic() - sent[1])
    finally:
        c.close()
    return None if r.status == 200 and got == small else "answered %d, %d bytes" % (r.status, len(got))


CURL = shutil.which("curl")
upload = os.path.join(here, "close-up.bin")


# curl's own account goes with a failure: its -v trace, each line timed
# (--trace-time), the last of it - where it was and what it waited on -
# and its -w timings, with --max-time stopping it before the gate does so
# that it says why. Once on Windows, over TLS, a run waited out the 30 s
# the gate gave it with nothing to show (CI job 119211068616).
TRACED = ("* ", "< HTTP", "> POST", "> GET")


def curl_said(err, tail=8):
    lines = [l for l in (err or b"").decode(errors="replace").splitlines()
             if l.split(" ", 1)[-1].startswith(TRACED) or "close notify" in l.lower() or "upload completely" in l]
    return " | ".join(l.strip() for l in lines[-tail:])


def by_curl(close):
    got = os.path.join(here, "curl-body-%d.bin" % port)
    args = [CURL, "-sS", "-v", "--trace-time", "--http1.1", "-H", "Expect:", "--data-binary", "@" + upload, "-o", got,
            "-w", "code=%{http_code} connect=%{time_connect} tls=%{time_appconnect} first=%{time_starttransfer} "
                  "total=%{time_total} up=%{size_upload} down=%{size_download} exit=%{exitcode}",
            "--connect-timeout", str(STALL), "--speed-time", str(STALL), "--speed-limit", "1", "--max-time", "15"]
    url = "/ignore?n=%d%s" % (N, "&close=1" if close else "")
    if root:
        # Schannel (Windows' curl) asks a revocation list the gate's own
        # root has none of, and refuses the server for it.
        if "Schannel" in subprocess.run([CURL, "--version"], capture_output=True, text=True).stdout:
            args.append("--ssl-no-revoke")
        args += ["--cacert", root, "--resolve", "localhost:%d:127.0.0.1" % port, "https://localhost:%d%s" % (port, url)]
    else:
        args.append("http://127.0.0.1:%d%s" % (port, url))
    began = time.monotonic()
    try:
        out = subprocess.run(args, capture_output=True, timeout=30)
    except subprocess.TimeoutExpired as e:
        held = os.path.getsize(got) if os.path.exists(got) else 0
        return "curl still running after 30 s, %d bytes of the answer in; its trace: %s" % (held, curl_said(e.stderr))
    body = open(got, "rb").read() if os.path.exists(got) else b""
    if out.returncode != 0 or body != want:
        return "curl exited %d after %.2f s with %d bytes: %s; its trace: %s" % (
            out.returncode, time.monotonic() - began, len(body), out.stdout.decode(errors="replace"), curl_said(out.stderr))
    return None

cases = {
    "Python reading as it sends, Connection: close": lambda: as_sent(True),
    "Python reading as it sends, a body past MAX_DRAIN": lambda: as_sent(False),
    "http.client, Connection: close": lambda: sent_first(True),
    "http.client, a body past MAX_DRAIN": lambda: sent_first(False),
    "200 requests pipelined behind Connection: close": pipelined,
}
if CURL:
    with open(upload, "wb") as f:
        f.write(b"u" * UP)
    cases["curl, Connection: close"] = lambda: by_curl(True)
    cases["curl, a body past MAX_DRAIN"] = lambda: by_curl(False)
# Only the cases named, when some are (a broken copy is held to the one
# that names it), one after another: on the cases' own threads, Windows'
# curl over TLS waited out its minute once (CI job 118970480233), where
# one at a time it had held - and the round's every case takes a second.
named = sys.argv[4:]
chosen = [(name, case) for name, case in cases.items() if not named or name in named]


# A case stops at its first failure, which is what it says; the slowest
# run's time goes with a case that held, for a runner whose closes come
# near the bounds to show it.
def verdict(name, case):
    slowest = 0.0
    for run in range(runs):
        began = time.monotonic()
        got = case()
        slowest = max(slowest, time.monotonic() - began)
        if got:
            return False, "  FAIL: %s: run %d of %d: %s" % (name, run + 1, runs, got)
    return True, "  %s: %d of %d whole, no reset, the end at once (the slowest %.2f s)" % (name, runs, runs, slowest)


verdicts = []
for name, case in chosen:
    verdicts.append(verdict(name, case))
    print(verdicts[-1][1])
    sys.stdout.flush()
if not CURL:
    print("  curl is not installed; its cases skipped")
sys.exit(0 if verdicts and all(held for held, _ in verdicts) else 1)
PY
# close_round <tag> <binary> <runs> <plain|tls> [case...]: the cases (or
# those named) against that binary's serve-close, its port file and log
# named by <tag> so that rounds run beside each other; fails when any
# case does.
close_round() {
  local tag="$1" bin="$2" runs="$3" over="$4" cpid cport code=0 root=-
  shift 4
  rm -f "$WORK/close-$tag.port"
  if [ "$over" = tls ]; then
    "$bin" serve-close "$WORK/close-$tag.port" "$WORK/tls/p256.pem" "$WORK/tls/leaf.key" >"$WORK/close-$tag.log" 2>&1 &
    root="$WORK/tls/root.pem"
  else
    "$bin" serve-close "$WORK/close-$tag.port" >"$WORK/close-$tag.log" 2>&1 &
  fi
  cpid=$!
  ris_ready_until=$((SECONDS + 10))
  while [ "$SECONDS" -lt "$ris_ready_until" ]; do
    [ -s "$WORK/close-$tag.port" ] && break
    sleep 0.01
  done
  cport="$(cat "$WORK/close-$tag.port" 2>/dev/null || echo 1)"
  timeout -k 5 600 "$PY" "$WORK/close.py" "$cport" "$runs" "$root" "$@" || code=1
  kill "$cpid" 2>/dev/null
  wait "$cpid" 2>/dev/null
  return "$code"
}
# The lingering close broken, in std/http or under it in std/tls: five
# copies, built here beside the good rounds below (a cache of each own,
# seeded from the shared one), then judged at the end: the case that
# names the break, three runs, must fail - and the client's own close
# where that is named. Moved here from test/cli/std_http_exercise.sh with
# the close server they run against.
close_mut_pids=""
close_mut() { # close_mut <name> <module> <old> <new>: build the copy
  local name="$1" module="$2" old="$3" new="$4"
  [ "$h2_built" -eq 1 ] && [ -n "$PY" ] || return 0
  (
    rm -rf "$WORK/$name"
    mkdir -p "$WORK/$name/std"
    if OLD="$old" NEW="$new" "$PY" - "$REPO/src/std/$module" "$WORK/$name/std/$module" >"$WORK/$name.log" 2>&1 <<'PY'
import os, sys
src = open(sys.argv[1], encoding="utf-8").read()
old = os.environ["OLD"]
if src.count(old) != 1:
    raise SystemExit("patch site missing or not unique: " + old)
open(sys.argv[2], "w", encoding="utf-8", newline="\n").write(src.replace(old, os.environ["NEW"], 1))
PY
    then
      seed_cache "$WORK/$name/cache" http2_exercise.ri
      RIS_CACHE_DIR="$WORK/$name/cache" RIS_PATH="$WORK/$name${PSEP}$REPO/src${PSEP}$REPO/samples/ris" \
        timeout 50 "$RIS" build -o "$WORK/$name.bin" "$REPO/test/cli/http2_exercise.ri" >"$WORK/$name.log" 2>&1
    else
      false
    fi
    echo $? >"$WORK/$name.built"
  ) &
  close_mut_pids="$close_mut_pids $!"
}
close_mut close_nolinger http.ri '    else
      linger
    end' '    else
      @state.value.socket.close
    end'
close_mut close_nohalf http.ri '    socket.close_write
' ''
close_mut close_nodrain tls.ri '    drain unless @eof
' ''
close_mut close_notify tls.ri '    close_write
    drain unless @eof' '    drain unless @eof'
close_mut close_client_tls http.ri '    elsif stream = @state.value.stream
      stream.close
    else' '    elsif stream = @state.value.stream
      close_now
    else'
# Five runs a case by default, CLOSE_RUNS= for more: closed at once, the
# old server lost every run of every case but two in 50 (above), so five
# catch it many times over, and each broken copy below fails the first of
# its three runs of the case that names it.
CLOSE_RUNS="${CLOSE_RUNS:-5}"
# The --release build serves: a lingering close waits a second at most
# for what the client still sends, and the plain build's TLS
# drains 8 MiB in 0.21 s on Linux (x86-64), the release build's in 0.04
# s - a Windows runner's plain build nearer the second than a check that
# must hold every run should stand. The broken copies below are plain
# builds: each need only fail.
CLOSE_BIN="$WORK/h2-release"
[ -x "$CLOSE_BIN" ] || [ -x "$CLOSE_BIN.exe" ] || CLOSE_BIN="$H2BIN"
close_ready=0
if [ "$h2_built" -ne 1 ] || [ -z "$PY" ]; then
  echo "  skipped: no server built, or no python3 to be the client"
else
  close_ready=1
  # Plain and over TLS beside each other, each with its own server.
  { close_round plain "$CLOSE_BIN" "$CLOSE_RUNS" plain >"$WORK/close-plain.out" 2>&1; echo $? >"$WORK/close-plain.code"; } &
  round_pids=$!
  if [ -s "$WORK/tls/p256.pem" ]; then
    { close_round tls "$CLOSE_BIN" "$CLOSE_RUNS" tls >"$WORK/close-tls.out" 2>&1; echo $? >"$WORK/close-tls.code"; } &
    round_pids="$round_pids $!"
  fi
  wait $round_pids
  echo "  plain, $CLOSE_RUNS runs a case:"
  cat "$WORK/close-plain.out"
  [ "$(cat "$WORK/close-plain.code")" = 0 ] || status=1
  if [ -s "$WORK/tls/p256.pem" ]; then
    echo "  over std/tls (TLS 1.3, the P-256 leaf), $CLOSE_RUNS runs a case:"
    cat "$WORK/close-tls.out"
    [ "$(cat "$WORK/close-tls.code")" = 0 ] || status=1
  else
    echo "  over TLS: skipped, no certificates (no python3 with cryptography to make them)"
  fi
fi
# The client's close, against a Python server that answers one request on
# a kept connection and then waits for the client's end - over TLS its
# close_notify, which Python is told to insist on - holds its own end back
# 300 ms, and closes: close_notify first over TLS, and Python reads
# whether the client's socket took it or answered with a reset. A client
# that lingers waits for that end before its close returns; one that
# closes at once is gone, and is reset by what comes after.
cat >"$WORK/close_server.py" <<'PY'
import os, socket, ssl, sys, time

# close_server.py PORTFILE [CHAIN KEY]
listener = socket.create_server(("127.0.0.1", 0))
with open(sys.argv[1] + ".tmp", "w", newline="\n") as f:
    f.write(str(listener.getsockname()[1]))
os.replace(sys.argv[1] + ".tmp", sys.argv[1])
listener.settimeout(60)
raw, _ = listener.accept()
raw.settimeout(10)
s = raw
if len(sys.argv) > 3:
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.load_cert_chain(sys.argv[2], sys.argv[3])
    s = ctx.wrap_socket(raw, server_side=True, suppress_ragged_eofs=False)
said = []
try:
    head = b""
    while b"\r\n\r\n" not in head:
        more = s.recv(65536)
        if not more:
            raise SystemExit("FAIL: the client went before its request")
        head += more
    s.sendall(b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok")
    if s.recv(1) != b"":
        raise SystemExit("FAIL: the client sent more after its request")
    said.append("the client's close_notify, then" if s is not raw else "the client's end, then")
    time.sleep(0.3)
    if s is not raw:
        raw = s.unwrap()
    else:
        raw.shutdown(socket.SHUT_WR)
    if raw.recv(1) != b"":
        raise SystemExit("FAIL: bytes after the client's end")
    time.sleep(0.2)
    err = raw.getsockopt(socket.SOL_SOCKET, socket.SO_ERROR)
    said.append("this side's end 300 ms later taken with no reset" if err == 0 else "this side's end answered with a reset (%d)" % err)
except OSError as e:
    said.append("%s: %s" % (type(e).__name__, e))
raw.close()
print(" ".join(said))
PY
# client_close_round <binary> [tls]: the iyi client's close against the
# Python server above; prints what each end saw.
client_close_round() { # client_close_round <binary> [tls] [tag]
  local bin="$1" over="${2:-}" tag="${3:-cserve}" spid sport
  rm -f "$WORK/$tag.port"
  if [ -n "$over" ]; then
    "$PY" "$WORK/close_server.py" "$WORK/$tag.port" "$WORK/tls/p256.pem" "$WORK/tls/leaf.key" >"$WORK/$tag.sout" 2>&1 &
  else
    "$PY" "$WORK/close_server.py" "$WORK/$tag.port" >"$WORK/$tag.sout" 2>&1 &
  fi
  spid=$!
  ris_ready_until=$((SECONDS + 10))
  while [ "$SECONDS" -lt "$ris_ready_until" ]; do
    [ -s "$WORK/$tag.port" ] && break
    sleep 0.01
  done
  sport="$(cat "$WORK/$tag.port" 2>/dev/null || echo 1)"
  if [ -n "$over" ]; then
    timeout -k 5 60 "$bin" close-client "https://localhost:$sport" "$WORK/tls/root.pem" 2>&1
  else
    timeout -k 5 60 "$bin" close-client "http://127.0.0.1:$sport" 2>&1
  fi
  wait "$spid"
  cat "$WORK/$tag.sout"
}
# client_close_holds <output>: the client waited for the server's end, a
# second at most, and the server saw a clean close.
client_close_holds() {
  local ms
  ms="$(printf '%s\n' "$1" | sed -n 's/^200 ok closed in \([0-9]*\) ms$/\1/p')"
  [ -n "$ms" ] && [ "$ms" -ge 250 ] && [ "$ms" -lt 1000 ] &&
    printf '%s\n' "$1" | grep -q "taken with no reset"
}
if [ "$close_ready" -eq 1 ]; then
  for over in "" tls; do
    [ -n "$over" ] && [ ! -s "$WORK/tls/p256.pem" ] && continue
    got="$(client_close_round "$H2BIN" "$over")"
    if client_close_holds "$got"; then
      echo "  the client's close${over:+ over TLS}: $(printf '%s' "$got" | tr '\n' ';' | sed 's/;/; /g')"
    else
      echo "  FAIL: the client's close${over:+ over TLS}: $(printf '%s' "$got" | tr '\n' ';' | sed 's/;/; /g')"
      status=1
    fi
  done
fi

# The broken copies: close_judge <label> <name> <plain|tls|-> <case>
# <client|client-tls|->, each beside the others.
mkdir -p "$WORK/closeres"
close_judge() {
  local label="$1" name="$2" over="$3" case_name="$4" client="$5" got said=""
  if [ "$(cat "$WORK/$name.built" 2>/dev/null)" != 0 ]; then
    printf '%s\n' "  FAIL: $label: the broken copy did not build" "$(sed -n '1,6p' "$WORK/$name.log" | sed 's/^/    /')"
    return 1
  fi
  if [ "$over" != - ]; then
    close_round "$name" "$WORK/$name.bin" 3 "$over" "$case_name" >"$WORK/$name.out" 2>&1
    if grep -qF -- "FAIL: $case_name:" "$WORK/$name.out"; then
      said="  $label: caught: $(grep -m1 -F -- "FAIL: $case_name:" "$WORK/$name.out" | sed 's/^ *FAIL: //' | cut -c1-150)"
    else
      printf '%s\n' "  FAIL: $label: the close cases did not fail at \"$case_name\"" "$(tail -4 "$WORK/$name.out" | sed 's/^/    /')"
      return 1
    fi
  fi
  if [ "$client" != - ]; then
    got="$(client_close_round "$WORK/$name.bin" "${client#client}" "$name-c")"
    if client_close_holds "$got"; then
      echo "  FAIL: $label: the client's close held on a broken copy: $(printf '%s' "$got" | tr '\n' ' ')"
      return 1
    fi
    said="${said:+$said
}  $label: caught at the client's close: $(printf '%s' "$got" | tr '\n' ' ' | cut -c1-140)"
  fi
  printf '%s\n' "$said"
}
if [ "$close_ready" -eq 1 ]; then
  wait $close_mut_pids
  echo "== the lingering close broken: each copy must fail"
  tls_ok=""
  [ -s "$WORK/tls/p256.pem" ] && tls_ok=1
  set -- \
    "the linger removed: a close at once|close_nolinger|plain|http.client, Connection: close|client" \
    "close_write skipped: the sending half never shut|close_nohalf|plain|Python reading as it sends, Connection: close|-" \
    "TLS: the drain removed|close_nodrain|tls|http.client, Connection: close|-" \
    "TLS: close_write skipped by close, so no close_notify|close_notify|tls|Python reading as it sends, Connection: close|-" \
    "TLS: the client closing at once|close_client_tls|-|-|client-tls"
  n=0
  judge_pids=""
  for spec in "$@"; do
    n=$((n + 1))
    IFS='|' read -r label name over case_name client <<<"$spec"
    if [ -z "$tls_ok" ] && case "$over$client" in *tls*) true ;; *) false ;; esac; then
      echo "  $label: skipped, no certificates" >"$WORK/closeres/$n"
      continue
    fi
    { close_judge "$label" "$name" "$over" "$case_name" "$client" >"$WORK/closeres/$n" 2>&1 || touch "$WORK/closeres/failed"; } &
    judge_pids="$judge_pids $!"
  done
  wait $judge_pids
  for i in $(seq 1 "$n"); do cat "$WORK/closeres/$i"; done
  [ -e "$WORK/closeres/failed" ] && status=1
fi

echo

exit "$status"
