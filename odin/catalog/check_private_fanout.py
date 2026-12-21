"""Verify an ordinary catalog CLI cannot enable agent admission via its environment.

Pass the path to an ordinary (non-probe) CLI binary.
"""
import os
from pathlib import Path
import subprocess
import sys
import tempfile
from contextlib import ExitStack
from fixture_fds import fixture_fds, fd_env

from check_barrier import FANOUT


def main(binary):
    binary = str(Path(binary).resolve(strict=True))
    with tempfile.TemporaryDirectory(prefix='catalog-private-fanout-', dir=os.environ['TMPDIR']) as directory, ExitStack() as descriptors:
        root = Path(directory)
        for name in ('config', 'store', 'project', 'cwd', 'home'):
            (root / name).mkdir(mode=0o700)
        fds = descriptors.enter_context(fixture_fds(root))
        env = {key: os.environ[key] for key in ('PATH', 'TMPDIR') if key in os.environ}
        env.update(HOME=str(root / 'home'), XDG_CONFIG_HOME=str(root / 'home' / '.config'),
                   NOKO_CATALOG_TEST_DRIVER='private-fanout-v1')
        fd_env(env, fds)
        fixture = FANOUT.replace(b'{"id":"copy","kind":"pass"}',
                                 b'{"id":"copy","kind":"agent"}')
        (root / 'project' / 'agent.json').write_bytes(fixture)
        def call(*args):
            return subprocess.run([binary, 'workflow', 'catalog', *args], cwd=root / 'cwd',
                                  env=env, pass_fds=fds, capture_output=True, timeout=30)
        init = call('init')
        assert init.returncode == 0, (init.returncode, init.stdout, init.stderr)
        result = call('import', 'demo', 'agent.json', '--request',
                      '00000000000000000000000000000001', '--reason', 'registration')
        assert result.returncode == 0, (result.returncode, result.stdout, result.stderr)
        exported = call('export', 'demo')
        assert exported.returncode == 0 and exported.stdout == fixture, (exported.stdout, exported.stderr)
        # Registration is decoupled from launch. The variable and a missing grant
        # must still deny the run before any process starts.
        run = call('run', 'demo')
        assert run.returncode != 0 and run.stdout == b'', (run.returncode, run.stdout, run.stderr)


if __name__ == '__main__':
    main(sys.argv[1])
