#!/usr/bin/env bash
# HTTP integration: clients.
. "$(dirname "$0")/../cli/lib/http_setup.sh"
. "$REPO/test/cli/lib/http_h2.sh"
echo "== HTTP/2: curl against the server"
if [ "$h2_built" -ne 1 ] || ! command -v curl >/dev/null 2>&1 || ! curl --version | grep -q 'HTTP2'; then
  echo "  skipped: no curl that speaks HTTP/2"
else
  h2_serve
  base="http://127.0.0.1:$H2PORT"
  ok=1
  got="$(curl -sS --http2-prior-knowledge -H 'X-Test: curl' "$base/echo?x=1")"
  [ "$got" = "GET /echo x=1 HTTP/2 host=127.0.0.1:$H2PORT length=0 fnv=cbf29ce484222325 x=curl" ] || { echo "  FAIL: GET answered '$got'"; ok=0; }
  if [ -n "$PY" ]; then
    "$PY" -c "import sys; sys.stdout.buffer.write(bytes((i * 31 + 7) & 255 for i in range(300000)))" >"$WORK/up.bin"
    got="$(curl -sS --http2-prior-knowledge -X PUT --data-binary @"$WORK/up.bin" "$base/echo")"
    want="PUT /echo  HTTP/2 host=127.0.0.1:$H2PORT length=300000 fnv=$("$PY" -c "
h = 0xcbf29ce484222325
for i in range(300000):
    h ^= (i * 31 + 7) & 255
    h = (h * 0x100000001b3) % 2**64
print(format(h, 'x'))") x="
    [ "$got" = "$want" ] || { echo "  FAIL: a 300 KB PUT answered '$got'"; ok=0; }
  fi
  curl -sS --http2-prior-knowledge -I "$base/big?n=12345" | tr -d '\r' >"$WORK/curl-head"
  grep -qx 'HTTP/2 200 ' "$WORK/curl-head" && grep -qx 'content-length: 12345' "$WORK/curl-head" || { echo "  FAIL: HEAD: $(cat "$WORK/curl-head" | tr '\n' ' ')"; ok=0; }
  got="$(curl -sS --http2-prior-knowledge --compressed "$base/text" | head -c 54)"
  [ "$got" = "hello, compressible world. hello, compressible world. " ] || { echo "  FAIL: gzip: '$got'"; ok=0; }
  got="$(curl -sS --http2-prior-knowledge -w '<%{num_connects}>' "$base/echo?a" "$base/echo?b" "$base/echo?c" | grep -o '<[0-9]*>' | tr -d '\n')"
  [ "$got" = "<1><0><0>" ] || { echo "  FAIL: three requests took connections '$got'"; ok=0; }
  [ "$ok" -eq 1 ] && echo "  GET, a 300 KB PUT, HEAD, gzip, and three requests over one connection, as curl (nghttp2) sends and reads them" || status=1
  h2_stop
fi

# Node's own HTTP/2 (nghttp2 under node:http2): the client against this
# server, and this client against its server - in the clear and under TLS
# with ALPN - with settings this end never sends itself: a 1000-byte window,
# a 256-byte HPACK table, padding on every frame, CONTINUATION, trailers and
# a 103 before the answer.
NODE=""
command -v node >/dev/null 2>&1 && node -e "require('http2')" >/dev/null 2>&1 && NODE=node

echo
echo "== HTTP/2: Node's client against the server"
if [ "$h2_built" -ne 1 ] || [ -z "$NODE" ]; then
  echo "  skipped: no node to be the client"
else
. "$REPO/test/cli/lib/http_node_client.sh"
  h2_serve
  timeout -k 5 120 "$NODE" "$WORK/h2-client.js" "$H2PORT" || status=1
  h2_stop
fi

echo
echo "== HTTP/2: the client against Node's server"
if [ "$h2_built" -ne 1 ] || [ -z "$NODE" ]; then
  echo "  skipped: no node to be the server"
else
  cat >"$WORK/h2-server.js" <<'JS'
const http2 = require("http2"), zlib = require("zlib"), fs = require("fs");
const [mode, portFile, logFile, cert, key] = process.argv.slice(2);
const pattern = (n) => { const b = Buffer.alloc(n); for (let i = 0; i < n; i++) b[i] = (i * 31 + 7) & 255; return b; };
const fnv = (buf) => { let h = 0xcbf29ce484222325n; for (const x of buf) { h ^= BigInt(x); h = (h * 0x100000001b3n) & 0xffffffffffffffffn; } return h.toString(16); };
const log = (line) => fs.appendFileSync(logFile, line + "\n");
// A header block past 16384 bytes goes as HEADERS and CONTINUATION; Node
// refuses to send one past maxSendHeaderBlockLength, 64 KiB unless raised.
const options = { settings: { initialWindowSize: 1000, headerTableSize: 256, maxConcurrentStreams: 5 },
                  maxSendHeaderBlockLength: 262144,
                  paddingStrategy: http2.constants.PADDING_STRATEGY_MAX };
const server = mode === "tls" ? http2.createSecureServer({ ...options, cert: fs.readFileSync(cert), key: fs.readFileSync(key) })
                              : http2.createServer(options);
const text = "hello, compressible world. ".repeat(400);
server.on("stream", (stream, headers) => {
  const path = headers[":path"];
  const send = (body, extra = {}, logged = body, big = 0, cookies = "") => {
    stream.respond({ ":status": 200, ...extra });
    stream.end(body);
    log(`${path} 200 ${logged.length} ${fnv(logged)} big=${big} cookies=${cookies}`);
  };
  if (path === "/echo?x=1") send(Buffer.from(`${headers[":method"]} ${path} x-test=${headers["x-test"]}`));
  else if (path === "/big?n=1000000") send(pattern(1000000));
  else if (path === "/trailers") {
    stream.respond({ ":status": 200 }, { waitForTrailers: true });
    stream.on("wantTrailers", () => stream.sendTrailers({ "x-trailer": "yes" }));
    stream.end("with trailers");
    log(`${path} 200 13 ${fnv(Buffer.from("with trailers"))} big=0 cookies=`);
  } else if (path === "/early") {
    stream.additionalHeaders({ ":status": 103, link: "</a.css>; rel=preload" });
    send(Buffer.from("after early hints"));
  } else if (path === "/headers") send(Buffer.from("big headers"), { "x-big": "a".repeat(70000) }, Buffer.from("big headers"), 70000);
  else if (path === "/padded?n=50000") send(pattern(50000));
  else if (path === "/gzip") send(zlib.gzipSync(text), { "content-encoding": "gzip" }, Buffer.from(text));
  else if (path === "/cookies") send(Buffer.from("cookies"), { "set-cookie": ["a=1", "b=2"] }, Buffer.from("cookies"), 0, "a=1|b=2");
  else if (path === "/upload") {
    const parts = [];
    stream.on("data", (c) => parts.push(c));
    stream.on("end", () => {
      const all = Buffer.concat(parts);
      const answer = `length=${all.length} fnv=${fnv(all)}`;
      stream.respond({ ":status": 200 });
      stream.end(answer);
      log(`/upload 200 ${answer}`);
    });
  } else { stream.respond({ ":status": 404 }); stream.end(); }
});
server.listen(0, "127.0.0.1", () => fs.writeFileSync(portFile, String(server.address().port)));
JS
  h2_fetch() { # h2_fetch <label> <mode> <scheme> [roots]
    local label="$1" mode="$2" scheme="$3" roots="${4:-}"
    rm -f "$WORK/node.port" "$WORK/node.log"
    "$NODE" "$WORK/h2-server.js" "$mode" "$WORK/node.port" "$WORK/node.log" "$WORK/tls/leaf.pem" "$WORK/tls/leaf.key" &
    local npid=$!
    ris_ready_until=$((SECONDS + 10))
    while [ "$SECONDS" -lt "$ris_ready_until" ]; do
      [ -s "$WORK/node.port" ] && break
      sleep 0.01
    done
    local host=127.0.0.1
    [ "$scheme" = "https" ] && host=localhost
    timeout -k 5 120 "$H2BIN" fetch "$scheme://$host:$(cat "$WORK/node.port")" $roots >"$WORK/fetch.out" 2>&1
    kill "$npid" 2>/dev/null
    wait "$npid" 2>/dev/null
    if ! grep -qx "connections 1" "$WORK/fetch.out"; then
      echo "  $label: FAIL: $(grep -v '^/' "$WORK/fetch.out" | head -n 3 | tr '\n' ' ')"
      status=1
    elif ! diff <(grep '^/' "$WORK/fetch.out") "$WORK/node.log" >"$WORK/fetch.diff"; then
      echo "  $label: FAIL: what the client read is not what Node sent"
      sed 's/^/    /' "$WORK/fetch.diff" | head -n 12
      status=1
    else
      echo "  $label: $(grep -c '^/' "$WORK/fetch.out") answers read as Node sent them, over one connection - padded frames, CONTINUATION, trailers, a 103, gzip, two set-cookie, and a 3 MB upload through a 1000-byte window"
    fi
  }
  h2_fetch "h2c" h2c http
  if [ -s "$WORK/tls/root.pem" ] && [ -s "$WORK/tls/leaf.key" ]; then
    h2_fetch "TLS, ALPN h2" tls https "$WORK/tls/root.pem"
  else
    echo "  TLS: skipped: no certificate from the https:// section above"
  fi
fi

echo

exit "$status"
