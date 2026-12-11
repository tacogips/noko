#!/usr/bin/env python3
"""Scan Lean source, ignoring nested comments and strings, for forbidden tokens."""
import pathlib, re, sys

roots = [pathlib.Path('NokoSpec'), pathlib.Path('Oracle'), pathlib.Path('aeneas')]
paths = ([pathlib.Path(p) for p in sys.argv[1:]] if len(sys.argv) > 1 else
         [p for root in roots for p in root.rglob('*.lean')] +
         [pathlib.Path(p) for p in ('NokoSpec.lean', 'Oracle.lean', 'Audit.lean')])
failed = False
for path in sorted(paths):
    if path in (pathlib.Path('NokoSpec/AuditFixture.lean'), pathlib.Path('NokoSpec/AuditFixturePrivate.lean')):
        continue
    text = path.read_text()
    out = list(text)
    i = depth = 0
    string = False
    while i < len(text):
        pair = text[i:i+2]
        if depth:
            if pair == '/-': depth += 1; out[i:i+2] = '  '; i += 2; continue
            if pair == '-/': depth -= 1; out[i:i+2] = '  '; i += 2; continue
            if text[i] != '\n': out[i] = ' '
            i += 1; continue
        if string:
            if text[i] == '\\': out[i] = ' '; i += 1; out[i:i+1] = ' '; i += 1; continue
            if text[i] == '"': string = False
            if text[i] != '\n': out[i] = ' '
            i += 1; continue
        if text[i] == '«':
            end = text.find('»', i + 1)
            if end >= 0:
                end += 1
                out[i:end] = ''.join('\n' if c == '\n' else ' ' for c in text[i:end])
                i = end; continue
        if pair == '/-': depth = 1; out[i:i+2] = '  '; i += 2; continue
        if pair == '--':
            end = text.find('\n', i)
            if end < 0: end = len(text)
            out[i:end] = ' ' * (end-i); i = end; continue
        # A quote inside a Lean character literal is not a string delimiter.
        # Do not mistake identifier primes for character literals.
        if text[i] == "'" and (i == 0 or not (text[i-1].isalnum() or text[i-1] in "_'")):
            literal = re.match(r"'(?:\\.|[^'\\\n])'", text[i:])
            if literal:
                end = i + len(literal.group())
                out[i:end] = ' ' * (end-i); i = end; continue
        if text[i] == '"': string = True; out[i] = ' '
        i += 1
    if depth or string:
        print(f'{path}: unterminated comment or string', file=sys.stderr); failed = True
    clean = ''.join(out)
    patterns = [r"(?<![\w.'])sorry(?![\w'])", r'@\[[^\]]*\b(?:implemented_by|extern)\b[^\]]*\]', r'\battribute\s*\[[^\]]*\b(?:implemented_by|extern)\b[^\]]*\]', r'\b(?:axiom|unsafe)\b']
    # The `admit` TACTIC is forbidden everywhere. The tactic takes no arguments, so a
    # tactic use is a bare `admit` followed by end of line, `;`, `<;>`, `<|>`, `|`, `)` or `}`.
    # Line comments are stripped above, leaving the end-of-line case.
    # Model functions named `admit` (def admit, `admit tier op`, `simp [admit, h]`,
    # qualified NokoSpec....admit) are ordinary identifiers and are allowed.
    patterns.append(r"(?<![\w.'])admit(?![\w'])[ \t]*(?=\r?\n|$|;|<;>|<\|>|\||\)|\})")
    for pattern in patterns:
        for match in re.finditer(pattern, clean, re.S):
            print(f'{path}:{clean.count(chr(10), 0, match.start()) + 1}: forbidden {match.group()}', file=sys.stderr); failed = True
sys.exit(1 if failed else 0)
