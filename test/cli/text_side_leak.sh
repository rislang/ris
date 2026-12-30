#!/usr/bin/env bash
# A text slot's lazy side reservation is released with its loop round:
# its anchor must not be a longer-lived side region (once leaked one
# mapping per round).
set -euo pipefail
cd "$(dirname "$0")/../.."
RIS="${RIS:-$PWD/bin/ris}"
work=$(mktemp -d "${TMPDIR:-/tmp}/ris-text-side-leak-XXXXXX")
trap 'rm -rf "$work"' EXIT
cat >"$work/leak.ri" <<'RI'
def text(size: Int32, &: Array::View(UInt8) -> _) -> String
  bytes = Array(UInt8).new(size, 0_u8)
  yield bytes[0, size]
  String.build(size) { |writer| bytes.each { |b| writer.push(b) } }
end
def st -> String
  secret = text(32) { |buf| buf[0] = 7_u8 }
  tagged = ""
  tagged << 0_u8.unsafe_chr
  tagged << "x" if secret.bytesize > 0
  tagged
end
def h(k: Array(UInt8), n: Int32) -> Int32
  i = 0
  sum = 0
  while i < n
    r = st
    sum = sum + r.bytesize
    i = i + 1
  end
  sum
end
k = Array(UInt8).new(32, 1_u8)
puts h(k, 1000)
RI
timeout 60 "$RIS" build -o "$work/leak" "$work/leak.ri"
out=$(RIS_TAPE_STATS=1 timeout 60 "$work/leak" 2>&1)
first=$(printf '%s\n' "$out" | head -n 1)
[ "$first" = 2000 ] || { echo "text_side_leak: wrong output: $first"; exit 1; }
made=$(printf '%s\n' "$out" | sed -n 's/.* \([0-9][0-9]*\) mappings made.*/\1/p')
[ -n "$made" ] || { echo "text_side_leak: no tape stats"; exit 1; }
if [ "$made" -gt 50 ]; then
  echo "text_side_leak: $made mappings made for 1000 rounds (max 50)"
  exit 1
fi
# A def returning Array(String) whose texts sit in its scratch (a text
# slot's side reservation, made in a closure's round) keeps that scratch:
# moving only the array's state once freed the element bytes
# (samples/ris/orders.ri panicked "unexpected byte 0").
cat >"$work/keep.ri" <<'RI'
def requests -> Array(String)
  x = 5_u64
  Array(String).new(3) do |r|
    x = x &+ 1
    body = "a"
    body << r
    request = "POST /orders HTTP/1.1\r\nHost: shop\r\n"
    request << body.bytesize << "\r\n\r\n" << body
    request
  end
end
texts = requests
texts.each { |t| puts t.inspect }
RI
timeout 60 "$RIS" build -o "$work/keep" "$work/keep.ri"
got=$(timeout 60 "$work/keep" 2>&1)
want='"POST /orders HTTP/1.1\r\nHost: shop\r\n2\r\n\r\na0"
"POST /orders HTTP/1.1\r\nHost: shop\r\n2\r\n\r\na1"
"POST /orders HTTP/1.1\r\nHost: shop\r\n2\r\n\r\na2"'
[ "$got" = "$want" ] || {
  echo "text_side_leak: returned Array(String) lost its texts:"
  printf '%s\n' "$got" | head -c 400
  exit 1
}
# Standard slices are kept without a limit, so they must not use up the
# room (SPARES, 64) of the other side spares: with 100 slices spare a
# growing String once mapped and unmapped its anchor in every round.
cat >"$work/spares.ri" <<'RI'
def slices(count: Int32) -> Int32
  rows = Array(Array(Int32)).new(count) { |i| [i] }
  rows.each { |row| 200.times { |i| row << i } }
  rows.size
end
def page(n: Int32) -> Int32
  text = ""
  text << "page " << n
  text.bytesize
end
puts slices(100)
sum = 0
1000.times { |i| sum = sum + page(i) }
puts sum
RI
timeout 60 "$RIS" build -o "$work/spares" "$work/spares.ri"
out=$(RIS_TAPE_STATS=1 timeout 60 "$work/spares" 2>&1)
first=$(printf '%s\n' "$out" | head -n 2 | tr '\n' ' ')
[ "$first" = "100 7890 " ] || {
  echo "text_side_leak: wrong output: $first"; exit 1; }
spared=$(printf '%s\n' "$out" |
  sed -n 's/.* \([0-9][0-9]*\) mappings made.*/\1/p')
[ -n "$spared" ] || { echo "text_side_leak: no tape stats"; exit 1; }
if [ "$spared" -gt 300 ]; then
  echo "text_side_leak: $spared mappings made beside 100 spare slices" \
    "(max 300)"
  exit 1
fi
echo "text_side_leak: ok ($made and $spared mappings, texts kept)"
