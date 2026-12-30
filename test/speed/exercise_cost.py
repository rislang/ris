#!/usr/bin/env python3
"""Measure exercises, compiler calls and proof jobs without changing limits.

Usage: test/speed/exercise_cost.py OUT [--cache DIR] [exercise.sh ...]
Use separate empty caches for cold before/after runs. Keep the same initial
exercise-times file in both caches if measuring an existing queue order.
"""
import argparse
import collections
import json
import os
from pathlib import Path
import resource
import shutil
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parents[2]


def compiler():
    start = time.monotonic()
    result = subprocess.run([os.environ['RIS_COST_COMPILER'], *sys.argv[1:]])
    row = dict(seconds=round(time.monotonic() - start, 3),
               args=sys.argv[1:], cache=os.environ.get('RIS_CACHE_DIR'),
               path=os.environ.get('RIS_PATH'), cwd=os.getcwd(),
               rc=result.returncode)
    # One append per record: concurrent compiler invocations share this log.
    fd = os.open(os.environ['RIS_COST_LOG'],
                 os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600)
    try:
        os.write(fd, (json.dumps(row) + '\n').encode())
    finally:
        os.close(fd)
    return result.returncode


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('out', type=Path)
    parser.add_argument('--cache', type=Path)
    args, scripts = parser.parse_known_args()
    out = args.out.resolve()
    out.mkdir(parents=True, exist_ok=False)
    cache = (args.cache or out / 'cache').resolve()
    cache.mkdir(parents=True, exist_ok=True)
    real = os.environ.get('RIS', str(ROOT / 'bin/ris'))
    real = shutil.which(real) or str(Path(real).resolve())
    env = dict(os.environ, RIS=str(Path(__file__).resolve()),
               RIS_COST_COMPILER=real, RIS_COST_LOG=str(out / 'builds.jsonl'),
               RIS_CACHE_DIR=str(cache), EXERCISE_LOGS=str(out / 'logs'),
               RIS_PROOFS=os.environ.get('RIS_PROOFS', 'changed'))
    env.pop('JOBS', None)
    load_start = os.getloadavg()
    start = time.monotonic()
    with (out / 'run.log').open('w') as log:
        result = subprocess.run(['bash', 'test/cli/exercises.sh', *scripts],
                                cwd=ROOT, env=env, stdout=log,
                                stderr=subprocess.STDOUT)
    elapsed = time.monotonic() - start
    cpu = resource.getrusage(resource.RUSAGE_CHILDREN)
    for name in ('proof-times', 'exercise-times'):
        if (cache / name).exists():
            shutil.copyfile(cache / name, out / name)
    rows = [json.loads(line) for line in
            (out / 'builds.jsonl').read_text().splitlines()]
    commands = collections.Counter(row['args'][0] for row in rows
                                   if row['args'])
    script_times = [int(p.read_text().split()[1]) for p in
                    (out / 'logs').glob('*.rc')]
    summary = dict(seconds=round(elapsed, 2), rc=result.returncode,
                   user_seconds=round(cpu.ru_utime, 2),
                   system_seconds=round(cpu.ru_stime, 2),
                   cpus=os.cpu_count(), load_start=load_start,
                   load_end=os.getloadavg(),
                   commands=commands, compiler_calls=len(rows),
                   compiler_seconds=round(sum(r['seconds'] for r in rows), 2),
                   script_seconds=sum(script_times), scripts=len(script_times))
    (out / 'summary.json').write_text(json.dumps(summary, indent=2) + '\n')
    print('\n'.join((out / 'run.log').read_text().splitlines()[-12:]))
    print(json.dumps(summary, indent=2))
    return result.returncode


if __name__ == '__main__':
    sys.exit(compiler() if os.environ.get('RIS_COST_COMPILER') else main())
