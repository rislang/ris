#!/usr/bin/env bash
# Exercises `std/smtp`.
#
#     bash test/cli/std_smtp_exercise.sh
#
# Core SMTP checks and caller refusals; mutations use one assertion
# section each. Independent Python/TLS peers and the release build have
# their own 60 s job in std_smtp_peers_exercise.sh.
set -u

REPO="$(cd "$(dirname "$0")/../.." && pwd)"

case "$(uname -s)" in
  MINGW* | MSYS* | CYGWIN* | Windows_NT) PSEP=';' ;;
  *) PSEP=':' ;;
esac

# the patches and oracles below are written in python, and windows answers
# `python3` with a store stub that prints and exits rather than running it, so
# the interpreter is measured here instead of assumed.
PY=""
for candidate in python3 python; do
  if command -v "$candidate" >/dev/null 2>&1 && "$candidate" -c 'import sys' >/dev/null 2>&1; then
    PY="$candidate"
    break
  fi
done

RIS="${RIS:-$REPO/bin/ris}"
mkdir -p "$REPO/test/cli/.work"
WORK="$(mktemp -d "$REPO/test/cli/.work/XXXXXX")"
case "$(uname -s)" in
  MINGW* | MSYS* | CYGWIN* | Windows_NT)
    REPO="$(cygpath -m "$REPO")"
    WORK="$(cygpath -m "$WORK")"
    ;;
esac

trap 'rm -rf "$WORK"' EXIT

status=0
. "$REPO/test/cli/lib/par.sh"
export RIS_PATH="$REPO/src${PSEP}$REPO/samples/ris"

build_and_run() {
  local label="$1" name="$2"
  shift 2
  if ! "$RIS" build "$@" -o "$WORK/$name" "$REPO/test/cli/std_smtp_exercise.ri" \
       >"$WORK/$name.build.log" 2>&1; then
    echo "$label: build failed"
    tail -12 "$WORK/$name.build.log"
    status=1
    return 1
  fi
  "$WORK/$name" >"$WORK/$name.out" 2>&1
  local exit_code=$?
  sed 's/^/  /' "$WORK/$name.out"
  if [ "$exit_code" -ne 0 ]; then
    echo "$label: exited $exit_code"
    status=1
    return 1
  fi
  return 0
}

echo "== the std/smtp exercise, plain build"
build_and_run "plain" smtp-plain
# Interop needs an executable; a build failure produced no run output.
[ -f "$WORK/smtp-plain.out" ] || exit 1
if ! grep -q "ALL CHECKS PASSED" "$WORK/smtp-plain.out" 2>/dev/null; then
  echo "plain: missing pass sentinel"
  status=1
fi

echo
echo "== every smtp section reported"
for phrase in "== a whole session" "== dot-stuffing" "== reply codes" "== EHLO and HELO" "== extensions in MAIL FROM" "== AUTH" "== servers that misbehave"; do
  if ! grep -q "$phrase" "$WORK/smtp-plain.out" 2>/dev/null; then
    echo "  missing section: $phrase"
    status=1
  fi
done
[ "$status" -eq 0 ] && echo "  sections reported"

echo
echo "== what smtp refuses"
cat >"$WORK/refuse.ri" <<'RIS'
module refuse

import std/smtp::{SmtpClient, SmtpError, SmtpSecurity}
import std/socket::{IyiSocket}
import std/tls::{TlsConfig}
import std/mail::{Mail}

# A session to a listener that never answers, which these never reach.
listener = IyiSocket.listen("127.0.0.1", 0)
client = SmtpClient.new("127.0.0.1", listener.local_port, SmtpSecurity::Cleartext, nil, "client.example", 1000)
case Program.args[0]
when "timeout"
  c = SmtpClient.new("127.0.0.1", 25, SmtpSecurity::Cleartext, nil, nil, 0)
  nil
when "helo"
  c2 = SmtpClient.new("127.0.0.1", 25, SmtpSecurity::Cleartext, nil, "two words")
  nil
when "no-recipients"
  client.send("a@x.test", [] of String, "x")
  nil
when "angle"
  client.send("a@x.test", ["b@x.test>"], "x")
  nil
when "command-break"
  client.command("NOOP\r\nRSET")
  nil
when "password-break"
  client.auth("ann", "pass\r\nQUIT")
  nil
when "no-from"
  m = Mail::Message.new
  m.to << Mail::Address.new("b@x.test")
  client.send(m)
  nil
when "no-date"
  m2 = Mail::Message.new
  m2.from = Mail::Address.new("a@x.test")
  m2.to << Mail::Address.new("b@x.test")
  client.send(m2)
  nil
when "or-panic"
  c3 = SmtpClient.new("127.0.0.1", listener.local_port, SmtpSecurity::Cleartext, nil, nil, 300)
  c3.connect.or_panic
  nil
end
puts "accepted"
RIS
# Built once; each case runs the binary.
if ! "$RIS" build -o "$WORK/refuse" "$WORK/refuse.ri" >"$WORK/refuse.build" 2>&1; then
  echo "  refuse.ri did not build: $(grep -m1 -E 'Error|BUG' "$WORK/refuse.build")"
  status=1
fi
refuse() { # refuse <case> <phrase>
  if "$WORK/refuse" "$1" >"$WORK/refuse.out" 2>&1; then
    echo "  $1 was accepted: $(tr -d '\r' <"$WORK/refuse.out" | tail -1)"
    status=1
  elif ! grep -qF -e "$2" "$WORK/refuse.out"; then
    echo "  $1 was refused without saying why: $(tr -d '\r' <"$WORK/refuse.out" | tail -1)"
    status=1
  else
    echo "  $1: $(tr -d '\r' <"$WORK/refuse.out" | grep -oF -e "$2" | head -1)"
  fi
}
par refuse timeout "SMTP: a timeout is a count of milliseconds, at least 1, not 0"
par refuse helo "SMTP: the EHLO name \"two words\" is not a name"
par refuse no-recipients "SMTP: a message with no recipients"
par refuse angle "SMTP: \"b@x.test>\" is not an address to put in angle brackets"
par refuse command-break "SMTP: a command holds a line break"
par refuse password-break "SMTP: a user name or password holds a line break"
par refuse no-from "SMTP: a message has no From"
par refuse no-date "mail: a message has no Date"
# An error value is not a panic until it is asked to be one.
par refuse or-panic "SMTP: reading from 127.0.0.1 failed: cannot read from socket: timed out"
par_wait

echo
echo "== proving the checks can fail when the module is broken"
# prove_broken <label> <phrase> <old> <new> [scenario]: on a copy of the
# module with <old> replaced, the exercise must fail at the check that
# names <phrase> - or, given a scenario, the client against the Python
# server must, saying <phrase>.
. "$REPO/test/cli/lib/smtp_proofs.sh"

par_proof prove_broken "a dot at a line's start sent once" "a lone dot" \
  'io.push(46_u8) if start && b == 46_u8' 'io.push(46_u8) if false && b == 46_u8'
par_proof prove_broken "a bare LF sent bare" "LF and CR become CRLF" \
  '        io << "\r\n"
        i = i + 1 if b == 13_u8' '        io.push(b)
        i = i + 1 if b == 13_u8'
par_proof prove_broken "a reply's continuation taken for its end" "EHLO was refused: 220 second line" \
  'return SmtpReply.new(code, lines[start, lines.size - start]) unless line.bytesize > 3 && p[3] == 45_u8' 'return SmtpReply.new(code, lines[start, lines.size - start])'
par_proof prove_broken "codes that disagree taken" "a reply whose codes disagree" \
  'if code != 0 && this != code' 'if false'
par_proof prove_broken "EHLO's first line taken for an extension" "the greeting line of EHLO is not an extension" \
  '      if i > 0
        space = line.index' '      if i >= 0
        space = line.index'
par_proof prove_broken "a refused recipient passed over" "a refused recipient is its 550" \
  'unless recipient_reply.code == 250 || recipient_reply.code == 251' 'unless true'
par_proof prove_broken "no RSET after a refused recipient" "the server waited for \"RSET\"" \
  '        reset = command("RSET")
        return retain(reset) if reset.is_a?(SmtpError)' '        reset = nil'
par_proof prove_broken "HELO never tried" "EHLO was refused: 502" \
  'if answer.code == 500 || answer.code == 502 || answer.code == 504' 'if false'
par_proof prove_broken "SIZE not asked of the server" "the server waited for \"MAIL FROM:<ANN@EXAMPLE.COM> SIZE=\"" \
  'params = " SIZE=#{wire.bytesize}" + params' 'params = "" + params'
par_proof prove_broken "8-bit data sent without 8BITMIME" "8-bit data is not sent to a server without 8BITMIME" \
  '      elsif !wide
        return SmtpError.new("the message has bytes past ASCII' '      elsif false
        return SmtpError.new("the message has bytes past ASCII'
par_proof prove_broken "SMTPUTF8 not asked for" "MAIL FROM asks for SMTPUTF8" \
  'params = params + " SMTPUTF8"' 'params = params + ""'
par_proof prove_broken "a password sent in the clear" "AUTH over cleartext is refused" \
  'unless tls? || @cleartext_auth' 'unless true'
par_proof prove_broken "PLAIN without its first NUL" "PLAIN's message is NUL, user, NUL, password" \
  'Base64.encode("\u0000" + user + "\u0000" + password)' 'Base64.encode(user + "\u0000" + password)'
par_proof prove_broken "CRAM-MD5 keyed with the challenge" "RFC 2195's response to its challenge" \
  'HMAC.hexdigest(MD5, password, challenge)' 'HMAC.hexdigest(MD5, challenge, password)'
par_proof prove_broken "a reply line unbounded" "a line too long" \
  'if (nl || held.bytesize) > MAX_LINE + 1' 'if false'
par_proof prove_broken "a reply unbounded in lines" "a reply too long" \
  'if lines.size - start >= MAX_LINES' 'if false'
par_proof prove_broken "bytes after STARTTLS's 220 taken" "bytes after STARTTLS's 220" \
  'unless @read_at == @input.bytesize' 'if false'
par_proof prove_broken "STARTTLS not required" "and heard \"STARTTLS" \
  'unless @extensions.has_key?("STARTTLS")' 'if false'
par_proof prove_broken "no timeout on a read" "a server that says nothing times out" \
  '@socket.read_timeout_ms = @timeout_ms' '@socket.read_timeout_ms = nil'

par_wait

echo
if [ "$status" -eq 0 ]; then
  echo "the std/smtp exercise holds"
else
  echo "the std/smtp exercise did not hold"
fi
exit $status
