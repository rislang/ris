#!/usr/bin/env python3
"""Run test/ris/check.sh's blocks on every core, output in file order.

check.sh stays the one list of checks. Its header (settings and the
expect helper) runs before each block; the blocks are its top-level
statements (see split), so a block must not read a variable
another block set. heap_check.py runs after all parallel jobs finish.
Each job gets its own TMPDIR; all share one compiler cache
(RIS_CHECK_CACHE, default .build/check-cache). Ordinary
jobs that run past RIS_CHECK_TIMEOUT seconds (default 60) are killed
with their processes and reported FAILED. The exercise gate runs after
the pool and retains its own per-script bounds.
RIS_CHECK_SERIAL=1 bash test/ris/check.sh runs it in order.
RIS_CHECK_MATCH selects blocks by regex and skips unrelated heap workloads.
RIS_CHECK_SKIP drops blocks by regex: macOS skips its Linux-only checks.
RIS_CHECK_SHARD=k/n runs every n-th block from the k-th (1-based), the
k-th of n parts of the exercises, and no heap gate; RIS_CHECK_SHARD=heap runs the heap gate alone. CI runs the n
block shards and the heap shard as separate jobs.
"""
import concurrent.futures
import os
import re
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "test/ris/check.sh"


def split():
    lines = SCRIPT.read_text().splitlines()
    # The expect helper closes the header (helpers above it end in "}" too).
    end = lines.index("}", lines.index("expect() {")) + 1
    # Drop the cd: jobs run in ROOT. The heap gate stays outside the pool.
    header = [line for line in lines[:end] if not line.startswith("cd ")]
    stop = lines.index(
        "# Run heap workloads after the other gates to avoid compiler contention."
    )
    # A block starts at a top-level comment, `out=$(`, `expect`, `for` or
    # a `check_` helper call
    # once every `if`/`for`/`while`/`case` and quote above it is closed.
    blocks, block, depth, quoted = [], [], 0, False
    for line in lines[end:stop]:
        starts = line.startswith(
            ("#", "out=$(", "result=$(", "expect ", "for ", "check_"))
        if not line.strip():
            continue
        # A `for` right after `out=$(` reads that output: keep them together.
        reads = line.startswith("for ") and block and \
            block[-1].startswith("out=$(")
        if starts and not reads and depth == 0 and not quoted and block and \
                not block[-1].startswith("#"):
            blocks.append(block)
            block = []
        block.append(line)
        word = line.split(" ", 1)[0].rstrip(";")
        closed = line.rstrip().endswith(("fi", "done", "esac"))
        if word in ("if", "for", "while", "case") and not closed:
            depth += 1
        elif word in ("fi", "done", "esac"):
            depth -= 1
        # `python3 -c '` opens a multi-line single-quoted program.
        odd = line.count("'") % 2
        if quoted and odd or "python3 -c '" in line and odd:
            quoted = not quoted
    if block:
        blocks.append(block)
    return header, blocks


def run(header, block, scratch, index):
    tmp = Path(scratch) / f"job-{index}"
    tmp.mkdir()
    script = tmp / "check.sh"
    script.write_text("\n".join(header + block + ['exit "$status"']) + "\n")
    # One compiler cache for every job, kept between runs: a fresh cache
    # per job rebuilt the prelude and std in each (45 s for std/http). The
    # compiler holds compiler.lock while it builds in a program's
    # directory, so two jobs building one .ri take turns.
    env = dict(os.environ, TMPDIR=str(tmp), RIS_CHECK_SERIAL="1",
               RIS_CACHE_DIR=CACHE, RIS_CACHE_KEEP="1000")
    limit = int(os.environ.get("RIS_CHECK_TIMEOUT", "60"))
    if any("bash test/cli/exercises.sh" in line for line in block):
        # Not one test: a runner whose scripts have 60 s each, and whose
        # total counts in check.sh's budget (full.sh's, with every proof).
        limit = int(os.environ.get("RIS_CHECK_BUDGET", "300"))
    t0 = time.monotonic()
    job = subprocess.Popen(["bash", str(script)], cwd=ROOT, env=env,
                           stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                           text=True, start_new_session=True)
    try:
        out, _ = job.communicate(timeout=limit)
        code = job.returncode
    except subprocess.TimeoutExpired:
        # TERM first, so exercises.sh names what it was running; then
        # KILL to every process of the job's session: a `timeout` makes a
        # process group of its own, which killpg missed, and its children
        # kept the pipe open (a 300 s limit took 576 s on macOS).
        os.killpg(job.pid, signal.SIGTERM)
        try:
            job.wait(timeout=5)
        except subprocess.TimeoutExpired:
            pass
        subprocess.run(["pkill", "-KILL", "-s", str(job.pid)],
                       stderr=subprocess.DEVNULL)
        try:
            out, _ = job.communicate(timeout=10)
        except subprocess.TimeoutExpired:
            job.kill()
            out = ""
        out += f"FAILED   timeout after {limit}s: {name(block)}\n"
        # The exercises' own log is a file the block reads at its end.
        for log in sorted(tmp.glob("ris-exercises.*")):
            out += "".join(f"    {line}\n" for line in
                           log.read_text(errors="replace").splitlines()[-30:])
        code = 1
    TIMES.append((time.monotonic() - t0, name(block)))
    return code, out


TIMES = []
CACHE = os.environ.get("RIS_CHECK_CACHE", str(ROOT / ".build/check-cache"))


def name(block):
    """The block's first line that is not a comment, for timing reports."""
    lines = [line.strip() for line in block if line.strip()]
    return next((line for line in lines if not line.startswith("#")),
                lines[0] if lines else "")[:70]


def heap(scratch):
    env = dict(os.environ, TMPDIR=scratch)
    done = subprocess.run([sys.executable, "test/ris/heap_check.py"],
                          cwd=ROOT, env=env, capture_output=True, text=True)
    return done.returncode, done.stdout + done.stderr


def main():
    header, blocks = split()
    # Select checks without running unrelated workloads or the heap suite.
    pattern = os.environ.get("RIS_CHECK_MATCH")
    if pattern:
        blocks = [block for block in blocks
                  if re.search(pattern, "\n".join(block), re.MULTILINE)]
        if not blocks:
            print("FAIL: no ris checks match RIS_CHECK_MATCH")
            return 1
    skip = os.environ.get("RIS_CHECK_SKIP")
    if skip:
        blocks = [block for block in blocks
                  if not re.search(skip, "\n".join(block), re.MULTILINE)]
    shard = os.environ.get("RIS_CHECK_SHARD", "")
    if shard == "heap":
        blocks = []
    elif shard:
        k, n = (int(part) for part in shard.split("/"))
        if not 1 <= k <= n:
            print(f"FAIL: RIS_CHECK_SHARD={shard} is not k/n with 1 <= k <= n")
            return 1
        # The exercises block runs in every shard, on its k-th of n parts
        # of the scripts (exercises.sh): whole, it takes over 300 s on a
        # 4-CPU runner.
        ex = [block for block in blocks
              if any("bash test/cli/exercises.sh" in line for line in block)]
        blocks = [block for block in blocks if block not in ex][k - 1::n] + ex
        os.environ["RIS_EXERCISES_SHARD"] = shard
    workers = int(os.environ.get("RIS_CHECK_JOBS", min(16, os.cpu_count() or 1)))
    with tempfile.TemporaryDirectory(prefix="ris-check-") as scratch:
        exercises = []
        with concurrent.futures.ThreadPoolExecutor(workers) as pool:
            jobs = []
            for index, block in enumerate(blocks):
                if any("bash test/cli/exercises.sh" in line or
                       "bash test/cli/tape_check_timing.sh" in line
                       for line in block):
                    exercises.append((index, block))
                else:
                    jobs.append(pool.submit(run, header, block, scratch, index))
            status = 0
            for job in jobs:
                code, out = job.result()
                sys.stdout.write(out)
                sys.stdout.flush()
                status |= code != 0
        for index, block in exercises:
            code, out = run(header, block, scratch, index)
            sys.stdout.write(out)
            sys.stdout.flush()
            status |= code != 0
        if not pattern and (not shard or shard == "heap"):
            code, out = heap(scratch)
            sys.stdout.write(out)
            sys.stdout.flush()
            status |= code != 0
    for secs, first in sorted(TIMES, reverse=True)[:5]:
        print(f"slowest  {secs:5.1f}s {first}")
    label = "selected ris checks" if pattern else "all ris checks"
    if shard:
        label = f"ris checks, shard {shard}"
    print(f"PASS: {label}" if status == 0 else f"FAIL: {label}")
    return status


if __name__ == "__main__":
    sys.exit(main())
