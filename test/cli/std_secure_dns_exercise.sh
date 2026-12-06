#!/usr/bin/env bash
# Exercises std/secure_dns: a `Resolver` asking DNS over TLS and DNS over
# HTTPS upstreams instead of plaintext servers.
#
#     bash test/cli/std_secure_dns_exercise.sh
#
# The servers are test/cli/std_secure_dns_server.py, Python's ssl and
# http.server answering a fixed zone under a test root they make (and
# HTTP/2 through the `h2` package where it imports). The gate runs
# test/cli/std_secure_dns_exercise.ri against them, plain and --release;
# asks dig the same questions over the same servers (`+tls`, `+https`,
# `+https-get`) - HTTPS records (RFC 9460) among them, which dig prints as
# `SvcbRecord#to_s` does - and holds the two to the same answers, which is what
# shows the scripted servers speak the protocols and not merely what the iyi
# client expects; holds the servers' padding rule, which every DoT and DoH
# query the iyi client sends must pass, to dig's `+padding`; and proves the
# checks can fail: one build selects one broken rule per fresh process,
# which must stop at the check about that rule. A control with every fault
# disabled must pass too.
set -u

REPO="$(cd "$(dirname "$0")/../.." && pwd)"
RIS="${RIS:-$REPO/bin/ris}"
mkdir -p "$REPO/test/cli/.work"
WORK="$(mktemp -d "$REPO/test/cli/.work/XXXXXX")"
SERVER_PID=""
cleanup() {
  [ -n "$SERVER_PID" ] && kill "$SERVER_PID" 2>/dev/null
  rm -rf "$WORK"
}
trap cleanup EXIT

# A native compiler and a native Python read Windows paths, not this
# shell's mapping of them; see test/cli/std_dns_exercise.sh.
case "$(uname -s)" in
  MINGW* | MSYS* | CYGWIN* | Windows_NT)
    REPO="$(cygpath -m "$REPO")"
    WORK="$(cygpath -m "$WORK")"
    PSEP=';'
    ;;
  *) PSEP=':' ;;
esac

PY=""
for candidate in python3 python; do
  if command -v "$candidate" >/dev/null 2>&1 && "$candidate" -c 'import sys' >/dev/null 2>&1; then
    PY="$candidate"
    break
  fi
done

if [ -z "$PY" ] || ! "$PY" -c 'import ssl; from cryptography import x509' >/dev/null 2>&1; then
  echo "skipped: no python3 with ssl and cryptography here, so there is no scripted server to ask"
  exit 0
fi

status=0
. "$REPO/test/cli/lib/par.sh"
export RIS_PATH="$REPO/src"
SRV="$WORK/servers"
mkdir -p "$SRV"
"$PY" "$REPO/test/cli/std_secure_dns_server.py" "$SRV" >"$WORK/server.log" 2>&1 &
SERVER_PID=$!
for _ in $(seq 200); do
  [ -f "$SRV/ready" ] && break
  sleep 0.1
done
if [ ! -f "$SRV/ready" ]; then
  echo "the scripted servers did not start"
  cat "$WORK/server.log"
  exit 1
fi
if [ -f "$SRV/h2.missing" ]; then
  echo "== $(cat "$SRV/h2.missing"): DNS over HTTPS is asked over HTTP/1.1 alone"
fi

# build_and_run <label> <name> [build flags]: the exercise, built and run
# against the servers.
build_and_run() {
  local label="$1" name="$2"
  shift 2
  local began=$SECONDS
  if ! "$RIS" build "$@" -o "$WORK/$name" "$REPO/test/cli/std_secure_dns_exercise.ri" \
       >"$WORK/$name.build.log" 2>&1; then
    echo "$label: build failed"
    tail -12 "$WORK/$name.build.log"
    status=1
    return 1
  fi
  echo "timing: $label build $((SECONDS - began))s" >&2
  if [ "$label" = release ]; then
    # dig and the release executable share the baseline peer's counters.
    while [ ! -f "$WORK/peers.done" ]; do sleep 0.05; done
  fi
  began=$SECONDS
  timeout -k 5 180 "$WORK/$name" "$SRV" >"$WORK/$name.out" 2>&1
  local exit_code=$?
  echo "timing: $label run $((SECONDS - began))s" >&2
  grep -v '^answer ' "$WORK/$name.out" | sed 's/^/  /'
  if [ "$exit_code" -ne 0 ]; then
    echo "$label: exited $exit_code"
    status=1
    return 1
  fi
  if grep -q "ris: panic" "$WORK/$name.out"; then
    echo "$label: a panic the program outlived"
    status=1
    return 1
  fi
  return 0
}

SECTIONS="wire wire_padding dot_answers dot_reuse dot_pipelined dot_idle dot_wrong_name dot_id_mismatch dot_truncated dot_oversized dot_recovers dot_padding edns_answers doh_post doh_get doh_zero_id doh_reuse doh_status doh_content_type doh_oversized doh_truncated doh_wrong_name doh_padding plaintext_unpadded https_plaintext no_plaintext_fallback plaintext_fallback connect_by_name"
if [ -f "$SRV/h2.port" ]; then
  SECTIONS="$SECTIONS doh_h2"
fi

run_mode() {
  local mode="$1"
  if [ "$mode" = plain ]; then
    echo "== the std/secure_dns exercise, plain build"
    build_and_run "plain" dns-plain
  else
    echo
    echo "== the same program with optimisation on (--release)"
    build_and_run "release" dns-release --release
  fi
  if ! grep -q "^all checks passed" "$WORK/dns-$mode.out" 2>/dev/null; then
    echo "  $mode: the run did not reach the end"
    status=1
  fi
  missing=""
  for section in $SECTIONS; do
    grep -q "^$section: ok" "$WORK/dns-$mode.out" 2>/dev/null || missing="$missing $section"
  done
  if [ -n "$missing" ]; then
    echo "  $mode: nothing reported for:$missing"
    status=1
  else
    echo "  $mode: all $(echo $SECTIONS | wc -w | tr -d ' ') sections reported ok"
  fi
}
run_mode plain
(
  status=0
  run_mode release
  echo "$status" > "$WORK/release.rc"
) > "$WORK/release.log" 2>&1 &
release_pid=$!

echo
echo "== dig asks the same servers the same questions"
# dig's DNS over HTTPS is HTTP/2's alone: against the HTTP/1.1 server it
# answers "ALPN for HTTP/2 failed" (dig 9.20.24, measured), so the
# HTTP/1.1 answers are held to dig through the HTTP/2 server, which answers
# from the same zone by the same code.
HAS_TLS=no
HAS_HTTPS=no
if command -v dig >/dev/null 2>&1; then
  dig -h 2>&1 | grep -q '+\[no\]tls ' && HAS_TLS=yes
  dig -h 2>&1 | grep -q '+\[no\]https\[=' && HAS_HTTPS=yes
fi
if ! command -v dig >/dev/null 2>&1; then
  echo "  skipped: no dig here, so nothing but the iyi client asks the scripted servers"
elif [ "$HAS_TLS" = no ] && [ "$HAS_HTTPS" = no ]; then
  echo "  skipped: this dig has neither +tls nor +https ($(dig -v 2>&1 | head -1))"
else
  DOT_PORT="$(cat "$SRV/dot.port")"
  # dig checks the certificate when it can read the test root and has the
  # options for it. Ubuntu's AppArmor profile for dig lets it read files
  # under $HOME outside dot directories and nothing else, so a root in a
  # scratch directory answers "TLS context cannot be created" (measured,
  # dig 9.20.24), and an older dig may not know +tls-ca. Either way dig
  # then asks without checking, the sentence says why, and the name is
  # the iyi client's to check (dot_wrong_name, doh_wrong_name).
  VERIFY=(+tls-ca="$SRV/ca.pem" +tls-hostname=dns.test)
  probe=(+tls -p "$DOT_PORT")
  [ "$HAS_TLS" = no ] && probe=(+https -p "$(cat "$SRV/h2.port" 2>/dev/null || echo 1)")
  checked="$(dig "${probe[@]}" "${VERIFY[@]}" @127.0.0.1 a.zone.test A +short +tries=1 +timeout=5 2>&1)"
  if [ "$checked" != "192.0.2.1" ]; then
    echo "  dig asks without checking the certificate: with +tls-ca it said \"$(printf '%s\n' "$checked" | head -1)\""
    VERIFY=()
  else
    echo "  dig checks the certificate for dns.test against the test root"
    # The refusal the iyi client gives wrong.test, dig's too: the server's
    # certificate names dns.test and 127.0.0.1 and nothing else.
    if dig "${probe[@]}" +tls-ca="$SRV/ca.pem" +tls-hostname=wrong.test @127.0.0.1 a.zone.test A +short +tries=1 +timeout=5 2>&1 | grep -q "192.0.2.1"; then
      echo "  dig took the certificate for wrong.test, which it does not name"
      status=1
    else
      echo "  dig refuses it for wrong.test, as the iyi client does"
    fi
  fi
  # A dig that predates the HTTPS type says ";; Warning, ignoring invalid
  # type HTTPS" to `-t HTTPS` (BIND's sentence for a type it does not
  # know, measured with an unknown type's name) and would read `HTTPS` as
  # a second name to ask about: its HTTPS rows are skipped, and said so.
  # Asked of the plaintext server, which every run has.
  HAS_HTTPS_TYPE=yes
  type_probe="$(dig -t HTTPS +short +tries=1 +timeout=5 @127.0.0.1 -p "$(cat "$SRV/udp.port")" svc.zone.test 2>&1)"
  if printf '%s' "$type_probe" | grep -qF 'ignoring invalid type HTTPS'; then
    HAS_HTTPS_TYPE=no
    echo "  HTTPS records skipped: this dig does not know the type ($(dig -v 2>&1 | head -1)): it said \"$(printf '%s' "$type_probe" | head -1)\""
  fi
  asked=0
  differs=0
  over=""
  while read -r _ via type name values; do
    [ "$type" = HTTPS ] && [ "$HAS_HTTPS_TYPE" = no ] && continue
    case "$via" in
      dot) [ "$HAS_TLS" = yes ] || continue; flags=(+tls) port="$DOT_PORT" ;;
      h2) [ "$HAS_HTTPS" = yes ] || continue; flags=(+https) port="$(cat "$SRV/h2.port")" ;;
      h2-get) [ "$HAS_HTTPS" = yes ] || continue; flags=(+https-get) port="$(cat "$SRV/h2.port")" ;;
      *) continue ;;
    esac
    case " $over " in *" ${flags[0]} "*) ;; *) over="$over ${flags[0]}" ;; esac
    got="$(dig "${flags[@]}" ${VERIFY[@]+"${VERIFY[@]}"} @127.0.0.1 -p "$port" "$name" -t "$type" +short +tries=1 +timeout=5 2>&1)"
    # +short: an address a line, a CNAME's target ending in a dot, a TXT
    # record's strings each quoted, an HTTPS record's data in presentation
    # format, which the iyi line holds as `SvcbRecord#to_s` prints it. The
    # iyi line joins a record's strings and separates records with " | ".
    if [ "$type" = TXT ]; then
      said="$(printf '%s\n' "$got" | "$PY" -c 'import sys, shlex; print(" | ".join("".join(shlex.split(line)) for line in sys.stdin.read().splitlines() if line))')"
    elif [ "$type" = HTTPS ]; then
      said="$(printf '%s\n' "$got" | sed '/^$/d' | sed ':a;N;$!ba;s/\n/ | /g')"
    else
      said="$(printf '%s\n' "$got" | grep -v '\.$' | tr '\n' ' ' | sed 's/ *$//')"
    fi
    asked=$((asked + 1))
    if [ "$said" != "$values" ]; then
      echo "  $via $type $name: iyi read \"$values\", dig \"$said\""
      differs=1
    fi
  done < <(grep '^answer ' "$WORK/dns-plain.out" 2>/dev/null)
  if [ "$asked" -eq 0 ] && { [ "$HAS_TLS" = yes ] || [ -f "$SRV/h2.port" ]; }; then
    echo "  nothing to ask: the exercise printed no answers dig can be asked for"
    status=1
  elif [ "$asked" -eq 0 ]; then
    :
  elif [ "$differs" -ne 0 ]; then
    status=1
  else
    echo "  dig and the iyi resolver agree on $asked answers, over$over"
  fi
  [ "$HAS_TLS" = yes ] || echo "  +tls skipped: this dig has no DNS over TLS ($(dig -v 2>&1 | head -1))"
  if [ "$HAS_HTTPS" = no ]; then
    echo "  +https skipped: this dig has no DNS over HTTPS ($(dig -v 2>&1 | head -1))"
  elif [ ! -f "$SRV/h2.port" ]; then
    echo "  +https skipped: there is no HTTP/2 server without the h2 package, and dig speaks DNS over HTTPS over HTTP/2 alone"
  fi
  # The server's padding rule, which the iyi client is held to, held to
  # dig's own padding (+padding, BIND's RFC 7830): a query dig pads to 128
  # passes it, and one dig does not pad is counted unpadded. The first ask
  # starts the server's counts again.
  if [ "$HAS_TLS" = yes ]; then
    pad_ask() {
      dig +tls ${VERIFY[@]+"${VERIFY[@]}"} @127.0.0.1 -p "$DOT_PORT" padding.zone.test TXT +short +tries=1 +timeout=5 "$@" 2>&1
    }
    pad_ask >/dev/null
    padded="$(pad_ask +padding=128)"
    unpadded="$(pad_ask)"
    if [ "$padded" != '"queries=1 edns=1 unpadded=0"' ]; then
      echo "  the server's padding rule refused dig's padded query: $padded"
      status=1
    elif [ "$unpadded" != '"queries=1 edns=1 unpadded=1 first=no Padding option"' ]; then
      echo "  the server's padding rule passed dig's unpadded query: $unpadded"
      status=1
    else
      echo "  the server's padding rule passes dig's +padding=128 query and refuses its unpadded one"
    fi
  fi
fi

echo
echo "== the checks fail when the module is broken"
touch "$WORK/peers.done"
# breaks <label> <dir> <phrase> <file> <old> <new> [<file> <old> <new>]:
# register a fault selecting *new* instead of *old* in std/<file>.
# It must fail at *phrase*, with every other fault disabled.
PROOF_JOBS="${PROOF_JOBS:-8}"
. "$REPO/test/cli/parallel_proofs.sh"
# These workers reuse an executable, so they need no compiler cache copy.
proof_cache_base=""
mutation_labels=() mutation_dirs=() mutation_phrases=()
breaks() {
  local label="$1" dir="$2" phrase="$3"
  mkdir -p "$WORK/mutants/std"
  REPO="$REPO" WORK="$WORK" FAULT="$dir" \
    FILE1="$4" OLD1="$5" NEW1="$6" \
    FILE2="${7:-}" OLD2="${8:-}" NEW2="${9:-}" "$PY" - <<'PYTHON'
import os
from pathlib import Path
name = os.environ["FAULT"]
guard = '(Program.env("RIS_DNS_FAULT") == "' + name + '")'
for n in ("1", "2"):
    filename = os.environ["FILE" + n]
    if not filename:
        continue
    target = Path(os.environ["WORK"]) / "mutants/std" / filename
    original = Path(os.environ["REPO"]) / "src/std" / filename
    source = (target if target.exists() else original).read_text()
    old, new = os.environ["OLD" + n], os.environ["NEW" + n]
    if old not in source:
        raise SystemExit("patch site missing in " + filename)
    if name in {"noprefix", "padded", "tcstream", "pastend",
                "nostatus", "notype", "unblocked"}:
        assert not new
        replacement = "unless " + guard + "\n" + old + "\nend\n"
    elif name in {"noid", "noreuse"}:
        replacement = "if " + guard + "\n" + new + "\nelse\n" + old + "\nend\n"
    elif name == "noname":
        assert new == old.replace("@name", "@address")
        replacement = old.replace("@name", "(" + guard + " ? @address : @name)")
    elif name == "silentplain":
        assert old == "if @plaintext_fallback && !@servers.empty?"
        assert new == "if !@servers.empty?"
        replacement = "if (" + guard + " || @plaintext_fallback) && !@servers.empty?"
    elif name == "noidle":
        assert old.startswith("if ") and new == "if false"
        replacement = "if !" + guard + " && (" + old.removeprefix("if ") + ")"
    elif name == "doh_id":
        assert new == old.replace("    true", "    false")
        replacement = old.replace("    true", "    !" + guard)
    elif name == "clienttls":
        assert new == old.replace(", tls: tls", "")
        replacement = old.replace("tls: tls", "tls: (" + guard + " ? nil : tls)")
    elif name == "clientaddress":
        assert old.strip() == "return at"
        assert new.strip() == 'return "127.0.0.2"'
        replacement = '      return (' + guard + ' ? "127.0.0.2" : at)\n'
    elif name == "unpadded":
        replacement = "sent << (" + guard + " ? " + new.split("sent << ", 1)[1]
        replacement += " : " + old.split("sent << ", 1)[1] + ")"
    elif name == "httpsclear":
        assert new == old + " || type == DnsTapeRecord::HTTPS"
        replacement = old + " || (" + guard + " && type == DnsTapeRecord::HTTPS)"
    elif name == "httpsparse":
        assert new.startswith("malformed = @upstreams.empty? ? ")
        assert new.split(" ? ", 1)[1].split(" : ", 1)[0] == old.removeprefix("malformed = ")
        replacement = new.replace("@upstreams.empty?", "(!" + guard + " || @upstreams.empty?)")
    else:
        raise SystemExit("unknown guarded mutation: " + name)
    target.write_text(source.replace(old, replacement, 1))
PYTHON
  if [ $? -ne 0 ]; then
    echo "  $label: the patch did not apply"
    status=1
    return
  fi
  mutation_labels+=("$label")
  mutation_dirs+=("$dir")
  mutation_phrases+=("$phrase")
}

run_mutant() {
  proof_defer "${FUNCNAME[0]}" "$@" 2>/dev/null && return 0 # proof_jobs.sh
  local dir="$1" label="$2" phrase="$3"
  local proof_srv="$WORK/$dir/servers"
  mkdir -p "$proof_srv"
  "$PY" "$REPO/test/cli/std_secure_dns_server.py" "$proof_srv" \
    >"$WORK/$dir/server.log" 2>&1 &
  proof_server_pid=$!
  trap 'kill "$proof_server_pid" 2>/dev/null || true' EXIT
  for _ in $(seq 100); do
    [ -f "$proof_srv/ready" ] && break
    kill -0 "$proof_server_pid" 2>/dev/null || break
    sleep 0.05
  done
  if [ ! -f "$proof_srv/ready" ]; then
    echo "  $label: the proof server did not start"
    tail -5 "$WORK/$dir/server.log"
    status=1
    return
  fi
  RIS_DNS_FAULT="$dir" timeout -k 2 15 "$WORK/mutants/program" \
    "$proof_srv" >"$WORK/$dir/out" 2>&1
  local code=$?
  kill "$proof_server_pid" 2>/dev/null || true
  wait "$proof_server_pid" 2>/dev/null || true
  trap - EXIT
  if [ "$dir" = control ]; then
    if [ "$code" -eq 0 ] && grep -q '^all checks passed' "$WORK/$dir/out"; then
      echo "  all faults disabled: all checks passed"
    else
      echo "  all faults disabled: the control failed (exit $code)"
      tail -5 "$WORK/$dir/out"
      status=1
    fi
  elif [ "$code" -eq 0 ]; then
    echo "  $label: the exercise PASSED on a broken module"
    status=1
  elif ! grep -qF -- "$phrase" "$WORK/$dir/out"; then
    echo "  $label: failed, but not at '$phrase' (exit $code)"
    tail -3 "$WORK/$dir/out"
    status=1
  else
    echo "  $label: caught at its named check"
  fi
}

breaks "the server's name not verified" noname "a server whose certificate does not name wrong.test" secure_dns.ri \
  'tls.configure(socket, @name, @config, @session)' \
  'tls.configure(socket, @address, @config, @session)'
breaks "the length prefix dropped" noprefix "the encrypted resolver asks over TLS" secure_dns.ri \
  '      framed << (query.bytesize >> 8).to_u8
      framed << (query.bytesize & 255).to_u8
' ''
breaks "the dns parameter sent with its padding" padded "the dns parameter is base64url without padding" secure_dns.ri \
  '    while size > 0 && text.byte_at(size - 1) == 61_u8
      size = size - 1
    end
' ''
# Not the slot matching: the server answers a pipelined pair last first,
# so a client that took answers in arrival order is caught at the first
# lookup of both families. This takes out the refusal alone.
breaks "an answer's ID not checked over TLS" noid "an answer with an ID no query has is refused over TLS" secure_dns.ri \
  '        return DnsError.new(DnsError::MALFORMED, "", label, "an answer with the ID #{id}, which no query waiting on the connection has")' \
  '        slot = 0'
breaks "the plaintext servers asked unasked" silentplain "a dead upstream, no fallback asked for" socket.ri \
  'if @plaintext_fallback && !@servers.empty?' \
  'if !@servers.empty?'
# A TC answer's records are not read (std/dns), so taken over a stream it
# reads as a name without the address: refused, but not as truncated.
breaks "TC taken over a stream" tcstream "TC over a stream is refused" socket.ri \
  '    return "the answer is truncated (TC), which an answer over a stream never is" if message.truncated?
' ''
breaks "bytes past the message taken" pastend "a frame longer than its message" socket.ri \
  '    return "oversized: #{bytes.bytesize - ends} bytes past the end of the message" if ends < bytes.bytesize
' ''
breaks "a connection per exchange" noreuse "every query over one TLS connection" secure_dns.ri \
  '    if kept = live
      got = over(kept, queries, timeout_ms, true, at, replies)
    end
' '    close
'
breaks "an idle connection kept past its timeout" noidle "a connection idle past its timeout is closed" secure_dns.ri \
  'if Resolver.now_ms - @used_ms > @idle_ms.to_i64' \
  'if false'
breaks "a DoH status not read" nostatus "a 500" secure_dns.ri \
  'return DnsError.new(DnsError::REFUSED, "", label, "HTTP #{response.status} #{response.reason}") unless response.status == 200' ''
breaks "a DoH Content-Type not read" notype "an answer as text/plain" secure_dns.ri \
  'return DnsError.new(DnsError::MALFORMED, "", label, "an answer of #{said.inspect}, not #{MEDIA}") unless media == MEDIA' ''
breaks "a DoH query with a random ID" doh_id "a POST's query has the ID 0" secure_dns.ri \
  '  def zero_id? -> Bool
    true' '  def zero_id? -> Bool
    false'
# std/http.ri holds a runtime-only mark, so a patched copy of it does
# not build: the DoH client is made without its configuration instead.
breaks "a DoH client without its TLS configuration" clienttls "over HTTPS from a server without h2" secure_dns.ri \
  'client = HTTPClient.new(idle: 1, tls: tls)' 'client = HTTPClient.new(idle: 1)'
breaks "a DoH upstream's address ignored" clientaddress "a URL's host pinned to an address" secure_dns.ri \
  '      return at
' '      return "127.0.0.2"
'
breaks "queries sent unpadded" unpadded "every DoT query is padded" socket.ri \
  'sent << DnsTapeMessage.query(id, name, type, DnsTapeMessage::PADDING_BLOCK)' \
  'sent << DnsTapeMessage.query(id, name, type)'
breaks "the padding not brought to a block" unblocked "not a multiple of 128" dns.ri \
  '      size = size + (block - size % block) % block
' ''
# HTTPS records over the upstreams: asked in the clear instead, of a
# resolver whose upstreams are its only servers; and their data not read
# as SVCB records when it came over an upstream.
breaks "HTTPS records asked in the clear despite upstreams" httpsclear "dot: a ServiceMode HTTPS record" socket.ri \
  'return plaintext(name, type, at) if @upstreams.empty?' \
  'return plaintext(name, type, at) if @upstreams.empty? || type == DnsTapeRecord::HTTPS'
breaks "HTTPS records not parsed when they came over an upstream" httpsparse "dot: a ServiceMode HTTPS record" socket.ri \
  'malformed = into.parse(found[index], owner)' \
  'malformed = @upstreams.empty? ? into.parse(found[index], owner) : DnsTapeMessage.malformed("an HTTPS record over an upstream, not read")'
# One build holds every fault behind its own runtime guard. Every proof
# enables only its fault in a fresh process, with private peer counters.
# The quick gate skips the proofs, so the build too.
if [ -n "${RIS_SKIP_PROOFS:-}" ]; then
  echo "  skipped: the module is unchanged (RIS_SKIP_PROOFS)"
elif RIS_PATH="$WORK/mutants${PSEP}$REPO/src" "$RIS" build \
    -o "$WORK/mutants/program" \
    "$REPO/test/cli/std_secure_dns_exercise.ri" \
    >"$WORK/mutants/build.log" 2>&1; then
  proof run_mutant control "all faults disabled" ""
  for ((n = 0; n < ${#mutation_dirs[@]}; n++)); do
    proof run_mutant "${mutation_dirs[n]}" "${mutation_labels[n]}" \
      "${mutation_phrases[n]}"
  done
  proofs_done
else
  echo "  the guarded mutation program did not build"
  tail -12 "$WORK/mutants/build.log"
  status=1
fi

wait "$release_pid" || status=1
cat "$WORK/release.log"
[ "$(cat "$WORK/release.rc" 2>/dev/null)" = 0 ] || status=1

echo

if [ "$status" -eq 0 ]; then
  echo "the std/secure_dns exercise holds"
else
  echo "the std/secure_dns exercise did not hold"
fi
exit $status
