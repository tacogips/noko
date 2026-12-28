"""Real `noko workflow checkout|create` processes over private synthetic catalogs.

usage: check.py [--only GROUP ...] NOKO [NOKO ...]

Each binary runs the same cases in its own private directory (see
tests/private_scratch.py), below TMPDIR when that is private. The catalog
is initialized and filled through `workflow catalog`. Every copy is compared
with an independent `catalog export` in a new process.
"""
from contextlib import ExitStack
import hashlib
import json
import os
from pathlib import Path
import shutil
import sqlite3
import stat
import struct
import subprocess
import sys

# Every verdict here is an assert. Refused before any setup.
if not __debug__:
    sys.exit('tests/workflow_copy/check.py: assertions are disabled, run without -O')

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / 'odin' / 'catalog'))
from fixture_fds import fixture_fds, fd_env  # noqa: E402
sys.path.append(str(Path(__file__).resolve().parents[1]))
from private_scratch import private_scratch  # noqa: E402

# The whole refusal for an unsafe parent or ancestor.
UNSAFE = ('invalid destination: the parent must be an owned mode 0700 directory without links, '
          'and every directory above it must belong to you or root and not be writable by others')


def definition(identifier, text):
    # Noncanonical spacing, and nested values equal to the root identifier.
    return (f'{{ "format" : "noko-local-v1",\n  "id":  "{identifier}" ,"entryStepId":"one",\n'
            f' "nodes":[{{"id":"one","kind":"literal","text":"{text}"}}],'
            f'"steps":[{{"id":"one","nodeId":"one"}}],"transitions":[] }}\n').encode()


def renamed(source, old, new):
    token = f'"id":  "{old}" ,'.encode()
    assert source.count(token) == 1
    return source.replace(token, f'"id":  "{new}" ,'.encode())


class Fixture:
    def __init__(self, binary, job, descriptors):
        self.binary, self.job = binary, job
        for name in ('config', 'store', 'project', 'work', 'home'):
            (job / name).mkdir(mode=0o700)
        self.work, self.store, self.project = job / 'work', job / 'store', job / 'project'
        self.fds = descriptors.enter_context(fixture_fds(job))
        self.env = {key: os.environ[key] for key in ('PATH', 'TMPDIR') if key in os.environ}
        self.env.update(HOME=str(job / 'home'), XDG_CONFIG_HOME=str(job / 'home' / '.config'))
        fd_env(self.env, self.fds)
        self.key = 0

    def process(self, *args, env=None, **kw):
        kw.setdefault('capture_output', True)
        kw.setdefault('pass_fds', self.fds)
        return subprocess.run([self.binary, *args], cwd=self.work, env=self.env if env is None else env,
                              timeout=PROCESS_LIMIT, **kw)

    def catalog(self, *args):
        result = self.process('workflow', 'catalog', *args)
        assert result.returncode == 0, (args, result.returncode, result.stdout, result.stderr)
        return result.stdout

    def change(self, verb, *args):
        self.key += 1
        out = self.catalog(verb, *args, '--request', f'{self.key:032x}', '--reason', 'fixture')
        return json.loads(out)['snapshots'][0]

    def source(self, name, data):
        path = self.project / name
        path.write_bytes(data)
        os.chmod(path, 0o600)
        return name

    def copy(self, verb, *args, **kw):
        return self.process('workflow', verb, *args, **kw)

    def remnants(self):
        return [p for p in self.job.rglob('.noko-copy-*')]

    def published(self, verb, args, destination, expected, **kw):
        result = self.copy(verb, *args, **kw)
        assert result.returncode == 0, (verb, args, result.returncode, result.stdout, result.stderr)
        assert result.stdout == f'{destination}\n'.encode() and result.stderr == b'', (result.stdout, result.stderr)
        assert sorted(p.name for p in destination.iterdir()) == ['workflow.json']
        assert stat.S_IMODE(destination.stat().st_mode) == 0o700
        assert stat.S_IMODE((destination / 'workflow.json').stat().st_mode) == 0o600
        assert (destination / 'workflow.json').read_bytes() == expected, (verb, args)
        assert self.remnants() == []

    def refused(self, verb, args, message, code=1, env=None, **kw):
        before = tree(self.work)
        result = self.copy(verb, *args, env=env, **kw)
        assert result.returncode == code, (verb, args, result.returncode, result.stdout, result.stderr)
        assert result.stdout == b'', (args, result.stdout)
        assert message.encode() in result.stderr, (args, message, result.stderr)
        assert tree(self.work) == before, (verb, args)


def tree(path):
    out = []
    for p in sorted(path.rglob('*')):
        kind = stat.S_IFMT(p.lstat().st_mode)
        out.append((str(p.relative_to(path)), kind, p.read_bytes() if stat.S_ISREG(p.lstat().st_mode) else None))
    return out


# The bound on one child process. The product's own stall deadline is shorter.
PROCESS_LIMIT = 1800


def reap(children, error):
    """Stops the live children, then drains and waits for each one. A step that fails
    is noted on `error` and never replaces it."""

    def attempt(step, action):
        try:
            action()
        except BaseException as failure:
            error.add_note(f'cleanup {step}: {failure!r}')
            return False
        return True

    def stop(child):
        if child.poll() is None:
            child.kill()

    # Every writer is stopped before any of them is waited for.
    for child in children:
        attempt('kill', lambda: stop(child))
    for child in children:
        if attempt('drain', lambda: child.communicate(timeout=PROCESS_LIMIT)):
            continue
        for pipe in (child.stdout, child.stderr):
            if pipe is not None:
                attempt('close', pipe.close)
        attempt('wait', lambda: child.wait(timeout=PROCESS_LIMIT))


def race(spawn, attempts=4, active=2):
    """Runs `attempts` children, at most `active` at once, and returns their exit
    codes. Every started child has ended when this returns or raises."""
    running, codes, started = [], [], 0
    try:
        while started < attempts or running:
            while started < attempts and len(running) < active:
                running.append(spawn())
                started += 1
            child = running[0]
            child.communicate(timeout=PROCESS_LIMIT)
            codes.append(child.returncode)
            running.pop(0)
    except BaseException as error:
        reap(running, error)
        raise
    return codes


class FakeChild:
    """A child of `check_race`. `fail` lists the communicate calls that raise."""

    def __init__(self, fail=(), ended=False):
        self.fail, self.ended = list(fail), ended
        self.returncode, self.stdout, self.stderr = None, FakePipe(), FakePipe()
        self.calls, self.kills, self.waits = 0, 0, 0
        self.limits = []  # every timeout supplied, also by a call that raises

    def poll(self):
        return 0 if self.ended else None

    def kill(self):
        self.kills += 1
        self.ended = True

    def communicate(self, timeout):
        self.limits.append(timeout)
        self.calls += 1
        if self.calls in self.fail:
            raise subprocess.TimeoutExpired('fake', timeout)
        self.ended, self.returncode = True, 0

    def wait(self, timeout):
        self.limits.append(timeout)
        self.waits += 1
        self.ended, self.returncode = True, -9


class FakePipe:
    closes = 0

    def close(self):
        self.closes += 1


def check_race():
    """Before any binary runs: the bound, and that no failure leaves a writer."""
    started = []

    def spawner(children, failure=None):
        queue = list(children)

        def spawn():
            if not queue:
                raise failure
            child = queue.pop(0)
            started.append(child)
            assert sum(not c.ended for c in started) <= 2, 'more than two active'
            return child
        return spawn

    def settled():
        """Every started child has a result, and no wait was bounded below 1800 s."""
        assert all(c.ended and c.returncode is not None for c in started), 'a child has no result'
        # The floor is written out: it must not follow PROCESS_LIMIT.
        limits = [limit for c in started for limit in c.limits]
        assert limits and all(limit is not None and limit >= 1800 for limit in limits), limits

    def failed(children, failure=None):
        started.clear()
        try:
            race(spawner(children, failure))
        except (OSError, subprocess.TimeoutExpired) as error:
            settled()
            return error
        raise AssertionError('the failure was lost')

    started.clear()
    assert race(spawner([FakeChild() for _ in range(4)])) == [0, 0, 0, 0]
    assert len(started) == 4 and all(c.calls == 1 and c.kills == 0 for c in started)
    settled()
    # The second start fails: the first child is stopped and drained.
    one, refused = FakeChild(), OSError('spawn')
    assert failed([one], refused) is refused
    assert (one.kills, one.calls, one.waits) == (1, 1, 0)
    # The first child times out; the other one is still live.
    one, two = FakeChild(fail=[1]), FakeChild()
    assert isinstance(failed([one, two]), subprocess.TimeoutExpired)
    assert [(c.kills, c.ended) for c in (one, two)] == [(1, True), (1, True)]
    # Its drain fails too: pipes are closed and it is waited for on its own.
    one, two = FakeChild(fail=[1, 2]), FakeChild()
    error = failed([one, two])
    assert (one.waits, one.stdout.closes, one.stderr.closes) == (1, 1, 1) and two.calls == 1
    assert any(note.startswith('cleanup drain') for note in error.__notes__), error.__notes__
    # The first wait, its drain and the fallback wait were each bounded.
    assert len(one.limits) == 3, one.limits
    # A child that already ended is drained and not killed.
    one, two = FakeChild(fail=[1]), FakeChild(ended=True)
    failed([one, two])
    assert two.kills == 0 and two.calls == 1


def usage(f):
    empty = {key: value for key, value in f.env.items() if not key.startswith('NOKO_')}
    cases = [
        ([], 'missing workflow'),
        (['a', 'b'], 'invalid workflow copy arguments'),
        (['a', '-x'], 'invalid workflow copy arguments'),
        (['a', '--'], 'invalid workflow copy arguments'),
        (['a', '--force=yes'], 'invalid workflow copy arguments'),
        (['a', '--source'], 'option requires a value'),
        (['a', '--source', '--force'], 'option value looks like an option'),
        (['a', '--scope', 'both'], 'invalid scope'),
        (['a', '--output', 'json'], 'unsupported option --output'),
    ]
    for flag in ('workflow-definition-dir', 'session-store', 'mutable', 'exclude-mutable'):
        cases.append((['a', f'--{flag}'], f'--{flag} has been removed'))
        cases.append((['a', f'--{flag}=value'], f'--{flag} has been removed'))
    for verb in ('checkout', 'create'):
        for args, message in cases:
            f.refused(verb, args, message, code=2, env=empty)
        f.refused(verb, ['a'], 'catalog configuration is unavailable', env=empty)
        for name in ('', '.', '..', 'a/b'):
            f.refused(verb, [name], 'invalid workflow name', env=empty)


def lifecycle(f):
    one = definition('one', 'first')
    two = definition('one', 'second, a longer text')
    other = definition('longer.identifier_2-x', 'other')
    f.catalog('init')
    s1 = f.change('import', 'one', f.source('one.json', one))
    f.change('import', 'longer.identifier_2-x', f.source('other.json', other))
    (f.project / 'one.json').unlink()
    (f.project / 'other.json').unlink()
    assert f.catalog('export', 'one') == one
    history = f.catalog('versions', 'one')
    work = f.work

    f.published('checkout', ['copy', '--source', 'one', '--destination', 'checked-out'], work / 'checked-out', one)
    f.published('create', ['newname', '--source', 'one', '--destination', 'created'], work / 'created',
                renamed(one, 'one', 'newname'))
    f.published('create', ['one'], work / 'one', one)
    f.published('checkout', ['alias-a', '--from', 'one', '--dest', 'a1', '--yes'], work / 'a1', one)
    f.published('checkout', ['alias-b', '--source', 'absent', '--source=one', '--to', 'unused', '--destination', 'a2'],
                work / 'a2', one)
    assert not (work / 'unused').exists()
    f.published('create', ['a3', '--from=one', f'--to={work}/a3', '--scope=project'], work / 'a3',
                renamed(one, 'one', 'a3'))
    f.published('checkout', ['one', '--destination', 'deep/er/out', '--scope', 'auto'], work / 'deep' / 'er' / 'out', one)
    f.published('checkout', ['longer.identifier_2-x'], work / 'longer.identifier_2-x', other)
    for name in ('z', 'n' * 128):
        f.published('create', [name, '--source', 'longer.identifier_2-x'], work / name,
                    renamed(other, 'longer.identifier_2-x', name))
    for flag in ('--overwrite', '--force', '-f'):
        f.published('checkout', ['one', flag], work / 'one', one)
    # The last repeated scope and destination win.
    f.published('checkout', ['one', '--scope', 'user', '--scope', 'auto', '--destination', 'first-destination',
                             '--destination', 'last-destination'], work / 'last-destination', one)
    assert not (work / 'first-destination').exists()
    f.refused('checkout', ['one', '--scope', 'auto', '--scope', 'user', '-f'], "unsupported scope 'user'")
    assert f.catalog('versions', 'one') == history

    # No copy is registered until a separate explicit import.
    missing = f.process('workflow', 'catalog', 'show', 'newname')
    assert missing.returncode == 1, missing
    f.change('import', 'newname', f.source('newname.json', (work / 'created' / 'workflow.json').read_bytes()))
    assert f.catalog('inspect', 'newname')

    for verb in ('checkout', 'create'):
        f.refused(verb, ['one'], 'destination already exists; use --overwrite')
        f.refused(verb, ['one', '--yes'], 'destination already exists; use --overwrite')
    f.refused('checkout', ['nope'], "unknown workflow 'nope'")
    f.refused('checkout', ['x', '--source', ''], "unknown workflow ''")
    f.refused('create', ['bad name', '--source', 'one'], 'invalid workflow name')
    f.refused('checkout', ['one', '--scope', 'user', '-f'], "unsupported scope 'user'")
    for bad in ('', '..', 'a//b', 'a/', './a', 'a/../b'):
        f.refused('checkout', ['one', '--destination', bad], 'invalid destination')
    unbound = {key: value for key, value in f.env.items() if key != 'NOKO_CATALOG_PROJECT_FD'}
    f.refused('checkout', ['one', '--scope', 'project', '-f'], 'requires a catalog project binding', env=unbound)

    # Force replaces only a complete export of a verified revision.
    s2 = f.change('update', 'one', f.source('two.json', two), '--expected', s1)
    f.refused('checkout', ['copy', '--source', 'one', '--destination', 'checked-out'], 'destination already exists')
    f.published('checkout', ['one', '--destination', 'checked-out', '--overwrite'], work / 'checked-out', two)
    s3 = f.change('restore', 'one', s1, '--expected', s2)
    f.published('checkout', ['one', '--destination', 'checked-out', '-f'], work / 'checked-out', one)
    f.published('create', ['newname', '--source', 'one', '--destination', 'created', '-f'], work / 'created',
                renamed(one, 'one', 'newname'))
    f.refused('create', ['another', '--source', 'one', '--destination', 'checked-out', '-f'],
              'destination is not an owned workflow bundle')
    stale = work / 'checked-out' / 'stale'
    stale.write_bytes(b'unrelated')
    f.refused('checkout', ['one', '--destination', 'checked-out', '--force'], 'destination is not an owned workflow bundle')
    assert stale.read_bytes() == b'unrelated'
    stale.unlink()
    (work / 'checked-out' / 'workflow.json').write_bytes(one + b' ')
    f.refused('checkout', ['one', '--destination', 'checked-out', '--force'], 'destination is not an owned workflow bundle')

    # Links, unsafe modes and catalog storage.
    (work / 'link').symlink_to(work / 'a1')
    f.refused('checkout', ['one', '--destination', 'link', '-f'], 'destination is not an owned workflow bundle')
    f.refused('checkout', ['one', '--destination', 'link/out'], 'invalid destination')
    (work / 'shared').mkdir(mode=0o755)
    os.chmod(work / 'shared', 0o755)
    f.refused('checkout', ['one', '--destination', 'shared/out'], 'invalid destination')
    for inside in (f.store / 'out', f.job / 'config' / 'out'):
        f.refused('checkout', ['one', '--destination', str(inside)], 'invalid destination')
        assert not inside.exists()
    # The catalog directories themselves are never a destination, even with force.
    for directory in (f.store, f.job / 'config'):
        before = sorted(p.name for p in directory.iterdir())
        f.refused('checkout', ['one', '--destination', str(directory), '-f'], 'invalid destination')
        assert sorted(p.name for p in directory.iterdir()) == before
    assert f.catalog('export', 'one') == one

    # A closed stdout is a reported failure after a confirmed publication.
    read_end, write_end = os.pipe()
    os.close(read_end)
    try:
        result = f.copy('checkout', 'one', '--destination', 'silent', capture_output=False,
                        stdout=write_end, stderr=subprocess.PIPE)
    finally:
        os.close(write_end)
    assert result.returncode == 1 and b'reporting failed' in result.stderr, result
    assert (work / 'silent' / 'workflow.json').read_bytes() == one

    # A full stdout with a reader that never reads ends in a bounded failure
    # (30 s) and the published tree stays.
    read_end, write_end = os.pipe()
    try:
        os.set_blocking(write_end, False)
        for size in (4096, 1):
            try:
                while True:
                    os.write(write_end, b'x' * size)
            except BlockingIOError:
                pass
        result = f.copy('checkout', 'one', '--destination', 'stalled', capture_output=False,
                        stdout=write_end, stderr=subprocess.PIPE)
    finally:
        os.close(read_end)
        os.close(write_end)
    assert result.returncode == 1 and b'reporting failed' in result.stderr, result
    assert (work / 'stalled' / 'workflow.json').read_bytes() == one

    # Competing creators leave one complete tree.
    codes = race(lambda: subprocess.Popen(
        [f.binary, 'workflow', 'checkout', 'one', '--destination', 'raced'], cwd=work,
        env=f.env, pass_fds=f.fds, stdout=subprocess.PIPE, stderr=subprocess.PIPE))
    assert codes.count(0) == 1 and sorted(codes) == [0, 1, 1, 1], codes
    assert (work / 'raced' / 'workflow.json').read_bytes() == one and f.remnants() == []

    f.change('delete', 'one', '--expected', s3)
    for verb in ('checkout', 'create'):
        f.refused(verb, ['one', '-f'], "unknown workflow 'one'")
    assert (work / 'one' / 'workflow.json').read_bytes() == one

    # Existing routes still answer.
    assert f.process('--help').returncode == 0
    assert f.process('workflow', 'catalog', '--help').returncode == 0


def ancestor(f):
    """A private parent is not enough: others must not be able to write above it."""
    one = definition('one', 'first')
    f.catalog('init')
    f.change('import', 'one', f.source('one.json', one))
    shared = f.work / 'shared'
    shared.mkdir(mode=0o700)
    (shared / 'parent').mkdir(mode=0o700)
    os.chmod(shared / 'parent', 0o700)
    os.chmod(shared, 0o777)
    before = tree(f.work)
    result = f.copy('checkout', 'one', '--destination', 'shared/parent/out')
    assert result.returncode == 1 and result.stdout == b'', (result.returncode, result.stdout, result.stderr)
    assert result.stderr == UNSAFE.encode() + b'\n', result.stderr
    assert tree(f.work) == before and f.remnants() == []
    os.chmod(shared, 0o755)
    f.published('checkout', ['one', '--destination', 'shared/parent/out'], shared / 'parent' / 'out', one)


def gaps(f):
    """States without durable support are refused at registration. Not ports."""
    f.catalog('init')
    count = 0
    legacy = definition('one', 'x').replace(b'"id":  "one" ,', b'"workflowId": "one" ,')
    payload = definition('one', 'x').replace(b'"kind":"literal","text":"x"', b'"nodeFile":"nodes/one.json"')
    for name, data in (('legacy.json', legacy), ('payload.json', payload)):
        result = f.process('workflow', 'catalog', 'import', 'one', f.source(name, data),
                           '--request', f'{count + 1:032x}', '--reason', 'gap')
        assert result.returncode == 1, (name, result)
        f.refused('create', ['copy', '--source', 'one'], "unknown workflow 'one'")
        count += 1
    print(f'explicit gap refusals={count}')


def corrupt(f):
    f.catalog('init')
    f.change('import', 'one', f.source('one.json', definition('one', 'first')))
    databases = [p for p in f.store.iterdir() if p.is_file() and p.read_bytes()[:16] == b'SQLite format 3\x00']
    assert len(databases) == 1, databases
    db = sqlite3.connect(databases[0])
    try:
        with db:
            changed = db.execute("UPDATE content SET bytes=CAST(replace(bytes,'first','FIRST') AS BLOB) WHERE id='one'")
            assert changed.rowcount == 1
    finally:
        db.close()
    f.refused('checkout', ['one'], 'Damaged_Snapshot')
    assert not (f.work / 'one').exists()


# A fixture map is independent of both the catalog inventory and the publisher.
# None denotes a directory. The empty path denotes the exported root itself.
def snapshot_tree(root):
    result = {}

    def visit(path, name):
        info = path.lstat()
        mode = stat.S_IMODE(info.st_mode)
        if stat.S_ISDIR(info.st_mode):
            result[name] = (mode, None)
            for child in path.iterdir():
                visit(child, f'{name}/{child.name}' if name else child.name)
        elif stat.S_ISREG(info.st_mode):
            result[name] = (mode, path.read_bytes())
        else:
            result[name] = (mode, stat.S_IFMT(info.st_mode))

    visit(root, '')
    return result


def materialize(root, expected):
    for name, (mode, data) in sorted(expected.items()):
        p = root / name
        if data is None:
            p.mkdir(mode=mode)
        else:
            p.write_bytes(data)
        p.chmod(mode)


def compare_bundle(root, expected):
    actual = snapshot_tree(root)
    missing = sorted(expected.keys() - actual.keys())
    extra = sorted(actual.keys() - expected.keys())
    changed = sorted(key for key in expected.keys() & actual.keys() if expected[key] != actual[key])
    assert not (extra or changed), f'bundle mismatch: extra {extra}, changed {changed}'
    assert not missing, 'bundle mismatch: missing ' + ', '.join(missing)


def bundle_body(expected):
    entries = []
    for name in sorted(expected.keys() - {''}):
        mode, data = expected[name]
        path = name.encode('ascii')
        row = struct.pack('>I', len(path)) + path
        if data is None:
            row += struct.pack('>BBI', 2, 0, 0)
        else:
            row += (struct.pack('>BBI', 1, int(bool(mode & 0o100)), len(data))
                    + hashlib.sha256(data).digest() + data)
        entries.append(row)
    return b'noko-bundle-1' + struct.pack('>I', len(entries)) + b''.join(entries)


def bundle_show(f, identifier, expected):
    shown = json.loads(f.catalog('show', identifier))
    assert shown['revision'] == hashlib.sha256(bundle_body(expected)).hexdigest(), shown
    return shown


def bundle_publish(f, verb, identifier, result, dest, expected, *options, **kw):
    reply = f.copy(verb, result, '--source', identifier, '--destination', str(dest), *options, **kw)
    assert (reply.returncode, reply.stdout, reply.stderr) == (0, f'{dest}\n'.encode(), b''), reply
    print('published bundle for exact inventory comparison', flush=True)
    compare_bundle(dest, expected)
    assert f.remnants() == []


def bundle_fixture(identifier, payload_path=None, prompt='quote " slash \\ line\n日本語'):
    root = definition(identifier, 'first')
    entries = {
        '': (0o700, None), '.hidden': (0o600, b''), 'app..data': (0o600, b'\x00\xff'),
        'a': (0o700, None), 'a.txt': (0o600, b'ordering'), 'a/x': (0o600, b'child'),
        'bin': (0o700, None), 'bin/program': (0o700, b'\0x'), 'empty': (0o700, None),
        'context': (0o700, None), 'context/nested': (0o700, None),
        'context/nested/input': (0o600, identifier.encode()),
        'z': (0o700, None), 'z/sub': (0o700, None), 'z/sub/asset.bin': (0o600, b'last\0'),
    }
    for n in range(8):
        entries[f'context/{n}'] = (0o600, bytes([n]))
    if payload_path is not None:
        node_id = 'worker' if Path(payload_path).stem.startswith('worker') else 'one'
        reference = json.dumps({'id': node_id, 'nodeFile': payload_path}, separators=(',', ':')).encode()
        root = root.replace(b'{"id":"one","kind":"literal","text":"first"}', reference)
        root = root.replace(b'"nodeId":"one"', f'"nodeId":"{node_id}"'.encode())
        parent = payload_path.split('/')[0]
        entries[parent] = (0o700, None)
        node = {'id': node_id, 'kind': 'literal', 'promptTemplateFile': 'prompt'}
        entries[payload_path] = (0o600, json.dumps(node, separators=(',', ':')).encode())
        entries['prompt'] = (0o600, prompt.encode())
        if parent != 'nodes':
            entries['nodes'] = (0o700, None)
            entries[f'nodes/{node_id}.json'] = (0o600, b'occupied')
        if parent.endswith('-1'):
            entries['.noko-exported-payloads'] = (0o700, None)
            entries[f'.noko-exported-payloads/{node_id}.json'] = (0o600, b'occupied again')
            entries[f'{parent}/{node_id.capitalize()}.json'] = (0o600, b'case-fold collision')
    entries['workflow.json'] = (0o600, root)
    return entries


def run_literal(f, root, expected_text, payload_path=None):
    source = root / 'workflow.json'
    if payload_path is not None:
        workflow = json.loads(source.read_bytes())
        node_id = 'worker' if Path(payload_path).stem.startswith('worker') else 'one'
        assert workflow['nodes'] == [{'id': node_id, 'nodeFile': payload_path}], workflow
        assert workflow['steps'] == [{'id': 'one', 'nodeId': node_id}], workflow
        node = json.loads((root / payload_path).read_bytes())
        assert node == {'id': node_id, 'kind': 'literal', 'promptTemplateFile': 'prompt'}, node
        text = (root / node['promptTemplateFile']).read_text()
        workflow['nodes'] = [{'id': node['id'], 'kind': node['kind'], 'text': text}]
        source = f.work / 'literal-projection.json'
        source.write_text(json.dumps(workflow))
    result = f.process('run', str(source))
    assert (result.returncode, result.stdout, result.stderr) == (0, expected_text.encode() + b'\n', b''), result


def bundle_asset(f):
    # M5 uses this same fixture and oracle. A dropped final entry leaves a
    # valid tree and must survive all the way to successful publication.
    expected = bundle_fixture('one', '.noko-exported-payloads-1/one-1.json')
    f.catalog('init')
    source = f.project / 'source'
    materialize(source, expected)
    f.change('import', 'one', 'source')
    shutil.rmtree(source)
    bundle_publish(f, 'checkout', 'one', 'copy', f.work / 'checked', expected)


def bundles(f):
    bundle_asset(f)
    prompt = 'quote " slash \\ line\n日本語'
    cases = (
        ('standalone', None, 'first'),
        ('nodes-payload', 'nodes/worker.json', prompt),
        ('alternate-payload', '.noko-exported-payloads/worker.json', prompt),
        ('numbered-payload', '.noko-exported-payloads-1/worker-1.json', prompt),
    )
    for identifier, payload, text in cases:
        expected = bundle_fixture(identifier, payload, text)
        source = f.project / 'source'
        materialize(source, expected)
        run_literal(f, source, text, payload)
        s1 = f.change('import', identifier, 'source')
        original = bundle_show(f, identifier, expected)
        shutil.rmtree(source)
        history = f.catalog('versions', identifier)
        for n, (verb, output_id) in enumerate((('checkout', identifier), ('create', identifier), ('create', 'renamed'))):
            output = dict(expected)
            if output_id != identifier:
                output['workflow.json'] = (0o600, renamed(expected['workflow.json'][1], identifier, output_id))
            with ExitStack() as local:
                job = f.job / f'reimport-{identifier}-{n}'
                job.mkdir(mode=0o700)
                reimport = Fixture(f.binary, job, local)
                copied = reimport.project / 'copied'
                bundle_publish(f, verb, identifier, 'copy' if verb == 'checkout' else output_id, copied, output)
                assert f.catalog('versions', identifier) == history
                missing = f.process('workflow', 'catalog', 'show', 'renamed')
                assert missing.returncode == 1 and missing.stdout == b'', missing
                reimport.catalog('init')
                snap = reimport.change('import', output_id, 'copied')
                shown = bundle_show(reimport, output_id, output)
                if output_id == identifier:
                    assert (shown['revision'], shown['instance']) == (original['revision'], original['instance'])
                refused = reimport.process('workflow', 'catalog', 'run', output_id, '--expected', snap)
                assert (refused.returncode, refused.stdout, refused.stderr) == (1, b'', b'Unsupported\n'), refused
                if output_id != identifier:
                    repeat = reimport.change('update', output_id, 'copied', '--expected', snap)
                    again = bundle_show(reimport, output_id, output)
                    assert repeat != snap and again['instance'] == shown['instance']
                shutil.rmtree(copied)
                checked = reimport.work / 'checkout'
                bundle_publish(reimport, 'checkout', output_id, output_id, checked, output)
                run_literal(reimport, checked, text, payload)

        if payload and identifier == 'numbered-payload':
            dest = f.work / 'history'
            bundle_publish(f, 'checkout', identifier, 'copy', dest, expected)
            # An asset-only update keeps workflow.json exactly identical.
            second = dict(expected, prompt=(0o600, b'second prompt'))
            materialize(source, second)
            s2 = f.change('update', identifier, 'source', '--expected', s1)
            shutil.rmtree(source)
            bundle_publish(f, 'checkout', identifier, 'copy', dest, second, '-f')
            run_literal(f, dest, 'second prompt', payload)
            third = dict(second)
            del third['empty']
            third['new-empty'] = (0o700, None)
            materialize(source, third)
            s3 = f.change('update', identifier, 'source', '--expected', s2)
            shutil.rmtree(source)
            bundle_publish(f, 'checkout', identifier, 'copy', dest, third, '-f')
            restored = f.change('restore', identifier, s1, '--expected', s3)
            bundle_publish(f, 'checkout', identifier, 'copy', dest, expected, '-f')
            bundle_publish(f, 'checkout', identifier, 'copy', dest, expected, '-f')
            denied = f.process('workflow', 'catalog', 'run', identifier, '--expected', s1)
            assert denied.returncode == 1 and denied.stdout == b'' and b'Conflict' in denied.stderr, denied

            for name, substitute in (
                ('empty', {}),
                ('z/sub/asset.bin', {}),
                ('z/sub/asset.bin', {'z/sub/asset.bin': (0o700, expected['z/sub/asset.bin'][1])}),
                (payload, {payload: (0o600, b'changed')}),
                ('prompt', {'prompt': second['prompt'], 'new-empty': (0o700, None)}),
                ('a.txt', {'a.txt': expected['a.txt'], 'extra': (0o600, b'foreign')}),
            ):
                shutil.rmtree(dest)
                different = dict(expected)
                del different[name]
                different.update(substitute)
                materialize(dest, different)
                f.refused('checkout', [identifier, '--dest', 'history', '-f'], 'not an owned workflow')
                compare_bundle(dest, different)
            for hard in (False, True):
                shutil.rmtree(dest)
                materialize(dest, expected)
                asset = dest / 'z/sub/asset.bin'
                asset.unlink()
                outside = f.work / 'sentinel'
                outside.write_bytes(expected['z/sub/asset.bin'][1])
                outside.chmod(0o600)
                os.link(outside, asset) if hard else asset.symlink_to(outside)
                different = snapshot_tree(dest)
                f.refused('checkout', [identifier, '--dest', 'history', '-f'], 'not an owned workflow')
                assert snapshot_tree(dest) == different and outside.read_bytes() == expected['z/sub/asset.bin'][1]
            deactivated = f.process('workflow', 'deactivate', identifier)
            assert deactivated.returncode == 0, deactivated
            f.refused('checkout', [identifier, '--dest', 'inactive'], 'Inactive')
            activated = f.process('workflow', 'activate', identifier)
            assert activated.returncode == 0, activated
            f.change('delete', identifier, '--expected', restored)
            f.refused('checkout', [identifier, '--dest', 'deleted'], 'unknown workflow')

    # A command's nested context is exported as inert data.
    command = bundle_fixture('command-tree')
    root = {'format': 'noko-plan-2', 'id': 'command-tree', 'entryStepId': 's',
            'nodes': [{'id': 'seed', 'kind': 'literal', 'text': 'go'}, {'id': 'n', 'nodeFile': 'node'}],
            'steps': [{'id': 's', 'nodeId': 'seed'}, {'id': 'c', 'nodeId': 'n'}],
            'transitions': [{'fromStepId': 's', 'target': {'kind': 'local', 'toStepId': 'c'}}]}
    command['workflow.json'] = (0o600, json.dumps(root).encode())
    command['node'] = (0o600, b'{"id":"n","kind":"command","command":{"argv":["/usr/bin/true"],"output":"status"},'
                               b'"executable":"bin/program","contextPath":"context/nested"}')
    source = f.project / 'command'
    materialize(source, command)
    f.change('import', 'command-tree', 'command')
    shutil.rmtree(source)
    root['id'] = 'new-command'
    command['workflow.json'] = (0o600, json.dumps(root).encode())
    bundle_publish(f, 'create', 'command-tree', 'new-command', f.work / 'command', command)

    # A bundle Update can follow a legacy file. After a restore to legacy,
    # the bundle remains a valid earlier export for overwrite.
    identifier = 'mixed'
    ordinary = definition(identifier, 'first')
    old = f.change('import', identifier, f.source('mixed.json', ordinary))
    dest = f.work / 'mixed'
    ordinary_tree = {'': (0o700, None), 'workflow.json': (0o600, ordinary)}
    bundle_publish(f, 'checkout', identifier, identifier, dest, ordinary_tree)
    expected = bundle_fixture(identifier)
    source = f.project / 'mixed-tree'
    materialize(source, expected)
    current = f.change('update', identifier, 'mixed-tree', '--expected', old)
    shutil.rmtree(source)
    bundle_publish(f, 'checkout', identifier, identifier, dest, expected, '-f')
    f.change('restore', identifier, old, '--expected', current)
    bundle_publish(f, 'checkout', identifier, identifier, dest, ordinary_tree, '-f')


def bundle_corruption(f):
    expected = bundle_fixture('one', 'nodes/one.json')
    revised = dict(expected)
    revised['z/sub/asset.bin'] = (0o600, b'next\0')
    canonical = bundle_body(revised)
    path = canonical.index(b'z/sub/asset.bin')
    kind = path + len('z/sub/asset.bin')
    content = kind + 6 + 32
    assert canonical[content:] == b'next\0'
    mutations = {
        'swap': lambda frame, prior: prior,
        'drop': lambda frame, _: frame[:103] + canonical[:13] +
                                  struct.pack('>I', len(revised) - 2) + canonical[17:path - 4],
        'extra': lambda frame, _: frame[:103] + canonical[:13] + struct.pack('>I', len(revised)) +
                                   canonical[17:] + struct.pack('>I', 3) + b'zzz' + struct.pack('>BBI', 2, 0, 0),
        'digest': lambda frame, _: frame[:36] + bytes(32) + frame[68:],
        'instance': lambda frame, _: frame[:68] + bytes(32) + frame[100:],
        'path': lambda frame, _: frame[:103 + path] + b'Z' + canonical[path + 1:],
        'kind': lambda frame, _: frame[:103 + kind] + bytes([2]) + canonical[kind + 1:],
        'execute': lambda frame, _: frame[:104 + kind] + bytes([1]) + canonical[kind + 2:],
        'truncate': lambda frame, _: frame[:-1],
    }
    for label, mutate in mutations.items():
        with ExitStack() as stack:
            job = f.job / label
            job.mkdir(mode=0o700)
            isolated = Fixture(f.binary, job, stack)
            isolated.catalog('init')
            materialize(isolated.project / 'source', expected)
            s1 = isolated.change('import', 'one', 'source')
            (isolated.project / 'source/z/sub/asset.bin').write_bytes(b'next\0')
            isolated.change('update', 'one', 'source', '--expected', s1)
            shutil.rmtree(isolated.project / 'source')
            # Change only the fixture's SQLite data. Each row is read by a
            # fresh CLI process, without access to the original source.
            db = sqlite3.connect(isolated.store / 'catalog.sqlite')
            try:
                with db:
                    prior, frame = (row[0] for row in db.execute(
                        "SELECT bytes FROM content WHERE id='one' ORDER BY seq"))
                    assert frame[103:] == canonical
                    replacement = mutate(frame, prior)
                    assert replacement != frame
                    updated = db.execute("UPDATE content SET bytes=? WHERE id='one' AND seq=2", (replacement,))
                    assert updated.rowcount == 1
            finally:
                db.close()
            for verb in ('checkout', 'create'):
                reply = isolated.copy(verb, 'new', '--source', 'one')
                assert (reply.returncode, reply.stdout) == (1, b''), (label, verb, reply)
                assert reply.stderr in (b'Damaged_Snapshot\n', b'Corrupt\n'), (label, verb, reply)
                assert not list(isolated.work.iterdir()) and not isolated.remnants(), label

    # With an intact head, a damaged prior revision is unavailable evidence.
    # A force operation cannot use it and must keep the target and scratch clean.
    f.catalog('init')
    source = f.project / 'source'
    materialize(source, expected)
    first = f.change('import', 'one', 'source')
    (source / 'z/sub/asset.bin').write_bytes(revised['z/sub/asset.bin'][1])
    f.change('update', 'one', 'source', '--expected', first)
    shutil.rmtree(source)
    db = sqlite3.connect(f.store / 'catalog.sqlite')
    try:
        with db:
            result = db.execute("UPDATE content SET bytes=substr(bytes,1,length(bytes)-1) WHERE id='one' AND seq=1")
            assert result.rowcount == 1
    finally:
        db.close()
    untouched = f.work / 'untouched'
    materialize(untouched, expected)
    f.refused('checkout', ['one', '--dest', 'untouched', '-f'], 'publication failed and the destination is unchanged')
    compare_bundle(untouched, expected)
    assert not f.remnants()
    bundle_publish(f, 'checkout', 'one', 'one', f.work / 'current', revised)


def bundle_limits(f):
    f.catalog('init')
    source = f.project / 'source'

    def import_denied(identifier, entries):
        materialize(source, entries)
        f.key += 1
        rejected = f.process('workflow', 'catalog', 'import', identifier, 'source',
                             '--request', f'{f.key:032x}', '--reason', 'fixture')
        assert rejected.returncode == 1 and rejected.stdout == b'' and rejected.stderr, rejected
        shutil.rmtree(source)
        missing = f.process('workflow', 'catalog', 'show', identifier)
        assert missing.returncode == 1 and missing.stdout == b'', missing

    count = {'': (0o700, None), 'workflow.json': (0o600, definition('count', 'first'))}
    count.update({f'x{n:03d}': (0o600, b'') for n in range(511)})
    materialize(source, count)
    f.change('import', 'count', 'source')
    shutil.rmtree(source)
    bundle_publish(f, 'checkout', 'count', 'count', f.work / 'count', count)
    import_denied('count-over', dict(count, extra=(0o600, b''),
                                     **{'workflow.json': (0o600, definition('count-over', 'first'))}))

    depth = {'': (0o700, None), 'workflow.json': (0o600, definition('depth', 'first'))}
    for n in range(1, 33):
        depth['/'.join(['d'] * n)] = (0o700, None)
    long_leaf = 'x' * 255
    depth[long_leaf] = (0o600, b'')
    materialize(source, depth)
    f.change('import', 'depth', 'source')
    shutil.rmtree(source)
    bundle_publish(f, 'checkout', 'depth', 'depth', f.work / 'depth', depth)
    depth['/'.join(['d'] * 33)] = (0o700, None)
    depth['workflow.json'] = (0o600, definition('depth-over', 'first'))
    import_denied('depth-over', depth)

    size = {'': (0o700, None), 'workflow.json': (0o600, definition('s', 'first')),
            'payload': (0o600, b'')}
    maximum = 1024 * 1024
    room = maximum - 100 - len('s') - len(bundle_body(size))
    size['payload'] = (0o600, bytes(room))
    assert len(bundle_body(size)) + 101 == maximum
    materialize(source, size)
    f.change('import', 's', 'source')
    shutil.rmtree(source)
    bundle_publish(f, 'checkout', 's', 's', f.work / 's', size)
    renamed_result = f.copy('create', 'ss', '--source', 's')
    assert (renamed_result.returncode, renamed_result.stdout, renamed_result.stderr) == (
        1, b'', b'renamed definition is not admissible\n'), renamed_result
    assert not (f.work / 'ss').exists() and not f.remnants()
    size['workflow.json'] = (0o600, definition('t', 'first'))
    size['payload'] = (0o600, bytes(room + 1))
    import_denied('t', size)

    invalid = bundle_fixture('invalid', 'nodes/one.json')
    del invalid['nodes/one.json']
    import_denied('invalid', invalid)
    invalid = bundle_fixture('invalid')
    del invalid['z/sub/asset.bin']
    materialize(source, invalid)
    (source / 'z/sub/asset.bin').symlink_to(source / 'workflow.json')
    rejected = f.process('workflow', 'catalog', 'import', 'invalid', 'source',
                         '--request', 'f' * 32, '--reason', 'fixture')
    assert rejected.returncode == 1 and rejected.stdout == b'' and rejected.stderr, rejected
    # Exercise the alias refusal if the fixture volume can represent both
    # spellings. The consumer independently tests folded aliases on every volume.
    (source / 'z/sub/asset.bin').unlink()
    (source / 'alias').write_bytes(b'one')
    try:
        with (source / 'Alias').open('xb') as second:
            second.write(b'two')
    except FileExistsError:
        pass
    else:
        rejected = f.process('workflow', 'catalog', 'import', 'invalid', 'source',
                             '--request', 'e' * 32, '--reason', 'fixture')
        assert rejected.returncode == 1 and rejected.stdout == b'' and rejected.stderr, rejected


def user_scope_checkout(f):
    user = {key: value for key, value in f.env.items() if not key.startswith('NOKO_')}
    user_bytes = definition('one', 'user')
    project_bytes = definition('one', 'project')
    user_root = f.job / 'home/.noko/nokoapp/catalog'

    def user_command(*args):
        result = f.process('workflow', *args, env=user, pass_fds=())
        assert result.returncode == 0 and result.stderr == b'', result
        return result.stdout

    def register(identifier, data):
        path = f.work / f'{identifier}.json'
        path.write_bytes(data)
        path.chmod(0o600)
        assert user_command('register', path.name) == f'{identifier}\n'.encode()
        path.unlink()

    def user_change(verb, *args):
        f.key += 1
        output = user_command('catalog', verb, *args, '--request', f'{f.key:032x}', '--reason', 'fixture')
        return json.loads(output)['snapshots'][0]

    register('one', user_bytes)
    register('user-only', definition('user-only', 'unique user'))
    register('same', definition('same', 'identical'))
    original = json.loads(user_command('catalog', 'show', 'one'))['snapshot']
    assert user_command('catalog', 'export', 'one') == user_bytes
    user_view = {'env': user, 'pass_fds': ()}
    for verb in ('checkout', 'create'):
        for scope in ('user', 'auto'):
            name = f'{verb}-{scope}'
            expected = renamed(user_bytes, 'one', name) if verb == 'create' else user_bytes
            f.published(verb, [name, '--source', 'one', '--scope', scope], f.work / name, expected, **user_view)
    f.refused('checkout', ['one', '--scope', 'project'], 'requires a catalog project binding', **user_view)
    assert b'create-user' not in user_command('catalog', 'list')

    f.catalog('init')
    p1 = f.change('import', 'one', f.source('one.json', project_bytes))
    both_same = definition('same', 'identical')
    f.change('import', 'same', f.source('same.json', both_same))
    only_project = definition('project-only', 'unique project')
    f.change('import', 'project-only', f.source('project-only.json', only_project))
    for source in f.project.iterdir():
        source.unlink()
    assert f.catalog('export', 'one') == project_bytes
    assert p1.split('/')[0] != original.split('/')[0]

    # Explicit project-only auto still sees just the project with a populated HOME.
    f.published('checkout', ['project-isolated', '--source', 'one'], f.work / 'project-isolated', project_bytes)
    f.refused('checkout', ['user-only'], "unknown workflow 'user-only'")
    with ExitStack() as descriptors:
        user_fds = []
        for folder in ('config', 'store'):
            fd = os.open(user_root / folder, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
            descriptors.callback(os.close, fd)
            user_fds.append(fd)
        pair = dict(zip(('NOKO_CATALOG_USER_CONFIG_FD', 'NOKO_CATALOG_USER_STORE_FD'), map(str, user_fds)))
        both = {'env': dict(f.env, **pair), 'pass_fds': (*f.fds, *user_fds)}
        bound_user = {'env': dict(user, **pair), 'pass_fds': tuple(user_fds)}
        f.published('checkout', ['fd-user', '--source', 'one'], f.work / 'fd-user', user_bytes, **bound_user)
        for verb in ('checkout', 'create'):
            for source in ('one', 'same'):
                for options in ([], ['--scope', 'auto']):
                    f.refused(verb, ['collision', '--source', source, *options], 'ambiguous workflow source', **both)
        for actor, data in (('project', project_bytes), ('user', user_bytes)):
            name = f'explicit-{actor}'
            f.published('checkout', [name, '--source', 'one', '--scope', 'auto', '--scope', actor],
                        f.work / name, data, **both)
        for actor, data in (('project-only', only_project), ('user-only', definition('user-only', 'unique user'))):
            f.published('checkout', [actor], f.work / actor, data, **both)
        f.refused('checkout', ['project-only', '--scope', 'user', '-f'], "unknown workflow 'project-only'", **both)
        user_command('deactivate', 'same')
        f.refused('checkout', ['inactive-collision', '--source', 'same'], 'ambiguous workflow source', **both)
        f.refused('checkout', ['inactive', '--source', 'same', '--scope', 'user'], 'Inactive', **both)
        f.published('checkout', ['active-project', '--source', 'same', '--scope', 'project'],
                    f.work / 'active-project', both_same, **both)

        v1_user = dict(user, NOKO_CATALOG_USER_CONFIG_FD=str(f.fds[0]), NOKO_CATALOG_USER_STORE_FD=str(f.fds[1]))
        f.refused('checkout', ['wrong-role', '--source', 'one', '--scope', 'user'], "unsupported scope 'user'",
                  env=v1_user)
        cross_pair = dict(user, NOKO_CATALOG_USER_CONFIG_FD=str(user_fds[0]), NOKO_CATALOG_USER_STORE_FD=str(f.fds[1]))
        f.refused('checkout', ['cross-pair', '--source', 'one'], 'Corrupt', env=cross_pair, pass_fds=both['pass_fds'])

        project_next = definition('one', 'second project')
        f.change('update', 'one', f.source('p2.json', project_next), '--expected', p1)
        (f.project / 'p2.json').unlink()
        user_next = definition('one', 'second user')
        path = f.work / 'u2.json'
        path.write_bytes(user_next)
        path.chmod(0o600)
        user_change('update', 'one', path.name, '--expected', original)
        path.unlink()
        f.refused('checkout', ['explicit-project', '--source', 'one', '--scope', 'user', '-f'],
                  'not an owned workflow', **both)
        f.refused('checkout', ['explicit-user', '--source', 'one', '--scope', 'project', '-f'],
                  'not an owned workflow', **both)
        p_history = f.catalog('versions', 'one')
        u_history = user_command('catalog', 'versions', 'one')
        for actor, data in (('project', project_next), ('user', user_next)):
            name = f'explicit-{actor}'
            f.published('checkout', [name, '--source', 'one', '--scope', actor, '-f'], f.work / name, data, **both)
        assert f.catalog('versions', 'one') == p_history
        assert user_command('catalog', 'versions', 'one') == u_history
        assert b'explicit-user' not in user_command('catalog', 'list')

        source = f.work / 'bundle-input'
        expected = bundle_fixture('bundle', 'nodes/one.json')
        materialize(source, expected)
        user_change('import', 'bundle', source.name)
        shutil.rmtree(source)
        output = dict(expected)
        output['workflow.json'] = (0o600, renamed(expected['workflow.json'][1], 'bundle', 'bundle-copy'))
        bundle_publish(f, 'create', 'bundle', 'bundle-copy', f.work / 'bundle-copy', output, '--scope', 'user', **both)
        with sqlite3.connect(user_root / 'store/catalog.sqlite') as db:
            db.execute("UPDATE receipts SET principal='another' WHERE commit_id=(SELECT commit_id FROM history WHERE id='one' AND seq=1)")
        f.refused('checkout', ['denied', '--source', 'one'], 'Unauthorized', **both)
        f.published('checkout', ['project-still-explicit', '--source', 'one', '--scope', 'project'],
                    f.work / 'project-still-explicit', project_next, **both)


def main():
    groups = {g.__name__: g for g in (usage, lifecycle, ancestor, gaps, corrupt, bundles, bundle_asset, bundle_corruption, bundle_limits, user_scope_checkout)}
    args = sys.argv[1:]
    only = []
    while args[:1] == ['--only']:
        assert len(args) >= 2 and args[1] in groups, f'unknown group, known: {" ".join(groups)}'
        only.append(args[1])
        args = args[2:]
    assert args, 'no executables'
    check_race()
    # Removed at exit by the helper.
    scratch = private_scratch(os.environ['TMPDIR'])
    for index, binary in enumerate(args):
        binary = str(Path(binary).resolve(strict=True))
        base = scratch / f'bin{index}'
        base.mkdir(mode=0o700)
        with ExitStack() as descriptors:
            for name in only or (key for key in groups if key != 'bundle_asset'):
                job = base / name
                job.mkdir(mode=0o700)
                groups[name](Fixture(binary, job, descriptors))
                print(f'ok: {name} {binary}', flush=True)


main()
