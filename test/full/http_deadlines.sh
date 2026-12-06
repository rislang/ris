#!/usr/bin/env bash
# HTTP integration: deadlines.
. "$(dirname "$0")/../cli/lib/http_setup.sh"
. "$REPO/test/cli/lib/http_h2.sh"
. "$REPO/test/cli/lib/http_certs.sh"
https_ready=1
echo "== HTTPS: the server's connection cap and request deadline"
# `Server.answer(max_connections: 2, timeout_ms: 3000, a tls_config,
# request_timeout_ms: 5000)` (http2_exercise's serve-guarded, the P-256
# leaf) against slow clients written here over Python's ssl. Two
# connections hold both places and a third is queued, not refused: its
# handshake goes unanswered until one of the two closes, and then it is
# served. A head sent a byte every half second is cut off at 3 s, as it was
# before; a body sent so - over HTTP/1.1, and over HTTP/2 a DATA frame of
# one byte at a time - at 5 s, where before each read's own 3 s limit was
# all it met and the body went on for as long as it dripped. Each close
# must come within 90% of its deadline and 1.5 s past it for the head (so
# a head held to the request's 5 s is caught), 2.5 s for a body, unanswered.
cat >"$WORK/guard.py" <<'PY'
import select, socket, ssl, struct, sys, threading, time

port, root = int(sys.argv[1]), sys.argv[2]
head_ms, request_ms = int(sys.argv[3]), int(sys.argv[4])
# How long a drip goes on: five seconds past the latest close judged in
# time (a body's, at the deadline and 2.5 s), where it was 30. A close
# after that fails as a close outside its time would, and the two copies
# that never close waited out all 30 s each.
LIMIT = (request_ms + 2500) / 1000 + 5
cases = sys.argv[5:] or ["cap", "head", "body", "h2"]
failed = 0


def connect(alpn, timeout=20):
    ctx = ssl.create_default_context(cafile=root)
    ctx.set_alpn_protocols([alpn])
    raw = socket.create_connection(("127.0.0.1", port), timeout=timeout)
    try:
        return ctx.wrap_socket(raw, server_hostname="localhost")
    except BaseException:
        raw.close()
        raise


def drip(s, first, unit, every=0.5, limit=LIMIT):
    """Sends *first*, then *unit* every *every* seconds, reading what comes:
    the seconds until the server closed (None if it had not in *limit*),
    and what it sent."""
    start = time.monotonic()
    got = b""
    s.sendall(first)
    # A record with no data in it - a TLS 1.3 NewSessionTicket, which the
    # server sends after the handshake - makes the socket readable while
    # recv has nothing to give: waited for unbounded, the drip stopped and
    # the server's pause between reads (3 s) closed it, not the deadline.
    s.settimeout(every)
    last = start
    while time.monotonic() - start < limit:
        wait = max(0.0, every - (time.monotonic() - last))
        if s.pending() or select.select([s], [], [], wait)[0]:
            try:
                chunk = s.recv(65536)
            except TimeoutError:
                chunk = None
            except (ssl.SSLError, OSError):
                return time.monotonic() - start, got
            if chunk is not None:
                if not chunk:
                    return time.monotonic() - start, got
                got += chunk
                continue
        try:
            s.sendall(unit)
        except (ssl.SSLError, OSError):
            return time.monotonic() - start, got
        last = time.monotonic()
    return None, got


def judge(name, closed, low_ms, high_ms, extra=None):
    global failed
    if closed is None:
        print(f"FAIL {name}: still open after {LIMIT:.1f} s")
        failed += 1
    elif not (low_ms <= closed * 1000 <= high_ms):
        print(f"FAIL {name}: closed after {closed:.1f} s, outside {low_ms / 1000:.1f}-{high_ms / 1000:.1f} s")
        failed += 1
    elif extra:
        print(f"FAIL {name}: {extra}")
        failed += 1
    else:
        print(f"ok {name}: closed after {closed:.1f} s")


def hpack(fields):
    # Literal header fields without indexing, new names (RFC 7541 6.2.2).
    out = b""
    for name, value in fields:
        out += b"\x00" + bytes([len(name)]) + name + bytes([len(value)]) + value
    return out


def frame(kind, flags, stream, payload):
    return struct.pack(">I", len(payload))[1:] + bytes([kind, flags]) + struct.pack(">I", stream) + payload


for case in cases:
    if case == "cap":
        # Two connections hold both places; a third waits in the listen
        # queue - its handshake unanswered - until one of them closes.
        # SO_REUSEPORT may queue b at a's listener (SPEC 5.6), where its
        # handshake waits out a's 3 s head limit while the other place is
        # free, and the third is served at once: b must be answered well
        # inside that limit, or both are dropped and the pair tried again.
        a = b = None
        for attempt in range(10):
            a = connect("http/1.1")
            try:
                b = connect("http/1.1", timeout=head_ms / 2000)
                break
            except (TimeoutError, ssl.SSLError, OSError):
                a.close()
                a = None
        if b is None:
            print("FAIL cap: no two connections were served at once in 10 tries")
            failed += 1
            continue
        seen = {}

        def third():
            try:
                c = connect("http/1.1", timeout=15)
                seen["at"] = time.monotonic()
                c.sendall(b"GET /echo?x=third HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
                data = b""
                while True:
                    chunk = c.recv(65536)
                    if not chunk:
                        break
                    data += chunk
                seen["answer"] = data.split(b"\r\n")[0].decode()
            except Exception as e:
                seen["error"] = repr(e)

        t = threading.Thread(target=third)
        t.start()
        time.sleep(1.0)
        closed_at = time.monotonic()
        a.close()
        t.join(20)
        b.close()
        if "error" in seen or "at" not in seen:
            print(f"FAIL cap: the third connection was not served: {seen.get('error', 'no answer in 20 s')}")
            failed += 1
        elif seen["at"] < closed_at:
            print(f"FAIL cap: the third connection was served {closed_at - seen['at']:.1f} s before a place was free")
            failed += 1
        elif seen.get("answer") != "HTTP/1.1 200 OK":
            print(f"FAIL cap: the third connection was answered {seen.get('answer')!r}")
            failed += 1
        else:
            print(f"ok cap: the third connection waited, then was served {seen['at'] - closed_at:.2f} s after a place was free: {seen['answer']}")
    elif case == "head":
        s = connect("http/1.1")
        closed, got = drip(s, b"GET /echo HTTP/1.1\r\nHost: localhost\r\nX-Drip: ", b"a")
        judge("a head a byte at a time", closed, head_ms * 0.9, head_ms + 1500, f"answered {got[:40]!r}" if got else None)
    elif case == "body":
        s = connect("http/1.1")
        closed, got = drip(s, b"POST /echo HTTP/1.1\r\nHost: localhost\r\nContent-Length: 100\r\n\r\n", b"b")
        judge("a body a byte at a time", closed, request_ms * 0.9, request_ms + 2500, f"answered {got[:40]!r}" if got else None)
    elif case == "h2":
        s = connect("h2")
        if s.selected_alpn_protocol() != "h2":
            print(f"FAIL an HTTP/2 body a frame of a byte at a time: ALPN chose {s.selected_alpn_protocol()!r}")
            failed += 1
            continue
        head = hpack([(b":method", b"POST"), (b":scheme", b"https"), (b":path", b"/echo"),
                      (b":authority", b"localhost"), (b"content-length", b"100")])
        first = b"PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n" + frame(4, 0, 0, b"") + frame(1, 4, 1, head)
        closed, got = drip(s, first, frame(0, 0, 1, b"c"))
        # Anything but SETTINGS, GOAWAY and WINDOW_UPDATE is an answer.
        kinds, at = set(), 0
        while at + 9 <= len(got):
            kinds.add(got[at + 3])
            at += 9 + int.from_bytes(got[at:at + 3], "big")
        judge("an HTTP/2 body a frame of a byte at a time", closed, request_ms * 0.9, request_ms + 2500,
              f"answered frames of types {sorted(kinds)}" if kinds - {4, 7, 8} else None)
sys.exit(1 if failed else 0)
PY
# guarded <binary> <output> [case...]: the slow clients against that
# binary's serve-guarded; answers whether every case held.
guarded() {
  local bin="$1" out="$2" gpid
  shift 2
  rm -f "$WORK/guarded.port"
  "$bin" serve-guarded "$WORK/guarded.port" "$WORK/tls/p256.pem" "$WORK/tls/leaf.key" 2 3000 5000 >"$WORK/guarded.log" 2>&1 &
  gpid=$!
  ris_ready_until=$((SECONDS + 10))
  while [ "$SECONDS" -lt "$ris_ready_until" ]; do
    [ -s "$WORK/guarded.port" ] && break
    sleep 0.01
  done
  timeout -k 5 180 "$PY" "$WORK/guard.py" "$(cat "$WORK/guarded.port" 2>/dev/null || echo 1)" "$WORK/tls/root.pem" 3000 5000 "$@" >"$out" 2>&1
  local code=$?
  kill "$gpid" 2>/dev/null
  wait "$gpid" 2>/dev/null
  return $code
}
guard_ready=0
if [ "$https_ready" -ne 1 ] || [ -z "$PY" ]; then
  echo "  skipped: no HTTPS server from the section above, or no python3 to be the slow clients"
else
  guard_ready=1
  guarded "$H2BIN" "$WORK/guarded.out"
  code=$?
  sed 's/^ok /  /; s/^FAIL /  FAIL: /' "$WORK/guarded.out"
  [ "$code" -eq 0 ] || status=1
fi

echo

exit "$status"
