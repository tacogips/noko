"""Check process interruption around a real catalog batch commit."""
import fcntl
import json
import os
from pathlib import Path
import select
import signal
import sqlite3
import subprocess
import tempfile
from contextlib import ExitStack

from fixture_fds import fixture_fds, fd_env

CUTS = ('apply-before-begin-v1', 'apply-between-items-v1',
        'apply-after-receipt-v1', 'apply-before-commit-v1', 'apply-after-commit-v1')
KEY = '00000000000000000000000000000042'
PAYLOAD = (b'{"format":"noko-local-v1","id":"demo","entryStepId":"s",'
           b'"nodes":[{"id":"n","kind":"literal","text":"actual payload"}],'
           b'"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}')


def run(normal, probe):
    normal, probe = (str(Path(p).resolve(strict=True)) for p in (normal, probe))
    root = Path(__file__).resolve().parents[2]
    logpath = root / '.raven' / 'catalog-commit-check.log'
    with logpath.open('w') as log, tempfile.TemporaryDirectory(prefix='catalog-commit-', dir=os.environ['TMPDIR']) as temp:
        for point in ('control', *CUTS):
            job = Path(temp) / point
            job.mkdir(mode=0o700)
            for name in ('config', 'store', 'project', 'cwd', 'home'):
                (job / name).mkdir(mode=0o700)
            with ExitStack() as stack:
                fds = stack.enter_context(fixture_fds(job))
                env = {k: os.environ[k] for k in ('PATH', 'TMPDIR') if k in os.environ}
                env.update(HOME=str(job / 'home'), XDG_CONFIG_HOME=str(job / 'home' / '.config'))
                fd_env(env, fds)
                for name, payload in (('first', PAYLOAD), ('second', PAYLOAD.replace(b'"demo"', b'"other"'))):
                    path = job / 'project' / (name + '.json')
                    path.write_bytes(payload)
                    path.chmod(0o600)
                args = ['import', 'demo', 'first.json', 'other', 'second.json', '--request', KEY, '--reason', 'commit recovery']
                def invoke(binary, argv):
                    result = subprocess.run([binary, 'workflow', 'catalog', *argv], cwd=job / 'cwd', env=env,
                                            pass_fds=fds, capture_output=True, timeout=30)
                    log.write(f'{point} {argv[0]} status={result.returncode} stdout={result.stdout[:4096]!r} stderr={result.stderr[:4096]!r}\n')
                    log.flush()
                    assert result.returncode == 0, (point, argv, result.stdout[:4096], result.stderr[:4096])
                    return result.stdout
                def state():
                    db = job / 'store' / 'catalog.sqlite'
                    with sqlite3.connect(db.as_uri() + '?mode=ro', uri=True) as con:
                        tables = con.execute("SELECT name FROM sqlite_master WHERE type='table' ORDER BY name").fetchall()
                        rows = {}
                        for (name,) in tables:
                            quoted = '"' + name.replace('"', '""') + '"'
                            rows[name] = sorted(con.execute('SELECT * FROM ' + quoted).fetchall(), key=repr)
                        return rows, {p.name: p.read_bytes() for p in (job / 'config').iterdir() if p.is_file()}
                invoke(normal, ['init'])
                old = state()
                if point == 'control':
                    receipt = json.loads(invoke(normal, args))
                else:
                    sr, sw = os.pipe()
                    cr, cw = os.pipe()
                    for fd in (sr, sw, cr, cw):
                        stack.callback(os.close, fd)
                    safe = tuple(fcntl.fcntl(fd, fcntl.F_DUPFD, 20) for fd in fds)
                    sw2, cr2 = (fcntl.fcntl(fd, fcntl.F_DUPFD, 10) for fd in (sw, cr))
                    for fd in (*safe, sw2, cr2):
                        stack.callback(os.close, fd)
                        os.set_inheritable(fd, True)
                    child_env = dict(env, NOKO_CATALOG_DURABILITY_TEST=point)
                    fd_env(child_env, safe)
                    def setup():
                        os.dup2(sw2, 3)
                        os.dup2(cr2, 4)
                    child = subprocess.Popen([probe, 'workflow', 'catalog', *args], cwd=job / 'cwd', env=child_env,
                                             close_fds=False, preexec_fn=setup, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
                    try:
                        os.write(cw, b'NOKODUR1')
                        assert select.select([sr], [], [], 15)[0], (point, 'cut timeout')
                        assert os.read(sr, 2) == b'D\n', point
                        child.kill()
                        out, err = child.communicate(timeout=30)
                        log.write(f'{point} reached status={child.returncode} stdout={out[:4096]!r} stderr={err[:4096]!r}\n')
                        log.flush()
                        assert child.returncode == -signal.SIGKILL
                    finally:
                        if child.poll() is None:
                            child.kill()
                            child.communicate(timeout=15)
                    observed = state()
                    for _ in range(2):
                        invoke(normal, ['list'])
                        assert state() == observed
                    if point != 'apply-after-commit-v1':
                        assert observed == old, point
                    else:
                        assert observed != old
                    receipt = json.loads(invoke(normal, args))
                new = state()
                assert new != old and len(receipt['snapshots']) == 2
                assert invoke(normal, ['export', 'demo']) == PAYLOAD
                assert invoke(normal, ['export', 'other']) == PAYLOAD.replace(b'"demo"', b'"other"')
                assert json.loads(invoke(normal, args)) == receipt
                assert state() == new
                if point == 'apply-after-commit-v1':
                    assert new == observed
        log.write('PASS available cuts\n')
    print('catalog commit recovery: available cuts passed; log:', logpath)
