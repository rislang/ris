#!/usr/bin/env bash
# HTTP integration: frames.
. "$(dirname "$0")/../cli/lib/http_setup.sh"
. "$REPO/test/cli/lib/http_h2.sh"
echo "== HTTP/2: raw frames against the server (RFC 9113's errors)"
# Each case a connection of its own, its frames written by hand - the
# header blocks as HPACK literals without indexing - and the answer read
# as frames: the GOAWAY a connection error ends with and its code, or the
# RST_STREAM a stream error is, the connection then still answering PING.
if [ "$h2_built" -ne 1 ] || [ -z "$PY" ]; then
  echo "  skipped: no server built, or no python3 to write frames with"
else
  h2_serve
  cat >"$WORK/h2frames.py" <<'PY'
import socket, struct, sys, time
port = int(sys.argv[1])
# Cases named after the port are the only ones asked: a broken copy is
# judged by the one its break names, and against a server broken there the
# others proved nothing and could wait out their reads.
ONLY = set(sys.argv[2:])
PREFACE = b"PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"
NAMES = {0: "NO_ERROR", 1: "PROTOCOL_ERROR", 3: "FLOW_CONTROL_ERROR", 5: "STREAM_CLOSED", 6: "FRAME_SIZE_ERROR",
         9: "COMPRESSION_ERROR", 11: "ENHANCE_YOUR_CALM", 7: "REFUSED_STREAM"}

def frame(kind, flags, stream, payload=b""):
    return struct.pack(">I", len(payload))[1:] + bytes([kind, flags]) + struct.pack(">I", stream) + payload

def lit(name, value):
    def s(b):
        assert len(b) < 127
        return bytes([len(b)]) + b
    return b"\x00" + s(name.encode()) + s(value.encode())

def request(method="GET", path="/echo", extra=(), drop=()):
    fields = [(":method", method), (":scheme", "http"), (":path", path), (":authority", "127.0.0.1")]
    fields = [f for f in fields if f[0] not in drop] + list(extra)
    return b"".join(lit(k, v) for k, v in fields)

SETTINGS = frame(4, 0, 0)

def frames_of(sock):
    data = b""
    while True:
        while len(data) >= 9:
            n = int.from_bytes(data[:3], "big")
            if len(data) < 9 + n:
                break
            yield data[3], data[4], int.from_bytes(data[5:9], "big") & 0x7FFFFFFF, data[9:9 + n]
            data = data[9 + n:]
        try:
            more = sock.recv(65536)
        except (socket.timeout, ConnectionResetError):
            return
        if not more:
            return
        data += more

def run(sent, settings=True):
    sock = socket.create_connection(("127.0.0.1", port), timeout=5)
    try:
        sock.sendall(PREFACE + (SETTINGS if settings else b"") + sent)
    except OSError:
        pass  # the server answered and closed before it had read it all
    return sock

def goaway(sent, settings=True):
    return goaway_on(run(sent, settings))

# Each check closes its connection when it is done: one left open holds
# its server task, and a later connection SO_REUSEPORT hands that task's
# listener waits behind it (SPEC 5.6 yields only between requests).
def goaway_on(sock):
    with sock:
        for kind, flags, stream, payload in frames_of(sock):
            if kind == 7:
                return int.from_bytes(payload[4:8], "big")
    return None

# What a refused client still sends, in two pieces after pauses: a server
# that closed on the refusal resets the connection, and a send breaks -
# or the reset takes the refusal from the buffer before it is read.
def late(sock, rest):
    for piece in (rest[:len(rest) // 2], rest[len(rest) // 2:]):
        time.sleep(0.3)
        try:
            sock.sendall(piece)
        except OSError as e:
            return type(e).__name__
    return None

def goaway_late(sent, rest):
    sock = run(sent)
    broke = late(sock, rest)
    if broke:
        sock.close()
        return broke
    return goaway_on(sock)

def status_late(sent, rest):
    with socket.create_connection(("127.0.0.1", port), timeout=5) as sock:
        return status_late_on(sock, sent, rest)

def status_late_on(sock, sent, rest):
    sock.sendall(sent)
    broke = late(sock, rest)
    if broke:
        return broke
    data = b""
    try:
        while b"\r\n" not in data:
            more = sock.recv(65536)
            if not more:
                break
            data += more
    except OSError as e:
        return type(e).__name__
    return data.split(b"\r\n")[0].decode()

def reset_then_ping(sent):
    with run(sent) as sock:
        return reset_then_ping_on(sock)

def reset_then_ping_on(sock):
    code = None
    for kind, flags, stream, payload in frames_of(sock):
        if kind == 3 and stream == 1 and code is None:
            code = int.from_bytes(payload, "big")
            try:
                sock.sendall(frame(6, 0, 0, b"pingpong"))
            except OSError:
                return code, False
        elif kind == 6 and flags & 1 and payload == b"pingpong":
            return code, True
        elif kind == 7:
            return code, False
    return code, False

failures = 0
def expect(name, ask, want):
    global failures
    if ONLY and name not in ONLY:
        return
    got = ask()
    if got == want:
        print(f"  {name}: {NAMES.get(want, want)}")
    else:
        failures += 1
        print(f"  FAIL: {name}: {NAMES.get(got, got)} where {NAMES.get(want, want)} is the answer")

def stream_error(name, sent, want):
    global failures
    if ONLY and name not in ONLY:
        return
    code, alive = reset_then_ping(sent)
    if code == want and alive:
        print(f"  {name}: RST_STREAM {NAMES.get(want, want)}, and the connection answers PING after")
    else:
        failures += 1
        print(f"  FAIL: {name}: RST_STREAM {NAMES.get(code, code)}, alive {alive}, where {NAMES.get(want, want)} and alive")

# The ordinary: SETTINGS acknowledged, PING answered, an unknown frame type
# passed over.
if not ONLY:
    sock = run(frame(0xFA, 0, 0, b"ignored") + frame(6, 0, 0, b"12345678"))
    acked = pinged = False
    for kind, flags, stream, payload in frames_of(sock):
        acked = acked or (kind == 4 and flags & 1 == 1)
        if kind == 6 and flags & 1 and payload == b"12345678":
            pinged = True
            break
    if acked and pinged:
        print("  SETTINGS acknowledged, an unknown frame type passed over, PING answered with its bytes")
    else:
        failures += 1
        print(f"  FAIL: SETTINGS acknowledged {acked}, PING answered {pinged}")
    sock.close()

expect("the first frame not SETTINGS", lambda: goaway(frame(6, 0, 0, b"12345678"), settings=False), 1)
expect("DATA on stream 0", lambda: goaway(frame(0, 0, 0, b"x")), 1)
expect("a frame past 16384 bytes", lambda: goaway(frame(0, 0, 1, b"x" * 16385)), 6)
big = frame(0, 0, 1, b"x" * 16385)
expect("a frame past 16384 bytes, its rest sent after the GOAWAY", lambda: goaway_late(big[:200], big[200:]), 6)
expect("a malformed head, a body sent after the answer",
       lambda: status_late(b"POST /echo HTTP/1.1\r\nHost: x\r\nno colon here\r\nContent-Length: 8000\r\n\r\n", b"y" * 8000),
       "HTTP/1.1 400 Bad Request")
expect("a head past 1 MiB, more sent after the answer",
       lambda: status_late(b"GET / HTTP/1.1\r\nX-Big: " + b"a" * 1048600, b"a" * 8000), "HTTP/1.1 431 Request Header Fields Too Large")
expect("a broken chunk, more sent after the answer",
       lambda: status_late(b"POST /echo HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\nzz\r\n", b"y" * 8000),
       "HTTP/1.1 400 Bad Request")
expect("SETTINGS of 5 bytes", lambda: goaway(frame(4, 0, 0, b"\x00\x04\x00\x00\x00")), 6)
expect("SETTINGS_INITIAL_WINDOW_SIZE past 2^31-1", lambda: goaway(frame(4, 0, 0, b"\x00\x04\x80\x00\x00\x00")), 3)
expect("SETTINGS_MAX_FRAME_SIZE under 16384", lambda: goaway(frame(4, 0, 0, b"\x00\x05\x00\x00\x00\x64")), 1)
expect("SETTINGS_ENABLE_PUSH of 2", lambda: goaway(frame(4, 0, 0, b"\x00\x02\x00\x00\x00\x02")), 1)
expect("PING of 7 bytes", lambda: goaway(frame(6, 0, 0, b"1234567")), 6)
expect("a WINDOW_UPDATE of 0 for the connection", lambda: goaway(frame(8, 0, 0, b"\x00\x00\x00\x00")), 1)
expect("the connection's window past 2^31-1", lambda: goaway(frame(8, 0, 0, b"\x7f\xff\xff\xff")), 3)
expect("a stream with an even number", lambda: goaway(frame(1, 5, 2, request())), 1)
expect("a header block broken off by another frame", lambda: goaway(frame(1, 1, 1, request()) + frame(6, 0, 0, b"12345678")), 1)
expect("CONTINUATION with no header block open", lambda: goaway(frame(9, 4, 1, request())), 1)
expect("a CONTINUATION flood", lambda: goaway(frame(1, 1, 1, request()) + b"".join(frame(9, 0, 1, b"\x00" * 16000) for _ in range(70))), 11)
expect("a header block that does not decode", lambda: goaway(frame(1, 5, 1, b"\x80")), 9)
expect("a PUSH_PROMISE from a client", lambda: goaway(frame(5, 4, 0, b"\x00\x00\x00\x02")), 1)
expect("RST_STREAM on a stream never opened", lambda: goaway(frame(3, 0, 5, b"\x00\x00\x00\x08")), 1)
expect("HEADERS on a closed stream", lambda: goaway(frame(1, 5, 1, request()) + frame(1, 5, 1, request())), 5)
stream_error("a field name in upper case", frame(1, 5, 1, request(extra=[("X-Up", "1")])), 1)
stream_error("no :method", frame(1, 5, 1, request(drop=[":method"])), 1)
stream_error("an empty :path", frame(1, 5, 1, request(path="")), 1)
stream_error("a connection-specific field", frame(1, 5, 1, request(extra=[("connection", "keep-alive")])), 1)
stream_error("te other than trailers", frame(1, 5, 1, request(extra=[("te", "gzip")])), 1)
stream_error("a value ending in white space", frame(1, 5, 1, request(extra=[("x-a", "b ")])), 1)
stream_error("an unknown pseudo-header", frame(1, 5, 1, request(extra=[(":protocol", "x")])), 1)
stream_error("a pseudo-header after a field", frame(1, 5, 1, lit("x-a", "1") + request()), 1)
stream_error("a body shorter than its content-length",
             frame(1, 4, 1, request("POST", extra=[("content-length", "10")])) + frame(0, 1, 1, b"12345"), 1)
stream_error("trailers without END_STREAM",
             frame(1, 4, 1, request("POST")) + frame(0, 0, 1, b"12345") + frame(1, 4, 1, lit("x-t", "1")), 1)
stream_error("a stream depending on itself", frame(2, 0, 1, b"\x00\x00\x00\x01\x10"), 1)
sys.exit(1 if failures else 0)
PY
  "$PY" "$WORK/h2frames.py" "$H2PORT" || status=1
  h2_stop
fi

echo

exit "$status"
