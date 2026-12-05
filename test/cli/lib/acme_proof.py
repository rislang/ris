#!/usr/bin/env python3
"""Run the ACME assertion section needed by a broken module."""
from pathlib import Path
import re
import sys
from proof_section import slice_checks

source, phrase, output = sys.argv[1:]
s = Path(source).read_text()
pure = re.search(r'^def pure_checks -> Nil\n(.*?)^end\n', s, re.M | re.S)
scripted = re.search(r'^def scripted\([^\n]*\n(.*?)^end\n', s, re.M | re.S)
if phrase in pure[1]:
    body = re.sub(r'^  ', '', pure[1], flags=re.M)
    body = slice_checks(body, phrase)
    field = re.search(r'^pub def field_s\(.*?^end\n', s, re.M | re.S)[0]
    s = s[:pure.start()] + field + '\n' + 'def pure_checks -> Nil\n' + body + '\nend\n'
    s = re.sub(r'^class RisAcmeScriptHandler\n.*?^end\n', '', s, flags=re.M | re.S)
    call = 'pure_checks\n'
else:
    body = scripted[1]
    # These assertions live in counters(), called after each exchange.
    anchor = {
        'each nonce used once': 'a problem document is an error',
        'jwk for newAccount alone and kid after it': 'a problem document is an error',
        "POST-as-GET's payload empty": 'the key authorization is token.thumbprint',
    }.get(phrase, phrase)
    paragraphs = re.split(r'\n[ \t]*\n', body)
    last = next(i for i, p in enumerate(paragraphs) if anchor in p)
    body = '\n\n'.join(paragraphs[:last + 1]) + '\n'
    s = s[:scripted.start(1)] + body + s[scripted.end(1):]
    s = s[:s.index('# --- the modes the gate drives ---')]
    s = s[:pure.start()] + s[pure.end():]
    call = 'scripted_checks\n'
s += call
Path(output).write_text(s)
