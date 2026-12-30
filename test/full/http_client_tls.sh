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
# The rest trusts the gate's root by a client of its own: a program's
# default configuration holds the system's roots alone. It keeps no
# connection: the server here serves one at a time.
trusting = HTTPClient.new(tls: config, idle: 0)
jar = CookieJar.new
down = trusting.request("GET", base + "/down", {"Authorization" => "Bearer t", "Proxy-Authorization" => "Basic cDpx", "Cookie" => "c=1"}, jar: jar).or_panic
puts "downgrade #{down.url} #{down.body}"
other = trusting.get("https://127.0.0.1:#{Program.args[0]}/landed")
puts "other #{other.is_a?(HTTPError) ? other.message : other.inspect}"
up = Upgraded.new
refused = up.connect(base + "/", "websocket", client: trusting)
puts "upgrade #{refused.is_a?(HTTPError) ? refused.message : refused.inspect}"
trusting.get(base + "/stop")
trusting.close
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
  # patch_std <dir> <module> <old> <new>...: a copy of std/<module> in
  # <dir>/std with each <old> (found once) replaced by its <new>.
  patch_std() {
    local dir="$1" module="$2"
    shift 2
    mkdir -p "$dir/std"
    "$PY" - "$REPO/src/std/$module" "$dir/std/$module" "$@" <<'PY'
import sys
src = open(sys.argv[1], encoding="utf-8").read()
pairs = sys.argv[3:]
for old, new in zip(pairs[::2], pairs[1::2]):
    if src.count(old) != 1:
        raise SystemExit(f"patch site missing or not unique: {old.strip()}")
    src = src.replace(old, new, 1)
open(sys.argv[2], "w", encoding="utf-8", newline="\n").write(src)
PY
  }
  # Three checks taken out of one copy, each seen on a part of its own
  # line: the pool's configuration check ("other roots"), the scheme's
  # part in the redirect's credential check (auth= on "downgrade") and
  # the jar's Secure check (s=1 in cookie= on "downgrade"). And a copy
  # that sends https:// in the clear. The three programs build at once:
  # a build is most of this test's time.
  patched=1
  patch_std "$WORK/broken" http.ri \
    '        if (h2 && !h2.usable?) || (tls && !(under && under.same?(tls)))' \
    '        if h2 && !h2.usable?' \
    '    return false unless sa == sb' '    nil' || patched=0
  patch_std "$WORK/broken" cookie.ri \
    '      next if cookie.secure && !secure' '      nil' || patched=0
  patch_std "$WORK/clear" http.ri \
    '          if secure
' '          if false
' || patched=0
  "$RIS" build -o "$WORK/tls_client" "$WORK/tls_client.ri" > "$WORK/tls_client.build" 2>&1 &
  b1=$!
  RIS_PATH="$WORK/broken${PSEP}$RIS_PATH" "$RIS" build -o "$WORK/tls_broken" "$WORK/tls_client.ri" > "$WORK/tls_broken.build" 2>&1 &
  b2=$!
  RIS_PATH="$WORK/clear${PSEP}$RIS_PATH" "$RIS" build -o "$WORK/tls_clear" "$WORK/tls_client.ri" > "$WORK/tls_clear.build" 2>&1 &
  b3=$!
  # run <program>: its answer against a server of its own, the port
  # written PORT.
  run() {
    serve_tls
    tport=$(await_port "$WORK/tls_server.out" "$tls_pid")
    timeout 30 "$1" "$tport" "$WORK/tls/root.pem" "$WORK/tls/other.pem" 2>&1 | sed "s/$tport/PORT/g"
    kill "$tls_pid" 2>/dev/null
    wait "$tls_pid" 2>/dev/null
  }
  expected="gzip true true
hop 200 GET https://localhost:PORT/landed
kept 1 made, 1 reused
other roots HTTP: tls: the server's certificate is not trusted: x509: no certificate here issued CN=http gate root, the issuer of CN=localhost (bad_certificate)
a new configuration, the same roots: 3 made, 2 reused
downgrade http://localhost:PORT/heard plain auth=- proxy-auth=- cookie=p=1
other HTTP: tls: the server's certificate is not trusted: x509: CN=localhost is not valid for 127.0.0.1: it names localhost (bad_certificate)
upgrade HTTP: the server answered 404 Not Found to an upgrade to websocket, not 101 Switching Protocols"
  if ! wait "$b1"; then
    echo "  the client did not build"
    sed -n '1,8p' "$WORK/tls_client.build"
    status=1
  else
    said=$(run "$WORK/tls_client")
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
  fi
  if [ "$patched" = 0 ]; then
    echo "  a patch did not apply"
    status=1
  elif ! wait "$b2"; then
    echo "  the broken copy did not build"
    sed -n '1,8p' "$WORK/tls_broken.build"
    status=1
  else
    broken=$(run "$WORK/tls_broken")
    # caught <label> <line> <part>: the broken copy's <line> differs from
    # the module's and holds <part>.
    caught() {
      local want got
      want=$(printf '%s\n' "$expected" | grep -m1 "^$2")
      got=$(printf '%s\n' "$broken" | grep -m1 "^$2")
      if [ -n "$got" ] && [ "$got" != "$want" ] && [[ "$got" == *"$3"* ]]; then
        echo "  $1: caught at \"$2\": $(printf '%s' "$got" | cut -c1-100)"
      else
        echo "  $1: not caught at \"$2\" (it answered \"$got\")"
        status=1
      fi
    }
    caught "a kept connection handed out under another configuration" "other roots" "other roots answered"
    caught "a credential carried from https:// to http:// at one host and port" "downgrade" "auth=Bearer t "
    caught "a Secure cookie sent over http://" "downgrade" "s=1"
  fi
  # And the proof: https:// written in the clear does not answer so.
  if [ "$patched" = 1 ] && ! wait "$b3"; then
    echo "  the client over the clear-text copy did not build"
    status=1
  elif [ "$patched" = 1 ]; then
    clear=$(run "$WORK/tls_clear")
    if [ "$clear" = "$expected" ]; then
      echo "  https:// sent in the clear answered the same, so the section does not test TLS"
      status=1
    else
      echo "  https:// sent in the clear is caught: $(printf '%s' "$clear" | head -1 | cut -c1-90)"
    fi
  fi
fi

echo
# Stop, resumption and HTTPS records: test/full/http_*.sh.


exit "$status"
