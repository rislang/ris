#!/usr/bin/env bash
# HTTP integration moved from std_http_exercise.sh.
#
#     bash test/full/http_records.sh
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
. "$REPO/test/cli/lib/seed_cache.sh"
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

echo "== HTTPS records: an HTTPClient connecting by them (test/cli/std_http_https_records.ri)"
# A name server and a TLS server holding ECH keys, both in the program,
# and a client with `use_https_records`: the record's ech taken as the
# connection's ECH configuration - the server opens the ClientHelloInner
# and answers for inner.test inside it, public.test outside - its alpn
# put first in the ClientHello, an endpoint of no protocol the client has
# passed over; AliasMode to a target and a port; a config the server no
# longer holds retried once under the retry_configs it sent, a second
# refusal the failure, a server with no keys retried without ECH; no fall
# back to the origin in the clear past endpoints that all carry ech; no
# records, and a failed lookup in the clear, as without records, and a
# failed lookup over an encrypted upstream the request's failure; and the
# connections and tickets kept held to the configuration they were made
# under, ech_configs and all. The program's lines are the checks, and a
# line that is not so says "FAIL <line>:". Then copies of std/http, and of
# std/tls's `TlsMadeUnder`, with one rule taken out, each caught at the
# line that names it.
if ! "$RIS" build -o "$WORK/records" "$REPO/test/cli/std_http_https_records.ri" >"$WORK/records.build" 2>&1; then
  echo "  test/cli/std_http_https_records.ri did not build"
  sed -n '1,8p' "$WORK/records.build"
  status=1
else
  said="$(timeout 120 "$WORK/records" 2>&1)"
  if printf '%s\n' "$said" | grep -qx 'ALL CHECKS PASSED' && ! printf '%s\n' "$said" | grep -q '^FAIL'; then
    printf '%s\n' "$said" | sed 's/^/  /'
  else
    echo "  the client's HTTPS records are not the expected ones:"
    printf '%s\n' "$said" | sed 's/^/    /'
    status=1
  fi
  # records_breaks <label> <old> <new> <line> [module]: the program over a
  # copy of std/http - or of std/<module> - with <old> made <new> must say
  # "FAIL <line>:".
  records_breaks() {
    local label="$1" old="$2" new="$3" line="$4" module="${5:-http}" got
    local B="$WORK/break$((++breaks))"
    mkdir -p "$B/recordsbreak/std"
    ( records_break_one "$@" ) >"$B/out" 2>&1 &
  }
  records_break_one() {
    local label="$1" old="$2" new="$3" line="$4" module="${5:-http}" got
    local status=0
    if ! { OLD="$old" NEW="$new" "$PY" - "$REPO/src/std/$module.ri" "$B/recordsbreak/std/$module.ri" <<'PY'
import os, sys
src = open(sys.argv[1], encoding="utf-8").read()
if src.count(os.environ["OLD"]) != 1:
    raise SystemExit("patch site missing or not unique")
open(sys.argv[2], "w", encoding="utf-8", newline="\n").write(src.replace(os.environ["OLD"], os.environ["NEW"], 1))
PY
    }; then
      echo "  $label: the patch did not apply"
      touch "$B/failed"
      return
    fi
    if ! RIS_PATH="$B/recordsbreak${PSEP}$RIS_PATH" "$RIS" build -o "$B/records-broken" "$REPO/test/cli/std_http_https_records.ri" >"$B/records-broken.build" 2>&1; then
      echo "  $label: the broken copy did not build"
      sed -n '1,6p' "$B/records-broken.build" | sed 's/^/    /'
      touch "$B/failed"
      return
    fi
    got="$(timeout 120 "$B/records-broken" 2>&1)"
    if printf '%s\n' "$got" | grep -q "^FAIL $line:"; then
      echo "  $label: caught at \"$line\": $(printf '%s\n' "$got" | grep -m1 "^$line:" | cut -c1-110)"
    else
      echo "  $label: not caught at \"$line\""
      printf '%s\n' "$got" | grep '^FAIL' | sed 's/^/    /'
      touch "$B/failed"
    fi
  }
  breaks=0
  records_breaks "an HTTPS record's ech passed over" \
    '        if configs.is_a?(Array(TlsEchConfig)) && configs.any? { |config| !config.hpke_suite.nil? }' '        if false' "ech"
  records_breaks "a turned-down ECH not retried" \
    'if problem && problem.alert == TlsAlert::ECH_REQUIRED && !config.ech_configs.nil? && address' \
    'if problem && problem.alert == TlsAlert::ECH_REQUIRED && !config.ech_configs.nil? && address && false' "retry"
  records_breaks "the record's protocols not put first" \
    '        if listed.includes?(protocol)
          protocols[protocol_at] = protocol
          protocol_at += 1
        end
      end
      alpn.each do |protocol|
        unless listed.includes?(protocol)' '        if true
          protocols[protocol_at] = protocol
          protocol_at += 1
        end
      end
      alpn.each do |protocol|
        if false' "ech"
  records_breaks "an endpoint of no protocol the client has taken" \
    '      next unless spoken.any? { |protocol| offered.includes?(protocol) }' '' "an endpoint of no protocol the client has"
  records_breaks "the origin fallen back to past endpoints that all carry ech" \
    '    return failed if reliant && failed' '' "no fallback past ech"
  records_breaks "HTTPS records asked for by default" \
    'property use_https_records: Bool = false' 'property use_https_records: Bool = true' "off by default"
  records_breaks "a failed lookup over an encrypted upstream passed over" \
    'found.malformed? || resolver.upstreams.empty?' 'found.malformed? || true' "SERVFAIL over an encrypted upstream"
  records_breaks "a record's configuration made anew for each connection" \
    'elsif found.nil? && held.matches?(ech, alpn)' 'elsif false' "resumed"
  records_breaks "a connection kept from before records were asked for taken" \
    'current = keeping.https_current(origin, under)' 'current = keeping.https_current(origin, under) || under' "records turned on and off"
  # `TlsMadeUnder` is std/tls's, which std/http's kept connections and
  # tickets are both held to.
  records_breaks "ech_configs assigned in place not seen" \
    '    return false unless ech_configs == config.ech_configs' '' "ech_configs assigned in place" tls
  # The broken copies build at once, each in its own directory; their
  # lines print in the order above.
  wait
  for i in $(seq 1 "$breaks"); do
    cat "$WORK/break$i/out"
    [ -e "$WORK/break$i/failed" ] && status=1
  done
fi

echo

exit "$status"
