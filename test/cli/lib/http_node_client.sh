# Node HTTP/2 client shared by cleartext and TLS peer checks.
NODE=""
command -v node >/dev/null 2>&1 && node -e "require('http2')" >/dev/null 2>&1 && NODE=node
  cat >"$WORK/h2-client.js" <<'JS'
const http2 = require("http2"), zlib = require("zlib"), fs = require("fs");
// The port, and the root to trust when the server is std/tls's (https).
const [port, ca] = process.argv.slice(2);
const pattern = (n) => { const b = Buffer.alloc(n); for (let i = 0; i < n; i++) b[i] = (i * 31 + 7) & 255; return b; };
const fnv = (buf) => { let h = 0xcbf29ce484222325n; for (const x of buf) { h ^= BigInt(x); h = (h * 0x100000001b3n) & 0xffffffffffffffffn; } return h.toString(16); };
const session = http2.connect(ca ? `https://localhost:${port}` : `http://127.0.0.1:${port}`,
  { settings: { initialWindowSize: 1000, headerTableSize: 256 }, ...(ca ? { ca: fs.readFileSync(ca) } : {}) });
session.on("error", (e) => { console.log("  FAIL: session error " + e.message); process.exit(1); });
const ask = (headers, body, cancelAfter) => new Promise((resolve, reject) => {
  const req = session.request(headers);
  const chunks = []; let head = null;
  req.on("response", (h) => { head = h; });
  req.on("data", (c) => { chunks.push(c); if (cancelAfter) req.close(http2.constants.NGHTTP2_CANCEL); });
  req.on("close", () => resolve({ head, data: Buffer.concat(chunks), code: req.rstCode }));
  req.on("error", (e) => { if (!cancelAfter) reject(e); });
  if (body) req.end(body); else req.end();
});
const fail = (what) => { console.log("  FAIL: " + what); process.exit(1); };
(async () => {
  const bigs = await Promise.all([...Array(100)].map(() => ask({ ":path": "/big?n=100000" })));
  bigs.forEach((r, i) => { if (!r.data.equals(pattern(100000))) fail(`concurrent GET ${i}: ${r.data.length} bytes`); });
  const ups = [...Array(20)].map((_, i) => pattern(250000 + i * 1000));
  const echoed = await Promise.all(ups.map((u) => ask({ ":method": "POST", ":path": "/echo" }, u)));
  echoed.forEach((r, i) => { if (!r.data.toString().includes(`length=${ups[i].length} fnv=${fnv(ups[i])}`)) fail(`upload ${i}: ${r.data}`); });
  const head = await ask({ ":method": "HEAD", ":path": "/big?n=777" });
  if (head.head[":status"] !== 200 || head.head["content-length"] !== "777" || head.data.length !== 0) fail("HEAD");
  const gz = await ask({ ":path": "/text", "accept-encoding": "gzip" });
  if (gz.head["content-encoding"] !== "gzip" || zlib.gunzipSync(gz.data).toString() !== "hello, compressible world. ".repeat(400)) fail("gzip");
  const cut = await ask({ ":path": "/big?n=5000000" }, null, true);
  const after = await ask({ ":path": "/echo?after=cancel" });
  if (!after.data.toString().startsWith("GET /echo after=cancel HTTP/2")) fail("a request after a cancelled one: " + after.data);
  const cookies = await ask({ ":path": "/cookie" });
  const set = cookies.head["set-cookie"];
  if (!Array.isArray(set) || set.join("|") !== "a=1|b=2; Path=/") fail("set-cookie " + JSON.stringify(set));
  const none = await ask({ ":path": "/missing" });
  if (none.head[":status"] !== 404) fail("404");
  console.log("  100 GETs at once and 20 uploads at once over one connection, under a 1000-byte window; HEAD, gzip, a stream cancelled mid-answer and the next request served, Set-Cookie twice, 404");
  session.close();
})().catch((e) => fail(e.message));
JS
