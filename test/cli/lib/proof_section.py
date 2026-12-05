"""Select an existing check and its preceding setup, not a new assertion."""
import re


def slice_checks(text, phrase):
    # Top-level declarations and compound statements can contain blank
    # lines. Shield them before splitting the remaining paragraphs.
    pattern = (r'^(?:def |class |struct |'
               r'if |unless |while |until |case |for |[^#\n]* do(?:\s|$))'
               r'[^\n]*\n.*?^end\n')
    saved = []

    def shield(match):
        saved.append(match.group())
        return f'\n@@{len(saved)-1}@@\n\n'

    masked = re.sub(pattern, shield, text, flags=re.M | re.S)
    chunks = []
    for paragraph in re.split(r'\n[ \t]*\n', masked):
        paragraph = paragraph.strip('\n')
        if not paragraph.strip():
            continue
        for key in re.findall(r'@@(\d+)@@', paragraph):
            paragraph = paragraph.replace(f'@@{key}@@', saved[int(key)])
        chunks.append(paragraph + '\n')
    targets = [i for i, chunk in enumerate(chunks) if phrase in chunk.replace('\\"', '"')]
    if not targets:
        raise ValueError(f'no assertion section contains {phrase!r}')
    # Helpers and types are lazy: retaining their definitions does not
    # instantiate unrelated code. Keep the module and imports as well.
    declarations = {i for i, chunk in enumerate(chunks)
                    if re.match(r'(?:#[^\n]*\n)*(?:def |class |struct |module |import |alias |[A-Z]\w*\s*=)', chunk)}
    chosen = set(targets) | declarations
    needed = set()
    for i in targets:
        needed.update(re.findall(r'\b[a-z_]\w*\b', chunks[i]))
    for i in range(max(targets) - 1, -1, -1):
        if i in declarations:
            continue
        # Assignments and receiver calls can both prepare a value. Include
        # all earlier writes to a needed local, preserving source order.
        writes = set(re.findall(r'^\s*([a-z_]\w*)\s*(?:=(?!=)|\.|<<|\[)', chunks[i], re.M))
        if writes & needed:
            chosen.add(i)
            needed.update(re.findall(r'\b[a-z_]\w*\b', chunks[i]))
    return '\n'.join(chunk for i, chunk in enumerate(chunks) if i in chosen)


if __name__ == '__main__':
    import sys
    from pathlib import Path
    source, phrase, output, key = sys.argv[1:]
    phrase = re.sub(r'\\([*\[\]])', r'\1', phrase)
    phrase = {
        'quadratic_sort': 'array: a sort keeps every element',
        'dup_default': 'hash: dup keeps the default',
        'no_default': 'hash: a default answers a missing key',
        'no_wrap': 'array: the last through a negative index',
        'past_end': "range: up to the type's maximum",
    }.get(key, phrase)
    Path(output).write_text(slice_checks(Path(source).read_text(), phrase))
