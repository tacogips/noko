"""Validate Raven run ownership and simulation announcements."""
import os
from pathlib import Path
import re
import sys


def run_dir(root, env=os.environ):
    base = (Path(root) / '.raven').resolve(strict=True)
    raw = env.get('RAVEN_RUN_DIR', '')
    p = Path(raw)
    if (not raw or not re.fullmatch(r'run\.[0-9a-f]{16}', p.name)
            or str(p) != raw or p.parent != base or p.is_symlink() or not p.is_dir()):
        raise ValueError('invalid RAVEN_RUN_DIR')
    return p


def simulation_dir(root, output, env=os.environ):
    base = (Path(root) / '.raven').resolve(strict=True)
    raw = env.get('RAVEN_RUN_DIR', '')
    run = run_dir(root, env) if raw else None
    parent = base if not run or env.get('RAVEN_QUINT_KEEP_ALL') == '1' else run
    prefix = '.raven/' + (run.name + '/' if parent == run and run else '')
    lines = [line for line in output.split('\n') if line.startswith('ITF directory')]
    if len(lines) != 1:
        raise ValueError('expected exactly one ITF directory announcement')
    match = re.fullmatch(r'ITF directory ' + re.escape(prefix) + r'(traces\.[A-Za-z0-9_-]+) \(seed 12345\)', lines[0])
    if not match:
        raise ValueError('invalid ITF directory announcement')
    path = parent / match.group(1)
    if path.is_symlink() or not path.is_dir():
        raise ValueError('invalid trace directory')
    files = list(path.glob('*.itf.json'))
    if len(files) != 100 or any(p.is_symlink() or not p.is_file() for p in files):
        raise ValueError('expected 100 regular trace files')
    return path


if __name__ == '__main__':
    try:
        root = Path(__file__).resolve().parents[1]
        print(run_dir(root) if sys.argv[1] == 'run' else simulation_dir(root, Path(sys.argv[2]).read_bytes().decode('utf-8')))
    except (ValueError, OSError, IndexError) as exc:
        print(str(exc), file=sys.stderr)
        sys.exit(1)
