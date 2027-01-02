#!/usr/bin/env python3
"""Run the external catalog consumer package in debug and speed builds."""
import hashlib
import os
from pathlib import Path
import subprocess
import tempfile

import check_link
import sys
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402


def run(root, scratch):
    fanout = root / 'examples' / 'workflows' / 'fanout.json'
    digest = hashlib.sha256(fanout.read_bytes()).hexdigest()
    for mode in check_modes.select(('none', 'speed')):
        temp = Path(tempfile.mkdtemp(prefix='consumer-' + mode + '-', dir=scratch))
        env = dict(os.environ, TMPDIR=str(temp), NOKO_CONSUMER_FANOUT=str(fanout), NOKO_CONSUMER_FANOUT_SHA256=digest)
        result = subprocess.run(['odin', 'test', 'odin/catalog/consumer', '-keep-executable', '-o:' + mode, '-out:' + str(temp / 'consumer-test')],
                                cwd=root, env=env, check=False, timeout=600)
        if result.returncode:
            raise SystemExit(result.returncode)
        check_link.check(temp / 'consumer-test', root)
