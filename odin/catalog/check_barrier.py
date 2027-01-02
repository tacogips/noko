"""Exercise catalog admission through the compiled fanout probe CLI."""
import json
import os
from pathlib import Path
import subprocess
import selectors
import sqlite3
import time
import tempfile
from contextlib import ExitStack
from fixture_fds import fixture_fds, fd_env


FANOUT = (b'{"format":"noko-local-v1","id":"demo","entryStepId":"start",'
          b'"nodes":[{"id":"seed","kind":"literal","text":"go"},'
          b'{"id":"copy","kind":"pass"}],"steps":[{"id":"start","nodeId":"seed"},'
          b'{"id":"each","nodeId":"copy"},{"id":"end","nodeId":"copy"}],'
          b'"transitions":[{"fromStepId":"start","target":{"kind":"fanout",'
          b'"targetStepId":"each","joinStepId":"end","fanoutDecl":'
          b'{"items":["left","right"],"concurrency":2}}}]}')


def run(binary):
    binary = str(Path(binary).resolve(strict=True))
    ordinary = str(Path(binary).with_name('noko').resolve(strict=True))
    with tempfile.TemporaryDirectory(prefix='catalog-barrier-', dir=os.environ['TMPDIR']) as directory, ExitStack() as descriptors:
        job = Path(directory).resolve()
        config, store, project, cwd, home = (job / name for name in ('config', 'store', 'project', 'cwd', 'home'))
        for path in (config, store, project, cwd, home):
            path.mkdir(mode=0o700)
        fds = descriptors.enter_context(fixture_fds(job))
        env = {key: os.environ[key] for key in ('PATH', 'TMPDIR') if key in os.environ}
        env.update(HOME=str(home), XDG_CONFIG_HOME=str(home / '.config'),
                   )
        fd_env(env, fds)
        env['NOKO_CATALOG_TEST_DRIVER'] = 'private-fanout-v1'
        fanout = FANOUT.replace(b'{"id":"copy","kind":"pass"}',
                                b'{"id":"copy","kind":"agent"},{"id":"join","kind":"pass"}').replace(
                                    b'{"id":"end","nodeId":"copy"}', b'{"id":"end","nodeId":"join"}')
        def call(*args, executable=binary):
            result = subprocess.run([executable, 'workflow', 'catalog', *args], cwd=cwd,
                                    env=env, pass_fds=fds, capture_output=True, timeout=30)
            if result.returncode:
                raise AssertionError((args, result.returncode, result.stdout, result.stderr))
            return result.stdout
        call('init')
        with tempfile.NamedTemporaryFile(prefix='fanout-', suffix='.json', dir=project) as fixture:
            fixture.write(fanout)
            fixture.flush()
            fixture_path = Path(fixture.name)
            snapshot = json.loads(call('import', 'demo', Path(fixture.name).name,
                                       '--request', '00000000000000000000000000000001',
                                       '--reason', 'barrier'))['snapshots'][0]
        assert not fixture_path.exists(), fixture_path
        assert call('export', 'demo') == fanout
        detail = json.loads(call('show', 'demo'))
        updated = fanout.replace(b'"left","right"', b'"new-left","new-right"')
        (project / 'updated.json').write_bytes(updated)
        (project / 'other.json').write_bytes(FANOUT.replace(b'"id":"demo"', b'"id":"other"'))
        def change(verb, *args, key):
            executable = binary if verb == 'update' else ordinary
            return json.loads(call(verb, *args, '--request', key, '--reason', 'barrier', executable=executable))
        other = change('import', 'other', 'other.json', key='00000000000000000000000000000002')['snapshots'][0]
        def database_state():
            databases = [p for p in store.iterdir() if p.is_file() and p.read_bytes()[:16] == b'SQLite format 3\x00']
            assert len(databases) == 1, databases
            with sqlite3.connect(f'file:{databases[0]}?mode=ro', uri=True) as db:
                tables = db.execute("SELECT name FROM sqlite_master WHERE type='table' ORDER BY name").fetchall()
                return [(name, db.execute('SELECT * FROM "' + name.replace('"', '""') + '" ORDER BY rowid').fetchall()) for (name,) in tables]

        child = subprocess.Popen([binary, 'workflow', 'catalog', 'run', 'demo', '--expected', snapshot],
                                 cwd=cwd, env=env, pass_fds=fds, stdin=subprocess.PIPE,
                                 stdout=subprocess.PIPE, stderr=subprocess.PIPE, bufsize=0)
        try:
            records = []
            pending = b''
            deadline = time.monotonic() + 8
            with selectors.DefaultSelector() as selector:
                selector.register(child.stderr, selectors.EVENT_READ)
                while b'I' not in records:
                    remaining = deadline - time.monotonic()
                    if remaining <= 0 or not selector.select(remaining):
                        raise AssertionError(('timed out waiting for first issue', records, pending))
                    chunk = os.read(child.stderr.fileno(), 4096)
                    if not chunk:
                        raise AssertionError(('probe exited before first issue', records, pending))
                    pending += chunk
                    while b'\n' in pending:
                        line, pending = pending.split(b'\n', 1)
                        records.append(line)
            # A second admitted process owns an independent shared fence.
            peer = subprocess.Popen([binary, 'workflow', 'catalog', 'run', 'demo', '--expected', snapshot],
                                    cwd=cwd, env=env, pass_fds=fds, stdin=subprocess.PIPE,
                                    stdout=subprocess.PIPE, stderr=subprocess.PIPE, bufsize=0)
            try:
                peer_records = b''
                with selectors.DefaultSelector() as selector:
                    selector.register(peer.stderr, selectors.EVENT_READ)
                    deadline = time.monotonic() + 8
                    while b'\nI\n' not in peer_records:
                        remaining = deadline - time.monotonic()
                        if remaining <= 0 or not selector.select(remaining):
                            raise AssertionError(('second pin timed out', peer_records))
                        chunk = os.read(peer.stderr.fileno(), 4096)
                        if not chunk:
                            raise AssertionError(('second pin exited', peer_records))
                        peer_records += chunk
                protected = database_state()
                simultaneous = subprocess.run(
                    [ordinary, 'workflow', 'catalog', 'delete', 'demo', '--expected', snapshot,
                     '--request', '00000000000000000000000000000007', '--reason', 'barrier'],
                    cwd=cwd, env=env, pass_fds=fds, capture_output=True, timeout=30)
                assert simultaneous.returncode != 0 and b'In_Use' in simultaneous.stderr, (simultaneous.returncode, simultaneous.stdout, simultaneous.stderr)
                assert database_state() == protected
                # Process loss must release only this process's pin.
                peer.terminate()
                peer.communicate(timeout=15)
                assert peer.returncode != 0
            finally:
                if peer.poll() is None:
                    peer.kill()
                    peer.communicate(timeout=15)
                else:
                    peer.wait(timeout=15)
            # Hold a real SQLite write transaction while the CLI attempts a write.
            with sqlite3.connect(str(store / 'catalog.sqlite'), timeout=0) as writer:
                writer.execute('PRAGMA busy_timeout=0')
                writer.execute('BEGIN IMMEDIATE')
                blocked = subprocess.run([binary, 'workflow', 'catalog', 'update', 'demo',
                                          'updated.json', '--expected', snapshot, '--request',
                                          '00000000000000000000000000000006', '--reason', 'barrier'],
                                         cwd=cwd, env=env, pass_fds=fds, capture_output=True, timeout=30)
                assert blocked.returncode != 0 and b'Busy' in blocked.stderr, (blocked.returncode, blocked.stdout, blocked.stderr)
                writer.rollback()
            b2 = change('update', 'demo', 'updated.json', '--expected', snapshot,
                        key='00000000000000000000000000000003')['snapshots'][0]
            new_detail = json.loads(call('show', 'demo'))
            assert new_detail['snapshot'] == b2
            before = database_state()
            delete_args = ('delete', 'demo', '--expected', b2, '--request',
                           '00000000000000000000000000000004', '--reason', 'barrier')
            refused = subprocess.run([ordinary, 'workflow', 'catalog', *delete_args], cwd=cwd,
                                     env=env, pass_fds=fds, capture_output=True, timeout=30)
            assert refused.returncode != 0 and b'In_Use' in refused.stderr, (refused.returncode, refused.stdout, refused.stderr)
            assert database_state() == before
            assert call('export', 'demo') == updated
            stale = subprocess.run([binary, 'workflow', 'catalog', 'run', 'demo', '--expected', snapshot],
                                   cwd=cwd, env=env, pass_fds=fds, capture_output=True, timeout=30)
            assert stale.returncode != 0 and stale.stdout == b'' and b'S ' not in stale.stderr, (stale.stdout, stale.stderr)
            change('delete', 'other', '--expected', other, key='00000000000000000000000000000005')
            child.stdin.write(b'R')
            child.stdin.close()
            child.stdin = None
            output, tail = child.communicate(timeout=15)
            records.extend((pending + tail).splitlines())
            assert child.returncode == 0, (child.returncode, output, records)
            assert records == [
                ('A 1 ' + detail['revision'] + ' ' + detail['instance']).encode(),
                b'S 0 6c656674', b'I', b'S 1 7269676874',
                b'C 1 7269676874', b'C 0 6c656674',
            ], records
            assert output.strip() == b'["left","right"]', output
            next_run = subprocess.run([binary, 'workflow', 'catalog', 'run', 'demo', '--expected', b2],
                                      cwd=cwd, env=env, pass_fds=fds, input=b'R', capture_output=True, timeout=15)
            assert next_run.returncode == 0, (next_run.stdout, next_run.stderr)
            assert next_run.stdout.strip() == b'["new-left","new-right"]', next_run.stdout
            assert next_run.stderr.splitlines() == [
                ('A 2 ' + new_detail['revision'] + ' ' + new_detail['instance']).encode(),
                b'S 0 6e65772d6c656674', b'I', b'S 1 6e65772d7269676874',
                b'C 1 6e65772d7269676874', b'C 0 6e65772d6c656674',
            ], next_run.stderr
            receipt = json.loads(call(*delete_args, executable=ordinary))
            assert json.loads(call(*delete_args, executable=ordinary)) == receipt
            assert len(json.loads(call('versions', 'demo', executable=ordinary))['entries']) == 3
        finally:
            if child.poll() is None:
                child.kill()
                child.communicate()
            else:
                child.wait()
