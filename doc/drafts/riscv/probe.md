# RISC-V probe (2026-12-03)

A probe, not a design: nothing here is in SPEC.md. Two targets that share
the RISC-V calling convention work.

| target              | state                                          |
|---------------------|------------------------------------------------|
| riscv64-linux-gnu   | runs under qemu-riscv64: hello, 26 samples,    |
|                     | fibers, boards; output equal to the host's     |
| ESP32-H2 (riscv32)  | image builds; the same ris code runs in        |
|                     | Espressif QEMU on esp32c3 (no esp32h2 machine) |

## What changed

* `src/compiler/iyi/codegen/abi/riscv.cr`: the psABI calling convention
  for RV64 LP64D and RV32 ILP32 (soft float), after clang's RISCVABIInfo:
  scalars in registers, `i32` sign-extended on RV64, a small struct of a
  float and a float or integer in FP registers when the ABI has them,
  other aggregates up to 2*XLEN in integer registers, larger ones by
  reference and `sret`. `src/llvm/abi/riscv64.cr` mirrors it for the
  deprecated public `LLVM::TargetMachine#abi`.
* `target.cr`: `riscv64`/`riscv32` architectures, the LLVM RISCV back end,
  RV64GC (`+m,+a,+f,+d,+c`) by default for riscv64; an `-elf` environment
  is bare metal (static relocation). `TargetMachine#features` added.
* `program.cr`, `gc_layouts.cr`: Linux riscv64 is a tape platform.
* Prelude and std (`src/ris/`, `src/std/`): every Linux gate that named
  aarch64 names riscv64 too. riscv64 uses the generic syscall table, so
  the numbers are aarch64's; each `svc #0` got an `ecall` twin (a7 for the
  number, a0-a5). Hand ports: the fiber switch (ra, s0-s11, fs0-fs11 in
  208 bytes, ra at 88 like x30), `clone`, the stop-the-world register
  spill, `__ehdr_start`, TLS variant I (block at tp), the signal
  context offsets (pc at 176, x1..x31 after it), memmove's byte copy.
  memcpy keeps the aligned check on riscv64, which may trap on a
  misaligned word.
* `src/fiber/context/riscv64.cr`, `src/lib_c/riscv64-linux-gnu/`: the
  Crystal-runtime files the task named. ris programs use neither (the
  prelude has its own switch and raw syscalls). lib_c is aarch64's with
  the sizes that differ, measured with clang and glibc 2.41 under qemu:
  pthread mutex 40, attr 56, mutexattr and condattr 4, SIGSTKSZ 8192.
* `ris build --prelude FILE`, only with `RIS_BARE_PRELUDE=1`: a bare
  target names its own prelude.

## A. riscv64-linux-gnu

Tools, no sudo: Debian trixie .debs unpacked under ~/opt.

```sh
cd ~/opt/downloads/riscv-debs     # qemu-user, libc6{,-dev},
for d in *riscv64-cross*.deb; do   # linux-libc-dev, libgcc-14-dev
  dpkg-deb -x $d ~/opt/riscv64-sysroot; done
dpkg-deb -x qemu-user_*.deb ~/opt/qemu-user
```

Build and run:

```sh
./bin/ris build --cross-compile --target riscv64-linux-gnu hello.ri -o hello
~/opt/llvm-23.1.3/bin/clang --target=riscv64-linux-gnu \
  --sysroot=$HOME/opt/riscv64-sysroot -fuse-ld=lld -static hello.o -o hello
~/opt/qemu-user/usr/bin/qemu-riscv64 ./hello
```

The object has no undefined symbols; glibc only supplies `_start`.
Results (host output compared byte for byte, exit codes too):

* samples/ris: every sample the host builds also builds for riscv64 and
  prints the same (orders, escape, respond are benchmarks: minutes under
  qemu, equal).
* test/ris/fibers/*, board_core, board_copies: equal.
* test/cli/concurrency_exercise: equal except measured times.

Missing:

* No `_start` of ris's own: `ld.lld -e main` without libc crashes,
  since `main` expects argc/argv in a0/a1. A 10-line `_start` (or the
  x86_64 path's equivalent) removes the sysroot.
* The driver links with the host `cc`; cross linking is by hand.
* Threads compile and the code paths are ported, but no test has run
  a second kernel thread or a stop-the-world under qemu.
* `i8`/`i16` arguments to C: LLVM types do not carry the C sign, so no
  `signext`/`zeroext`; a C callee may read garbage upper bits.
* No check.sh gate runs riscv64 yet.

## B. ESP32-H2 (riscv32imac, ilp32, no FPU, no OS)

Files: `esp32h2/` holds an ESP-IDF project. `ris/bare.ri` is the
prelude: `primitives` only, a 4 KiB static tape with bump allocation
(`mark`/`alloc`/`release` around one call), `__crystal_raise_overflow`
calling `abort`. `ris/compute.ri` (module `probe`) counts primes with a
sieve on the tape and blinks a pin; `ris/idf.ri` is the `@[Ffi]` module
binding `gpio_*` and `vTaskDelay`. `main/main.c` defines the tape buffer
and calls both from `app_main`.

ESP-IDF v5.5.1, no sudo:

```sh
git clone -b v5.5.1 --recursive --depth 1 --shallow-submodules \
  https://github.com/espressif/esp-idf.git ~/esp/esp-idf
IDF_TOOLS_PATH=~/esp/.espressif ~/esp/esp-idf/install.sh esp32h2
IDF_TOOLS_PATH=~/esp/.espressif python3 \
  ~/esp/esp-idf/tools/idf_tools.py install qemu-riscv32
```

Build and run:

```sh
doc/drafts/riscv/esp32h2/build.sh esp32h2   # image: build-esp32h2/
doc/drafts/riscv/esp32h2/build.sh esp32c3   # for QEMU
cd doc/drafts/riscv/esp32h2/build-esp32c3
python -m esptool --chip esp32c3 merge_bin --fill-flash-size 4MB \
  -o flash.bin @flash_args
qemu-system-riscv32 -nographic -M esp32c3 \
  -drive file=flash.bin,if=mtd,format=raw -icount 3
```

The QEMU log shows `ris: primes below 1000 = 168` and `ris: blink done`
(the blink's GPIO calls return; QEMU shows no pin). Espressif's QEMU
(esp_develop_9.0.0) has only the esp32c3 RISC-V machine; the esp32h2
image builds and links, which is all that can be shown without a board.
The ris object is ELF32, flags RVC with no float ABI, and imports only
`gpio_*`, `vTaskDelay`, `memset`, `abort` and `ris_tape`.

Missing:

* No way to export a C function from a module: a `fun` with a body is
  refused outside an `@[Ffi]` module, and a `module` line makes the file
  non-global, where `fun` cannot stand. The probe puts the two entry
  points as shims in the prelude (`ris/exports.ri`). ris needs an
  export form (e.g. `@[Export] def` in an `@[Ffi]` module).
* The bare prelude has no `String`, `Array`, `puts` or `[]` on pointers;
  `Int32#to_u32` lives in `std/int`. Printing from ris needs a small
  console binding.
* The tape symbol is defined in C: `$x` in a `lib` is extern only.
* `--prelude` is behind an environment variable; a real target wants
  `--target riscv32-...-elf` to pick the bare prelude itself.

## Effort left

| step                                                  | estimate  |
|-------------------------------------------------------|-----------|
| riscv64: own `_start`, cross link in the driver,      | 2-3 days  |
| check.sh gate under qemu, thread and stop tests       |           |
| riscv64: i8/i16 extension from the ris type, ABI      | 1-2 days  |
| tests against clang-compiled C (struct/float cases)   |           |
| ESP32: export form in the compiler + SPEC clause      | 2-3 days  |
| ESP32: bare prelude as a real target (String, Array   | 1-2 weeks |
| on a static tape, console print, panic), CI build     |           |
| ESP32-H2 on a board (flash, GPIO, timing)             | 1-2 days  |
