#!/usr/bin/env bash
# HTTP integration: TCP_NODELAY and TLS flight writes (split from
# http_client_tls.sh so each runs under its own 60 s in the full gate).
. "$(dirname "$0")/../cli/lib/http_setup.sh"
if [ -n "$PY" ] && "$PY" -c 'import ssl; from cryptography import x509' >/dev/null 2>&1; then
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
fi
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
  if { "$PY" - "$REPO/src/std/socket.ri" \
       "$WORK/nodelay-copy/std/socket.ri" <<'PYTHON'
from pathlib import Path
import sys
source = Path(sys.argv[1]).read_text()
old = "    __sys_set_nodelay(fd, true) unless family == AF_UNIX\n  end"
if source.count(old) != 1:
    raise SystemExit("missing nodelay patch site")
Path(sys.argv[2]).write_text(source.replace(old, "    nil\n  end"))
PYTHON
  }; then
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
exit "$status"
