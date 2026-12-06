#!/usr/bin/env bash
# What ris's CI jobs add to crystallang/crystal:1.21.0-build: LLVM 23 (21 and
# 22 miscompile, see LLVM.md) and the tools test/ris/check.sh calls.
set -euo pipefail
# Each tape Array is a mapping of its own (TODO.md 1): std_big peaks near
# 700,000. Ubuntu allows 1048576; the runner had less. Needs --privileged.
sysctl -w vm.max_map_count=1048576 > /dev/null 2>&1 ||
  echo "vm.max_map_count stays $(cat /proc/sys/vm/max_map_count)"
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq --no-install-recommends \
  ca-certificates curl netcat-openbsd nodejs python3 python3-cryptography \
  xz-utils zstd > /dev/null
curl -fsSL https://apt.llvm.org/llvm-snapshot.gpg.key \
  > /etc/apt/trusted.gpg.d/apt.llvm.org.asc
echo "deb http://apt.llvm.org/noble/ llvm-toolchain-noble-23 main" \
  > /etc/apt/sources.list.d/llvm.list
apt-get update -qq
apt-get install -y -qq --no-install-recommends llvm-23-dev > /dev/null
llvm-config-23 --version
