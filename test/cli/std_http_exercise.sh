#!/usr/bin/env bash
# Exercises `std/http`.
#
#     bash test/cli/std_http_exercise.sh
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

build_and_run() {
  local label="$1" name="$2"
  shift 2
  if [ -f "$WORK/PROGRAM_READY" ]; then
    cp "$WORK/PROGRAM_READY" "$WORK/$name"
    cp "$WORK/PROGRAM_READY.out" "$WORK/$name.out"
    [ ! -f "$WORK/PROGRAM_READY.err" ] || cp "$WORK/PROGRAM_READY.err" "$WORK/$name.err"
    return 0
  fi
  if ! "$RIS" build "$@" -o "$WORK/$name" "$REPO/test/cli/std_http_exercise.ri" \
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
  cp "$WORK/$name" "$WORK/PROGRAM_READY"
  cp "$WORK/$name.out" "$WORK/PROGRAM_READY.out"
  [ ! -f "$WORK/$name.err" ] || cp "$WORK/$name.err" "$WORK/PROGRAM_READY.err"
  return 0
}

echo "== the std/http exercise, shared build"
build_and_run "plain" http-plain || exit 1
# Interop needs an executable; a build failure produced no run output.
[ -f "$WORK/http-plain.out" ] || exit 1
if ! grep -q "ALL CHECKS PASSED" "$WORK/http-plain.out" 2>/dev/null; then
  echo "plain: missing pass sentinel"
  status=1
fi

echo
echo "== every http section reported"
for phrase in "== request" "== response" "== messages at the edges" "== over a socket" "== the server, from a raw socket" "== a burst of connections" "== bodies as streams" "== content codings" "== redirects" "== forms" "== kept connections" "== timeouts" "== upgrades" "== proxies"; do
  if ! grep -q "$phrase" "$WORK/http-plain.out" 2>/dev/null; then
    echo "  missing section: $phrase"
    status=1
  fi
done
[ "$status" -eq 0 ] && echo "  sections reported"

echo
echo "== the shared program passed"
build_and_run "release" http-release --release >/dev/null
if ! grep -q "ALL CHECKS PASSED" "$WORK/http-release.out" 2>/dev/null; then
  echo "release: missing pass sentinel"
  status=1
fi

echo
echo "== what the module reaches"
# What std/socket reaches, and std/tls for https:// - the operating
# system's trusted roots and its entropy - and nothing of its own: cookies
# (the clock) and files are std/cookie's and std/fileserver's, and a
# multipart boundary is the parts' own hash, not the system's randomness.
# A deadline reads the monotonic clock through std/time rather than the
# runtime's hook, and std/socket brings std/time already (a DNS query's ID
# is std/random's, which reads the clock), so it adds nothing to what the
# module reaches. These are the modules it may import, and none but
# std/socket, std/time and std/tls reaches anything: HTTP/2's std/hpack
# and the byte slices it reads are iyi over the prelude, as std/zstd is
# over std/digest's XXH64, and std/x509 - the certificate a request
# carries - is std/tls's own already, as std/unicode is std/uri's, and
# std/dns - the HTTPS records a client may connect by - std/socket's. No
# std/env: a proxy the environment names is std/http_proxy's to read.
# The extension modules are pure, and sorting must ignore the locale.
imports=$(grep -oE '^import std/[a-z_0-9]+' "$REPO/src/std/http.ri" | sed 's/^import //' | LC_ALL=C sort | tr '\n' ' ')
if [ "$imports" = "std/base64 std/compress std/digest std/dns std/hpack std/http_head std/indexable std/int std/io std/mime std/slice std/socket std/static_array std/text std/time std/tls std/unicode std/uri std/x509 std/zstd " ]; then
  echo "  std/socket, std/time and std/tls (std/x509 its own, std/dns std/socket's), and std/base64, std/compress, std/digest, std/hpack, std/mime, std/slice, std/unicode, std/uri and std/zstd, which reach nothing"
else
  echo "  std/http imports $imports"
  status=1
fi

echo
echo "== what a request refuses before it is written"
. "$REPO/test/cli/lib/panics.sh"
PANIC_IMPORTS='import std/http::{HTTP}'
refuses() {
  panic_case "$1" "$2" "$3" "puts ($4).to_s"
}
refuses "a method with a space" method_space "HTTP: not a method" \
  'HTTP.format_request("GET /", "/", "127.0.0.1")'
refuses "a header value with a line break" header_break "HTTP: header X-A contains a line break" \
  'HTTP.format_request("GET", "/", "127.0.0.1", "", {"X-A" => "1\r\nX-B: 2"})'
refuses "a header the request writes itself" header_own "is the request.s own header" \
  'HTTP.format_request("GET", "/", "127.0.0.1", "", {"content-length" => "5"})'
refuses "a caller's Transfer-Encoding" header_te "a request's body goes with its length" \
  'HTTP.format_request("POST", "/", "127.0.0.1", "abc", {"Transfer-Encoding" => "chunked"})'
refuses "a scheme that is not HTTP's" scheme_ftp "HTTP: only http:// and https://" \
  'HTTP.get("ftp://127.0.0.1/").or_panic.status'
refuses "a Content-Length that is not a number" length_text "HTTP: Content-Length is not a number" \
  'HTTP.parse_response("HTTP/1.1 200 OK\r\nContent-Length: many\r\n\r\nabc").body'
refuses "a Content-Length past Int32's" length_large "HTTP: Content-Length \"3000000000\" is past the 2147483647 bytes a string holds" \
  'HTTP.parse_response("HTTP/1.1 200 OK\r\nContent-Length: 3000000000\r\n\r\nabc").body'
refuses "a chunked body cut inside a chunk" chunk_cut "HTTP: chunked body ends inside a chunk" \
  'HTTP.parse_response("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n9\r\nabc").body'
refuses "a status that is not a number" status_text "HTTP: not a status line" \
  'HTTP.parse_response("HTTP/1.1 OK\r\n\r\n").status'

panic_check

# Real peer integrations: test/full/http_*.sh.

echo "== proving the checks can fail when the module is broken"
mutations=0
# The broken copies are built and run beside each other, MUT_JOBS at a
# time: a run of the exercise is 21 seconds of mostly waiting on its own
# sockets and clocks, and ninety-seven of them one at a time took the gate
# past the 35 minutes `test/cli/std_siblings.sh` gives a sibling. Each answer
# goes to a file of its own and they are printed in order once all have
# ended.
#
# The builds were one after another too, sharing the compiler's cache, and
# they were what the copies waited on: 97 builds of 2.6 s, 254 s in a row,
# ran under 886 s of runs four at a time, and the copies took 353 s from
# the first build to the last answer (Linux, x86-64, 12 threads). So each
# copy is built in its own job, from a patched module and into a compiler
# cache of its own, as std/tls's copies are: two builds writing one cache
# at once would race. So built, and stopped at 60 s as below, the copies
# took 293 s.
#
# A copy is stopped at 60 s, where it was 120: two copies never end - a
# client that waits on a silent server for as long as it takes, a server
# that joins a 24 MB body anew at every read - and each held its place
# for the whole 120 s. Of the copies that end, the slowest failed after
# 64 s (a server that never says 100 Continue), the next after 28, and
# half of them within 5; a copy stopped is a copy that did not pass, as at
# 120. What 60 s must leave room for is an unbroken run, which takes 21 s
# on CI's runners (its plain build and run, 23.5 to 24.8 s).
MUT_JOBS="${MUT_JOBS:-4}"
mutation_pids=""
mkdir -p "$WORK/mutres"
mutation_said() { # mutation_said <n> <line>...: the n-th mutation's answer
  local n="$1"
  shift
  printf '%s\n' "$@" > "$WORK/mutres/$n"
}
mutate() { # mutate <label> <old> <new> [module, http.ri by default]
  proof_defer "${FUNCNAME[0]}" "$@" 2>/dev/null && return 0 # proof_jobs.sh
  # A binary of its own each: on Windows the last one's file can still be
  # held a moment after it ended, and the next link over it failed with
  # LNK1104 - three of thirty mutations here, whichever came after.
  mutations=$((mutations + 1))
  local label="$1" old="$2" new="$3" module="${4:-http.ri}" n="$mutations"
  local P="$WORK/patched-$n"
  if [ -z "$PY" ]; then
    mutation_said "$n" "  $label: skipped, no working python3 to make the broken copy with"
    return 0
  fi
  mkdir -p "$P/std"
  OLD="$old" NEW="$new" "$PY" - <<PY
import os
from pathlib import Path
src = Path("$REPO/src/std/$module").read_text()
old = os.environ["OLD"]
if old not in src:
    raise SystemExit("patch site missing: " + old)
Path("$P/std/$module").write_text(src.replace(old, os.environ["NEW"], 1))
PY
  if [ $? -ne 0 ]; then
    mutation_said "$n" "  $label: the patch did not apply"
    touch "$WORK/mutres/failed"
    return 0
  fi
  (
    # Build first, then run: a patch that does not compile would also
    # "fail", and that proves nothing about whether the exercise catches
    # the break.
    seed_cache "$P/cache"
    if ! RIS_CACHE_DIR="$P/cache" RIS_PATH="$P${PSEP}$REPO/src${PSEP}$REPO/samples/ris" timeout 300 "$RIS" build -o "$WORK/mut-$n.bin" "$REPO/test/cli/std_http_exercise.ri" >"$P/build.log" 2>&1; then
      mutation_said "$n" "  $label: the broken copy did not compile" "$(sed -n '1,6p' "$P/build.log")"
      touch "$WORK/mutres/failed"
    elif timeout -k 5 60 "$WORK/mut-$n.bin" >"$WORK/mut-$n.out" 2>&1; then
      mutation_said "$n" "  $label: the exercise PASSED on a broken module"
      touch "$WORK/mutres/failed"
    else
      mutation_said "$n" "  $label: caught"
    fi
    rm -rf "$P/cache"
  ) &
  mutation_pids="$mutation_pids $!"
  # `wait -n` where the shell has it (bash 4.3); darwin's 3.2 polls.
  while [ "$(jobs -rp | wc -l)" -ge "$MUT_JOBS" ]; do
    wait -n 2>/dev/null || sleep 0.2
  done
}
mutations_report() { # every answer, in the order the mutations were made
  local pid n=1
  for pid in $mutation_pids; do
    wait "$pid"
  done
  while [ "$n" -le "$mutations" ]; do
    cat "$WORK/mutres/$n"
    n=$((n + 1))
  done
  [ -e "$WORK/mutres/failed" ] && status=1
  return 0
}
mutate "a status parsed as zero" '{code, reason}' '{0, reason}'
mutate "header names compared by case" 'ca = ca + 32_u8 if ca >= 65_u8 && ca <= 90_u8' 'ca = ca + 0_u8 if ca >= 65_u8 && ca <= 90_u8'
mutate "a chunked body left as it came" 'body = HTTP.decode_chunked(body)' 'body = body + ""'
mutate "a server that forgets keep-alive" 'socket.write(format_response(response, head, closing)).is_a?(Int32) && !closing' 'socket.write(format_response(response, head, closing)).is_a?(Int32) && false'
mutate "a block's Connection: close dropped" 'closing = true if HTTP.has_token?(said, "close")' ''
mutate "Connection read as one value" 'close = HTTP.has_token?(conn, "close") || (version' 'close = HTTP.same_name?(HTTP.trim(conn), "close") || (version'
mutate "a server that answers every request 200" 'Response.new(error.status, error.reason' 'Response.new(200, error.reason'
mutate "a server that joins the body so far after every read" '      pieces << got
    end' '      pieces = [pieces.join + got]
    end'
mutate "a server that keeps a chunked body so far beside it, copied per piece" '      want = @left if want > @left
      want = max.to_i64 if want > max.to_i64
      piece = conn.take(want.to_i32)
      @left = @left - piece.bytesize.to_i64
      @total = @total + piece.bytesize.to_i64
      if @left == 0_i64' '      want = @left if want > @left
      want = max.to_i64 if want > max.to_i64
      piece = conn.take(want.to_i32)
      @text = @text + piece
      @left = @left - piece.bytesize.to_i64
      @total = @total + piece.bytesize.to_i64
      if @left == 0_i64'
mutate "a server that holds a body at its declared length, not at what has arrived" '      pieces << got
    end' '      Pointer(UInt8).malloc(@declared.to_u64) if pieces.size == 1
      pieces << got
    end'
mutate "a server that copies the head so far at every read" '      @searched = @stop
      return HTTPError.new("#{what} headers past #{limit} bytes", 431) if available > limit' '      @searched = @stop
      String.new(available) do |copy|
        copy.copy_from(@data + @start.to_i64, available)
        nil
      end
      return HTTPError.new("#{what} headers past #{limit} bytes", 431) if available > limit'
mutate "a server that waits on a client partway through a request" 'conn = Conn.new(client, listener, idle, stream)' 'conn = Conn.new(client, listener, nil, stream)'
mutate "a server that moves the rest of the read to a buffer of its own per request" '  def consume(count: Int32) -> Nil
    @start = @start + count' '  def consume(count: Int32) -> Nil
    rest = Pointer(UInt8).malloc(@capacity.to_u64)
    rest.copy_from(@data + @start.to_i64, @stop - @start)
    @data = rest
    @stop = @stop - @start
    @searched = @searched - @start
    @start = 0
    @start = @start + count'
mutate "a client that reads a head for as long as it comes" 'conn.read_head(Server::MAX_HEAD, "response")' 'conn.read_head(2147483647, "response")'
mutate "a server that never says 100 Continue" '    return true unless @continue_pending
    @continue_pending = false' '    return true
    @continue_pending = false'
mutate "a server whose tasks share the accept loop's variable" '          spawn_handler(g, client, handler, listener, idle, stream_bodies, compress, timeout_ms, tls, request_timeout_ms, slots)' '          accepted = client
          g.spawn do
            handle(accepted, handler)
            slots.take_now if slots
            0
          end'
mutate "a coding this client cannot undo read as chunked" 'return "transfer coding #{coding.inspect} is not one this client decodes" unless same_name?(coding, "chunked")' 'next unless same_name?(coding, "chunked")'
mutate "a body chunked twice decoded as if once" 'return "Transfer-Encoding #{te.inspect} is chunked twice" if chunked > 1' ''
mutate "a length past Int32's read as no number" 'return 2147483648_i64 if n > 2147483647_i64' 'return nil if n > 2147483647_i64'
mutate "a malformed chunked body that raises in the server" 'return "not a chunk size: #{size_text.inspect}" unless size' 'raise "HTTP: not a chunk size: #{size_text.inspect}" unless size'
mutate "a chunk's end added past Int32's" 'return nil if size > n - i - 2' 'return nil if i + size + 2 > n'
mutate "a decoded chunk's end added past Int32's" 'raise "HTTP: chunked body ends inside a chunk" if size > n - i' 'raise "HTTP: chunked body ends inside a chunk" if i + size > n'
mutate "control characters let into a field value" 'return "header #{name} contains a control character" if control?(value)' ''
mutate "control characters let into a request target" 'target.bytesize == 0 || HTTP.control?(target)' 'target.bytesize == 0'
mutate "a folded answer read as fields of its own" 'lines = unfolded(lines) if unfold' ''
mutate "a folded request unfolded too" '    while at < split_at
      stop = HTTP.crlf_in(p, at, split_at)' '    while at < split_at
      stop = HTTP.crlf_in(p, at, split_at)
      if p[at] == 32_u8 || p[at] == 9_u8
        at = stop + 2
        next
      end'
mutate "a control character written into a request" 'raise "HTTP: header #{name} contains a control character" if control?(value)' ''
mutate "a control character written into an answer" '      raise "HTTP: header #{name} contains a control character" if HTTP.control?(value)' ''
mutate "a status written outside 100 to 999" 'unless response.status >= 100 && response.status <= 999' 'unless true'
mutate "a reason written with a line break in it" '      raise "HTTP: the reason contains a line break" if HTTP.has_break?(response.reason)
      raise "HTTP: the reason contains a control character" if HTTP.control?(response.reason)
' ''
mutate "control characters let into a reason" 'return HTTPError.new("not a status line: #{line}") if control?(reason)' ''
mutate "Host: a and Host: b on one request served as one" 'return HeadError.new("Host on #{hosts} lines") if hosts > 1' ''
mutate "an HTTP/1.1 request with no Host served" 'hosts == 0 && version == "HTTP/1.1"' 'false'
mutate "a Host that is not a host served" 'unless HTTP.host?(value)' 'if false'
mutate "an absolute-form target's authority left for the Host line's" 'headers[host_name] = named' ''
mutate "repeated fields told apart by case" 'key = name.downcase' 'key = name'
mutate "two lengths that differ read as the first" 'return nil unless trim(part) == first' 'return nil if false'
mutate "chunks beside a length that keep the connection" 'close = true if stub.header("Content-Length") || version == "HTTP/1.0"' 'close = true if false'
mutate "a signed or low status read as one" 'code_text.bytesize == 3 && digits?(code_text) && code >= 100' 'code_text.bytesize == 3'
mutate "any version under HTTP/" 'sp1 && sp1 == 8 && digits?(line[5, 1]) && line.to_unsafe[6] == 46_u8 && digits?(line[7, 1])' 'sp1'
mutate "an interim answer taken for the answer" 'break unless status >= 100 && status < 200 && status != 101 && start < text.bytesize' 'break'
mutate "a 204 written with a body and a length" '    (status >= 100 && status < 200) || status == 204 || status == 304' '    false'
mutate "an empty line before a request read as one" '      if blank_first
        while available' '      if false
        while available'
mutate "a client that reads an answer with a length to the close" 'return BodyReader.new(conn, BodyReader::LENGTH, n, unlimited)' 'return BodyReader.new(conn, BodyReader::CLOSE, n, unlimited)'
mutate "a client that reads a chunked answer to the close" 'return BodyReader.new(conn, BodyReader::CHUNKED, 0_i64, unlimited)' 'return BodyReader.new(conn, BodyReader::CLOSE, 0_i64, unlimited)'
mutate "an absolute-form target handed on whole" 'if authority = HTTP.absolute_form(target)' 'if authority = nil.as(Int32?)'
mutate "a caller's length written beside a body it does not measure" 'unless head || response.status == 304' 'unless true'
mutate "a caller's chunked framing written beside a length" 'raise "HTTP: #{name} is not written; the body goes with its length" if lower == "transfer-encoding"' ''
mutate "a line's search kept as a place in a buffer that moves" 'searched = at - @start' 'searched = at'
mutate "a connection handed over and left open past the listener's close" 'conn.held { takeover.call(socket, leftover) }' 'takeover.call(socket, leftover)'
mutate "a block's unread body read for as long as it comes" 'reader.drain(MAX_DRAIN.to_i64)' 'reader.drain(9223372036854775807_i64)'
mutate "a q of 0 taken for gzip" 'return 0 if zero_weight?(text)' 'return 1000 if zero_weight?(text)'
mutate "a q read as 0 or 1" 'value = value + (p[i] - 48_u8).to_i32 * scale' 'value = 1000'
mutate "a short body compressed" 'response.body.bytesize >= COMPRESS_FROM' 'response.body.bytesize >= 0'
mutate "an image compressed" 'return nil unless type && MIME.compressible?(type)' 'return nil unless type'
mutate "a gzip answer that does not vary" 'headers["Vary"] = "Accept-Encoding"' ''
mutate "a bare deflate stream read as zlib's" 'envelope = Envelope::Raw unless zlib' ''
mutate "a decoded body that keeps the coded body's fields" 'fields.reject_in_place { |key, _| same_name?(key, "Content-Encoding") || same_name?(key, "Content-Length") }' ''
mutate "zstd not asked for" 'sent["Accept-Encoding"] = "gzip, deflate, zstd" if asked' 'sent["Accept-Encoding"] = "gzip, deflate" if asked'
mutate "a zstd answer left as it came" '    if name == "zstd"
      reader.decode_zstd(Zstd::WINDOW_LIMIT)' '    if name == "zstd"
      return false'
mutate "a zstd window past 8 MiB taken" 'reader.decode_zstd(Zstd::WINDOW_LIMIT)' 'reader.decode_zstd(536870912)'
mutate "zstd sent where the client prefers gzip" 'return "zstd" if zstd > 0 && zstd >= gzip' 'return "zstd" if zstd > 0'
mutate "a tie given to gzip" 'return "zstd" if zstd > 0 && zstd >= gzip' 'return "zstd" if zstd > 0 && zstd > gzip'
mutate "zstd sent to a client that refuses it" 'return "zstd" if zstd > 0 && zstd >= gzip' 'return "zstd" if zstd >= gzip'
mutate "a stream sent gzip to a client that takes zstd alone" 'if response.source.nil? && response.writer.nil?' 'if true'
mutate "HTTP/2 answers in gzip where zstd was chosen" 'response = Server.compressed(response, coding) if coding && response.body.bytesize >= Server::COMPRESS_FROM' 'response = Server.compressed(response, "gzip") if coding && response.body.bytesize >= Server::COMPRESS_FROM'
mutate "an upgrade sent past its proxy" 'exchange = exchange("GET", url, sent, "", nil, false, "Upgrade", nil, timeout_ms, route)' 'exchange = exchange("GET", url, sent, "", nil, false, "Upgrade", nil, timeout_ms, nil)'
mutate "an upgrade to http:// sent to a proxy in absolute form" 'tunneled = !route.nil? && (secure || !upgrade.nil?)' 'tunneled = !route.nil? && secure'
mutate "a redirect that never changes the method" 'unless keeps || (status != 303 && !same_name?(verb, "POST")) || same_name?(verb, "HEAD")' 'unless true'
mutate "credentials carried to another host" 'sent = without(sent, ["Authorization", "Proxy-Authorization", "Cookie"]) unless same_authority?(current, target)' ''
mutate "a part that does not end at its boundary" '          @held = @held[@delimiter.bytesize, @held.bytesize - @delimiter.bytesize]
          @part_done = true' '          @held = @held[@delimiter.bytesize, @held.bytesize - @delimiter.bytesize]'
mutate "a client that never keeps a connection" 'conn = keeping.take(key, secure ? under : nil)' ''
mutate "a client that keeps a connection the answer closed" 'keep = got.starts_with?("HTTP/1.1 ") && !reader.to_close? && status != 101 && (said.nil? || !has_token?(said, "close"))' 'keep = true'
mutate "a client that holds a connection for whatever was left unread" 'client && @keep && !@conn.ended? && @reader.drain(65536_i64)' 'client && @keep && !@conn.ended? && @reader.drain(9223372036854775807_i64)'
mutate "a GET not sent again when its kept connection was closed" 'retry = body.is_a?(String) && (head ||' 'retry = false && (head ||'
mutate "a POST sent again when its kept connection was closed" 'retry = body.is_a?(String) && (head || same_name?(method, "GET") || same_name?(method, "PUT") || same_name?(method, "DELETE") || same_name?(method, "OPTIONS") || same_name?(method, "TRACE"))' 'retry = body.is_a?(String)'
mutate "a head given as long as each read is short" '        conn.deadline_at(until_head(started, timeout_ms, whole))
        got = conn.read_head(' '        got = conn.read_head('
mutate "an upgraded connection held to the server's timeout" '      conn.unlimited
' ''
mutate "a client that waits for an answer as long as it takes" '        conn.gap = timeout_ms if timeout_ms > 0
        if speaks_h2' '        if speaks_h2'
mutate "a request that does not name its client" '    remote = client.remote_address' '    remote = nil.as(String?)'
mutate "a boundary that falls across reads missed" 'safe = @held.bytesize - (@delimiter.bytesize - 1)' 'safe = @held.bytesize'
mutate "an http:// request to a proxy in origin form" 'target = "http://" + host_line + path' 'target = path'
mutate "a proxy URL's credential not sent with an http:// request" '          sent["Proxy-Authorization"] = credential' '          nil'
mutate "kept proxy connections filed by origin, not by proxy" 'key = via.key
        target = ' 'target = '
mutate "a CONNECT without the caller's own credential" 'tunnel_credential = via.authorization || header_in(headers, "Proxy-Authorization")' 'tunnel_credential = via.authorization'
mutate "HTTP/2 with prior knowledge spoken to a proxy" '&& client.prior_knowledge && route.nil?' '&& client.prior_knowledge'
mutate "a CONNECT refused taken for a tunnel" 'unless status >= 200 && status < 300' 'if false'
mutate "bytes after a CONNECT's 200 handed to TLS" 'if conn.available > 0
        return HTTPError.new("the proxy at' 'if false
        return HTTPError.new("the proxy at'
mutate "an https:// proxy spoken in the clear" 'only http:// proxies") unless scheme == "http"' 'only http:// proxies") if false'
mutate "https:// taking HTTP_PROXY" 'chosen = if scheme == "https"
               https_proxy' 'chosen = if scheme == "https"
               http_proxy'
mutate "localhost sent through a proxy" 'return false if ascii == "localhost"' ''
mutate "a loopback address sent through a proxy" 'return false if ip && loopback?(ip)' ''
mutate "a NO_PROXY domain matching names that merely end in it" 'suffix = "." + ascii_name(phost)' 'suffix = ascii_name(phost)'
mutate "NO_PROXY's CIDR ranges passed over" 'return false if ip && in_range?(ip, net, dotted ? bits + 96 : bits)' 'nil'
mutate "an IPv6 range holding IPv4 addresses" '    return false unless mapped?(ip) == mapped?(cut)' ''
mutate "a NO_PROXY address's port passed over" 'return false if ip && ip == pip && (pport.bytesize == 0 || pport == port)' 'return false if ip && ip == pip'
mutate "a NO_PROXY domain's port passed over" 'return false if pport.bytesize == 0 || pport == port' 'return false'

# HTTP/2, each mechanism taken out of a copy that compiles: the iyi-to-iyi
# exercise stops at the check that names it, or the raw frames find the
# answer RFC 9113 asks for missing.
#
# Every copy from here on - std/http or std/tls broken under
# http2_exercise, the HTTPS server, the slow clients, the proxy's client -
# is patched and built when its call below is reached, in a job of its own
# beside the copies above (MUT_JOBS at a time, the same places), and its
# call is kept. Once the copies above have answered, the calls are made
# again, `judging` set: those of one kind one after another, as written,
# the kinds side by side, MUT_JOBS at a time; their answers are printed in
# the order the calls are written. A kind's servers write their ports to
# files of its own (h2.port, h2tls.port, guarded.port, mtls.port, the
# proxy's), every server takes a port the system gives it, and the
# lingering close's copies are judged in this shell, as they were.
# Built and judged one after another, these 39 copies took 255 s after
# the copies above had answered; built beside those, 159 s, 142 of them
# in eleven copies each waiting out a timeout of the round it fails;
# judged side by side too, 49 s (Linux, x86-64, 12 threads).
later_n=0
later_pids=""
judging=""
mkdir -p "$WORK/later" "$WORK/judged"
# later <name> <program> <module> <old> <new> <call>...: <name>'s copy of
# std/<module>, <old> replaced by <new>, built from <program> into
# $WORK/<name>.bin in a job of its own, a compiler cache of its own too;
# <call> kept, to be made when judging.
later() {
  proof_defer "${FUNCNAME[0]}" "$@" 2>/dev/null && return 0 # proof_jobs.sh
  local name="$1" program="$2" module="$3" old="$4" new="$5"
  shift 5
  later_n=$((later_n + 1))
  printf '%q ' "$@" >"$WORK/later/$later_n"
  [ -n "$PY" ] || return 0
  (
    rm -rf "$WORK/$name"
    mkdir -p "$WORK/$name/std"
    if { OLD="$old" NEW="$new" "$PY" - "$REPO/src/std/$module" "$WORK/$name/std/$module" >"$WORK/$name.log" 2>&1 <<'PY'
import os, sys
src = open(sys.argv[1], encoding="utf-8").read()
old = os.environ["OLD"]
if src.count(old) != 1:
    raise SystemExit("patch site missing or not unique: " + old)
open(sys.argv[2], "w", encoding="utf-8", newline="\n").write(src.replace(old, os.environ["NEW"], 1))
PY
    }; then
      seed_cache "$WORK/$name/cache" "${program##*/}"
      RIS_CACHE_DIR="$WORK/$name/cache" RIS_PATH="$WORK/$name${PSEP}$REPO/src${PSEP}$REPO/samples/ris" \
        timeout 300 "$RIS" build -o "$WORK/$name.bin" "$program" >"$WORK/$name.log" 2>&1
    else
      false
    fi
    echo $? >"$WORK/$name.built"
    rm -rf "$WORK/$name/cache"
  ) &
  later_pids="$later_pids $!"
  while [ "$(jobs -rp | wc -l)" -ge "$MUT_JOBS" ]; do
    wait -n 2>/dev/null || sleep 0.2
  done
}
h2_patched() { # h2_patched <name>: whether later's copy <name> built
  [ "$(cat "$WORK/$1.built" 2>/dev/null)" = 0 ]
}
judged_kind() { # judged_kind <n>: which kind the n-th kept call is
  local fn
  read -r fn _ <"$WORK/later/$1"
  case "$fn" in
    h2_node_breaks | h2_frames_breaks) echo h2_serve ;;
    *) echo "$fn" ;;
  esac
}
judge_later() { # every call later kept, made and answered as above
  local pid kind n running kinds=""
  for pid in $later_pids; do
    wait "$pid" 2>/dev/null
  done
  judging=1
  # The longest kinds first: 47, 41, 24, 23, 22 and 1 s here.
  for kind in guard_breaks h2_breaks h2_serve https_breaks proxy_breaks mtls_breaks; do
    (
      n=1
      while [ "$n" -le "$later_n" ]; do
        if [ "$(judged_kind "$n")" = "$kind" ]; then
          status=0
          eval "$(cat "$WORK/later/$n")" >"$WORK/judged/$n" 2>&1
          [ "$status" -eq 0 ] || touch "$WORK/judged/failed"
        fi
        n=$((n + 1))
      done
    ) &
    kinds="$kinds $!"
    while :; do
      running=""
      for pid in $kinds; do
        kill -0 "$pid" 2>/dev/null && running="$running $pid"
      done
      [ "$(echo $running | wc -w)" -lt "$MUT_JOBS" ] && break
      sleep 0.2
    done
  done
  n=1
  while [ "$n" -le "$later_n" ]; do
    [ "$(judged_kind "$n")" = close_breaks ] && eval "$(cat "$WORK/later/$n")"
    n=$((n + 1))
  done
  for pid in $kinds; do
    wait "$pid"
  done
  n=1
  while [ "$n" -le "$later_n" ]; do
    [ -f "$WORK/judged/$n" ] && cat "$WORK/judged/$n"
    n=$((n + 1))
  done
  [ -e "$WORK/judged/failed" ] && status=1
  return 0
}
h2_breaks() { # h2_breaks <label> <name> <old> <new> <check>
  [ -n "$judging" ] || { later "$2" "$REPO/test/cli/http2_exercise.ri" http.ri "$3" "$4" h2_breaks "$@"; return; }
  local label="$1" name="$2" old="$3" new="$4" check="$5"
  if [ "$h2_built" -ne 1 ] || [ -z "$PY" ]; then
    echo "  $label: skipped, no HTTP/2 exercise or no python3"
  elif ! h2_patched "$name"; then
    echo "  $label: the broken copy did not build"
    sed -n '1,6p' "$WORK/$name.log" | sed 's/^/    /'
    status=1
  else
    timeout -k 5 120 "$WORK/$name.bin" >"$WORK/$name.out" 2>&1
    if grep -q "ALL CHECKS PASSED" "$WORK/$name.out"; then
      echo "  $label: the HTTP/2 exercise PASSED on a broken module"
      status=1
    elif ! grep -qF -- "ASSERTION FAILED: $check" "$WORK/$name.out"; then
      echo "  $label: it failed, but not at '$check'"
      grep -m2 'panic\|FAILED' "$WORK/$name.out" | sed 's/^/    /'
      status=1
    else
      echo "  $label: caught at \"$check\""
    fi
  fi
}
# h2_node_breaks <label> <name> <old> <new>: Node's client, which holds a
# server to the 1000-byte windows it advertises, fails on the broken one.
h2_node_breaks() {
  [ -n "$judging" ] || { later "$2" "$REPO/test/cli/http2_exercise.ri" http.ri "$3" "$4" h2_node_breaks "$@"; return; }
  local label="$1" name="$2" old="$3" new="$4"
  if [ "$h2_built" -ne 1 ] || [ -z "$PY" ] || [ -z "$NODE" ] || [ ! -s "$WORK/h2-client.js" ]; then
    echo "  $label: skipped, no HTTP/2 server, python3 or node"
  elif ! h2_patched "$name"; then
    echo "  $label: the broken copy did not build"
    sed -n '1,6p' "$WORK/$name.log" | sed 's/^/    /'
    status=1
  else
    local good="$H2BIN"
    H2BIN="$WORK/$name.bin"
    h2_serve
    timeout -k 5 120 "$NODE" "$WORK/h2-client.js" "$H2PORT" >"$WORK/$name.out" 2>&1
    local code=$?
    h2_stop
    H2BIN="$good"
    if [ "$code" -ne 0 ] && grep -q "FAIL\|FLOW_CONTROL" "$WORK/$name.out"; then
      echo "  $label: caught by Node's client: $(grep -m1 'FAIL' "$WORK/$name.out" | sed 's/^ *//')"
    else
      echo "  $label: Node's client did not fail on a broken server (exit $code)"
      status=1
    fi
  fi
}
h2_frames_breaks() { # h2_frames_breaks <label> <name> <old> <new> <case>
  [ -n "$judging" ] || { later "$2" "$REPO/test/cli/http2_exercise.ri" http.ri "$3" "$4" h2_frames_breaks "$@"; return; }
  local label="$1" name="$2" old="$3" new="$4" case_name="$5"
  if [ "$h2_built" -ne 1 ] || [ -z "$PY" ] || [ ! -s "$WORK/h2frames.py" ]; then
    echo "  $label: skipped, no HTTP/2 server, python3 or frames to send it"
  elif ! h2_patched "$name"; then
    echo "  $label: the broken copy did not build"
    sed -n '1,6p' "$WORK/$name.log" | sed 's/^/    /'
    status=1
  else
    local good="$H2BIN"
    H2BIN="$WORK/$name.bin"
    h2_serve
    local code=0
    # The named case alone: asked every case, "a request's fields
    # unchecked" took 48 s and "HEADERS on a closed stream passed over" 37,
    # the other seven 7 to 13 s each (CI, Linux, job 120040655161).
    timeout -k 5 300 "$PY" "$WORK/h2frames.py" "$H2PORT" "$case_name" >"$WORK/$name.out" 2>&1 || code=$?
    h2_stop
    H2BIN="$good"
    if grep -qF -- "FAIL: $case_name:" "$WORK/$name.out"; then
      echo "  $label: caught by the frames for \"$case_name\""
    else
      # A miss and a run that never reached the case read apart: once on
      # Windows (tls/resumption, job 118118781204) this missed where every
      # other run caught it, and nothing was left to say which. 124 is the
      # timeout's; the frames exit 1 for a failure, 0 for none.
      if [ "$code" -eq 0 ]; then
        echo "  $label: the frames for \"$case_name\" did not fail on a broken server"
      else
        echo "  $label: the frames stopped (exit $code) without a verdict on \"$case_name\""
      fi
      tail -4 "$WORK/$name.out" | sed 's/^/    /'
      status=1
    fi
  fi
}
h2_breaks "a stream's window never opened again" h2_stream_window \
  '          write_frame(WINDOW_UPDATE, 0, id, H2Connection.u32(piece.bytesize))' '          nil' \
  'a megabyte up through the windows'
h2_breaks "the connection's window never opened again" h2_conn_window \
  '      return false unless write_frame(WINDOW_UPDATE, 0, 0, H2Connection.u32(size.to_i32))' '      nil' \
  'a megabyte up through the windows'
h2_node_breaks "the peer's stream window passed over" h2_peer_window \
  '      room = s.send_window.to_i32 if s.send_window < room.to_i64' '      nil'
h2_breaks "the preface not recognised" h2_preface \
  '        return false if conn.peek(seen) != wanted.to_unsafe[seen]' '        return false' \
  'GET over HTTP/2'
h2_breaks "Set-Cookie lines joined into one field" h2_cookies \
  '        each_line.each { |line| fields.push(Std::Hpack::TapeHeaderField.new(
          lower, H2Connection.trimmed(line.as_tape))) }' \
  '        fields.push(Std::Hpack::TapeHeaderField.new(
          lower, H2Connection.trimmed(value.as_tape)))' \
  'Set-Cookie on fields of their own'
h2_breaks "an upgrade reset as if cancelled" h2_upgrade \
  '      refuse(id, HTTP_1_1_REQUIRED)' '      refuse(id, CANCEL)' \
  'an upgrade is reset with HTTP_1_1_REQUIRED'
h2_breaks "a stream's reset taking its connection" h2_reset_closes \
  '        if h2.usable?
          # One stream' '        if false
          # One stream' \
  "a stream's reset leaves its connection"
h2_breaks "a gzip answer left coded" h2_gzip \
  '      decoded = undo_coding(reader, headers)
      if decoded.is_a?(HTTPError)
        h2.forget(id)' '      decoded = false
      if decoded.is_a?(HTTPError)
        h2.forget(id)' \
  'a gzip answer decoded as it is read'
h2_frames_breaks "a request's fields unchecked" h2_fields \
  '      return refuse(id, PROTOCOL_ERROR) if H2Connection.request_flaw(decoded)' '      nil' \
  'a field name in upper case'
h2_frames_breaks "a header block held whatever its size" h2_flood \
  '    return fail(ENHANCE_YOUR_CALM, "a header block past #{HEADER_LIST} bytes") if @block.size + piece.bytesize > HEADER_LIST' '    nil' \
  'a CONTINUATION flood'
h2_frames_breaks "the first frame taken whatever it is" h2_first \
  '    if !@settled && (type != SETTINGS || flags & ACK != 0)' '    if false' \
  'the first frame not SETTINGS'
h2_frames_breaks "a frame of any size read" h2_frame_size \
  '    return fail(FRAME_SIZE_ERROR, "a frame of #{length} bytes, past the #{FRAME} this end takes") if length > FRAME' '    nil' \
  'a frame past 16384 bytes'
h2_frames_breaks "a GOAWAY for a connection error closed on at once" linger_h2 \
  '    h2.goaway
    true
  end' '    h2.goaway
    false
  end' \
  'a frame past 16384 bytes, its rest sent after the GOAWAY'
h2_frames_breaks "a malformed head's 400 closed on at once" linger_head \
  '          refuse(conn.transport, parsed)
          return true' '          refuse(conn.transport, parsed)
          return false' \
  'a malformed head, a body sent after the answer'
h2_frames_breaks "a 431 closed on at once" linger_431 \
  '        refuse(conn.transport, got)
        return true' '        refuse(conn.transport, got)
        return false' \
  'a head past 1 MiB, more sent after the answer'
h2_frames_breaks "a broken body's 400 closed on at once" linger_body \
  '            refuse(conn.transport, body)
            return true' '            refuse(conn.transport, body)
            return false' \
  'a broken chunk, more sent after the answer'
# The lingering close broken, in std/http or under it in std/tls: the case
# that names the break, three runs, must fail - and the client's own close
# where that is named. The copies are built as the others here are (later,
# above) and run MUT_JOBS at a time, each against servers of its own; the
# answers are printed in order once all have ended.
# The close server (close_round) lives in test/full/http_close.sh now:
# these copies have nothing to run against here, so each says "skipped".
close_ready=0
close_n=0
close_pids=""
mkdir -p "$WORK/closeres"
close_judged() { # close_judged <n> <label> <name> <plain|tls|-> <case> <client|client-tls|->
  local n="$1" label="$2" name="$3" over="$4" case_name="$5" client="$6" got said=""
  if [ "$over" != - ]; then
    close_round "$name" "$WORK/$name.bin" 3 "$over" "$case_name" >"$WORK/$name.out" 2>&1
    if grep -qF -- "FAIL: $case_name:" "$WORK/$name.out"; then
      said="  $label: caught: $(grep -m1 -F -- "FAIL: $case_name:" "$WORK/$name.out" | sed 's/^ *FAIL: //' | cut -c1-150)"
    else
      printf '%s\n' "  $label: the close cases did not fail at \"$case_name\"" "$(tail -4 "$WORK/$name.out" | sed 's/^/    /')" >"$WORK/closeres/$n"
      touch "$WORK/closeres/failed"
      return
    fi
  fi
  if [ "$client" != - ]; then
    got="$(client_close_round "$WORK/$name.bin" "${client#client}" "$name-c")"
    if client_close_holds "$got"; then
      printf '%s\n' "  $label: the client's close held on a broken copy: $(printf '%s' "$got" | tr '\n' ' ')" >"$WORK/closeres/$n"
      touch "$WORK/closeres/failed"
      return
    fi
    said="${said:+$said
}  $label: caught at the client's close: $(printf '%s' "$got" | tr '\n' ' ' | cut -c1-140)"
  fi
  printf '%s\n' "$said" >"$WORK/closeres/$n"
}
close_breaks() { # close_breaks <label> <name> <module> <old> <new> <plain|tls|-> <case> [client|client-tls]
  [ -n "$judging" ] || { later "$2" "$REPO/test/cli/http2_exercise.ri" "$3" "$4" "$5" close_breaks "$@"; return; }
  local label="$1" name="$2" module="$3" old="$4" new="$5" over="$6" case_name="$7" client="${8:--}" pid running
  close_n=$((close_n + 1))
  if [ "$close_ready" -ne 1 ] || { case "$over$client" in *tls*) true ;; *) false ;; esac && [ ! -s "$WORK/tls/p256.pem" ]; }; then
    echo "  $label: skipped with the close cases" >"$WORK/closeres/$close_n"
    return
  elif ! h2_patched "$name"; then
    printf '%s\n' "  $label: the broken copy did not build" "$(sed -n '1,6p' "$WORK/$name.log" | sed 's/^/    /')" >"$WORK/closeres/$close_n"
    touch "$WORK/closeres/failed"
    return
  fi
  close_judged "$close_n" "$label" "$name" "$over" "$case_name" "$client" &
  close_pids="$close_pids $!"
  while :; do
    running=""
    for pid in $close_pids; do
      kill -0 "$pid" 2>/dev/null && running="$running $pid"
    done
    close_pids="$running"
    [ "$(echo $close_pids | wc -w)" -lt "$MUT_JOBS" ] && break
    sleep 0.2
  done
}
close_breaks_report() {
  local pid n=1
  for pid in $close_pids; do
    wait "$pid"
  done
  while [ "$n" -le "$close_n" ]; do
    cat "$WORK/closeres/$n"
    n=$((n + 1))
  done
  [ -e "$WORK/closeres/failed" ] && status=1
  return 0
}
close_breaks "the linger removed: a close at once" close_nolinger http.ri \
  '    else
      linger
    end' '    else
      @socket.close
    end' plain 'http.client, Connection: close' client
close_breaks "close_write skipped: the sending half never shut" close_nohalf http.ri \
  '    socket.close_write
' '' plain 'Python reading as it sends, Connection: close'
close_breaks "TLS: the drain removed" close_nodrain tls.ri \
  '    drain unless @eof
' '' tls 'http.client, Connection: close'
close_breaks "TLS: close_write skipped by close, so no close_notify" close_notify tls.ri \
  '    close_write
    drain unless @eof' '    drain unless @eof' tls 'Python reading as it sends, Connection: close'
close_breaks "TLS: the client closing at once" close_client_tls http.ri \
  '    elsif stream = @stream
      stream.close
    else' '    elsif stream = @stream
      close_now
    else' - - client-tls
h2_frames_breaks "HEADERS on a closed stream passed over" h2_stale \
  '          mode = @reset_lately.includes?(id) ? IGNORED_BLOCK : STALE_BLOCK' '          mode = IGNORED_BLOCK' \
  'HEADERS on a closed stream'
# The HTTPS server broken, the checks above run against it with the good
# client: each must fail somewhere.
https_breaks() { # https_breaks <label> <name> <old> <new>
  [ -n "$judging" ] || { later "$2" "$REPO/test/cli/http2_exercise.ri" http.ri "$3" "$4" https_breaks "$@"; return; }
  local label="$1" name="$2" old="$3" new="$4"
  if [ "$https_ready" -ne 1 ] || [ -z "$PY" ]; then
    echo "  $label: skipped, no HTTPS server to break"
  elif ! h2_patched "$name"; then
    echo "  $label: the broken copy did not build"
    sed -n '1,6p' "$WORK/$name.log" | sed 's/^/    /'
    status=1
  elif HTTPS_FIRST_FAIL=1 HTTPS_GET_SECONDS=20 https_checks "$WORK/$name.bin" "$WORK/tls/ed.pem" "$WORK/tls/ed.key" ed >"$WORK/$name.out" 2>&1; then
    echo "  $label: the HTTPS checks passed on a broken server"
    status=1
  else
    echo "  $label: caught: $(grep -m1 'FAIL' "$WORK/$name.out" | sed 's/^ *FAIL: //' | cut -c1-120)"
  fi
}
https_breaks "an answer written past TLS" https_clear \
  '    socket = conn.transport
    head = HTTP.same_name?(req.method, "HEAD")' '    socket = conn.socket
    head = HTTP.same_name?(req.method, "HEAD")'
https_breaks "the TLS handshake skipped" https_plain \
  '    unless config = tls' '    unless config = nil.as(TlsServerConfig?)'
https_breaks "no close_notify at the end" https_notify \
  '      stream.close_write
      stream.abort' '      stream.abort'
# The cap and the request deadline broken, the slow clients run against
# the copy: each must fail at the case that names it.
guard_breaks() { # guard_breaks <label> <name> <old> <new> <case> <phrase>
  [ -n "$judging" ] || { later "$2" "$REPO/test/cli/http2_exercise.ri" http.ri "$3" "$4" guard_breaks "$@"; return; }
  local label="$1" name="$2" old="$3" new="$4" case_name="$5" phrase="$6"
  if [ "${guard_ready:-0}" -ne 1 ]; then
    echo "  $label: skipped with the slow clients' section"
  elif ! h2_patched "$name"; then
    echo "  $label: the broken copy did not build"
    sed -n '1,6p' "$WORK/$name.log" | sed 's/^/    /'
    status=1
  elif guarded "$WORK/$name.bin" "$WORK/$name.out" "$case_name"; then
    echo "  $label: the slow clients were cut off by a broken server"
    status=1
  elif grep -qF "FAIL $phrase:" "$WORK/$name.out"; then
    echo "  $label: caught: $(grep -m1 'FAIL' "$WORK/$name.out" | sed 's/^FAIL //' | cut -c1-120)"
  else
    echo "  $label: failed, but not at \"$phrase\": $(sed -n '1p' "$WORK/$name.out")"
    status=1
  fi
}
guard_breaks "a request's body bounded per read alone" guard_body \
  '          conn.deadline_at(whole, true) if whole > 0_i64
          reader = body_reader(conn, head)' '          reader = body_reader(conn, head)' \
  body "a body a byte at a time"
guard_breaks "an HTTP/2 body bounded per read alone" guard_h2 \
  '      conn.deadline_at(whole, true) if whole > 0_i64
      unless stream_bodies' '      unless stream_bodies' \
  h2 "an HTTP/2 body a frame of a byte at a time"
guard_breaks "connections served past the cap" guard_cap \
  '      count.times do
        supervise(workers' '      (count * 4).times do
        supervise(workers' \
  cap "cap"
guard_breaks "a head held to the whole request's deadline alone" guard_head \
  '    head = timeout_ms > 0 ? started + timeout_ms.to_i64 * 1000000_i64 : 0_i64' '    head = 0_i64' \
  head "a head a byte at a time"
# The client's certificate, lost on the way to the handler or the server:
# the mTLS checks must fail.
mtls_breaks() { # mtls_breaks <label> <name> <old> <new>
  [ -n "$judging" ] || { later "$2" "$REPO/test/cli/http2_exercise.ri" http.ri "$3" "$4" mtls_breaks "$@"; return; }
  local label="$1" name="$2" old="$3" new="$4"
  if [ "$https_ready" -ne 1 ] || [ -z "$PY" ]; then
    echo "  $label: skipped, no HTTPS server to break"
  elif ! h2_patched "$name"; then
    echo "  $label: the broken copy did not build"
    sed -n '1,6p' "$WORK/$name.log" | sed 's/^/    /'
    status=1
  elif mtls_checks "$WORK/$name.bin" >"$WORK/$name.out" 2>&1; then
    echo "  $label: the client-certificate checks passed on a broken copy"
    status=1
  else
    echo "  $label: caught: $(grep -m1 'FAIL' "$WORK/$name.out" | sed 's/^ *FAIL: //' | cut -c1-120)"
  fi
}
mtls_breaks "an HTTP/1.1 request without the client's certificate" mtls_h1 \
  '        req.peer_certificates = peer
' ''
mtls_breaks "an HTTP/2 request without the client's certificate" mtls_h2 \
  '      req.peer_certificates = peer
      response = handler.call(req)' '      response = handler.call(req)'
mtls_breaks "an upgrade's handshake presenting no certificate" mtls_upgrade \
  '              offered.identity = under.identity
' ''
# The client through a proxy, broken in a copy: the round against the
# Python proxy and the iyi server above must fail.
proxy_breaks() { # proxy_breaks <label> <name> <old> <new>
  [ -n "$judging" ] || { later "$2" "$WORK/proxy_client.ri" http.ri "$3" "$4" proxy_breaks "$@"; return; }
  local label="$1" name="$2" old="$3" new="$4"
  if [ "$proxy_ready" -ne 1 ]; then
    echo "  $label: skipped, no proxy round to break"
    return
  fi
  if ! h2_patched "$name"; then
    echo "  $label: the broken copy did not build"
    sed -n '1,6p' "$WORK/$name.log" | sed 's/^/    /'
    status=1
  # Twenty seconds for a broken copy, which fails where it fails: without
  # a tunnel the client waited out all 120 (123 s of the gate).
  elif PROXY_ROUND_SECONDS=20 proxy_round "$WORK/$name.bin" http/1.1 HTTP/1.1 >"$WORK/$name.out" 2>&1; then
    echo "  $label: the proxy round passed on a broken client"
    status=1
  else
    echo "  $label: caught: $(sed -n '1p' "$WORK/$name.out" | sed 's/^ *//' | cut -c1-120)"
  fi
}
proxy_breaks "the caller's Proxy-Authorization written inside the tunnel" proxy_inside \
  'tunnel_credential = via.authorization || header_in(headers, "Proxy-Authorization")
        sent = without(sent, ["Proxy-Authorization"])' \
  'tunnel_credential = via.authorization || header_in(headers, "Proxy-Authorization")'
proxy_breaks "a CONNECT without its credential" proxy_connect_bare \
  '      ask << "Proxy-Authorization: " << credential << "\r\n"' '      nil'
proxy_breaks "https:// through a proxy without a tunnel" proxy_no_tunnel \
  'if tunneled && (via = route)' 'if false && (via = route)'
proxy_breaks "a tunnel kept under the proxy alone" proxy_tunnel_key \
  'key = via.key + " " + key' 'key = via.key'
proxy_breaks "an upgrade sent past its proxy" proxy_upgrade_direct \
  'exchange = exchange("GET", url, sent, "", nil, false, "Upgrade", nil, timeout_ms, route)' \
  'exchange = exchange("GET", url, sent, "", nil, false, "Upgrade", nil, timeout_ms, nil)'
proxy_breaks "a ws:// handshake sent to the proxy in absolute form" proxy_upgrade_absolute \
  'tunneled = !route.nil? && (secure || !upgrade.nil?)' 'tunneled = !route.nil? && secure'

# The copies above, then those whose calls later kept, judged now, then
# the lingering close's, which judging started beside what came after it.
mutations_report
judge_later
close_breaks_report
echo
if [ "$status" -eq 0 ]; then
  echo "the std/http exercise holds"
else
  echo "the std/http exercise did not hold"
fi
exit $status
