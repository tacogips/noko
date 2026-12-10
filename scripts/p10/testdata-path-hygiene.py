#!/usr/bin/env python3
"""Reject captured home and temporary paths in text fixtures."""
import pathlib
import re
import sys
import hashlib
import json

PATTERN = re.compile(rb'(?:^|[\s"\x27=:(,\[]|file://)/(?:(?:Users|home)/[^/\s"\\]+/|(?:private/)?(?:var/folders|tmp)/)')


def violations(root, allowlist=None):
    allowlist = allowlist or {}
    for path in sorted(root.rglob('*')):
        if path.is_file() and not path.is_symlink():
            data = path.read_bytes()
            if b'\0' not in data and PATTERN.search(data.replace(b'\\/', b'/')):
                entry = allowlist.get(path.relative_to(root).as_posix())
                if entry and entry.get('reason') and hashlib.sha256(data).hexdigest() == entry.get('sha256'):
                    continue
                yield path


def main():
    root = pathlib.Path(__file__).resolve().parents[2] / 'testdata'
    allowlist_path = pathlib.Path(__file__).with_name('testdata-path-hygiene-allowlist.json')
    allowlist = json.loads(allowlist_path.read_text())
    paths = list(violations(root, allowlist))
    for path in paths:
        print(path.relative_to(root))
    if not paths:
        print('Fixture path hygiene passed.')
    return bool(paths)


if __name__ == '__main__':
    sys.exit(main())
