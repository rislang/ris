#!/usr/bin/env python3
"""Keep the explicit TLS client's existing resumption checks."""
from pathlib import Path
import sys

source, output = sys.argv[1:]
s = Path(source).read_text()
header = s[:s.index('args = Program.args')]
header += s[s.index('def check(label:'):s.index('if mode.empty?')]
body = s[s.index('if mode.empty?'):s.index('if mode == "s_server"')]
body = body.replace('if mode.empty?', 'if true', 1)
a = body.index('    g.spawn do\n      RisExerciseServer.answer(port1')
b = body.index('    client_task = g.spawn do', a)
body = body[:a] + body[b:]
a = body.index('      pem_store_1 =')
b = body.index('      client = HTTPClient.new', a)
setup = body[a:b]
c = body.index('      mine = TlsConfig.new', b)
d = body.index('      # A server that sends eight tickets', c)
own = body[c:d]
e = body.index('      failures.size', d)
body = (body[:a] + setup + own +
        '      RisExerciseServer.stop(RisResume0Handler)\n' + body[e:])
Path(output).write_text(header + body)
