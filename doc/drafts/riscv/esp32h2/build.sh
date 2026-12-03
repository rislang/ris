#!/bin/bash
# Builds the ris object and the ESP-IDF image for one chip.
#   doc/drafts/riscv/esp32h2/build.sh [esp32h2|esp32c3]
# esp32c3 is the same RV32 ILP32 ABI and is what Espressif's QEMU runs.
set -euo pipefail
chip=${1:-esp32h2}
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../../../.." && pwd)
case $chip in
  esp32h2) mattr=+m,+a,+c ;;
  esp32c3) mattr=+m,+c ;;
  *) echo "chip: esp32h2 or esp32c3" >&2; exit 2 ;;
esac
mkdir -p "$here/build-ris"
cd "$here/ris"
RIS_PATH="$here/ris:$root/src" RIS_BARE_PRELUDE=1 "$root/bin/ris" build \
  --cross-compile --target riscv32-unknown-none-elf --mattr "$mattr" \
  --prelude bare compute.ri -o "$here/build-ris/probe" --release >/dev/null
rm -f "$here/build-ris/libris_probe.a"
"${LLVM_BIN:-$HOME/opt/llvm-23.1.3/bin}/llvm-ar" rcs \
  "$here/build-ris/libris_probe.a" "$here/build-ris/probe.o"
export IDF_TOOLS_PATH=${IDF_TOOLS_PATH:-$HOME/esp/.espressif}
. "${IDF_PATH:-$HOME/esp/esp-idf}/export.sh" >/dev/null
cd "$here"
idf.py -B "build-$chip" -DIDF_TARGET="$chip" \
  -DSDKCONFIG="build-$chip/sdkconfig" build | tail -3
