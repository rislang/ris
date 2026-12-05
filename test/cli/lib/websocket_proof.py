#!/usr/bin/env python3
"""Run only the existing WebSocket section a mutation must fail."""
from pathlib import Path
import re
import sys

source, phrase, output = sys.argv[1:]
text = Path(source).read_text()
header = text[:text.index("if Program.args.size > 0")]
sections = list(re.finditer(
    r'^def (section_\w+) -> Nil\n.*?^end\n', text, re.M | re.S))
for section in sections:
    if phrase in section.group():
        text = header + section.group() + "\n" + section[1] + "\n"
        break
else:
    begin = text.index('puts "== handshake"')
    end = text.index("# Each section's sockets", begin)
    if phrase in text[begin:end]:
        text = header + text[begin:end]
Path(output).write_text(text)
