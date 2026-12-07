#!/usr/bin/env bash
# spec: 5.1@b5c69786
# Sockets, driven. Runs the socket exercise plain and optimised,
# checks each phase reached its expected output, tests connection refusal,
# and proves each check can fail via patched copies of the prelude.
#
#   bash test/cli/socket_exercise.sh
#
# Needs `make` first. Exits non-zero if any check fails.

set -u

REPO="$(cd "$(dirname "$0")/../.." && pwd)"

# The search path is a list, and the byte between its entries is the
# platform's: `;` where a drive letter already owns the colon.
case "$(uname -s)" in
  MINGW* | MSYS* | CYGWIN* | Windows_NT) PSEP=';' ;;
  *) PSEP=':' ;;
esac

RIS="${RIS:-$REPO/bin/ris}"
# On darwin under /tmp: its TMPDIR, /var/folders/..., and a runner's
# job directories made the sandbox's unix socket paths 121 bytes, past
# darwin's 103.
case "$(uname -s)" in
  Darwin) WORK="$(mktemp -d /tmp/ris-socket.XXXXXX)" ;;
  *) WORK="$(mktemp -d "${TMPDIR:-/tmp}/ris-socket.XXXXXX")" ;;
esac
# A native compiler cannot resolve this shell's own path mapping: a search
# path built from `pwd` is `/c/...` and finds no prelude at all, and a
# scratch directory named `/tmp/tmp.X` is silently ignored on that path, so
# the patched copy is never read and the proof that a check can fail quietly
# stops proving it.
case "$(uname -s)" in
  MINGW* | MSYS* | CYGWIN* | Windows_NT)
    REPO="$(cygpath -m "$REPO")"
    WORK="$(cygpath -m "$WORK")"
    ;;
esac

trap 'rm -rf "$WORK"' EXIT

# The unix sockets the exercise makes live in the sandbox, so a proof whose
# broken close leaves its file leaves it where the trap above removes it.
export TMPDIR="$WORK"
case "$(uname -s)" in
  MINGW* | MSYS* | CYGWIN* | Windows_NT) export TEMP="$(cygpath -w "$WORK")" ;;
esac

status=0
. "$REPO/test/cli/lib/par.sh"
# Keep compiler directory locks private to each parallel step.
cache_step() {
  local base="${RIS_CACHE_DIR:-${XDG_CACHE_HOME:-$HOME/.cache}/ris}"
  export RIS_CACHE_DIR="$WORK/compiler-cache"
  mkdir -p "$RIS_CACHE_DIR"
  local program="${0##*/}" entry
  program="${program%.sh}.ri"
  for entry in "$base"/*; do
    [ -e "$entry" ] || continue
    if [ -f "$entry" ] || [[ "$entry" == *"$program" ]]; then
      cp -R "$entry" "$RIS_CACHE_DIR/" || { status=1; return; }
    fi
  done
  "$@"
}

run_case() {
  local label="$1" name="$2"
  shift 2
  if ! "$RIS" build "$@" -o "$WORK/$name" "$REPO/test/cli/socket_exercise.ri" \
       >"$WORK/$name.build.log" 2>&1; then
    echo "$label: build failed"
    sed -n '1,12p' "$WORK/$name.build.log"
    status=1
    return 1
  fi
  RIS_TAPE_POISON=1 "$WORK/$name" >"$WORK/$name.out" 2>&1
  local exit_code=$?
  sed 's/^/  /' "$WORK/$name.out"
  if [ "$exit_code" -ne 0 ]; then
    echo "$label: exited $exit_code"
    status=1
    return 1
  fi
  # A fiber that panics after its group has joined prints and is not
  # propagated: the exit status alone does not see it.
  if grep -q "ris: panic" "$WORK/$name.out"; then
    echo "$label: a panic the program outlived"
    status=1
    return 1
  fi
  return 0
}

echo "== the socket exercise, plain build"
run_case "plain" socket-exercise
if ! grep -q "all checks passed" "$WORK/socket-exercise.out" 2>/dev/null; then
  echo "  MISSING: the run did not reach the end"
  status=1
fi

echo
echo "== every socket check reported"
phrases="connect_accept message_exchange short_read small_read nodelay connect_bound closed_peer close_write ipv6 localhost localhost_v6 localhost_race unix timeout closed_under_read stream"
case "$(uname -s)" in
  MINGW* | MSYS* | CYGWIN* | Windows_NT) phrases="$phrases backlog" ;;
  Linux) phrases="$phrases reset_after_chunk" ;;
esac
for phrase in $phrases; do
  grep -q "$phrase: ok" "$WORK/socket-exercise.out" 2>/dev/null || {
    echo "  MISSING: nothing reported for $phrase"
    status=1
  }
done
[ "$status" -eq 0 ] && echo "  connect_accept, message_exchange, short_read, nodelay, connect_bound, closed_peer, close_write, ipv6, localhost, localhost_v6, localhost_race, unix, timeout and stream all reported ok"

echo
echo "== the same program with optimisation on (--release)"
run_case "release" socket-exercise-release --release
if ! grep -q "all checks passed" "$WORK/socket-exercise-release.out" 2>/dev/null; then
  echo "  MISSING: the optimised build did not reach the end"
  status=1
fi

echo
echo "== refused connection exits non-zero with diagnostic"
"$WORK/socket-exercise" refused >"$WORK/refused.out" 2>&1
exit_code=$?
if [ "$exit_code" -eq 0 ]; then
  echo "  refused connection unexpectedly succeeded"
  status=1
elif ! grep -q "cannot connect to 127.0.0.1:" "$WORK/refused.out"; then
  echo "  refused connection failed with unexpected message:"
  sed 's/^/    /' "$WORK/refused.out"
  status=1
else
  printf '  refused connection: exits %s at "%s"\n' "$exit_code" \
    "$(grep -m1 "cannot connect to 127.0.0.1:" "$WORK/refused.out" | sed 's/^ris: panic: //')"
fi

echo "== a negative count is refused by name"
# `recv(-1)` died of "arithmetic overflow" on a `to_u64`, a sentence about
# neither the count nor the call.
printf 'module main\n\nimport std/socket::{IyiSocket}\n\nl = IyiSocket.listen(0)\nc = IyiSocket.connect("127.0.0.1", l.local_port).or_panic\nputs l.accept.or_panic.recv(-1).inspect\n' > "$WORK/negative.ri"
if "$RIS" run "$WORK/negative.ri" > "$WORK/negative.out" 2>&1; then
  echo "  a negative count was taken"; status=1
elif ! grep -q "negative count: -1" "$WORK/negative.out"; then
  echo "  a negative count was refused, but not by name:"; sed 's/^/    /' "$WORK/negative.out"; status=1
else
  echo "  recv(-1): exits 1 at \"$(grep -m1 'negative count' "$WORK/negative.out" | sed 's/^ris: panic: //')\""
fi

echo "== two tasks borrowing one socket are refused"
# On every platform: the readiness one of them is woken for is not the
# other's. Windows posted both reads and let them take the bytes in turns,
# so a program written there panicked everywhere else.
cat > "$WORK/readers.ri" <<'RIS'
module main

import std/socket::{IyiSocket}

l = IyiSocket.listen("127.0.0.1", 0)
c = IyiSocket.connect("127.0.0.1", l.local_port).or_panic
a = l.accept.or_panic
group do |g|
  g.spawn { a.read(16); 0 }
  g.spawn { a.read(16); 0 }
  0
end
puts "two readers were let in"
RIS
if timeout -k 5 60 "$RIS" build --no-codegen "$WORK/readers.ri" > "$WORK/readers.out" 2>&1; then
  echo "  two readers were let in"; status=1
elif ! grep -q "the task owns it now" "$WORK/readers.out"; then
  echo "  two readers were refused, but not by name:"; sed 's/^/    /' "$WORK/readers.out"; status=1
else
  echo "  two readers: refused at compile time (the task owns it now)"
fi

echo
echo "== the checks fail when the socket mechanism is broken"
prove_fails() {
  proof_defer "${FUNCNAME[0]}" "$@" 2>/dev/null && return 0 # proof_jobs.sh
  # $5, when given, is a build flag: a proof about what an optimised build
  # inlines has to be built with `--release`.
  local label="$1" dir="$2" phrase="$3" script="$4" flag="${5:-}"
  # The library the program imports, not the prelude: `std/socket` is a
  # module now, so the patched copy is `std/` beside an untouched `ris/`
  # and `RIS_PATH` finds this one first.
  mkdir -p "$WORK/$dir/std"
  cp -R "$REPO/src/std/." "$WORK/$dir/std/"
  awk "$script" "$REPO/src/std/socket.ri" > "$WORK/$dir/std/socket.ri"
  if cmp -s "$REPO/src/std/socket.ri" "$WORK/$dir/std/socket.ri"; then
    echo "  $label: the patch changed nothing"
    status=1
    return
  fi
  if ! RIS_PATH="$WORK/$dir${PSEP}$REPO/src" "$RIS" build $flag \
       -o "$WORK/$dir/program" "$REPO/test/cli/socket_exercise.ri" \
       >"$WORK/$dir/build.log" 2>&1; then
    if [ "$dir" = heapread ] &&
       grep -q 'a tape pointer in a @\[TapeUnsafe\] def' \
         "$WORK/$dir/build.log"; then
      echo "  $label: raw result view refused at compile time"
      return
    fi
    echo "  $label: the patched library did not build"
    sed -n '1,12p' "$WORK/$dir/build.log"
    status=1
    return
  fi
  # A broken copy may wait forever: held to 40 s, it fails by its name.
  RIS_TAPE_POISON=1 timeout -k 5 40 "$WORK/$dir/program" >"$WORK/$dir/out" 2>&1
  local exit_code=$?
  if [ "$exit_code" -eq 124 ] || [ "$exit_code" -eq 137 ]; then
    echo "  $label: the patched exercise hung past 40 s"
    sed -n '$p' "$WORK/$dir/out"
    status=1
    return
  fi
  if [ "$exit_code" -eq 0 ]; then
    echo "  $label: the exercise still passed, so it does not test this"
    status=1
    return
  fi
  if ! grep -q "$phrase" "$WORK/$dir/out"; then
    echo "  $label: failed, but not at the expected check"
    sed -n '$p' "$WORK/$dir/out"
    status=1
    return
  fi
  printf '  %s: exits %s at "%s"\n' "$label" "$exit_code" \
    "$(grep -m1 "$phrase" "$WORK/$dir/out" | sed 's/^ris: panic: //')"
}

# 1. Broken payload reception
par cache_step prove_fails "message payload mismatch" badpayload "message_exchange:" \
  '{ sub(/^      received > 0_i64 \? received\.to_i32 : 0$/, "      room[0] = 63_u8 if received > 0_i64; received > 0_i64 ? received.to_i32 : 0"); print }'

# 2. Broken short read (clamping buffer size below 16 bytes alters chunk size)
par cache_step prove_fails "short read size mismatch" badshort "short_read:" \
  '{ sub(/^        max_bytes\.to_u64\)$/, "        (max_bytes < 16 ? 1 : max_bytes).to_u64)"); print }'
# 3. Broken closed peer detection (does not answer empty string on EOF)
par cache_step prove_fails "closed peer EOF missed" badoff "closed_peer:" \
  '{ sub(/^      return got unless got\.nil\?$/, "      return (got.is_a?(String) \\&\\& got.empty? ? \"eof_missed\" : got) unless got.nil?"); print }'
# A returned String must own its bytes on the caller's tape. Rebuilding a
# raw view is refused; finish is the safe result form.
par cache_step prove_fails "a read returning a view of reclaimed storage" heapread "small_read:" \
  '/private def read_ready/ { inside = 1 }
   inside && /^    writer\.finish$/ {
     print "    max_bytes == 65536 ? String.new(writer.finish.to_unsafe, received.to_i32) : writer.finish"
     next
   }
   inside && /^  end$/ { inside = 0 }
   { print }'

# The peer's name asked of this end: `getsockname` for `getpeername`.
par cache_step prove_fails "the peer's address read from this end" peername "remote_port:" \
  '{ sub(/return nil if IyiSocket.__sys_getpeername\(@state\.value\.fd, addr, pointerof\(len\)\) < 0$/, "return nil if IyiSocket.__sys_getsockname(@state.value.fd, addr, pointerof(len)) < 0"); print }'

# Nagle left on: at the connected end, at the accepted end, and a
# `nodelay = false` that sets nothing.
par cache_step prove_fails "a connected socket left with Nagle on" nagleconnect "nodelay: the connected end" \
  '{ sub(/^    __send_at_once\(fd, family\)$/, ""); print }'
par cache_step prove_fails "an accepted socket left with Nagle on" nagleaccept "nodelay: the accepted end" \
  '{ sub(/^        IyiSocket.__send_at_once\(client_fd, @state\.value\.family\)$/, ""); print }'
par cache_step prove_fails "nodelay = false that sets nothing" naglesetter "nodelay: TCP_NODELAY still set" \
  '{ sub(/^    IyiSocket.__sys_set_nodelay\(@state\.value\.fd, on\) unless @state\.value\.family == AF_UNIX$/, ""); print }'

# 5. A write to a gone peer panicking, as it did
par cache_step prove_fails "a gone peer is a panic" panicwrite "cannot write to socket" \
  '{ sub(/return SocketError.new\("write to socket", n < 0_i64 \? IyiSocket.__sys_code\(n\) : 0\) if n <= 0_i64/, "raise \"cannot write to socket\" if n <= 0_i64"); print }'

# 5b. `localhost` raced ::1 first, as a name with a route to ::1 is: the
#     refusal names the two the other way round.
par cache_step prove_fails "localhost raced ::1 first" localhostorder "localhost_race:" \
  '{ sub(/race\(address, port, loopback, timeout_ms\)/, "race(address, port, loopback.reversed, timeout_ms)"); print }'
# 5c. The attempt delay an hour: ::1 starts only once 127.0.0.1 has been
#     refused, which Windows takes 2 s to do. Elsewhere the refusal is at
#     once and the delay is never waited; std_dns_exercise.sh proves it
#     with a listener that drops SYNs.
case "$(uname -s)" in
  MINGW* | MSYS* | CYGWIN* | Windows_NT)
    par cache_step prove_fails "localhost's ::1 waiting for 127.0.0.1's refusal" localhostserial "localhost_v6:" \
      '{ sub(/ATTEMPT_DELAY_MS = 250/, "ATTEMPT_DELAY_MS = 3600000"); print }' ;;
  *)
    echo "  localhost's ::1 waiting for 127.0.0.1's refusal: Windows' 2 s refusal shows it, proved there" ;;
esac

# 5d. A connect whose handshake wait has no deadline, as Windows' had:
#     `ConnectEx` parked until the kernel gave up, 2 s for a loopback port
#     nobody holds against a 500 ms bound and 21 s for 10.255.255.1
#     against 2000 ms. The POSIX arms' call answers "in progress" at once
#     and never reads the bound it is handed, so on Linux and darwin this
#     copy is the same program and nothing can catch it there.
case "$(uname -s)" in
  MINGW* | MSYS* | CYGWIN* | Windows_NT)
    par cache_step prove_fails "a ConnectEx parked without the connect's bound" connectunbound "connect_bound:" \
      '{ sub(/res = __sys_connect\(fd, addr, family, ms\)/, "res = __sys_connect(fd, addr, family, -1)"); print }' ;;
  *)
    echo "  a ConnectEx parked without the connect's bound: the POSIX arms' connect never waits, proved on Windows" ;;
esac

# 6. The write without MSG_NOSIGNAL: on Linux the kernel's SIGPIPE ends the
#    process at the first write to the gone peer, with nothing printed.
prove_sigpipe() {
  proof_defer "${FUNCNAME[0]}" "$@" 2>/dev/null && return 0 # proof_jobs.sh
  mkdir -p "$WORK/sigpipe/std"
  cp -R "$REPO/src/std/." "$WORK/sigpipe/std/"
  awk '{ sub(/len.to_i64, 0x4000_i64, 0_i64, 0_i64\)/, "len.to_i64, 0_i64, 0_i64, 0_i64)"); print }' \
    "$REPO/src/std/socket.ri" > "$WORK/sigpipe/std/socket.ri"
  if cmp -s "$REPO/src/std/socket.ri" "$WORK/sigpipe/std/socket.ri"; then
    echo "  SIGPIPE on a gone peer: the patch changed nothing"
    status=1
  elif ! RIS_PATH="$WORK/sigpipe${PSEP}$REPO/src" "$RIS" build -o "$WORK/sigpipe/program" \
       "$REPO/test/cli/socket_exercise.ri" >"$WORK/sigpipe/build.log" 2>&1; then
    echo "  SIGPIPE on a gone peer: the patched library did not build"
    status=1
  else
    # The runner may inherit SIGPIPE ignored. Python resets it for exec.
    python3 - "$WORK/sigpipe/program" >"$WORK/sigpipe/out" 2>&1 <<'PYTHON'
import subprocess
import sys
code = subprocess.run([sys.argv[1]], restore_signals=True).returncode
sys.exit(128 - code if code < 0 else code)
PYTHON
    code=$?
    if [ "$code" -eq 141 ] && ! grep -q "disconnect: ok" "$WORK/sigpipe/out"; then
      echo "  SIGPIPE on a gone peer: killed by the signal at the disconnect (exit 141)"
    else
      echo "  SIGPIPE on a gone peer: exited $code, so the check does not see it"
      status=1
    fi
  fi
}
case "$(uname -s)" in
  Linux)
    prove_sigpipe "SIGPIPE on a gone peer" ;;
  *)
    echo "  SIGPIPE on a gone peer: Linux's MSG_NOSIGNAL, proved there" ;;
esac

# A socket has one task owner under SPEC 5.1. The compile refusal
# above replaces the old two-waiter mutation proof: that program cannot
# be expressed with a safe socket API until it supports split endpoints.
par_wait
echo "  one waiter per fd: shared socket refused at compile time"

# 11. An io wait that ends before its deadline and stays in the sleep heap:
#     the deadline comes later and ends whatever the fiber waits on then.
#     A read with no deadline of its own is where that shows, on every
#     poller: epoll and kqueue wake it, Windows cancels its operation, and
#     it answers "timed out". The sleep after the early read stopped
#     showing it - a sleep writes its own deadline over the old one, and a
#     fiber already woken is not queued twice - and on Linux this proof
#     reported the exercise passing with the deadline left behind.
prove_deadline() {
  proof_defer "${FUNCNAME[0]}" "$@" 2>/dev/null && return 0 # proof_jobs.sh
  mkdir -p "$WORK/stale/ris"
  cp -R "$REPO/src/ris/." "$WORK/stale/ris/"
  awk '{ sub(/return unless fiber\.io_timed$/, "return"); print }' \
    "$REPO/src/ris/concurrency.ri" > "$WORK/stale/ris/concurrency.ri"
  if cmp -s "$REPO/src/ris/concurrency.ri" "$WORK/stale/ris/concurrency.ri"; then
    echo "  a deadline left behind: the patch changed nothing"
    status=1
  elif ! RIS_PATH="$WORK/stale${PSEP}$REPO/src" "$RIS" build -o "$WORK/stale/program" \
       "$REPO/test/cli/socket_exercise.ri" >"$WORK/stale/build.log" 2>&1; then
    echo "  a deadline left behind: the patched prelude did not build"
    status=1
  else
    timeout 60 "$WORK/stale/program" >"$WORK/stale/out" 2>&1
    code=$?
    if [ "$code" -eq 0 ] && ! grep -q "ris: panic" "$WORK/stale/out"; then
      echo "  a deadline left behind: the exercise still passed, so it does not test this"
      status=1
    elif ! grep -q -E "timeout: (a read with no deadline|the read's old deadline)" "$WORK/stale/out"; then
      echo "  a deadline left behind: failed (exit $code), but not at a deadline's check"
      tail -2 "$WORK/stale/out" | sed 's/^/    /'
      status=1
    else
      echo "  a deadline left behind: caught (exit $code: $(grep -m1 -E "timeout: (a read with no deadline|the read's old deadline)" "$WORK/stale/out" | sed 's/^ris: panic: //'))"
    fi
  fi
}
prove_deadline "a deadline left behind"

# 8. An IPv6 address written without its `::`, or a family forgotten.
par cache_step prove_fails "ipv6 written uncompressed" badsix "ipv6:" \
  '{ sub(/best_size = 1$/, "best_size = 8"); print }'
par cache_step prove_fails "an IPv6 socket made as IPv4" badfamily "cannot bind socket to \[::1\]:0" \
  '{ sub(/^      return AF_INET6$/, "      return AF_INET"); print }'

# A listener on `::` left dual-stack: IPv4 connects queue at it.
par cache_step prove_fails "a listener on :: taking IPv4 too" dualstack "ipv6: an IPv4 connect reached" \
  '/def self.__sys_set_v6only/ { inside = 1 }
   inside && /val = 1_i32/ { sub(/1_i32/, "0_i32"); inside = 0 }
   { print }'

# 9. A unix listener whose close leaves its file: the path cannot be bound
#    again.
par cache_step prove_fails "a unix listener's file left behind" unixleft "cannot bind socket to .*the address is in use" \
  '/^  def close -> Nil$/ { inside = 1 }
   inside && /^      if path\.is_a\?\(String\)$/ {
     sub(/if path/, "if false \\&\\& path"); inside = 0
   }
   { print }'
# A unix socket that says it is not one, which std/tls would then ask the
# port of.
par cache_step prove_fails "a unix socket taken for TCP" unixtcp "unix?: the unix ends say false" \
  '{ sub(/^    @state\.value\.family == AF_UNIX$/, "    false"); print }'

# 10. A read whose deadline passes and which waits on regardless.
par cache_step prove_fails "a read timeout not kept" untimed "timeout: the read answered" \
  '{ sub(/return SocketError.timed_out\("read from socket"\) unless waited/, ""); print }'

# 4. Broken local port (answers 0 instead of assigned ephemeral port)
par cache_step prove_fails "local port returns 0" badport "local_port failed:" \
  '{ sub(/\(high << 8\) \| low/, "0"); print }'

# A read the socket refuses taken for a clean end: `read_failed?` says no.
par cache_step prove_fails "a refused socket read taken for the end" quiet_end "stream: a timed-out read" \
  '{ sub(/return -1_i64 if got.is_a\?\(SocketError\)/, "return 0_i64 if got.is_a?(SocketError)"); print }'

# 12. A read whose second receive met the peer's reset and dropped it: the
#     next read answered an end of file, and the aborted transfer read as
#     a complete one. The exercise measures it on Linux.
case "$(uname -s)" in
  Linux)
    par cache_step prove_fails "a reset dropped after a full chunk" reset_dropped "reset_after_chunk:" \
      '{ sub(/^      return nil if IyiSocket\.__sys_would_block\?\(received\)$/, "      return nil if IyiSocket.__sys_would_block?(received); return writer.finish"); print }'
    # 13. A half-close that ends nothing: the peer waits for an end that
    #     never comes. And one that ends both halves: the answer sent
    #     after it is lost. Each patches the Linux arm, so it is measured
    #     there.
    par cache_step prove_fails "a half-close that ends nothing" shutdown_none "close_write: the peer's read waited" \
      '{ sub(/__sys3\(SYS_SHUTDOWN, fd.to_i64, 1_i64, 0_i64\)/, "0_i64"); print }'
    par cache_step prove_fails "a half-close that ends both halves" shutdown_both "close_write: the answer after the end" \
      '{ sub(/__sys3\(SYS_SHUTDOWN, fd.to_i64, 1_i64, 0_i64\)/, "__sys3(SYS_SHUTDOWN, fd.to_i64, 2_i64, 0_i64)"); print }'
    ;;
esac

par_wait
echo
echo "== what is not a port, and what is not an address"

# A panicking program has no next line to assert on, so these are driven
# here. `listen(70000)` used to pack the port into sixteen bits without
# asking and bind 4464; `-1` bound 65535. The address parser accumulated
# digits unbounded, so a long run of them left `Int32` and panicked about
# arithmetic rather than naming the address it could not resolve; it read
# `"010.1.1.1"` as 10.1.1.1 where glibc reads 8.1.1.1 (octal); and its
# sentence did not inspect the host, so `" 1.2.3.4"` looked valid.
refuses() { # refuses <label> <name> <phrase> <expression>
  local label="$1" name="$2" phrase="$3" expression="$4"
  printf 'module main\n\nimport std/socket::{IyiSocket}\n\n\nputs (%s).to_s\n' \
    "$expression" > "$WORK/$name.ri"
  if ! "$RIS" build -o "$WORK/$name" "$WORK/$name.ri" > "$WORK/$name.build" 2>&1; then
    echo "  $label: the program did not build"
    sed -n '1,8p' "$WORK/$name.build"
    status=1
    return
  fi
  "$WORK/$name" > "$WORK/$name.out" 2>&1
  local code=$?
  if [ "$code" -eq 0 ]; then
    echo "  $label: it answered instead of refusing"
    status=1
    return
  fi
  if ! grep -q "$phrase" "$WORK/$name.out"; then
    echo "  $label: refused, but not with '$phrase'"
    tail -2 "$WORK/$name.out"
    status=1
    return
  fi
  printf '  %s: exits %s at "%s"\n' "$label" "$code" \
    "$(grep -m1 -o "$phrase.*" "$WORK/$name.out")"
}

par cache_step refuses "a port past sixteen bits" port_big "is not a port" \
  "IyiSocket.listen(70000, 1).local_port"
par cache_step refuses "a negative port" port_neg "is not a port" \
  "IyiSocket.listen(-1, 1).local_port"
par cache_step refuses "an address with too many digits" addr_long "cannot resolve address" \
  "IyiSocket.connect(\"999999999999.1.1.1\", 80).or_panic.closed?"
par cache_step refuses "an octet past 255" addr_octet "cannot resolve address" \
  "IyiSocket.connect(\"256.1.1.1\", 80).or_panic.closed?"
par cache_step refuses "an octet with a leading zero" addr_octal "cannot resolve address: \"010.1.1.1\": an octet with a leading zero" \
  "IyiSocket.connect(\"010.1.1.1\", 80).or_panic.closed?"
par cache_step refuses "a one-digit leading zero" addr_octal_short "cannot resolve address: \"01.2.3.4\"" \
  "IyiSocket.connect(\"01.2.3.4\", 80).or_panic.closed?"
par cache_step refuses "a host with a leading space, shown inspected" addr_space "cannot resolve address: \" 1.2.3.4\"" \
  "IyiSocket.parse_ip(\" 1.2.3.4\").b0"
par cache_step refuses "a host with a trailing space, shown inspected" addr_tspace "cannot resolve address: \"1.2.3.4 \"" \
  "IyiSocket.parse_ip(\"1.2.3.4 \").b0"
par cache_step refuses "an IPv6 address given to the IPv4 parser, named as such" addr_v6 "cannot resolve address: \"::1\": an IPv6 address, which \`parse_ipv6\` reads" \
  "IyiSocket.parse_ip(\"::1\").b0"
# `localhost` is matched without regard to case and with one trailing
# dot, the way a name written fully qualified has it; two are not a name.
par cache_step refuses "localhost with two trailing dots" addr_two_dots "cannot resolve address: \"localhost..\"" \
  "IyiSocket.parse_ip(\"localhost..\").b0"
par cache_step refuses "an IPv6 zone" addr_zone "cannot resolve address: \"fe80::1%eth0\": a zone" \
  "IyiSocket.parse_ipv6(\"fe80::1%eth0\")"
par cache_step refuses "seven IPv6 groups and no gap" addr_seven "7 groups, not eight" \
  "IyiSocket.parse_ipv6(\"1:2:3:4:5:6:7\")"
par cache_step refuses "a gap with eight groups beside it" addr_nine "stands for nothing" \
  "IyiSocket.parse_ipv6(\"1:2:3:4::5:6:7:8\")"
par cache_step refuses "a trailing colon" addr_trailing "a trailing colon" \
  "IyiSocket.parse_ipv6(\"1::2:\")"
par cache_step refuses "a unix socket path past the platform's room" unix_long "is 300 bytes, and the platform's limit is" \
  "IyiSocket.listen_unix(\"/\" * 300).local_address"
# darwin's sun_path holds 104 bytes with its NUL; a 105-byte path was
# taken there by Linux's limit and cut by the kernel to another path.
case "$(uname -s)" in
  Darwin)
    par cache_step refuses "a unix socket path past darwin's room" unix_darwin "is 105 bytes, and the platform's limit is 103" \
      "IyiSocket.listen_unix(\"/\" * 105).local_address" ;;
esac
par cache_step refuses "a negative timeout" timeout_negative "negative timeout: -1" \
  "IyiSocket.listen(0).read_timeout_ms = -1"
par cache_step refuses "an empty unix socket path" unix_empty "a unix socket path is empty" \
  "IyiSocket.connect_unix(\"\").or_panic.closed?"
# A port somebody listens on is theirs, whichever address either side
# names. On Windows a bind to 127.0.0.1:P went through while 0.0.0.0:P
# listened, and the other way round, and the more specific listener took
# the connections - from another process as readily as from this one.
# Not darwin's: BSD's SO_REUSEADDR is what lets a bind name an address
# more specific than a listener's wildcard, by design, and the listener
# asks for it there as on Linux, which refuses it anyway.
case "$(uname -s)" in
  Darwin) echo "  a port held on another address: darwin lets a more specific bind through, by BSD's design; not asked" ;;
  *)
    par cache_step refuses "a port held on every address, bound on one" port_held_any "cannot bind socket to 127.0.0.1:[0-9]*: [a-z]" \
      "IyiSocket.listen(\"127.0.0.1\", IyiSocket.listen(\"0.0.0.0\", 0).local_port).local_port"
    par cache_step refuses "a port held on one address, bound on every one" port_held_one "cannot bind socket to 0.0.0.0:[0-9]*: [a-z]" \
      "IyiSocket.listen(\"0.0.0.0\", IyiSocket.listen(\"127.0.0.1\", 0).local_port).local_port"
    ;;
esac
# The wildcard a server prints is not an address Windows connects to,
# and the refusal was "error 10049", a number with no sentence.
case "$(uname -s)" in
  MINGW* | MSYS* | CYGWIN* | Windows_NT)
    par cache_step refuses "a connect to the wildcard address" connect_any "not an address this host can use" \
      "IyiSocket.connect(\"0.0.0.0\", IyiSocket.listen(\"0.0.0.0\", 0).local_port).or_panic.closed?"
    ;;
esac
par cache_step refuses "a port asked of a unix socket" unix_port "a unix socket has no port" \
  "IyiSocket.listen_unix(\"$WORK/port.sock\").local_port"
par cache_step refuses "a dotted tail past six groups" addr_tail "a dotted tail after more than six groups" \
  "IyiSocket.parse_ipv6(\"1:2:3:4:5:6:7:1.2.3.4\")"

par_wait
echo
echo "== a closed socket says so"

# `close` sets the descriptor to -1 and `closed?` knows it, but each call on
# a closed socket blamed the syscall ("cannot read from socket"), and
# `write("")` had nothing to send and answered 0.
refuses_after_close() { # refuses_after_close <label> <name> <statements on a closed connection c and listener l>
  local label="$1" name="$2" body="$3"
  printf 'module main\n\nimport std/socket::{IyiSocket}\n\n\nl = IyiSocket.listen(0)\nc = IyiSocket.connect("127.0.0.1", l.local_port).or_panic\nc.close\nl.close\n%s\n' \
    "$body" > "$WORK/$name.ri"
  if ! "$RIS" build -o "$WORK/$name" "$WORK/$name.ri" > "$WORK/$name.build" 2>&1; then
    echo "  $label: the program did not build"
    sed -n '1,8p' "$WORK/$name.build"
    status=1
    return
  fi
  "$WORK/$name" > "$WORK/$name.out" 2>&1
  local code=$?
  if [ "$code" -eq 0 ]; then
    echo "  $label: it answered instead of refusing: $(cat "$WORK/$name.out")"
    status=1
    return
  fi
  if ! grep -q "socket is closed" "$WORK/$name.out"; then
    echo "  $label: refused, but not with 'socket is closed'"
    tail -2 "$WORK/$name.out"
    status=1
    return
  fi
  printf '  %s: exits %s at "socket is closed"\n' "$label" "$code"
}
par cache_step refuses_after_close "a read after close" closed_read 'puts c.read(10).or_panic.inspect'
par cache_step refuses_after_close "a write after close" closed_write 'puts c.write("x").or_panic'
par cache_step refuses_after_close "an empty write after close" closed_write_empty 'puts c.write("").or_panic'
par cache_step refuses_after_close "local_port after close" closed_port 'puts c.local_port'
par cache_step refuses_after_close "accept after close" closed_accept 'puts l.accept.or_panic.closed?'

par_wait
echo
if [ "$status" -eq 0 ]; then
  echo "Sockets: connect, accept, message exchange, short reads, closed peer,"
  echo "refused connections, IPv6, unix sockets and timeouts all verified, a port and an address are checked before"
  echo "they are packed, a closed socket says so, and every check is proved to fail"
  echo "when broken."
else
  echo "Sockets: something above failed."
fi
exit "$status"
