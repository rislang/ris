# Shared HTTP/2 peer executable and server lifecycle.
echo "== HTTP/2: the server and the client together (test/cli/http2_exercise.ri)"
# h2c with prior knowledge both ways: every shape of body through the
# windows, gzip, cookies, a redirect, 200 requests on one connection, and
# what HTTP/2 refuses. Plain and --release.
H2BIN="$WORK/h2"
h2_built=0
if ! "$RIS" build -o "$H2BIN" "$REPO/test/cli/http2_exercise.ri" >"$WORK/h2.build.log" 2>&1; then
  echo "  build failed"
  tail -12 "$WORK/h2.build.log"
  status=1
else
  h2_built=1

fi

# The exercise's server, for the peers below: up until a GET of /quit.
h2_serve() {
  rm -f "$WORK/h2.port"
  "$H2BIN" serve "$WORK/h2.port" >"$WORK/h2-serve.log" 2>&1 &
  H2PID=$!
  ris_ready_until=$((SECONDS + 10))
  while [ "$SECONDS" -lt "$ris_ready_until" ]; do
    [ -s "$WORK/h2.port" ] && break
    sleep 0.01
  done
  H2PORT="$(cat "$WORK/h2.port" 2>/dev/null)"
}
h2_stop() {
  if [ -n "$PY" ]; then
    "$PY" -c "import urllib.request; urllib.request.urlopen('http://127.0.0.1:$H2PORT/quit').read()" >/dev/null 2>&1
  elif command -v curl >/dev/null 2>&1; then
    curl -s "http://127.0.0.1:$H2PORT/quit" >/dev/null 2>&1
  fi
  ( sleep 10; kill "$H2PID" 2>/dev/null ) &
  wait "$H2PID" 2>/dev/null
}

echo
