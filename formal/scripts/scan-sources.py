#!/usr/bin/env python3
"""Scan Lean source, ignoring nested comments and strings, for forbidden tokens."""
import pathlib, re, sys

roots = [pathlib.Path('NokoSpec'), pathlib.Path('Oracle')]
paths = [p for root in roots for p in root.rglob('*.lean')] + [pathlib.Path(p) for p in ('NokoSpec.lean', 'Oracle.lean', 'Audit.lean')]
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
        if pair == '/-': depth = 1; out[i:i+2] = '  '; i += 2; continue
        if pair == '--':
            end = text.find('\n', i)
            if end < 0: end = len(text)
            out[i:end] = ' ' * (end-i); i = end; continue
        if text[i] == '"': string = True; out[i] = ' '
        i += 1
    if depth or string:
        print(f'{path}: unterminated comment or string', file=sys.stderr); failed = True
    clean = ''.join(out)
    patterns = [r'\bsorry\b', r'@\[[^\]]*\b(?:implemented_by|extern)\b[^\]]*\]', r'\battribute\s*\[[^\]]*\b(?:implemented_by|extern)\b[^\]]*\]', r'\b(?:axiom|unsafe)\b']
    if path != pathlib.Path('NokoSpec/Foundation/Routine.lean'):
        # Bare `admit` (the tactic) is forbidden outside the plan-exempt model file.
        # A qualified reference such as NokoSpec.Foundation.Routine.admit names that
        # exempt model function and is allowed.
        patterns.append(r'(?<![\w.])admit\b')
    for pattern in patterns:
        for match in re.finditer(pattern, clean, re.S):
            print(f'{path}:{clean.count(chr(10), 0, match.start()) + 1}: forbidden {match.group()}', file=sys.stderr); failed = True
sys.exit(1 if failed else 0)
