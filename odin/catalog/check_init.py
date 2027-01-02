#!/usr/bin/env python3
"""Exercise initialization recovery through real CLI processes."""
import json
import os
from pathlib import Path
import select
import shutil
import signal
import sqlite3
import subprocess
import sys
import tempfile
from contextlib import ExitStack

from fixture_fds import fixture_fds, fd_env

CUTS = ('reservation-durable-v1', 'schema-committed-v1')
ERRORS = ('reservation-write-v1', 'reservation-sync-v1')


def run(normal, probe):
    normal, probe = (str(Path(p).resolve(strict=True)) for p in (normal, probe))
    root = Path(__file__).resolve().parents[2]
    log_path = root / '.raven' / 'catalog-init-check.log'
    with log_path.open('w') as log, tempfile.TemporaryDirectory(prefix='catalog-init-', dir=os.environ['TMPDIR']) as temp:
        def record(label, result):
            log.write(f'{label}: status={result.returncode} stdout={result.stdout!r} stderr={result.stderr!r}\n')
            log.flush()

        def fixture(name):
            job = Path(temp) / name
            job.mkdir(mode=0o700)
            for part in ('config', 'store', 'project', 'cwd', 'home'):
                (job / part).mkdir(mode=0o700)
            return job

        def invoke(job, binary, args, point=None, cut=False):
            with ExitStack() as stack:
                fds = stack.enter_context(fixture_fds(job))
                env = {k: os.environ[k] for k in ('PATH', 'TMPDIR') if k in os.environ}
                env.update(HOME=str(job / 'home'), XDG_CONFIG_HOME=str(job / 'home' / '.config'))
                fd_env(env, fds)
                if point is None:
                    result = subprocess.run([binary, 'workflow', 'catalog', *args], cwd=job / 'cwd', env=env,
                                            pass_fds=fds, capture_output=True, timeout=30)
                else:
                    env['NOKO_CATALOG_DURABILITY_TEST'] = point
                    sr, sw = os.pipe()
                    cr, cw = os.pipe()
                    for fd in (sr, sw, cr, cw):
                        stack.callback(os.close, fd)
                    # Move sources away from target descriptors before mapping in the child.
                    import fcntl
                    safe_fds = tuple(fcntl.fcntl(fd, fcntl.F_DUPFD, 20) for fd in fds)
                    for fd in safe_fds:
                        stack.callback(os.close, fd)
                    fd_env(env, safe_fds)
                    sw2 = fcntl.fcntl(sw, fcntl.F_DUPFD, 10)
                    cr2 = fcntl.fcntl(cr, fcntl.F_DUPFD, 10)
                    for fd in (sw2, cr2):
                        stack.callback(os.close, fd)
                    def setup():
                        os.dup2(sw2, 3)
                        os.dup2(cr2, 4)
                    # Descriptor targets must survive Python's close-fds processing.
                    for fd in (*safe_fds, sw2, cr2):
                        os.set_inheritable(fd, True)
                    child = subprocess.Popen([binary, 'workflow', 'catalog', *args], cwd=job / 'cwd', env=env,
                                             close_fds=False, preexec_fn=setup, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
                    try:
                        os.write(cw, b'NOKODUR1')
                        if cut:
                            assert select.select([sr], [], [], 15)[0], (point, 'signal timeout')
                            assert os.read(sr, 2) == b'D\n', point
                            child.kill()
                        out, err = child.communicate(timeout=30)
                        result = subprocess.CompletedProcess(child.args, child.returncode, out, err)
                    finally:
                        if child.poll() is None:
                            child.kill()
                            child.communicate(timeout=15)
                record(f'{job.name} {point or "normal"} {args}', result)
                return result

        def meta(job):
            db = job / 'store' / 'catalog.sqlite'
            if not db.exists() or db.stat().st_size == 0:
                return None
            with sqlite3.connect('file:' + str(db) + '?mode=ro', uri=True) as con:
                if not con.execute("SELECT count(*) FROM sqlite_master WHERE type='table' AND name='meta'").fetchone()[0]:
                    return None
                return con.execute('SELECT authority, high_water FROM meta').fetchone()

        for point in (*CUTS, *ERRORS):
            job = fixture(point)
            result = invoke(job, probe, ['init'], point, point in CUTS)
            assert result.stdout == b'', (point, result)
            if point in CUTS:
                assert result.returncode == -signal.SIGKILL, (point, result)
            else:
                assert result.returncode == 1 and result.stderr == b'noko: catalog initialization failed\n', (point, result)
            original = meta(job)
            binding = {p.name: p.read_bytes() for p in (job / 'config').iterdir() if p.is_file()}
            if point != 'schema-committed-v1':
                assert original is None, (point, original)
            else:
                assert original is not None and len(original[0]) == 16 and original[1] == 0
            for _ in range(2):
                reopened = invoke(job, normal, ['list'])
                if point == 'schema-committed-v1':
                    assert reopened.returncode == 0 and json.loads(reopened.stdout)['entries'] == [], reopened
                    assert meta(job) == original
                    assert {p.name: p.read_bytes() for p in (job / 'config').iterdir() if p.is_file()} == binding
                else:
                    assert reopened.returncode == 1 and reopened.stdout == b'', reopened
                    assert meta(job) is None
        for point in (*CUTS, *ERRORS):
            job = fixture('normal-' + point)
            result = invoke(job, normal, ['init'], point)
            assert result.returncode == 0, (point, result)
            assert meta(job)[1] == 0

        def trusted_record(job):
            return {p.name: p.read_bytes() for p in (job / 'config').iterdir() if p.is_file()}

        for case in ('foreign-database', 'same-authority-copy', 'changed-authority', 'foreign-schema'):
            job = fixture(case)
            initialized = invoke(job, normal, ['init'])
            assert initialized.returncode == 0, (case, initialized)
            original = meta(job)
            binding = trusted_record(job)
            good = invoke(job, normal, ['list'])
            assert good.returncode == 0 and json.loads(good.stdout)['entries'] == [], (case, good)
            assert meta(job) == original and trusted_record(job) == binding

            db = job / 'store' / 'catalog.sqlite'
            original_inode = (db.stat().st_dev, db.stat().st_ino)
            if case == 'foreign-database':
                other = fixture('donor')
                donor = invoke(other, normal, ['init'])
                assert donor.returncode == 0 and meta(other)[0] != original[0], donor
                os.replace(other / 'store' / 'catalog.sqlite', db)
            elif case == 'same-authority-copy':
                copy = job / 'store' / 'copy.sqlite'
                shutil.copyfile(db, copy)
                os.chmod(copy, 0o600)
                assert copy.read_bytes() == db.read_bytes()
                os.replace(copy, db)
            elif case == 'changed-authority':
                changed = bytes([original[0][0] ^ 1]) + original[0][1:]
                with sqlite3.connect(db) as con:
                    con.execute('UPDATE meta SET authority = ?', (changed,))
                assert meta(job)[0] == changed
            else:
                with sqlite3.connect(db) as con:
                    con.execute('CREATE TABLE foreign_schema (value INTEGER)')

            identity = (db.stat().st_dev, db.stat().st_ino)
            assert (identity != original_inode) == (case in ('foreign-database', 'same-authority-copy'))
            payload = db.read_bytes()
            assert trusted_record(job) == binding
            for _ in range(2):
                rejected = invoke(job, normal, ['list'])
                assert rejected.returncode == 1 and rejected.stdout == b'', (case, rejected)
                assert (db.stat().st_dev, db.stat().st_ino) == identity
                assert db.read_bytes() == payload and trusted_record(job) == binding
        log.write('PASS\n')
        log.flush()
    print('catalog init recovery passed; log:', log_path)


if __name__ == '__main__':
    if len(sys.argv) != 3:
        raise SystemExit('usage: check_init.py NORMAL_CLI DURABILITY_CLI')
    run(*sys.argv[1:])
