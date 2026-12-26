"""Real `noko workflow checkout|create` processes over private synthetic catalogs.

usage: check.py [--only GROUP ...] NOKO [NOKO ...]

Each binary runs the same cases in its own private directory (see
tests/private_scratch.py), below TMPDIR when that is private. The catalog
is initialized and filled through `workflow catalog`. Every copy is compared
with an independent `catalog export` in a new process.
"""
from contextlib import ExitStack
import json
import os
from pathlib import Path
import sqlite3
import stat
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
        return subprocess.run([self.binary, *args], cwd=self.work, env=self.env if env is None else env,
                              pass_fds=self.fds, timeout=PROCESS_LIMIT, **kw)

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

    def published(self, verb, args, destination, expected):
        result = self.copy(verb, *args)
        assert result.returncode == 0, (verb, args, result.returncode, result.stdout, result.stderr)
        assert result.stdout == f'{destination}\n'.encode() and result.stderr == b'', (result.stdout, result.stderr)
        assert sorted(p.name for p in destination.iterdir()) == ['workflow.json']
        assert stat.S_IMODE(destination.stat().st_mode) == 0o700
        assert stat.S_IMODE((destination / 'workflow.json').stat().st_mode) == 0o600
        assert (destination / 'workflow.json').read_bytes() == expected, (verb, args)
        assert self.remnants() == []

    def refused(self, verb, args, message, code=1, env=None):
        before = tree(self.work)
        result = self.copy(verb, *args, env=env)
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


def main():
    groups = {g.__name__: g for g in (usage, lifecycle, ancestor, gaps, corrupt)}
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
            for name in only or groups:
                job = base / name
                job.mkdir(mode=0o700)
                groups[name](Fixture(binary, job, descriptors))
                print(f'ok: {name} {binary}', flush=True)


main()
