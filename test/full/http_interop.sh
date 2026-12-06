#!/usr/bin/env bash
# HTTP integration: interop.
. "$(dirname "$0")/../cli/lib/http_setup.sh"
echo "== Python's http.client against the server"
if "$RIS" build -o "$WORK/server" "$REPO/test/cli/std_http_server.ri" >"$WORK/server.build.log" 2>&1; then
  "$WORK/server" > "$WORK/server.out" 2>&1 &
  server_pid=$!
  port=$(await_port "$WORK/server.out" "$server_pid")
  if [ -z "$port" ]; then
    echo "  the server printed no port"
    sed -n '1,5p' "$WORK/server.out" | sed 's/^/    /'
    kill "$server_pid" 2>/dev/null
    status=1
  elif [ -z "$PY" ]; then
    echo "  skipped: no working python3, so its http.client was not run against the server"
    kill "$server_pid" 2>/dev/null
  elif { PORT="$port" "$PY" - <<'PY'
import http.client, os, shutil, subprocess, sys, gzip, zlib
try:
    from compression import zstd  # Python 3.14
except ImportError:
    zstd = None
from email.mime.multipart import MIMEMultipart
from email.mime.base import MIMEBase
from email.mime.text import MIMEText
import email.policy
port = int(os.environ["PORT"])
c = http.client.HTTPConnection("127.0.0.1", port, timeout=10)
bad = 0
def check(cond, what):
    global bad
    if not cond:
        print("  FAIL:", what); bad += 1
# three requests on one keep-alive connection
c.request("POST", "/echo?k=v", body=b"payload", headers={"Content-Type": "text/plain"})
r = c.getresponse(); body = r.read()
check(r.status == 200 and body == b"payload", f"echo: {r.status} {body!r}")
check(r.getheader("X-Method") == "POST" and r.getheader("X-Query") == "k=v" and r.getheader("Content-Type") == "text/plain", "echo headers")
c.request("GET", "/missing"); r = c.getresponse(); body = r.read()
check(r.status == 404 and body == b"no /missing\n", f"404: {r.status} {body!r}")
c.request("GET", "/big"); r = c.getresponse(); body = r.read()
check(r.status == 200 and len(body) == 1000000 and body == b"x" * 1000000, f"a megabyte: {len(body)}")
# chunked request body, http.client style
c.request("PUT", "/echo", body=iter([b"ab", b"cd", b"e"]), encode_chunked=True)
r = c.getresponse(); body = r.read()
check(r.status == 200 and body == b"abcde" and r.getheader("X-Method") == "PUT", f"chunked: {r.status} {body!r}")
# gzip, which Python's own gzip undoes: whole, and a stream a piece at a time
c.request("GET", "/text", headers={"Accept-Encoding": "gzip"}); r = c.getresponse(); body = r.read()
check(r.getheader("Content-Encoding") == "gzip" and gzip.decompress(body) == b"all work and no play makes jack a dull boy\n" * 2500, f"gzip: {r.getheader('Content-Encoding')} {len(body)} bytes")
c.request("GET", "/stream", headers={"Accept-Encoding": "gzip"}); r = c.getresponse(); body = r.read()
d = zlib.decompressobj(31)
plain = d.decompress(body) + d.flush()
check(r.getheader("Content-Encoding") == "gzip" and d.eof and plain == b"".join((("piece %d " % i) * 100 + "\n").encode() for i in range(10)), f"a gzip stream: {len(plain)} bytes, eof {d.eof}")
# zstd, which Python's compression.zstd undoes: a whole body at gzip's
# weight or above, gzip where the client wants it more, and a stream
# gzip or as it is, never zstd
text = b"all work and no play makes jack a dull boy\n" * 2500
streamed = b"".join((("piece %d " % i) * 100 + "\n").encode() for i in range(10))
said = "zstd unchecked: no compression.zstd in this Python"
if zstd:
    c.request("GET", "/text", headers={"Accept-Encoding": "gzip, deflate, zstd"}); r = c.getresponse(); body = r.read()
    check(r.getheader("Content-Encoding") == "zstd" and r.getheader("Vary") == "Accept-Encoding" and zstd.decompress(body) == text, f"zstd: {r.getheader('Content-Encoding')} {len(body)} bytes")
    c.request("GET", "/text", headers={"Accept-Encoding": "zstd;q=0.5, gzip;q=0.8"}); r = c.getresponse(); body = r.read()
    check(r.getheader("Content-Encoding") == "gzip" and gzip.decompress(body) == text, f"gzip preferred: {r.getheader('Content-Encoding')}")
    c.request("GET", "/stream", headers={"Accept-Encoding": "zstd"}); r = c.getresponse(); body = r.read()
    check(r.getheader("Content-Encoding") is None and body == streamed, f"a stream to a client of zstd alone: {r.getheader('Content-Encoding')}")
    said = "zstd whole as Python's compression.zstd reads it"
# curl --compressed asks for every coding its build decodes; with zstd
# among them, the server's choice is zstd, and curl undoes it.
curl = shutil.which("curl")
if curl and "zstd" in subprocess.run([curl, "--version"], capture_output=True, text=True).stdout.split("Features:")[-1].lower().split():
    out = subprocess.run([curl, "-sS", "--compressed", "-D", "-", f"http://127.0.0.1:{port}/text"], capture_output=True)
    head, _, got = out.stdout.partition(b"\r\n\r\n")
    check(out.returncode == 0 and b"\r\ncontent-encoding: zstd" in head.lower() and got == text, f"curl --compressed: {head!r}, {len(got)} bytes")
    said += ", and by curl --compressed"
else:
    said += "; curl --compressed unchecked: its build lists no zstd"
# multipart as Python's email package writes it
m = MIMEMultipart("form-data", boundary="py-boundary-1")
f = MIMEText("hello", "plain"); del f["Content-Type"]; del f["MIME-Version"]; del f["Content-Transfer-Encoding"]
f.add_header("Content-Disposition", "form-data", name="greeting"); m.attach(f)
u = MIMEBase("application", "json"); u.set_payload('{"k": [1, 2]}'); del u["MIME-Version"]
u.add_header("Content-Disposition", "form-data", name="doc", filename="d.json"); m.attach(u)
whole = m.as_bytes(policy=email.policy.HTTP)
body = whole[whole.index(b"\r\n\r\n") + 4:]
c.request("POST", "/parts", body=body, headers={"Content-Type": m["Content-Type"]}); r = c.getresponse(); got = r.read()
check(got == b'greeting|-|-|hello;doc|d.json|application/json|{"k": [1, 2]};', f"multipart from Python: {got!r}")
c.request("GET", "/stop"); r = c.getresponse(); body = r.read()
check(r.status == 200 and body == b"stopping", "stop")
c.close()
print("  requests on one connection, a chunked one, a megabyte, gzip whole and streamed, multipart, and stop; " + said)
sys.exit(1 if bad else 0)
PY
  }; then
    wait "$server_pid"
    grep -q "^stopped$" "$WORK/server.out" || { echo "  the server did not return from serve"; status=1; }
  else
    echo "  Python's client and the server disagree"
    kill "$server_pid" 2>/dev/null
    status=1
  fi
else
  echo "  the server did not build"
  tail -5 "$WORK/server.build.log"
  status=1
fi

echo
echo "== the client against a server that resets the connection after a whole answer"
# Read to the close, `HTTP.get` answered `SocketError` ("the connection was
# reset by the peer") for a whole 200 that the server reset 300 ms after
# it, where Python's http.client answers the 200: an answer is read as far
# as its framing says, and what the connection does after it is not read.
if [ -z "$PY" ]; then
  echo "  skipped: no working python3 to reset the connection with"
else
  cat > "$WORK/reset_client.ri" <<'RIS'
module main

import std/http::{HTTP, Response, HTTPError}
import std/socket::{SocketError}

case got = HTTP.get("http://127.0.0.1:#{Program.args[0]}/x")
in Response
  puts "#{got.status} #{got.body}"
in SocketError
  puts "SocketError: #{got.message}"
in HTTPError
  puts "HTTPError: #{got.message}"
in Cancelled
  puts "Cancelled"
end
RIS
  if ! "$RIS" build -o "$WORK/reset_client" "$WORK/reset_client.ri" > "$WORK/reset_client.build" 2>&1; then
    echo "  the client did not build"
    sed -n '1,8p' "$WORK/reset_client.build"
    status=1
  else
    "$PY" - > "$WORK/reset.server.out" 2>&1 <<'PY' &
import socket, struct, sys, time
ls = socket.socket()
ls.bind(("127.0.0.1", 0))
ls.listen(1)
print(ls.getsockname()[1], flush=True)
c, _ = ls.accept()
data = b""
while b"\r\n\r\n" not in data:
    data += c.recv(65536)
c.sendall(b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nhi")
time.sleep(0.3)
# A close with no lingering is a reset, on every platform.
linger = struct.pack("HH", 1, 0) if sys.platform == "win32" else struct.pack("ii", 1, 0)
c.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, linger)
c.close()
PY
    reset_pid=$!
    rport=$(await_port "$WORK/reset.server.out" "$reset_pid")
    said=$(timeout 30 "$WORK/reset_client" "$rport" 2>&1)
    wait "$reset_pid" 2>/dev/null
    if [ "$said" = "200 hi" ]; then
      echo "  a whole 200 that the server resets after is the 200"
    else
      echo "  the client answered: $said"
      status=1
    fi
  fi
fi

echo
echo "== the client against Python's server"
# What Python's zlib writes - gzip, deflate in zlib's envelope and bare -
# and its compression.zstd (Python 3.14) - one frame, two, a window of
# 8 MiB taken and one of 16 MiB refused - undone by the client as it
# arrives; a redirect chain; a multipart body the client built, read back
# by Python's email parser; and a chunked upload from a stream, read by
# Python's server.
if [ -z "$PY" ]; then
  echo "  skipped: no working python3 to serve with"
else
  printf 'one line of the upload\n%.0s' $(seq 1 4000) > "$WORK/upload.txt"
  cat > "$WORK/py_client.ri" <<'RIS'
module main

import std/http::{HTTP, HTTPError, MultipartBuilder}
import std/file::{File}

base = "http://127.0.0.1:#{Program.args[0]}"
paths = ["/gzip", "/deflate", "/raw-deflate"]
paths = paths + ["/zstd", "/zstd-frames", "/zstd-8mib"] if Program.args.size > 2
paths.each do |path|
  r = HTTP.get(base + path).or_panic
  puts "#{path} #{r.decoded?} #{r.body.bytesize} #{r.body == "python's own words " * 1000}"
end
if Program.args.size > 2
  wide = HTTP.get(base + "/zstd-16mib")
  puts "/zstd-16mib #{wide.is_a?(HTTPError) ? wide.message : "answered"}"
end
hop = HTTP.post(base + "/hop", "dropped").or_panic
puts "hop #{hop.status} #{hop.body} #{hop.url}"
built = MultipartBuilder.new
built.field("name", "value")
built.file("upload", "notes.txt", "a\r\nb--c\r\n")
parts = HTTP.post(base + "/parts", built.finish, {"Content-Type" => built.content_type}).or_panic
puts "parts #{parts.body}"
up = HTTP.put(base + "/upload", File.open(Program.args[1])).or_panic
puts "upload #{up.body}"
HTTP.get(base + "/stop")
RIS
  if ! "$RIS" build -o "$WORK/py_client" "$WORK/py_client.ri" > "$WORK/py_client.build" 2>&1; then
    echo "  the client did not build"
    sed -n '1,8p' "$WORK/py_client.build"
    status=1
  else
    "$PY" - > "$WORK/py_server.out" 2>&1 <<'PY' &
import gzip, zlib, sys, email.parser, email.policy
from http.server import HTTPServer, BaseHTTPRequestHandler
try:
    from compression import zstd
    from compression.zstd import ZstdCompressor, CompressionParameter
except ImportError:
    zstd = None

text = b"python's own words " * 1000

# A frame with no content size, asking for a window of 2^log bytes.
def windowed(log):
    c = ZstdCompressor(options={CompressionParameter.window_log: log})
    return c.compress(text) + c.flush()

class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *a): pass
    def answer(self, status, body, headers=()):
        self.send_response(status)
        for k, v in headers: self.send_header(k, v)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)
    def do_GET(self):
        accepts = self.headers.get("Accept-Encoding", "")
        if self.path == "/gzip":
            self.answer(200, gzip.compress(text), [("Content-Encoding", "gzip")])
        elif self.path == "/deflate":
            self.answer(200, zlib.compress(text), [("Content-Encoding", "deflate")])
        elif self.path == "/raw-deflate":
            c = zlib.compressobj(9, zlib.DEFLATED, -15)
            self.answer(200, c.compress(text) + c.flush(), [("Content-Encoding", "deflate")])
        elif self.path == "/zstd" and zstd:
            self.answer(200, zstd.compress(text), [("Content-Encoding", "zstd")])
        elif self.path == "/zstd-frames" and zstd:
            self.answer(200, zstd.compress(text[:7000]) + zstd.compress(text[7000:]), [("Content-Encoding", "zstd")])
        elif self.path == "/zstd-8mib" and zstd:
            self.answer(200, windowed(23), [("Content-Encoding", "zstd")])
        elif self.path == "/zstd-16mib" and zstd:
            self.answer(200, windowed(24), [("Content-Encoding", "zstd")])
        elif self.path == "/landed":
            self.answer(200, f"{self.command} accepts={accepts}".encode())
        elif self.path == "/stop":
            self.answer(200, b"bye")
            self.server.done = True
        else:
            self.answer(404, b"no")
    def do_POST(self):
        n = int(self.headers.get("Content-Length", "0"))
        body = self.rfile.read(n)
        if self.path == "/hop":
            self.answer(303, b"", [("Location", "/landed")])
        elif self.path == "/parts":
            msg = email.parser.BytesParser(policy=email.policy.HTTP).parsebytes(
                b"Content-Type: " + self.headers["Content-Type"].encode() + b"\r\n\r\n" + body)
            said = ";".join(f"{p.get_param('name', header='content-disposition')}|{p.get_filename()}|{p.get_content_type()}|{p.get_payload(decode=True)!r}" for p in msg.iter_parts())
            self.answer(200, said.encode())
    def do_PUT(self):
        size = 0
        chunks = 0
        if self.headers.get("Transfer-Encoding") == "chunked":
            while True:
                n = int(self.rfile.readline().split(b";")[0], 16)
                if n == 0:
                    self.rfile.readline()
                    break
                size += len(self.rfile.read(n)); self.rfile.readline(); chunks += 1
        self.answer(200, f"{size} bytes in {chunks} chunks".encode())

s = HTTPServer(("127.0.0.1", 0), Handler)
s.done = False
print(s.server_address[1], flush=True)
while not s.done:
    s.handle_request()
PY
    py_pid=$!
    pport=$(await_port "$WORK/py_server.out" "$py_pid")
    zstd_args="" zstd_lines=""
    if "$PY" -c 'import compression.zstd' 2>/dev/null; then
      zstd_args="zstd"
      zstd_lines="
/zstd true 19000 true
/zstd-frames true 19000 true
/zstd-8mib true 19000 true
/zstd-16mib HTTP: the body's coding: zstd: the frame needs a window of 16777216 bytes, past the limit of 8388608"
    fi
    said=$(timeout 60 "$WORK/py_client" "$pport" "$WORK/upload.txt" $zstd_args 2>&1)
    wait "$py_pid" 2>/dev/null
    expected="/gzip true 19000 true
/deflate true 19000 true
/raw-deflate true 19000 true$zstd_lines
hop 200 GET accepts=gzip, deflate, zstd http://127.0.0.1:$pport/landed
parts name|None|text/plain|b'value';upload|notes.txt|text/plain|b'a\\r\\nb--c\\r\\n'
upload 92000 bytes in 2 chunks"
    if [ "$said" = "$expected" ]; then
      echo "  gzip, deflate both ways, ${zstd_args:+zstd one frame and two, its window refused past 8 MiB, }a 303 to a GET, multipart read by Python's email parser, a chunked upload"
    else
      echo "  the client and Python's server disagree:"
      printf '%s\n' "$said" | sed 's/^/    got:  /'
      printf '%s\n' "$expected" | sed 's/^/    want: /'
      status=1
    fi
  fi
fi

echo

exit "$status"
