#!/usr/bin/env bash
# HTTP integration: client tls.
. "$(dirname "$0")/../cli/lib/http_setup.sh"
echo "== https:// against Python's own TLS server"
# Python's ssl module is OpenSSL's TLS, held to 1.3 here, serving under a
# certificate for localhost from a root made for the run: gzip undone over
# TLS, a 303 followed on the same scheme, a kept connection used twice, a
# host the certificate does not name refused, and an upgrade over https://
# reaching the server, whose 404 it names.
# A kept connection is not handed to a request made after the client's
# own `tls:` takes roots in place that do not reach the server's (a root
# made beside the first): that request makes a connection of its own and
# is refused; the first roots assigned back make a new connection too,
# which the next request under them reuses.
# A redirect from https:// to http:// at the same host and port - the
# server reads TLS or plain HTTP on one port, by the first byte - carries
# no Authorization, Proxy-Authorization or Cookie the caller wrote, and
# the jar's cookie set with `Secure` over https:// stays behind while the
# one set without goes on (Go's client and curl strip the same).
# Then the same client against a copy of the module that sends https://
# in the clear, which must not answer the same; and copies with the pool's
# configuration check, the scheme's part in the redirect's credential
# check, and the jar's `Secure` check taken out, each caught.
if [ -z "$PY" ] || ! "$PY" -c 'import ssl; from cryptography import x509' >/dev/null 2>&1; then
  echo "  skipped: no python3 with ssl and cryptography to serve TLS with"
else
  "$PY" - "$WORK/tls" <<'PY'
import datetime as dt, ipaddress, os, sys
from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.x509.oid import NameOID
out = sys.argv[1]; os.makedirs(out, exist_ok=True)
now = dt.datetime.now(dt.timezone.utc)
def name(cn): return x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, cn)])
ca_key = ec.generate_private_key(ec.SECP256R1())
ca = (x509.CertificateBuilder().subject_name(name("http gate root")).issuer_name(name("http gate root"))
      .public_key(ca_key.public_key()).serial_number(1).not_valid_before(now - dt.timedelta(days=1))
      .not_valid_after(now + dt.timedelta(days=2)).add_extension(x509.BasicConstraints(ca=True, path_length=None), critical=True)
      .add_extension(x509.KeyUsage(False, False, False, False, False, True, True, False, False), critical=True)
      .add_extension(x509.SubjectKeyIdentifier.from_public_key(ca_key.public_key()), critical=False)
      .sign(ca_key, hashes.SHA256()))
key = ec.generate_private_key(ec.SECP256R1())
leaf = (x509.CertificateBuilder().subject_name(name("localhost")).issuer_name(ca.subject)
        .public_key(key.public_key()).serial_number(2).not_valid_before(now - dt.timedelta(days=1))
        .not_valid_after(now + dt.timedelta(days=2))
        .add_extension(x509.SubjectAlternativeName([x509.DNSName("localhost")]), critical=False)
        .add_extension(x509.SubjectKeyIdentifier.from_public_key(key.public_key()), critical=False)
        .add_extension(x509.AuthorityKeyIdentifier.from_issuer_public_key(ca_key.public_key()), critical=False)
        .sign(ca_key, hashes.SHA256()))
open(f"{out}/root.pem", "wb").write(ca.public_bytes(serialization.Encoding.PEM))
open(f"{out}/leaf.pem", "wb").write(leaf.public_bytes(serialization.Encoding.PEM))
open(f"{out}/leaf.key", "wb").write(key.private_bytes(serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8, serialization.NoEncryption()))
# The same P-256 leaf with its root, for std/tls's server to send.
open(f"{out}/p256.pem", "wb").write(leaf.public_bytes(serialization.Encoding.PEM) + ca.public_bytes(serialization.Encoding.PEM))
# An Ed25519 leaf for the same name, the one std/tls's server signs with.
from cryptography.hazmat.primitives.asymmetric import ed25519
ed_key = ed25519.Ed25519PrivateKey.generate()
ed = (x509.CertificateBuilder().subject_name(name("localhost")).issuer_name(ca.subject)
      .public_key(ed_key.public_key()).serial_number(3).not_valid_before(now - dt.timedelta(days=1))
      .not_valid_after(now + dt.timedelta(days=2))
      .add_extension(x509.SubjectAlternativeName([x509.DNSName("localhost")]), critical=False)
      # Python's ssl verifies strictly: a leaf names its issuer's key.
      .add_extension(x509.SubjectKeyIdentifier.from_public_key(ed_key.public_key()), critical=False)
      .add_extension(x509.AuthorityKeyIdentifier.from_issuer_public_key(ca_key.public_key()), critical=False)
      .sign(ca_key, hashes.SHA256()))
open(f"{out}/ed.pem", "wb").write(ed.public_bytes(serialization.Encoding.PEM) + ca.public_bytes(serialization.Encoding.PEM))
open(f"{out}/ed.key", "wb").write(ed_key.private_bytes(serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8, serialization.NoEncryption()))
# Another root, which signs nothing the server sends.
other_key = ec.generate_private_key(ec.SECP256R1())
other = (x509.CertificateBuilder().subject_name(name("http gate other root")).issuer_name(name("http gate other root"))
         .public_key(other_key.public_key()).serial_number(4).not_valid_before(now - dt.timedelta(days=1))
         .not_valid_after(now + dt.timedelta(days=2)).add_extension(x509.BasicConstraints(ca=True, path_length=None), critical=True)
         .add_extension(x509.KeyUsage(False, False, False, False, False, True, True, False, False), critical=True)
         .add_extension(x509.SubjectKeyIdentifier.from_public_key(other_key.public_key()), critical=False)
         .sign(other_key, hashes.SHA256()))
open(f"{out}/other.pem", "wb").write(other.public_bytes(serialization.Encoding.PEM))
PY
  cat > "$WORK/tls_client.ri" <<'RIS'
module main

import std/http::{HTTP, HTTPClient, HTTPError, Upgraded}
import std/cookie::{CookieJar}
import std/tls::{TlsConfig}
import std/x509::{RisCertificateStore}
import std/file::{File}

config = TlsConfig.new
store = RisCertificateStore.new
if problem = store.read_pem(File.read(Program.args[1]))
  raise problem.message
end
config.roots = store.kept_certificates
base = "https://localhost:#{Program.args[0]}"
once = HTTPClient.new(tls: config)
r = once.get(base + "/gzip").or_panic
puts "gzip #{r.decoded?} #{r.body == "python's own words " * 1000}"
hop = once.post(base + "/hop", "dropped").or_panic
puts "hop #{hop.status} #{hop.body} #{hop.url}"
once.close
client = HTTPClient.new(tls: config)
2.times { client.get(base + "/landed").or_panic }
puts "kept #{client.connections_made} made, #{client.connections_reused} reused"
first = config.roots
other = RisCertificateStore.new
if problem = other.read_pem(File.read(Program.args[2]))
  raise problem.message
end
config.roots = other.kept_certificates
moved = client.get(base + "/landed")
puts "other roots #{moved.is_a?(HTTPError) ? moved.message : "answered #{moved.inspect}"}"
config.roots = first
2.times { client.get(base + "/landed").or_panic }
puts "a new configuration, the same roots: #{client.connections_made} made, #{client.connections_reused} reused"
client.close
jar = CookieJar.new
down = HTTP.request("GET", base + "/down", {"Authorization" => "Bearer t", "Proxy-Authorization" => "Basic cDpx", "Cookie" => "c=1"}, jar: jar).or_panic
puts "downgrade #{down.url} #{down.body}"
other = HTTP.get("https://127.0.0.1:#{Program.args[0]}/landed")
puts "other #{other.is_a?(HTTPError) ? other.message : other.inspect}"
up = Upgraded.new
refused = up.connect(base + "/", "websocket")
puts "upgrade #{refused.is_a?(HTTPError) ? refused.message : refused.inspect}"
HTTP.get(base + "/stop")
RIS
  serve_tls() {
    "$PY" - "$WORK/tls" > "$WORK/tls_server.out" 2>&1 <<'PY' &
import gzip, socket, ssl, sys
from http.server import HTTPServer, BaseHTTPRequestHandler
text = b"python's own words " * 1000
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
        secure = isinstance(self.connection, ssl.SSLSocket)
        if self.path == "/heard":
            # What the redirect's target was sent, and over what.
            said = lambda name: self.headers.get(name, "-")
            self.answer(200, f"{'tls' if secure else 'plain'} auth={said('Authorization')} proxy-auth={said('Proxy-Authorization')} cookie={said('Cookie')}".encode())
        elif not secure:
            self.answer(400, b"only /heard is served in the clear")
        elif self.path == "/gzip":
            self.answer(200, gzip.compress(text), [("Content-Encoding", "gzip")])
        elif self.path == "/landed":
            self.answer(200, self.command.encode())
        elif self.path == "/down":
            # To http:// at this host and port, with a Secure cookie and
            # one without.
            self.answer(302, b"", [("Location", f"http://localhost:{self.server.server_address[1]}/heard"),
                                   ("Set-Cookie", "s=1; Secure"), ("Set-Cookie", "p=1")])
        elif self.path == "/stop":
            self.answer(200, b"bye")
            self.server.done = True
        else:
            self.answer(404, b"no")
    def do_POST(self):
        self.rfile.read(int(self.headers.get("Content-Length", "0")))
        self.answer(303, b"", [("Location", "/landed")])
context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
context.minimum_version = ssl.TLSVersion.TLSv1_3
context.load_cert_chain(f"{sys.argv[1]}/leaf.pem", f"{sys.argv[1]}/leaf.key")
class Server(HTTPServer):
    # TLS or HTTP in the clear on one port, told apart by the first byte:
    # 0x16 opens a TLS handshake record.
    def get_request(self):
        sock, addr = self.socket.accept()
        sock.settimeout(30)
        if sock.recv(1, socket.MSG_PEEK) == b"\x16":
            sock = context.wrap_socket(sock, server_side=True)
        return sock, addr
s = Server(("127.0.0.1", 0), Handler)
s.done = False
s.timeout = 30
print(s.server_address[1], flush=True)
while not s.done:
    s.handle_request()
PY
    tls_pid=$!
  }
  if ! "$RIS" build -o "$WORK/tls_client" "$WORK/tls_client.ri" > "$WORK/tls_client.build" 2>&1; then
    echo "  the client did not build"
    sed -n '1,8p' "$WORK/tls_client.build"
    status=1
  else
    serve_tls
    tport=$(await_port "$WORK/tls_server.out" "$tls_pid")
    said=$(timeout 60 "$WORK/tls_client" "$tport" "$WORK/tls/root.pem" "$WORK/tls/other.pem" 2>&1)
    kill "$tls_pid" 2>/dev/null
    wait "$tls_pid" 2>/dev/null
    expected="gzip true true
hop 200 GET https://localhost:$tport/landed
kept 1 made, 1 reused
other roots HTTP: tls: the server's certificate is not trusted: x509: no certificate here issued CN=http gate root, the issuer of CN=localhost (bad_certificate)
a new configuration, the same roots: 3 made, 2 reused
downgrade http://localhost:$tport/heard plain auth=- proxy-auth=- cookie=p=1
other HTTP: tls: the server's certificate is not trusted: x509: CN=localhost is not valid for 127.0.0.1: it names localhost (bad_certificate)
upgrade HTTP: the server answered 404 Not Found to an upgrade to websocket, not 101 Switching Protocols"
    if [ "$said" = "$expected" ]; then
      echo "  gzip over TLS 1.3, a 303 on https://, a kept connection used twice, a host the certificate does not name, an upgrade over https:// answered 404"
      echo "  a kept connection not reused under other roots, nor under a new configuration of the same roots"
      echo "  https:// to http:// at the same host and port: no Authorization, Proxy-Authorization or Cookie of the caller's, the Secure cookie kept back"
    else
      echo "  the client and Python's TLS server disagree:"
      printf '%s\n' "$said" | sed 's/^/    got:  /'
      printf '%s\n' "$expected" | sed 's/^/    want: /'
      status=1
    fi
    # tls_breaks <label> <module> <old> <new> <line>: the client over a copy
    # of std/<module> with <old> replaced must answer the line starting
    # with <line> otherwise than the module does.
    tls_breaks() {
      local label="$1" module="$2" old="$3" new="$4" line="$5" broken want got
      rm -rf "$WORK/tlsbreak" && mkdir -p "$WORK/tlsbreak/std"
      if ! OLD="$old" NEW="$new" "$PY" - "$REPO/src/std/$module" "$WORK/tlsbreak/std/$module" <<'PY'
import os, sys
src = open(sys.argv[1], encoding="utf-8").read()
if src.count(os.environ["OLD"]) != 1:
    raise SystemExit("patch site missing or not unique")
open(sys.argv[2], "w", encoding="utf-8", newline="\n").write(src.replace(os.environ["OLD"], os.environ["NEW"], 1))
PY
      then
        echo "  $label: the patch did not apply"
        status=1
        return
      fi
      if ! RIS_PATH="$WORK/tlsbreak${PSEP}$RIS_PATH" "$RIS" build -o "$WORK/tls_broken" "$WORK/tls_client.ri" > "$WORK/tls_broken.build" 2>&1; then
        echo "  $label: the broken copy did not build"
        status=1
        return
      fi
      serve_tls
      tport=$(await_port "$WORK/tls_server.out" "$tls_pid")
      broken=$(timeout 60 "$WORK/tls_broken" "$tport" "$WORK/tls/root.pem" "$WORK/tls/other.pem" 2>&1)
      kill "$tls_pid" 2>/dev/null
      wait "$tls_pid" 2>/dev/null
      want="$(printf '%s\n' "$expected" | sed "s/$tport/PORT/g" | grep -m1 "^$line")"
      got="$(printf '%s\n' "$broken" | sed "s/$tport/PORT/g" | grep -m1 "^$line")"
      if [ -n "$got" ] && [ "$got" != "$want" ]; then
        echo "  $label: caught at \"$line\": $(printf '%s' "$got" | cut -c1-100)"
      else
        echo "  $label: not caught at \"$line\" (it answered \"$got\")"
        status=1
      fi
    }
    tls_breaks "a kept connection handed out under another configuration" http.ri \
      '        if tls && !(under && under.same?(tls))' '        if false' "other roots"
    tls_breaks "a credential carried from https:// to http:// at one host and port" http.ri \
      '    return false unless sa == sb' '    nil' "downgrade"
    tls_breaks "a Secure cookie sent over http://" cookie.ri \
      '      next if cookie.secure && !secure' '      nil' "downgrade"
    # And the proof: https:// written in the clear does not answer so.
    mkdir -p "$WORK/clear/std"
    sed 's/^          if secure$/          if false/' "$REPO/src/std/http.ri" > "$WORK/clear/std/http.ri"
    if cmp -s "$REPO/src/std/http.ri" "$WORK/clear/std/http.ri"; then
      echo "  the patch that sends https:// in the clear changed nothing, so it proves nothing"
      status=1
    elif ! RIS_PATH="$WORK/clear${PSEP}$RIS_PATH" "$RIS" build -o "$WORK/tls_clear" "$WORK/tls_client.ri" > "$WORK/tls_clear.build" 2>&1; then
      echo "  the client over the clear-text copy did not build"
      status=1
    else
      serve_tls
      tport=$(await_port "$WORK/tls_server.out" "$tls_pid")
      clear=$(timeout 60 "$WORK/tls_clear" "$tport" "$WORK/tls/root.pem" "$WORK/tls/other.pem" 2>&1)
      kill "$tls_pid" 2>/dev/null
      wait "$tls_pid" 2>/dev/null
      if [ "$clear" = "$expected" ]; then
        echo "  https:// sent in the clear answered the same, so the section does not test TLS"
        status=1
      else
        echo "  https:// sent in the clear is caught: $(printf '%s' "$clear" | head -1 | cut -c1-90)"
      fi
    fi
  fi
fi

echo
 echo "== TCP_NODELAY and TLS flight writes"
if ! "$RIS" build --release -o "$WORK/latency" \
     "$REPO/test/cli/std_http_nodelay.ri" >"$WORK/latency.build" 2>&1; then
  tail -8 "$WORK/latency.build"
  status=1
elif ! "$WORK/latency" >"$WORK/latency-alone.out" 2>&1; then
  tail -8 "$WORK/latency-alone.out"
  status=1
else
  grep '^nodelay:' "$WORK/latency-alone.out"
fi
# A socket implementation that leaves Nagle on must fail the option check.
if [ -n "$PY" ]; then
  mkdir -p "$WORK/nodelay-copy/std"
  if "$PY" - "$REPO/src/std/socket.ri" \
       "$WORK/nodelay-copy/std/socket.ri" <<'PYTHON'
from pathlib import Path
import sys
source = Path(sys.argv[1]).read_text()
old = "    __sys_set_nodelay(fd, true) unless family == AF_UNIX\n  end"
if source.count(old) != 1:
    raise SystemExit("missing nodelay patch site")
Path(sys.argv[2]).write_text(source.replace(old, "    nil\n  end"))
PYTHON
  then
    if ! RIS_PATH="$WORK/nodelay-copy${PSEP}$RIS_PATH" "$RIS" build \
         -o "$WORK/nodelay-broken" "$REPO/test/cli/std_http_nodelay.ri" \
         >"$WORK/nodelay-broken.build" 2>&1; then
      echo "  FAIL: broken nodelay probe did not build"
      status=1
    elif "$WORK/nodelay-broken" >"$WORK/nodelay-broken.out" 2>&1; then
      echo "  FAIL: sockets with Nagle on passed the option check"
      status=1
    elif ! grep -q 'nodelay:' "$WORK/nodelay-broken.out"; then
      echo "  FAIL: broken nodelay probe failed for another reason"
      status=1
    fi
  else
    status=1
  fi
fi
# The record count is a functional property, independent of the clock.
if [ -s "$WORK/tls/root.pem" ] && command -v strace >/dev/null 2>&1 &&
   strace -f -qq -e trace=write -o /dev/null true >/dev/null 2>&1; then
  "$RIS" build --release -o "$WORK/latency" \
    "$REPO/test/speed/http_latency.ri" >"$WORK/flight.build" 2>&1
  if ! strace -f -qq -e trace=sendto,write -o "$WORK/flight.trace" \
       "$WORK/latency" once "$WORK/tls/p256.pem" \
       "$WORK/tls/leaf.key" "$WORK/tls/root.pem" >/dev/null 2>&1; then
    echo "  FAIL: TLS flight probe"
    status=1
  elif grep -q '"\\24\\3\\3\\0\\1\\1", 6' "$WORK/flight.trace"; then
    echo "  FAIL: ChangeCipherSpec written alone"
    status=1
  fi
fi

echo
# Stop, resumption and HTTPS records: test/full/http_*.sh.


exit "$status"
