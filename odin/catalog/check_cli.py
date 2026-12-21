"""Run with: python3 odin/catalog/check_cli.py /absolute/path/to/noko.

The binary must be the actual compiled CLI. Fixtures remain in the private job.
"""
import base64
import json
import os
import sqlite3
from pathlib import Path
import subprocess
import sys
import tempfile
from contextlib import ExitStack
from fixture_fds import fixture_fds, fd_env


def run(binary):
    binary = str(Path(binary).resolve(strict=True))
    with tempfile.TemporaryDirectory(prefix='catalog-cli-', dir=os.environ['TMPDIR']) as directory, ExitStack() as descriptors:
        run_fixture(binary, Path(directory).resolve(), descriptors)


def run_fixture(binary, job, descriptors):
    os.chmod(job, 0o700)
    config, store, project, cwd, home = (job / name for name in ('config', 'store', 'project', 'cwd', 'home'))
    for directory in (config, store, project, cwd, home):
        directory.mkdir(mode=0o700)
    fds = descriptors.enter_context(fixture_fds(job))
    env = {key: os.environ[key] for key in ('PATH', 'TMPDIR') if key in os.environ}
    env.update(HOME=str(home), XDG_CONFIG_HOME=str(home / '.config'),
               )
    fd_env(env, fds)
    first = b'{"format":"noko-local-v1","id":"demo","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"a"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}'
    second = first.replace(b'"text":"a"', b'"text":"changed"')
    (project / 'first.json').write_bytes(first)
    (project / 'second.json').write_bytes(second)
    (project / 'other.json').write_bytes(first.replace(b'"id":"demo"', b'"id":"other"'))
    for fixture in project.iterdir():
        os.chmod(fixture, 0o600)
    def call(*args, success=True):
        result = subprocess.run([binary, 'workflow', 'catalog', *args], cwd=cwd, env=env, pass_fds=fds, capture_output=True, timeout=30)
        if (result.returncode == 0) != success:
            raise AssertionError((args, result.returncode, result.stdout, result.stderr))
        return result.stdout
    def obj(*args):
        output = call(*args)
        try:
            return json.loads(output)
        except json.JSONDecodeError as error:
            raise AssertionError((args, 'invalid JSON output', output)) from error
    def key(n):
        return f'{n:032x}'
    def change(verb, *args, n):
        return obj(verb, *args, '--request', key(n), '--reason', 'smoke')
    call('init')
    # Each rejected descriptor must fail before it can modify the catalog.
    bad_file = job / 'not-a-directory'
    bad_file.write_bytes(b'')
    file_fd = os.open(bad_file, os.O_RDONLY | os.O_NOFOLLOW)
    descriptors.callback(os.close, file_fd)
    bad_dir = job / 'wrong-mode'
    bad_dir.mkdir(mode=0o755)
    os.chmod(bad_dir, 0o755)
    mode_fd = os.open(bad_dir, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    descriptors.callback(os.close, mode_fd)
    for index, name in enumerate(('CONFIG', 'STORE', 'PROJECT')):
        key_name = 'NOKO_CATALOG_' + name
        args = ('import', 'invalid', 'first.json', '--request', key(99), '--reason', 'negative')
        for bad_fd in (file_fd, mode_fd):
            bad_env = dict(env, **{key_name + '_FD': str(bad_fd)})
            result = subprocess.run([binary, 'workflow', 'catalog', *args], cwd=cwd,
                                    env=bad_env, pass_fds=(*fds, bad_fd), capture_output=True, timeout=30)
            assert result.returncode != 0, (name, bad_fd, result.stdout, result.stderr)
        bad_env = dict(env, **{key_name: str((config, store, project)[index])})
        result = subprocess.run([binary, 'workflow', 'catalog', *args], cwd=cwd,
                                env=bad_env, pass_fds=fds, capture_output=True, timeout=30)
        assert result.returncode != 0, (name, result.stdout, result.stderr)
    call('init', success=False)
    r1 = change('import', 'demo', 'first.json', n=1)
    s1 = r1['snapshots'][0]
    other = change('import', 'other', 'other.json', n=5)['snapshots'][0]
    # Compare logical SQLite contents, including counters and receipts, across
    # rejected operations; filesystem metadata and WAL layout may change.
    def database_state():
        databases = [p for p in store.iterdir() if p.is_file() and p.read_bytes()[:16] == b'SQLite format 3\x00']
        assert len(databases) == 1, databases
        with sqlite3.connect(f'file:{databases[0]}?mode=ro', uri=True) as db:
            tables = db.execute("SELECT name FROM sqlite_master WHERE type='table' ORDER BY name").fetchall()
            return [(name, db.execute('SELECT * FROM "' + name.replace('"', '""') + '" ORDER BY rowid').fetchall()) for (name,) in tables]
    os.mkfifo(project / 'unwritten', 0o600)
    before = database_state()
    for args in [
        ('import', 'new', 'first.json', 'last', 'unwritten', '--request', key(20), '--reason', 'fifo'),
        ('update', 'demo', 'unwritten', '--expected', s1, '--request', key(21), '--reason', 'fifo'),
    ]:
        result = subprocess.run([binary, 'workflow', 'catalog', *args], cwd=cwd, env=env, pass_fds=fds, capture_output=True, timeout=5)
        assert result.returncode == 1 and b'Invalid_Input_File' in result.stderr, (args, result.returncode, result.stdout, result.stderr)
        assert database_state() == before
    assert obj('receipt', key(1)) == r1
    # Replay the original request, change its reason, then replay it again.
    original = ('import', 'demo', 'first.json', '--request', key(1), '--reason', 'smoke')
    assert obj(*original) == r1
    mutated = (*original[:-1], 'changed')
    before_mutation = database_state()
    rejected = subprocess.run([binary, 'workflow', 'catalog', *mutated], cwd=cwd,
                              env=env, pass_fds=fds, capture_output=True, timeout=30)
    assert rejected.returncode == 1 and b'Request_Conflict' in rejected.stderr, (rejected.returncode, rejected.stdout, rejected.stderr)
    assert rejected.stdout == b'' and database_state() == before_mutation
    assert obj(*original) == r1 and database_state() == before_mutation
    assert any(e['id'] == 'demo' for e in obj('list')['entries'])
    assert len(obj('versions', 'demo')['entries']) == 1
    assert obj('show', 'demo')['snapshot'] == s1
    assert call('inspect', 'demo')
    assert call('validate', 'demo').strip() == b'valid'
    assert call('export', 'demo') == first
    r2 = change('update', 'demo', 'second.json', '--expected', s1, n=2)
    s2 = r2['snapshots'][0]
    change('delete', 'other', '--expected', other, n=6)
    # Admission must use the retained catalog bytes and reject an old head.
    (project / 'first.json').unlink()
    (project / 'second.json').unlink()
    before_stale = database_state()
    stale = subprocess.run([binary, 'workflow', 'catalog', 'run', 'demo', '--expected', s1],
                           cwd=cwd, env=env, pass_fds=fds, capture_output=True, timeout=30)
    assert stale.returncode == 1 and b"Conflict" in stale.stderr, (stale.returncode, stale.stdout, stale.stderr)
    assert stale.stdout == b'' and database_state() == before_stale
    assert obj('show', 'demo')['snapshot'] == s2
    assert call('run', 'demo', '--expected', s2).strip() == b'changed'
    comparison = obj('compare', 'demo', s1, s2)
    p, s = comparison['prefix'], comparison['suffix']
    removed = base64.b64decode(comparison['removed'], validate=True)
    inserted = base64.b64decode(comparison['inserted'], validate=True)
    assert first[:p] == second[:p]
    assert first[len(first)-s:] == second[len(second)-s:] if s else True
    assert p == min(len(first), len(second)) or first[p] != second[p]
    assert p + s == min(len(first), len(second)) or first[len(first)-s-1] != second[len(second)-s-1]
    assert removed == first[p:len(first)-s if s else len(first)]
    assert first[:p] + inserted + (first[-s:] if s else b'') == second
    assert call('export', 'demo') == second
    assert len(obj('versions', 'demo')['entries']) == 2
    delete_receipt = change('delete', 'demo', '--expected', s2, n=3)
    deleted = delete_receipt['snapshots'][0]
    assert change('delete', 'demo', '--expected', s2, n=3) == delete_receipt
    assert len(obj('versions', 'demo')['entries']) == 3
    call('export', 'demo', success=False)
    restored = change('restore', 'demo', s1, '--expected', deleted, n=4)['snapshots'][0]
    assert obj('show', 'demo')['snapshot'] == restored
    assert call('export', 'demo') == first
    for args in [('import',), ('list', '--limit', '0'), ('receipt', 'bad'), ('show', 'demo', 'bad'), ('restore', 'demo')]:
        call(*args, success=False)
    check_inputs(call, obj, change, key, project, database_state)
    print('catalog CLI smoke passed')


def check_inputs(call, obj, change, key, project, database_state):
    """Explicit --param and --allow-dependency on every content verb, with refusals leaving the catalog unchanged."""
    plan = (b'{"format":"noko-plan-1","id":"typed","entryStepId":"s","parameters":[{"name":"p","type":"text"}],'
            b'"nodes":[{"id":"n","kind":"literal","text":{"param":"p"}}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}')
    (project / 'typed.json').write_bytes(plan)
    os.chmod(project / 'typed.json', 0o600)
    value = 'héllo=x'
    # A missing binding refuses registration and leaves no rows or receipt.
    before = database_state()
    call('import', 'typed', 'typed.json', '--request', key(40), '--reason', 'inputs', success=False)
    assert database_state() == before
    # Unknown, duplicate and malformed pairs and a surplus permission refuse the same way.
    for extra in (('--param', 'q=1'), ('--param', 'p=a', '--param', 'p=b'), ('--param', 'p'), ('--param', '=a'),
                  ('--param', 'p=a', '--allow-dependency', 'unused'), ('--allow-dependency', 'unused', '--param', 'p= ')):
        call('import', 'typed', 'typed.json', *extra, '--request', key(41), '--reason', 'inputs', success=False)
        assert database_state() == before, extra
    registered = change('import', 'typed', 'typed.json', '--param', 'p=' + value, n=42)['snapshots'][0]
    # The same request with other inputs conflicts. The exact retry returns the receipt.
    call('import', 'typed', 'typed.json', '--param', 'p=other', '--request', key(42), '--reason', 'smoke', success=False)
    assert obj('import', 'typed', 'typed.json', '--param', 'p=' + value, '--request', key(42), '--reason', 'smoke')['snapshots'][0] == registered
    # Reads need the same inputs again and never change the catalog.
    before = database_state()
    call('show', 'typed', success=False)
    call('inspect', 'typed', success=False)
    call('validate', 'typed', '--param', 'p=changed', success=False)
    call('run', 'typed', '--expected', registered, '--param', 'p=changed', success=False)
    call('run', 'typed', '--expected', registered, '--param', 'p=' + value, '--allow-dependency', 'unused', success=False)
    for verb in ('show', 'inspect', 'validate'):
        call(verb, 'typed', '--param', 'p=' + value)
    assert obj('show', 'typed', '--param', 'p=' + value)['snapshot'] == registered
    assert call('export', 'typed', '--param', 'p=' + value) == plan
    assert call('run', 'typed', '--expected', registered, '--param', 'p=' + value).strip() == value.encode()
    for args in (('list', '--param', 'p=a'), ('versions', 'typed', '--allow-dependency', 'd'), ('receipt', key(42), '--param', 'p=a'),
                 ('compare', 'typed', registered, registered, '--param', 'p=a'), ('init', '--param', 'p=a'),
                 ('compare', 'typed', registered, registered, '--left-param', 'p'),
                 ('compare', 'typed', registered, registered, '--right-allow-dependency'),
                 ('show', 'typed', '--left-param', 'p=a')):
        call(*args, success=False)
    assert database_state() == before


VERBS = ['init', 'import', 'update', 'restore', 'delete', 'list', 'versions', 'show', 'export', 'compare',
         'receipt', 'inspect', 'validate', 'run']
ORDER = ['init', 'import', 'update', 'restore', 'list', 'versions', 'show', 'export', 'compare', 'receipt',
         'inspect', 'validate', 'run', 'delete']
EXAMPLE_PREFIX = '    example: noko workflow catalog '


def advertised_examples(binary):
    """Read the canonical examples back out of the built executable's root help."""
    done = subprocess.run([binary, '--help'], capture_output=True, timeout=30)
    assert done.returncode == 0 and done.stderr == b'', (done.returncode, done.stderr)
    found, current = {}, None
    for line in done.stdout.decode().splitlines():
        if line.startswith('  noko.workflow.catalog.'):
            current = line.split()[0].rsplit('.', 1)[1]
            assert current not in found, current
            found[current] = []
        elif line.startswith('  ') and not line.startswith('    '):
            current = None
        elif current and line.startswith(EXAMPLE_PREFIX):
            found[current].append(line[len(EXAMPLE_PREFIX):])
    return found


def run_examples(binary):
    """Execute every advertised example, alternatives included, against a private fixture."""
    import shlex
    binary = str(Path(binary).resolve(strict=True))
    examples = advertised_examples(binary)
    assert sorted(examples) == sorted(VERBS), sorted(examples)
    for verb, lines in examples.items():
        assert lines and all(shlex.split(line)[0] == verb for line in lines), (verb, lines)
    with tempfile.TemporaryDirectory(prefix='catalog-examples-', dir=os.environ['TMPDIR']) as directory, ExitStack() as descriptors:
        job = Path(directory).resolve()
        os.chmod(job, 0o700)
        config, store, project, cwd, home = (job / name for name in ('config', 'store', 'project', 'cwd', 'home'))
        for path in (config, store, project, cwd, home):
            path.mkdir(mode=0o700)
        fds = descriptors.enter_context(fixture_fds(job))
        env = {key: os.environ[key] for key in ('PATH', 'TMPDIR') if key in os.environ}
        env.update(HOME=str(home), XDG_CONFIG_HOME=str(home / '.config'))
        fd_env(env, fds)
        first = b'{"format":"noko-local-v1","id":"demo","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"a"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}'
        second = first.replace(b'"text":"a"', b'"text":"changed"')
        (project / 'first.json').write_bytes(first)
        (project / 'second.json').write_bytes(second)
        for fixture in project.iterdir():
            os.chmod(fixture, 0o600)

        def database_state():
            databases = [p for p in store.iterdir() if p.is_file() and p.read_bytes()[:16] == b'SQLite format 3\x00']
            assert len(databases) == 1, databases
            with sqlite3.connect(f'file:{databases[0]}?mode=ro', uri=True) as db:
                names = [n for (n,) in db.execute("SELECT name FROM sqlite_master WHERE type='table' ORDER BY name")]
                return [(n, db.execute('SELECT * FROM "' + n.replace('"', '""') + '" ORDER BY rowid').fetchall()) for n in names]

        values = {'$HEAD': '', '$OLD': '', '$KEY': '', '$FILE': ''}
        counter = [0]
        first_key = []

        def execute(line, verb):
            if verb in ('import', 'update', 'restore', 'delete'):
                counter[0] += 1
                values['$KEY'] = f'{counter[0]:032x}'
            elif verb == 'receipt':
                values['$KEY'] = first_key[0]
            values['$FILE'] = 'second.json' if verb == 'update' else 'first.json'
            argv = [values.get(token, token) for token in shlex.split(line)]
            result = subprocess.run([binary, 'workflow', 'catalog', *argv], cwd=cwd, env=env, pass_fds=fds,
                                    capture_output=True, timeout=30)
            assert result.returncode == 0, (line, result.returncode, result.stdout, result.stderr)
            assert result.stderr == b'', (line, result.stderr)
            return result.stdout

        for verb in ORDER:
            for line in examples[verb]:
                reads = verb in ('list', 'versions', 'show', 'export', 'compare', 'receipt', 'inspect', 'validate')
                before = database_state() if reads else None
                output = execute(line, verb)
                if reads:
                    assert database_state() == before, ('read example changed the catalog', line)
                if verb in ('import', 'update', 'restore', 'delete'):
                    snapshot = json.loads(output)['snapshots'][0]
                    if verb == 'import':
                        first_key.append(values['$KEY'])
                        values['$HEAD'] = snapshot
                    elif verb == 'update':
                        values['$OLD'], values['$HEAD'] = values['$HEAD'], snapshot
                    elif verb == 'restore':
                        head_before_restore = values['$HEAD']
                        values['$HEAD'] = snapshot
                elif verb == 'export':
                    assert output == first, ('export must return the restored source bytes', output)
                elif verb == 'validate':
                    assert output.strip() == b'valid', output
                elif verb == 'run':
                    assert output.strip() == b'a', output
            if verb == 'restore':
                # Later reads compare against the update's snapshot, an earlier non-head.
                values['$OLD'] = head_before_restore
        # Every changing example above succeeded once; the deleted head now refuses its source.
        refused = subprocess.run([binary, 'workflow', 'catalog', 'export', 'demo'], cwd=cwd, env=env, pass_fds=fds,
                                 capture_output=True, timeout=30)
        assert refused.returncode == 1 and refused.stdout == b'', (refused.returncode, refused.stdout)
    print('catalog examples executed')


if __name__ == '__main__':
    if len(sys.argv) != 2:
        raise SystemExit(__doc__)
    run(sys.argv[1])
    run_examples(sys.argv[1])
