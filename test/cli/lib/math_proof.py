#!/usr/bin/env python3
"""Keep the math checks and oracle for the function being mutated."""
from pathlib import Path
import re
import sys

source, label, output = sys.argv[1:]
text = Path(source).read_text()
header = text[:text.index('puts "== sqrt"')]
helpers = text[text.index('def against('):text.index('args = Program.args')]
if 'subnormal left unscaled' in label:
    function = 'frexp'
elif 'erf of a single' in label:
    function = 'erf_single'
elif 'yn\'s recurrence' in label:
    function = 'bessely'
elif 'j0 below' in label:
    function = 'besselj0'
elif 'fma' in label or 'vfmadd' in label:
    function = 'fma'
elif label.startswith("sin's, cos's"):
    function = 'sin'
else:
    function = re.search(r'\b(exp2|expm1|exp|pow|log10|log1p|log2|log|sinh|cosh|tanh|erfc|erf|asinh|acosh|atanh|atan2|atan|asin|acos|lgamma|tgamma|tan|cos|sin|cbrt|hypot|isqrt|ilogb|gcd|max|min)\b', label)[0]

starts = [m.start() for m in re.finditer(r'^puts "(?:\\n)?== ', text, re.M)]
sections = [text[a:b] for a, b in zip(starts, starts[1:] + [text.index('# The oracles')]) if a < text.index('# The oracles')]
if function == 'erf_single':
    body = next(s for s in sections if '== the Float32 overloads' in s)
    expected = 'ASSERTION FAILED: erf(0.5_f32)'
else:
    # The ordinary edge cases precede the oracle, just as in the exercise.
    body = next((s for s in sections if f'Math.{function}(' in s), '')
    expected = f'ASSERTION FAILED: {function}'
    if function == 'gcd':
        expected = 'arithmetic overflow'
    if function == 'fma':
        body += text[text.index('fma_doubles ='):text.index('puts "\\nALL CHECKS PASSED"')]
    elif function == 'pow':
        a = text.index('if args.size > 1\n')
        b = text.index('\nend', a) + 4
        body += 'args = Program.args\n' + text[a:b] + '\n'
    elif function == 'bessely':
        a = text.index('if args.size > 29\n')
        b = text.index('\nend', a) + 4
        body += 'args = Program.args\n' + text[a:b] + '\n'
    else:
        oracle = next((line for line in text.splitlines() if line.startswith(('against(', 'against_pairs(')) and f'"{function}"' in line), '')
        if oracle:
            body += 'args = Program.args\n' + oracle + '\n'
Path(output).write_text(header + helpers + body)
if function == 'pow':
    expected += '\nASSERTION FAILED: 10^100\nASSERTION FAILED: 2^1023'
if function == 'min':
    expected += '\nASSERTION FAILED: max and min of two literals'
Path(output + '.expected').write_text(expected + '\n')
