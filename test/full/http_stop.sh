#!/usr/bin/env bash
# HTTP integration moved from std_http_exercise.sh.
#
#     bash test/full/http_stop.sh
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

# The negative proofs are patched by python, and a machine can answer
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
seed_cache_program=std_http_stop.ri
PAR_COPY=1
. "$REPO/test/cli/lib/par.sh"
export RIS_PATH="$REPO/src${PSEP}$REPO/samples/ris"


if [ -z "$PY" ] || ! "$PY" -c "import cryptography" 2>/dev/null; then
  echo "SKIP: HTTP integration needs Python cryptography"
  exit 0
fi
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
PY

echo "== a server stopped while clients hold connections (test/cli/std_http_stop.ri)"
# `serve` closes the connections it waits on when its listener closes. A
# kept-alive TLS client while the server stopped printed "ris: panic:
# socket is closed" - the connection's own task then sent close_notify on
# the socket the stop had closed - and the program went on to exit 0, so
# only its output said so; a TLS upgrade's protocol that wrote its goodbye
# panicked the same way. Now a stopping server sends close_notify on each
# TLS connection waiting between requests before it closes the socket,
# and std/tls answers a socket closed under it as the connection's end
# (`closed?`, and a `TlsError` from a write) instead of reaching
# `IyiSocket#write`, whose refusal of a closed socket is a panic. Held
# here: std/http's clients keeping HTTP/1.1 and HTTP/2 over TLS, HTTP/1.1
# and h2c in the clear, and an upgrade each way whose block reads until
# the stop and asks `closed?` before it says goodbye, as std/websocket
# does - no panic printed, exit 0, both upgrades told "closed"; and
# Python's ssl, holding a kept-alive connection with
# `suppress_ragged_eofs=False` while the server stops, reading
# close_notify rather than an end without one (SSLEOFError, which it read
# before). Then copies of the modules without the write's check, with
# `closed?` blind to the socket, and with a stop that sends no
# close_notify, each caught at the line that names it. The iyi half is
# the program run with no arguments, as CI runs every bench program: it
# holds what each of its lines should say, under a test PKI of its own -
# a std/tls client among its own clients, reading close_notify as Python
# does - and names one that is not so with "FAIL <line>:".
STOP_EXPECTED="ALL CHECKS PASSED
exit 0
kept connection: HTTP/1.1 200 OK, then on the server's stop: close_notify
the TLS server: stopped, exit 0
panics printed: 0"
# stop_run <binary>: the binary's ALL CHECKS PASSED or FAIL lines with no
# arguments and how it exited,
# what Python read on its kept connection while the binary's `serve`
# stopped and how that ended, and the number of panics printed by either
# (their lines, and the "at" line a panic's place is printed on, apart).
stop_run() {
  local bin="$1" code pid
  timeout 120 "$bin" >"$WORK/stop-self.out" 2>&1
  code=$?
  grep -e '^FAIL ' -e '^ALL CHECKS PASSED$' "$WORK/stop-self.out"
  echo "exit $code"
  rm -f "$WORK/stop.port"
  "$bin" serve "$WORK/stop.port" "$WORK/tls/p256.pem" "$WORK/tls/leaf.key" >"$WORK/stop-serve.out" 2>&1 &
  pid=$!
  ris_ready_until=$((SECONDS + 60))
  while [ "$SECONDS" -lt "$ris_ready_until" ]; do
    [ -s "$WORK/stop.port" ] && break
    kill -0 "$pid" 2>/dev/null || break
    sleep 0.01
  done
  timeout 60 "$PY" - "$(cat "$WORK/stop.port" 2>/dev/null)" "$WORK/tls/root.pem" <<'PY'
import socket, ssl, sys
port, root = int(sys.argv[1]), sys.argv[2]
context = ssl.create_default_context(cafile=root)
def connect():
    raw = socket.create_connection(("127.0.0.1", port), 10)
    return context.wrap_socket(raw, server_hostname="localhost", suppress_ragged_eofs=False)
def status(s, request):
    s.sendall(request)
    got = b""
    while b"\r\n\r\n" not in got or not got.endswith(b"ok"):
        piece = s.recv(4096)
        if not piece:
            break
        got += piece
    return got.split(b"\r\n", 1)[0].decode()
kept = connect()
first = status(kept, b"GET / HTTP/1.1\r\nHost: localhost\r\n\r\n")
status(connect(), b"GET /stop HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
try:
    end = kept.recv(4096)
    said = "close_notify" if end == b"" else f"{len(end)} bytes more"
except ssl.SSLEOFError:
    said = "an end without close_notify (SSLEOFError)"
except OSError as e:
    said = type(e).__name__
print(f"kept connection: {first}, then on the server's stop: {said}")
PY
  wait "$pid"
  code=$?
  echo "the TLS server: $(grep -v -e 'panic' -e '^  at ' "$WORK/stop-serve.out" | tr '\n' ' ' | sed 's/ $//'), exit $code"
  echo "panics printed: $(cat "$WORK/stop-self.out" "$WORK/stop-serve.out" | grep -c 'panic')"
}
if [ ! -s "$WORK/tls/root.pem" ]; then
  echo "  skipped: the https:// section above made no certificates (no python3 with ssl and cryptography)"
elif ! "$RIS" build -o "$WORK/stop" "$REPO/test/cli/std_http_stop.ri" >"$WORK/stop.build" 2>&1; then
  echo "  test/cli/std_http_stop.ri did not build"
  sed -n '1,8p' "$WORK/stop.build"
  status=1
else
  # Without carriage returns: on Windows, python's print and the program's
  # puts end lines with them, and the same five lines then compared unequal
  # (integration/0.20, job 119456003554).
  said="$(stop_run "$WORK/stop" | tr -d '\r')"
  if [ "$said" = "$STOP_EXPECTED" ]; then
    grep -v 'ALL CHECKS PASSED' "$WORK/stop-self.out" | sed 's/^/  /'
    printf '%s\n' "$said" | sed 's/^/  /'
  else
    echo "  a server stopped under its clients did not stop cleanly:"
    printf '%s\n' "$said" | sed 's/^/    got:  /'
    printf '%s\n' "$STOP_EXPECTED" | sed 's/^/    want: /'
    status=1
  fi
  # stop_breaks <label> <module> <old> <new> <line>: the program over a
  # copy of <module> with <old> made <new> must fail at <line>: say
  # "FAIL <line>:" itself, or answer the gate's line starting with <line>
  # otherwise than the modules do.
  stop_breaks() {
    local label="$1" module="$2" old="$3" new="$4" line="$5" want got
    rm -rf "$WORK/stopbreak" && mkdir -p "$WORK/stopbreak/std"
    if ! OLD="$old" NEW="$new" "$PY" - "$REPO/src/std/$module" "$WORK/stopbreak/std/$module" <<'PY'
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
    if ! RIS_PATH="$WORK/stopbreak${PSEP}$RIS_PATH" "$RIS" build -o "$WORK/stop-broken" "$REPO/test/cli/std_http_stop.ri" >"$WORK/stop-broken.build" 2>&1; then
      echo "  $label: the broken copy did not build"
      sed -n '1,6p' "$WORK/stop-broken.build" | sed 's/^/    /'
      status=1
      return
    fi
    want="$(printf '%s\n' "$STOP_EXPECTED" | grep -m1 "^$line")"
    [ -n "$want" ] || line="FAIL $line"
    # Read whole first: a grep that stops at its line would close the pipe
    # under the rest of the run, Python's print among it.
    got="$(stop_run "$WORK/stop-broken")"
    got="$(printf '%s\n' "$got" | grep -m1 "^$line")"
    if [ -n "$got" ] && [ "$got" != "$want" ]; then
      echo "  $label: caught at \"$line\": $got"
    else
      echo "  $label: not caught at \"$line\" (it answered \"$got\")"
      status=1
    fi
  }
  par stop_breaks "a record written on a socket closed under the connection" tls.ri \
    '    return tls_error("the socket under the connection is closed") if @socket.closed?
    sent = @socket.write' '    sent = @socket.write' "panics printed"
  par stop_breaks "closed? blind to the socket under the connection" tls.ri \
    '    @closed || @socket.closed?' '    @closed' "the upgrades' last writes"
  par stop_breaks "a stop that sends no close_notify" tls.ri \
    'sent = send_protected(TlsRecords::ALERT, [1_u8, 0_u8])' 'sent = nil.as(TlsError?)' "kept connection"
  par stop_breaks "a stop that sends no close_notify, as a std/tls client reads it" tls.ri \
    'sent = send_protected(TlsRecords::ALERT, [1_u8, 0_u8])' 'sent = nil.as(TlsError?)' "the waiting std/tls client, on the stop"
fi

echo

par_wait
exit "$status"
