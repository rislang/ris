#!/usr/bin/env bash
# One-call results made in a block must not escape its scratch.
set -euo pipefail
cd "$(dirname "$0")/../.."
RIS=${RIS:-./bin/ris}
export RIS_CACHE_DIR=${RIS_CACHE_DIR:-$PWD/.build/check-cache}
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
cat > "$WORK/base.ri" <<'RI'
module e
class Item
  getter id: Int64
  def initialize(@id: Int64)
  end
  def self.make(id: Int64) -> Item
    Item.new(id)
  end
  def self.chained(id: Int64) -> Item
    Item.make(id)
  end
  def itself -> Item
    self
  end
end
def each_row(n: Int32, &: Int32 ->) -> Nil
  i = 0
  while i < n
    yield i
    i += 1
  end
end
items = [] of Item
RI
for shape in constructor direct chain local forward; do
  case "$shape" in
    constructor) expression='items << Item.new(i.to_i64)' ;;
    direct) expression='items << Item.make(i.to_i64)' ;;
    chain) expression='items << Item.make(i.to_i64).itself' ;;
    local) expression='item = Item.make(i.to_i64); items << item' ;;
    forward) expression='items << Item.chained(i.to_i64)' ;;
  esac
  cp "$WORK/base.ri" "$WORK/escape.ri"
  printf 'each_row(3) { |i| %s }\n' "$expression" >> "$WORK/escape.ri"
  if "$RIS" build "$WORK/escape.ri" --no-codegen \
      >"$WORK/refused" 2>&1; then
    echo "FAIL: $shape block result escaped"
    exit 1
  fi
  grep -Eq 'cannot store data made in this (def|block)' "$WORK/refused"
  grep -q 'copy_to(owner)' "$WORK/refused"
  echo "PASS: $shape block result refused with copy_to hint"
done
# copy_to's generated macro names the class from outside its module.
awk '
  /^class Item$/ { $0 = "pub class Item" }
  /^  def self.chained/ {
    print "  def self.kept(id: Int64) -> Item"
    print "    Item.new(id).copy_to(Program.tape)"
    print "  end"
  }
  { print }
' "$WORK/base.ri" > "$WORK/kept.ri"
cat >> "$WORK/kept.ri" <<'RI'
each_row(3) { |i| items << Item.make(i.to_i64).copy_to(Program.tape) }
each_row(3) { |i| items << Item.kept(i.to_i64) }
6.times do |i|
  it = items[i]
  raise "bad #{i}: #{it.id}" unless it.id == (i % 3).to_i64
end
puts "ok"
RI
for mode in plain release; do
  flags=()
  [ "$mode" = plain ] || flags+=(--release)
  if ! "$RIS" build "${flags[@]}" "$WORK/kept.ri" \
      -o "$WORK/run" >"$WORK/build" 2>&1; then
    tail -12 "$WORK/build"
    exit 1
  fi
  out=$(RIS_TAPE_POISON=1 "$WORK/run")
  test "$out" = ok
  echo "$mode: PASS: copied block results keep correct ids"
done
