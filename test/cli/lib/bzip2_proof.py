#!/usr/bin/env python3
"""Reuse only the bzip2 section that must observe a mutation."""
from pathlib import Path
import sys

source, phrase, output = sys.argv[1:]
s = Path(source).read_text()
header = s[:s.index('alias Corpus =')]
setup = 'big_text = text(12000)\n'
setup += 'edge = big_text + run_of(0x7a, 1000) + random_bytes(5000, 7_u64)\n'
if phrase in ('four equal at level 1', 'three equal at level 1', 'one byte at level 1', 'text at level 1'):
    value = {'four equal at level 1': '"aaaa"', 'three equal at level 1': '"aaa"', 'one byte at level 1': '"x"', 'text at level 1': 'big_text'}[phrase]
    body = f'every_feed(Bzip2.compress({value}, 1), {value}, "{phrase}")\n'
elif phrase == 'fc891918':
    a = s.index('empty_stream =')
    setup += s[a:s.index('\nbig_text =', a)] + '\n'
    body = s[s.index('puts "\\n== the format'):s.index('puts "\\n== streaming')]
elif phrase in ('a read stops where a block ends', 'what is left over is what was fed past the stream'):
    body = s[s.index('puts "\\n== streaming'):s.index('puts "\\n== concatenated')]
elif phrase == "against libbzip2's":
    body = 'dir = Program.args[0]\n'
    a = s.index('  names = ["empty"')
    b = s.index('  plain = File.read("#{dir}/many.bin")', a)
    body += s[a:b]
else:
    body = s[s.index('puts "\\n== refused as a value"'):s.index('args = Program.args')]
Path(output).write_text(header + setup + body)
