#!/usr/bin/env bash
# HTTP integration: server tls.
. "$(dirname "$0")/../cli/lib/http_setup.sh"
. "$REPO/test/cli/lib/http_h2.sh"
. "$REPO/test/cli/lib/http_certs.sh"
https_ready=1
. "$REPO/test/cli/lib/http_node_client.sh"
echo "== HTTPS: the server over std/tls (Ed25519 and P-256 certificates, ALPN h2 and http/1.1)"
# `Server.answer` over TLS: the exercise's server behind TlsServer, asked by
# the iyi client over h2 and over http/1.1, curl both ways, Node's client
# (100 GETs and 20 uploads at once under a 1000-byte window), Python
# reading an HTTP/1.0 answer to the end - which must close with
# close_notify - an upgrade answered 101, and a TLS 1.2 client refused
# with the next request still served; once with an Ed25519 certificate
# and once with a P-256 one.
# Python reading an HTTP/1.0 answer to the end, refusing an end that is
# not close_notify. A file of its own: macOS's bash 3.2 misreads a here
# document inside $( ) that holds a quote.
cat >"$WORK/eof-check.py" <<'PY'
import socket, ssl, sys
ctx = ssl.create_default_context(cafile=sys.argv[2])
# suppress_ragged_eofs=False: an end that is not close_notify raises
# SSLEOFError, where the default reads it as an ordinary end.
raw = socket.create_connection(("127.0.0.1", int(sys.argv[1])), timeout=20)
with ctx.wrap_socket(raw, server_hostname="localhost", suppress_ragged_eofs=False) as s:
    s.sendall(b"GET /echo?x=old HTTP/1.0\r\nHost: localhost\r\n\r\n")
    data = b""
    while True:
        chunk = s.recv(65536)
        if not chunk:
            break
        data += chunk
print(data.decode().split("\r\n")[0], data.decode().split("\r\n\r\n")[1].split(" host=")[0])
PY
# Whether curl is asked of a server with a <ed|p256> certificate: curl on
# LibreSSL (macOS's) or schannel (Windows') takes no Ed25519 certificate,
# and is refused it, rightly.
curl_asked() {
  command -v curl >/dev/null 2>&1 && curl --version | grep -q 'HTTP2' &&
    { [ "$1" = p256 ] || curl --version | head -1 | grep -q 'OpenSSL/'; }
}
# https_checks <binary> <chain> <key> <ed|p256>: every check against that
# binary's serve-tls; answers the number that failed.
https_checks() {
  local bin="$1" chain="$2" key="$3" kind="$4" failed=0 got want tport tpid
  rm -f "$WORK/h2tls.port"
  "$bin" serve-tls "$WORK/h2tls.port" "$chain" "$key" >"$WORK/h2tls.log" 2>&1 &
  tpid=$!
  ris_ready_until=$((SECONDS + 10))
  while [ "$SECONDS" -lt "$ris_ready_until" ]; do
    [ -s "$WORK/h2tls.port" ] && break
    sleep 0.01
  done
  tport="$(cat "$WORK/h2tls.port" 2>/dev/null)"
  local base="https://localhost:$tport"
  https_fail() { echo "  FAIL: $1"; failed=$((failed + 1)); }
  for alpn in h2,http/1.1 http/1.1; do
    local version="HTTP/2"
    [ "$alpn" = http/1.1 ] && version="HTTP/1.1"
    got="$(timeout -k 5 "${HTTPS_GET_SECONDS:-60}" "$H2BIN" tls-get "$base" "$WORK/tls/root.pem" "$alpn" 2>&1 | tr '\n' '|')"
    want="echo 200 GET /echo x=1 $version host=localhost:$tport length=0 fnv=cbf29ce484222325 x=iyi|big 200 1000000 true|post 200 true|connections 1|"
    [ "$got" = "$want" ] || https_fail "the iyi client offering $alpn: $got"
    # The first failure ends a broken copy's round here too: "the TLS
    # handshake skipped" waited its 20 s out once for each offer, 45 s.
    [ -n "${HTTPS_FIRST_FAIL:-}" ] && [ "$failed" -gt 0 ] && break
  done
  # A broken copy is caught at its first failure, and the clients after
  # it only wait out their timeouts against a server that cannot answer
  # them: "the TLS handshake skipped" spent 684 s of the gate there.
  if [ -n "${HTTPS_FIRST_FAIL:-}" ] && [ "$failed" -gt 0 ]; then
    kill "$tpid" 2>/dev/null
    wait "$tpid" 2>/dev/null
    return $failed
  fi
  if curl_asked "$kind"; then
    local c=(curl -sS --cacert "$WORK/tls/root.pem" --resolve "localhost:$tport:127.0.0.1")
    got="$("${c[@]}" -H 'X-Test: curl' -w ' <%{http_version}>' "$base/echo?x=1" 2>&1)"
    [ "$got" = "GET /echo x=1 HTTP/2 host=localhost:$tport length=0 fnv=cbf29ce484222325 x=curl <2>" ] || https_fail "curl over h2: $got"
    got="$("${c[@]}" --http1.1 -w ' <%{http_version}>' "$base/echo?x=1" 2>&1)"
    [ "$got" = "GET /echo x=1 HTTP/1.1 host=localhost:$tport length=0 fnv=cbf29ce484222325 x= <1.1>" ] || https_fail "curl over http/1.1: $got"
    got="$("${c[@]}" -w '<%{num_connects}>' "$base/echo?a" "$base/echo?b" "$base/echo?c" 2>&1 | grep -o '<[0-9]*>' | tr -d '\n')"
    [ "$got" = "<1><0><0>" ] || https_fail "three requests took connections '$got'"
    got="$("${c[@]}" --compressed "$base/text" 2>&1 | head -c 54)"
    [ "$got" = "hello, compressible world. hello, compressible world. " ] || https_fail "gzip over TLS: '$got'"
    # curl asked for no upgrade, so after the 101 it waits for an answer
    # the block never sends: "Empty reply", and the code it saw.
    got="$("${c[@]}" --http1.1 -o /dev/null -w '%{http_code}' "$base/upgrade" 2>/dev/null)"
    [ "$got" = "101" ] || https_fail "an upgrade over TLS answered '$got'"
    if "${c[@]}" --tlsv1.2 --tls-max 1.2 -o /dev/null "$base/echo" 2>/dev/null; then
      https_fail "a TLS 1.2 client was served"
    fi
    got="$("${c[@]}" "$base/echo?after=refusal" 2>&1)"
    case "$got" in "GET /echo after=refusal HTTP/2 "*) ;; *) https_fail "a request after a refused handshake: $got" ;; esac
  fi
  if [ -n "$PY" ]; then
    got="$("$PY" "$WORK/eof-check.py" "$tport" "$WORK/tls/root.pem" 2>&1)"
    [ "$got" = "HTTP/1.1 200 OK GET /echo x=old HTTP/1.0" ] || https_fail "Python read to the end of an HTTP/1.0 answer: $got"
  fi
  if [ -n "$NODE" ] && [ -s "$WORK/h2-client.js" ]; then
    got="$(timeout -k 5 120 "$NODE" "$WORK/h2-client.js" "$tport" "$WORK/tls/root.pem" 2>&1)"
    case "$got" in *FAIL*|"") https_fail "Node's client: $got" ;; esac
  fi
  kill "$tpid" 2>/dev/null
  wait "$tpid" 2>/dev/null
  return $failed
}
# mtls_checks <binary>: its serve-tls asking for a client's certificate
# under the gate's root, and its own client presenting the localhost leaf
# over h2, over http/1.1 and through an upgrade - the handler must see
# that certificate - then presenting none, refused each way; and Python
# presenting the leaf. Answers the number that failed.
mtls_checks() {
  local bin="$1" failed=0 got want mport mpid
  rm -f "$WORK/mtls.port"
  "$bin" serve-tls "$WORK/mtls.port" "$WORK/tls/ed.pem" "$WORK/tls/ed.key" "$WORK/tls/root.pem" >"$WORK/mtls.log" 2>&1 &
  mpid=$!
  ris_ready_until=$((SECONDS + 10))
  while [ "$SECONDS" -lt "$ris_ready_until" ]; do
    [ -s "$WORK/mtls.port" ] && break
    sleep 0.01
  done
  mport="$(cat "$WORK/mtls.port" 2>/dev/null)"
  local base="https://localhost:$mport"
  got="$(timeout -k 5 60 "$bin" whoami "$base" "$WORK/tls/root.pem" "$WORK/tls/leaf.pem" "$WORK/tls/leaf.key" 2>&1 | tr '\n' '|')"
  want="h2,http/1.1: 200 peer=CN=localhost HTTP/2|http/1.1: 200 peer=CN=localhost HTTP/1.1|upgrade: 101 CN=localhost|"
  [ "$got" = "$want" ] || { echo "  FAIL: a client certificate presented: $got"; failed=$((failed + 1)); }
  local refused="cannot read from localhost: tls: the server sent alert certificate_required (116)"
  got="$(timeout -k 5 60 "$bin" whoami "$base" "$WORK/tls/root.pem" 2>&1 | tr '\n' '|')"
  want="h2,http/1.1: $refused|http/1.1: $refused|upgrade: $refused|"
  [ "$got" = "$want" ] || { echo "  FAIL: no client certificate: $got"; failed=$((failed + 1)); }
  if [ -n "$PY" ]; then
    got="$("$PY" -c '
import socket, ssl, sys
ctx = ssl.create_default_context(cafile=sys.argv[2])
ctx.load_cert_chain(sys.argv[3], sys.argv[4])
with ctx.wrap_socket(socket.create_connection(("127.0.0.1", int(sys.argv[1])), timeout=20), server_hostname="localhost") as s:
    s.sendall(b"GET /whoami HTTP/1.0\r\nHost: localhost\r\n\r\n")
    data = b""
    while True:
        chunk = s.recv(65536)
        if not chunk:
            break
        data += chunk
print(data.decode().split("\r\n\r\n")[1])
' "$mport" "$WORK/tls/root.pem" "$WORK/tls/leaf.pem" "$WORK/tls/leaf.key" 2>&1)"
    [ "$got" = "peer=CN=localhost HTTP/1.0" ] || { echo "  FAIL: Python presenting a certificate: $got"; failed=$((failed + 1)); }
  fi
  kill "$mpid" 2>/dev/null
  wait "$mpid" 2>/dev/null
  return $failed
}
if [ "$h2_built" -ne 1 ] || [ ! -s "$WORK/tls/ed.key" ]; then
  echo "  skipped: no HTTP/2 exercise or no Ed25519 certificate from the https:// section above"
  https_ready=0
else
  https_ready=1
  for kind in ed p256; do
    chain="$WORK/tls/$kind.pem"
    key="$WORK/tls/$kind.key"
    [ "$kind" = p256 ] && key="$WORK/tls/leaf.key"
    if https_checks "$H2BIN" "$chain" "$key" "$kind"; then
      echo "  $kind: the iyi client over h2 and http/1.1, Python reading to close_notify, Node's 100 GETs and 20 uploads at once"
      if curl_asked "$kind"; then
        echo "  $kind: curl both ways, gzip, three requests on one connection, an upgrade answered 101, TLS 1.2 refused and the next request served"
      else
        echo "  $kind: curl not asked: no curl with HTTP/2, or one whose TLS takes no Ed25519 certificate"
      fi
    else
      status=1
    fi
  done
  if mtls_checks "$H2BIN"; then
    echo "  a client's certificate asked for: the handler sees it over h2, http/1.1 and an upgrade; none is refused; Python's presented"
  else
    status=1
  fi
fi

echo

exit "$status"
