#!/usr/bin/env python3
"""Keep the SMTP assertion section a mutation must fail."""
from pathlib import Path
import re
import sys

source, phrase, output, *mode = sys.argv[1:]
text = Path(source).read_text()
header = text[:text.index('if Program.args.size > 0')]
if mode and mode[0]:
    begin = text.index('if Program.args.size > 0')
    end = text.index('puts "== dot-stuffing"', begin)
    selected = text[begin:end]
else:
    anchor = {
        'EHLO was refused: 220 second line': '== a whole session',
        'the server waited for "RSET"': '== reply codes',
        'EHLO was refused: 502': '== EHLO and HELO',
        'the server waited for "MAIL FROM:<ANN@EXAMPLE.COM> SIZE="': '== a whole session',
        'and heard "STARTTLS': '== servers that misbehave',
    }.get(phrase, phrase)
    starts = [m.start() for m in re.finditer(r'^puts "== ', text, re.M)]
    sections = [text[a:b] for a, b in zip(starts, starts[1:] + [len(text)])]
    selected = next((s for s in sections if anchor in s), None)
    if selected is None:
        raise SystemExit(f'no SMTP assertion section contains {phrase!r}')
Path(output).write_text(header + selected)
