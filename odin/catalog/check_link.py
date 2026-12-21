"""Assert a built executable embeds Hako's pinned SQLite and no system library.

Every binary that links the catalog must carry the one SQLite implementation
from vendor/hako/.raven/libhako_sqlite.a: the pinned source ID is present in
its bytes, sqlite3_open is defined in it, no SQLite symbol is left unresolved
and otool lists no SQLite dynamic library. Nothing here runs the binary.
"""
from pathlib import Path
import re
import subprocess


def pinned_source_id(root):
    header = (Path(root) / 'vendor/hako/.raven/amalgamation/sqlite3.h').read_text()
    match = re.search(r'#define\s+SQLITE_SOURCE_ID\s+"([^"]+)"', header)
    assert match, 'pinned amalgamation header has no SQLITE_SOURCE_ID'
    return match.group(1).encode()


def check(binary, root):
    binary = Path(binary)
    assert binary.is_file(), f'missing binary {binary.name}'
    libraries = subprocess.run(['otool', '-L', str(binary)], capture_output=True, text=True, check=True, timeout=60).stdout
    assert 'sqlite' not in libraries.lower(), (binary.name, 'direct SQLite dynamic library', libraries)
    defined = subprocess.run(['nm', '-gU', str(binary)], capture_output=True, text=True, check=True, timeout=60).stdout
    assert any(line.split()[-1:] == ['_sqlite3_open'] for line in defined.splitlines()), (binary.name, 'sqlite3_open is not defined')
    undefined = subprocess.run(['nm', '-u', str(binary)], capture_output=True, text=True, check=True, timeout=60).stdout
    missing = [line for line in undefined.splitlines() if 'sqlite3' in line]
    assert not missing, (binary.name, 'unresolved SQLite references', missing)
    assert pinned_source_id(root) in binary.read_bytes(), (binary.name, 'does not contain the pinned SQLite source ID')


if __name__ == '__main__':
    import sys
    if len(sys.argv) != 2:
        raise SystemExit('usage: check_link.py BINARY (run from the checkout root)')
    check(sys.argv[1], Path.cwd())
    print('sqlite link ok:', Path(sys.argv[1]).name)
