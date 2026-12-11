#!/usr/bin/env python3
"""Scan structured credential values and Rust prose without printing findings' contents."""
import argparse
import json
import pathlib
import re
import sys

KEY = re.compile(r"(?i)(?<![\w-])sk-or-[a-z0-9_-]{16,}(?![\w-])")
WORDING = re.compile(r"(?i)(?<![\w])gateways?(?![\w])")
# Matches Rust comments and ordinary/raw string literals; other Rust tokens are ignored.
RUST_PROSE = re.compile(r'//[^\n]*|/\*.*?\*/|r(\#{0,16})".*?"\1|"(?:\\.|[^"\\])*"', re.DOTALL)


def values(value):
    if isinstance(value, dict):
        for key, child in value.items():
            yield from values(key)
            yield from values(child)
    elif isinstance(value, list):
        for child in value:
            yield from values(child)
    elif isinstance(value, str):
        yield value


def credential_found(text, suffix):
    try:
        if suffix == '.json':
            return any(KEY.search(value) for value in values(json.loads(text)))
        if suffix == '.jsonl':
            return any(KEY.search(value) for line in text.splitlines() if line.strip()
                       for value in values(json.loads(line)))
    except ValueError:
        # Invalid structured files fall through to credential-bearing assignments.
        pass
    for line in text.splitlines():
        if KEY.search(line):
            return True
        try:
            if any(KEY.search(value) for value in values(json.loads(line))):
                return True
        except ValueError:
            pass
    return False


def prose_found(text):
    return any(WORDING.search(match.group()) for match in RUST_PROSE.finditer(text))


def files(paths):
    for root in map(pathlib.Path, paths):
        if root.is_dir():
            yield from (path for path in root.rglob('*') if path.is_file())
        else:
            yield root


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('mode', choices=['values', 'prose'])
    parser.add_argument('paths', nargs='+')
    args = parser.parse_args()
    findings = []
    for path in files(args.paths):
        try:
            data = path.read_bytes()
            if b'\0' in data:
                continue
            # ASCII token bytes remain intact even in logs with damaged UTF-8.
            text = data.decode('utf-8', errors='replace')
        except OSError as exc:
            print(f'{path}: unable to scan: {exc}', file=sys.stderr)
            return 2
        if (credential_found(text, path.suffix.lower()) if args.mode == 'values'
                else path.suffix == '.rs' and prose_found(text)):
            findings.append(path)
    for path in findings:
        print(path)
    return int(bool(findings))


if __name__ == '__main__':
    sys.exit(main())
