#!/usr/bin/env bash
# HTTP integration moved from std_http_exercise.sh.
#
#     bash test/full/http_resume.sh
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
seed_cache_program=std_http_resume.ri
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

echo "== TLS resumption: an HTTPClient's tickets (test/cli/std_http_resume.ri)"
# A second connection to an origin resumes by a ticket the first was sent:
# std/http's own server says so (`Incoming#tls_resumed?`), and so does
# OpenSSL's s_server, whose -www page reads "Reused, TLSv1.3" as the tls
# gate reads it. Whom a ticket goes to is read from what the server did
# with the ClientHello and from the ClientHello's own bytes: three of the
# iyi server's listeners share the keys their tickets are sealed under,
# so a ticket one origin sent, offered to another, would resume there;
# and s_server -msg prints every ClientHello it read, whose extensions
# say whether it carried a ticket (pre_shared_key, 41) or asked to send
# early data (early_data, 42). After the client's `tls:` roots are
# assigned again - the same root, in an array of its own - the next
# connection is a full handshake that offers no ticket, and under roots
# that do not reach the server it is refused, where a ticket would have
# skipped the check; the same for a client made with a TLS configuration
# of its own, whose roots are assigned while another client's config
# stays. The limits: four tickets an origin by default of the
# eight a server sends, two when asked, room for two origins at two each,
# and none when none are kept. No early data: s_server's tickets allow
# 16 KiB of it (-max_early_data), but no ClientHello asks. Then
# copies of the module with the sessions kept under the origin alone (the
# configuration ignored), under the default `HTTP.tls_config` where the
# client has a configuration of its own, a ticket offered to any origin, no
# session handed to the handshake, early data sent, and each origin's limit and
# the total left out, each caught at the line that names it. The iyi
# server's half is the program run with no arguments, as CI runs every
# bench program: it holds what each line should say, under a test PKI of
# its own, and names a line that is not so with "FAIL <line>:".
RESUME_SSERVER="s_server: New then Reused, the response says true
s_server under new roots: New then Reused
s_server read ClientHellos with: no ticket, a ticket, no ticket, a ticket; early data asked in 0, EndOfEarlyData 0"
# macOS's `openssl` is LibreSSL; Homebrew's OpenSSL 3 is asked where it is
# installed, as the tls gate does. Windows' s_server is not driven here,
# and neither is LibreSSL's, should it be the one found: its s_server
# reads the gate's flags and prints its -msg dump as OpenSSL's does by
# no promise this gate has checked.
OPENSSL=openssl
for candidate in /opt/homebrew/opt/openssl@3/bin/openssl /usr/local/opt/openssl@3/bin/openssl; do
  if [ -x "$candidate" ]; then
    OPENSSL="$candidate"
    break
  fi
done
resume_openssl=yes
case "$(uname -s)" in
  MINGW* | MSYS* | CYGWIN* | Windows_NT) resume_openssl=no ;;
esac
if [ -z "$PY" ] || ! command -v "$OPENSSL" >/dev/null 2>&1 || ! "$OPENSSL" version 2>/dev/null | grep -q '^OpenSSL '; then
  resume_openssl=no
fi
# resume_run <binary> <self|s_server|both>: the binary's lines with no
# arguments;
# and its `s_server` lines against OpenSSL's server, then what that
# server read: each ClientHello's extensions, from its -msg dump. Only
# flags OpenSSL 3.0 takes, as the Linux CI container's 3.0.13 does:
# -early_data, which makes s_server read 0-RTT itself, is refused there
# beside -www ("Can't use -early_data in combination with -www"), and
# s_server exited before it listened; -max_early_data puts the allowance
# in its tickets all the same, which is what a client would send under,
# and 3.0 then turns the early data down and resumes. A server that never
# listens is said so, its output with it - "s_server never listened" -
# for the caller to skip by, not to pass.
resume_run() {
  local bin="$1" which="$2" port pid log="$WORK/resume-s_server.log" listening=no
  if [ "$which" != s_server ]; then
    timeout 60 "$bin" 2>&1
  fi
  [ "$which" != self ] && [ "$resume_openssl" = yes ] || return 0
  port="$("$PY" -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')"
  "$OPENSSL" s_server -accept "127.0.0.1:$port" -www -msg -tls1_3 -max_early_data 16384 -cert "$WORK/tls/leaf.pem" -key "$WORK/tls/leaf.key" \
    >"$log" 2>&1 </dev/null &
  pid=$!
  ris_ready_until=$((SECONDS + 10))
  while [ "$SECONDS" -lt "$ris_ready_until" ]; do
    if grep -q ACCEPT "$log"; then
      listening=yes
      break
    fi
    kill -0 "$pid" 2>/dev/null || break
    sleep 0.01
  done
  if [ "$listening" = no ]; then
    kill "$pid" 2>/dev/null
    wait "$pid" 2>/dev/null
    echo "s_server never listened: $("$OPENSSL" version 2>&1 | head -1); it said: $(head -5 "$log" | tr '\n' ' ')"
    return 0
  fi
  timeout 60 "$bin" s_server "$port" "$WORK/tls/root.pem" 2>&1
  kill "$pid" 2>/dev/null
  wait "$pid" 2>/dev/null
  "$PY" - "$log" <<'PY'
import re, sys
lines = open(sys.argv[1], encoding="utf-8", errors="replace").read().splitlines()
hellos = []
i = 0
while i < len(lines):
    if lines[i].startswith("<<<") and lines[i].endswith(", ClientHello"):
        data = bytearray()
        i += 1
        while i < len(lines) and re.fullmatch(r"\s+[0-9a-f]{2}( [0-9a-f]{2})*\s*", lines[i]):
            data += bytes.fromhex(lines[i].replace(" ", ""))
            i += 1
        hellos.append(bytes(data))
        continue
    i += 1
def extensions(m):
    # The handshake header, version and random; then the session ID,
    # the suites and the compression methods, each led by its length.
    at = 4 + 2 + 32
    at += 1 + m[at]
    at += 2 + int.from_bytes(m[at:at + 2], "big")
    at += 1 + m[at]
    end = at + 2 + int.from_bytes(m[at:at + 2], "big")
    at += 2
    found = []
    while at + 4 <= end:
        found.append(int.from_bytes(m[at:at + 2], "big"))
        at += 4 + int.from_bytes(m[at + 2:at + 4], "big")
    return found
seen = [extensions(h) for h in hellos]
tickets = ", ".join("a ticket" if 41 in e else "no ticket" for e in seen)
early = sum(1 for e in seen if 42 in e)
ended = sum(1 for line in lines if line.endswith(", EndOfEarlyData"))
print(f"s_server read ClientHellos with: {tickets}; early data asked in {early}, EndOfEarlyData {ended}")
PY
}
if [ ! -s "$WORK/tls/root.pem" ]; then
  echo "  skipped: the https:// section above made no certificates (no python3 with ssl and cryptography)"
elif ! "$RIS" build -o "$WORK/resume" "$REPO/test/cli/std_http_resume.ri" >"$WORK/resume.build" 2>&1; then
  echo "  test/cli/std_http_resume.ri did not build"
  sed -n '1,8p' "$WORK/resume.build"
  status=1
else
  said=$(resume_run "$WORK/resume" both)
  unasked="no OpenSSL here (LibreSSL is not it) with python3, or Windows, whose s_server this gate does not drive"
  if [ "$resume_openssl" = yes ] && printf '%s\n' "$said" | grep -q '^s_server never listened'; then
    # Said, and skipped: what OpenSSL refused is in its own words.
    unasked="$(printf '%s\n' "$said" | grep -m1 '^s_server never listened')"
    said="$(printf '%s\n' "$said" | grep -v '^s_server never listened')"
    resume_openssl=no
  fi
  servers="$(printf '%s\n' "$said" | grep '^s_server')"
  if printf '%s\n' "$said" | grep -qx 'ALL CHECKS PASSED' && ! printf '%s\n' "$said" | grep -q '^FAIL' &&
     { [ "$resume_openssl" != yes ] || [ "$servers" = "$RESUME_SSERVER" ]; }; then
    printf '%s\n' "$said" | sed 's/^/  /'
    [ "$resume_openssl" = yes ] || echo "  $unasked: s_server goes unasked, and so does the check that no early data is sent"
  else
    echo "  the client's resumption is not the expected one:"
    printf '%s\n' "$said" | sed 's/^/    got:  /'
    [ "$resume_openssl" = yes ] && printf '%s\n' "$RESUME_SSERVER" | sed 's/^/    want: /'
    status=1
  fi
  # resume_breaks <label> <old> <new> <line> [module]: the program over a
  # copy of std/http - or of std/<module>, for what std/http takes from
  # it - with <old> made <new> must fail at <line>: say "FAIL <line>:"
  # with no arguments, or answer s_server's line otherwise than the module
  # does.
  resume_breaks() {
    local label="$1" old="$2" new="$3" line="$4" module="${5:-http}" which=self want got said
    case "$line" in
      s_server*)
        which=s_server
        if [ "$resume_openssl" != yes ]; then
          echo "  $label: skipped, no OpenSSL here to read the ClientHello"
          return
        fi
        ;;
    esac
    rm -rf "$WORK/resumebreak" && mkdir -p "$WORK/resumebreak/std"
    if ! { OLD="$old" NEW="$new" "$PY" - "$REPO/src/std/$module.ri" "$WORK/resumebreak/std/$module.ri" <<'PY'
import os, sys
src = open(sys.argv[1], encoding="utf-8").read()
if src.count(os.environ["OLD"]) != 1:
    raise SystemExit("patch site missing or not unique")
open(sys.argv[2], "w", encoding="utf-8", newline="\n").write(src.replace(os.environ["OLD"], os.environ["NEW"], 1))
PY
    }; then
      echo "  $label: the patch did not apply"
      status=1
      return
    fi
    local program="$REPO/test/cli/std_http_resume.ri"
    if [ "$line" = "own tls" ]; then
      program="$WORK/own-tls.ri"
      if ! "$PY" "$REPO/test/cli/lib/http_resume_proof.py" \
          "$REPO/test/cli/std_http_resume.ri" "$program"; then
        status=1
        return
      fi
    fi
    if ! RIS_PATH="$WORK/resumebreak${PSEP}$RIS_PATH" "$RIS" build -o "$WORK/resume-broken" "$program" >"$WORK/resume-broken.build" 2>&1; then
      echo "  $label: the broken copy did not build"
      sed -n '1,6p' "$WORK/resume-broken.build" | sed 's/^/    /'
      status=1
      return
    fi
    # Read whole first: a grep that stops at its line would close the pipe
    # under the rest of the run.
    said="$(resume_run "$WORK/resume-broken" "$which")"
    got="$(printf '%s\n' "$said" | grep -m1 "^$line")"
    if [ "$which" = self ]; then
      printf '%s\n' "$said" | grep -q "^FAIL $line:" && want="" || want="$got"
    else
      want="$(printf '%s\n' "$RESUME_SSERVER" | grep -m1 "^$line")"
    fi
    if [ -n "$got" ] && [ "$got" != "$want" ]; then
      echo "  $label: caught at \"$line\": $(printf '%s' "$got" | cut -c1-110)"
    else
      echo "  $label: not caught at \"$line\" (it answered \"$got\")"
      status=1
    fi
  }
  par resume_breaks "an origin's tickets from under the old configuration kept beside the new" \
    'unless held.used && held.origin == origin && held.under.same?(tls)' 'unless held.used && held.origin == origin' "new roots"
  par resume_breaks "a client's own tls: its tickets passed over" \
    'session = keeping.session_for(origin, under) unless upgrade' 'session = keeping.tls ? nil : keeping.session_for(origin, under) unless upgrade' "own tls"
  # `TlsMadeUnder` is std/tls's, which std/http's kept connections and
  # tickets are both held to.
  par resume_breaks "require_staple assigned in place not seen" \
    ' && @require_staple == config.require_staple' '' "staple" tls
  par resume_breaks "a ticket offered to another origin" \
    'held = found || chosen
    unless held.used && held.origin == origin && held.under.same?(tls)' 'held = @sessions[0]
    unless held.used && held.under.same?(tls)' "another origin"
  par resume_breaks "resumption never attempted" \
    'tls.configure(socket, host, offered, session)' 'tls.configure(socket, host, offered, nil)' "same origin"
  par resume_breaks "early data (0-RTT) sent with a ticket" \
    'tls.configure(socket, host, offered, session)' 'tls.configure(socket, host, offered, session)
            socket.write("GET / HTTP/1.0\r\n\r\n")' "s_server read ClientHellos"
  par resume_breaks "an origin's tickets unbounded by the client" \
    'TlsSession.new(limit)' 'TlsSession.new' "an origin's tickets"
  par resume_breaks "the tickets in all unbounded" \
    'sessions.truncate(room)' 'sessions.truncate(MAX_SESSION_ORIGINS)' "tickets in all"
fi

echo

par_wait
exit "$status"
