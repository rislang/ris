#!/usr/bin/env python3
"""Keep a big-number mutation's original checks in a small program."""
from pathlib import Path
import re
import sys

source, phrase, output = sys.argv[1:]
text = Path(source).read_text()
header = text[:text.index("# 1. Construction and Integer Conversions")]
# Keep each original section and its dependencies, so the mutation
# meets the same assertions without compiling unrelated sections.
sections = [
    ("# 1. Construction and Integer Conversions", "# 2. Predicates"),
    ("# 2. Predicates", "# 3. Basic Arithmetic"),
    ("# 3. Basic Arithmetic", "# 4. Division Corner"),
    ("# 4. Division Corner", "# 5. Bitwise"),
    ("# 5. Bitwise", "# 6. Known Large"),
    ("# 6. Known Large", "# 7. Round-Trip"),
    ("# 10. Hashing: any size", "# 11. Decimal arithmetic"),
    ("# 11. Decimal arithmetic", "# 12. Rational arithmetic"),
    ("long = BigInt.new(3_i64) ** 9000", "# A long value still"),
]
for start, stop in sections:
    begin = text.index(start, len(header))
    end = text.index(stop, begin)
    section = text[begin:end]
    if phrase in section:
        dependencies = ""
        if start == "# 4. Division Corner":
            dependencies = re.search(
                r"^class PowCases\n.*?^end\n", text, re.M | re.S)[0]
        elif start == "# 5. Bitwise":
            dependencies = "x = BigInt.new(123456789)\n"
        text = header + dependencies + section
        break
Path(output).write_text(text)
