"""Fault and race cases against the production publisher.

usage: consumer_check.py [--only GROUP ...] CONSUMER

Every case runs in its own private directory (see tests/private_scratch.py),
below TMPDIR when that is private. The consumer is an
independent program that drives the publisher with barriers. These cases are
separate from the ordinary CLI runs in check.py.
"""
import fcntl
import os
from pathlib import Path
import signal
import stat
import subprocess
import sys
import tempfile

sys.path.append(str(Path(__file__).resolve().parents[1]))
from private_scratch import private_scratch  # noqa: E402

CONSUMER = ''  # set by main, after the options
CASES = [0]


class Case:
    def __init__(self, base, old=False):
        CASES[0] += 1
        self.root = Path(tempfile.mkdtemp(prefix=f'case{CASES[0]:03d}-', dir=base))
        self.parent = self.root / 'work'
        self.parent.mkdir(mode=0o700)
        self.leaf = self.parent / 'out'
        self.sentinel = self.parent / 'sentinel'
        self.sentinel.write_bytes(b'outside the leaf')
        if old:
            bundle(self.leaf, b'OLD\n')

    def run(self, action='none', mode='keep', dest=None, forbidden=None):
        args = [CONSUMER, str(dest or self.leaf), action, mode]
        if forbidden:
            args.append(str(forbidden))
        result = subprocess.run(args, capture_output=True, timeout=30)
        if action.startswith('kill:'):
            assert result.returncode == -signal.SIGKILL, (action, result)
            return None, None
        assert result.returncode == 0, (action, result.returncode, result.stdout, result.stderr)
        status, retained, memory = result.stdout.decode().split('\n')[:3]
        assert memory == 'leaks=0 bad_frees=0', (action, memory)
        return status, retained

    def stages(self, parent=None):
        return sorted(p for p in (parent or self.parent).iterdir() if p.name.startswith('.noko-copy-'))


def bundle(path, data):
    path.mkdir(mode=0o700)
    (path / 'workflow.json').write_bytes(data)
    os.chmod(path / 'workflow.json', 0o600)


def content(path):
    assert sorted(p.name for p in path.iterdir()) == ['workflow.json'], list(path.iterdir())
    assert stat.S_IMODE(path.stat().st_mode) == 0o700
    assert stat.S_IMODE((path / 'workflow.json').stat().st_mode) == 0o600
    return (path / 'workflow.json').read_bytes()


def clean(case, expected):
    assert case.stages() == [], case.stages()
    assert case.sentinel.read_bytes() == b'outside the leaf'
    if expected is None:
        assert not case.leaf.exists()
    else:
        assert content(case.leaf) == expected


def publication(base):
    case = Case(base)
    assert case.run() == ('Published', '')
    clean(case, b'NEW\n')
    case = Case(base, old=True)
    assert case.run()[0] == 'Exists'
    clean(case, b'OLD\n')
    assert case.run(mode='overwrite')[0] == 'Published'
    clean(case, b'NEW\n')
    nested = Case(base)
    deep = nested.parent / 'a' / 'b' / 'out'
    assert nested.run(dest=deep)[0] == 'Published'
    assert content(deep) == b'NEW\n'
    for made in (nested.parent / 'a', nested.parent / 'a' / 'b'):
        assert stat.S_IMODE(made.stat().st_mode) == 0o700
    unwound = Case(base)
    assert unwound.run('fail:Staged', dest=unwound.parent / 'a' / 'b' / 'out')[0] == 'Failed'
    assert sorted(p.name for p in unwound.parent.iterdir()) == ['sentinel']
    # A failure between parent creation and staging removes the created parents.
    unwound = Case(base)
    assert unwound.run('fail:Parents_Created', dest=unwound.parent / 'a' / 'b' / 'out')[0] == 'Failed'
    assert sorted(p.name for p in unwound.parent.iterdir()) == ['sentinel']


def failures(base):
    for point in ('Validated', 'Staged', 'Before_Publish', 'Published', 'Before_Commit'):
        for old in (False, True):
            case = Case(base, old=old)
            assert case.run(f'fail:{point}', 'overwrite')[0] == 'Failed', (point, old)
            clean(case, b'OLD\n' if old else None)
    case = Case(base, old=True)
    assert case.run('stale:Before_Publish', 'overwrite')[0] == 'Stale'
    clean(case, b'OLD\n')
    case = Case(base, old=True)
    assert case.run('truncate:Before_Publish', 'overwrite')[0] == 'Failed'
    clean(case, b'OLD\n')
    # Committed output with incomplete cleanup is not a rollback.
    case = Case(base, old=True)
    status, retained = case.run('fail:Committed', 'overwrite')
    assert status == 'Committed_Unclean' and content(case.leaf) == b'NEW\n'
    assert content(Path(retained) / 'bundle') == b'OLD\n'
    assert case.run(mode='overwrite') == ('Recovery_Required', retained)
    assert content(case.leaf) == b'NEW\n' and content(Path(retained) / 'bundle') == b'OLD\n'


def races(base):
    # Another publisher holding the parent lock is refused without any change.
    case = Case(base, old=True)
    holder = os.open(case.parent, os.O_RDONLY)
    try:
        fcntl.flock(holder, fcntl.LOCK_EX | fcntl.LOCK_NB)
        assert case.run(mode='overwrite')[0] == 'Busy'
        clean(case, b'OLD\n')
    finally:
        os.close(holder)
    assert case.run(mode='overwrite')[0] == 'Published'
    clean(case, b'NEW\n')
    case = Case(base)
    assert case.run('race:Before_Publish')[0] == 'Failed'
    assert (case.leaf / 'foreign').read_bytes() == b'X' and case.stages() == []
    case = Case(base, old=True)
    assert case.run('edit:Before_Publish', 'overwrite')[0] == 'Failed'
    assert (case.leaf / 'stale').read_bytes() == b'keep'
    assert (case.leaf / 'workflow.json').read_bytes() == b'OLD\n' and case.stages() == []
    case = Case(base, old=True)
    assert case.run('leaf:Before_Publish', 'overwrite')[0] == 'Failed'
    assert (case.leaf / 'foreign').read_bytes() == b'X' and case.stages() == []
    assert content(case.parent / 'out.moved') == b'OLD\n'
    case = Case(base, old=True)
    assert case.run('parent:Before_Publish', 'overwrite')[0] == 'Failed'
    moved = case.root / 'work.moved'
    assert list(case.parent.iterdir()) == [] and case.stages(moved) == []
    assert content(moved / 'out') == b'OLD\n'
    # A competing entry blocks the restore. Both it and the old bytes stay.
    case = Case(base, old=True)
    status, retained = case.run('block:Published', 'overwrite')
    assert status == 'Recovery_Required', status
    assert (case.leaf / 'foreign').read_bytes() == b'X'
    assert content(case.parent / 'out.moved') == b'NEW\n'
    assert content(Path(retained) / 'bundle') == b'OLD\n'


def interruption(base):
    expected = {
        'Staged': (b'OLD\n', b'NEW\n'),
        'Before_Publish': (b'OLD\n', b'NEW\n'),
        'Published': (b'NEW\n', b'OLD\n'),
        'Before_Commit': (b'NEW\n', b'OLD\n'),
        'Committed': (b'NEW\n', b'OLD\n'),
    }
    for point, (visible, staged) in expected.items():
        for old in (False, True):
            case = Case(base, old=old)
            case.run(f'kill:{point}', 'overwrite')
            published = visible == b'NEW\n'
            if old:
                assert content(case.leaf) == visible, point
            elif published:
                assert content(case.leaf) == b'NEW\n', point
            else:
                assert not case.leaf.exists(), point
            stages = case.stages()
            assert len(stages) == 1, (point, stages)
            before = tree(stages[0])
            if old or not published:
                assert content(stages[0] / 'bundle') == staged, point
            # A fresh process reports the remnant and changes nothing.
            status, retained = case.run(mode='overwrite')
            assert (status, retained) == ('Recovery_Required', str(stages[0])), (status, retained)
            assert tree(stages[0]) == before and case.stages() == stages


def tree(path):
    return sorted((str(p.relative_to(path)), p.read_bytes() if p.is_file() else None) for p in path.rglob('*'))


def unsafe(base):
    def foreign(prepare):
        case = Case(base, old=True)
        prepare(case)
        before = tree(case.parent)
        for mode, status in (('keep', 'Exists'), ('overwrite', 'Foreign')):
            assert case.run(mode=mode)[0] == status, (mode, status)
            assert tree(case.parent) == before

    foreign(lambda c: (c.leaf / 'stale').write_bytes(b'unrelated'))
    foreign(lambda c: (c.leaf / 'workflow.json').write_bytes(b'edited\n'))
    foreign(lambda c: (c.leaf / 'sub').mkdir(mode=0o700))
    foreign(lambda c: os.chmod(c.leaf / 'workflow.json', 0o644))
    foreign(lambda c: os.chmod(c.leaf, 0o755))
    foreign(lambda c: os.link(c.leaf / 'workflow.json', c.root / 'second-name'))
    foreign(lambda c: os.mkfifo(c.leaf / 'pipe', 0o600))

    case = Case(base)
    bundle(case.root / 'elsewhere', b'OLD\n')
    case.leaf.symlink_to(case.root / 'elsewhere')
    assert case.run(mode='overwrite')[0] == 'Foreign'
    assert case.leaf.is_symlink() and content(case.root / 'elsewhere') == b'OLD\n'

    case = Case(base)
    (case.parent / 'link').symlink_to(case.root)
    assert case.run(dest=case.parent / 'link' / 'out')[0] == 'Unsafe_Destination'
    assert not (case.root / 'out').exists()

    case = Case(base)
    os.chmod(case.parent, 0o755)
    assert case.run()[0] == 'Unsafe_Destination' and not case.leaf.exists()
    assert case.run(dest=case.parent / 'missing' / 'out')[0] == 'Unsafe_Destination'
    assert not (case.parent / 'missing').exists()

    case = Case(base)
    assert case.run(forbidden=case.parent)[0] == 'Unsafe_Destination' and not case.leaf.exists()
    case = Case(base, old=True)
    assert case.run(mode='overwrite', forbidden=case.leaf)[0] == 'Unsafe_Destination'
    assert content(case.leaf) == b'OLD\n'

    case = Case(base)
    for bad in (f'{case.parent}/../out', f'{case.parent}//out', f'{case.parent}/out/', 'relative'):
        assert case.run(dest=bad)[0] == 'Invalid_Destination', bad
    assert sorted(p.name for p in case.parent.iterdir()) == ['sentinel']

    # A case alias is refused on a case insensitive volume. A case sensitive
    # volume has no alias and publishes the distinct leaf.
    case = Case(base)
    bundle(case.parent / 'OUT', b'OLD\n')
    aliased = case.leaf.exists()
    status = case.run(mode='overwrite')[0]
    assert status == ('Unsafe_Destination' if aliased else 'Published'), (aliased, status)
    assert content(case.parent / 'OUT') == b'OLD\n'


def ancestor(base):
    """Others may not write any directory above the destination. Its own group may."""
    case = Case(base)
    shared = case.parent / 'shared'
    shared.mkdir(mode=0o700)
    (shared / 'inner').mkdir(mode=0o700)
    os.chmod(shared / 'inner', 0o700)
    for mode, status in ((0o777, 'Unsafe_Destination'), (0o757, 'Unsafe_Destination'),
                         (0o775, 'Published'), (0o755, 'Published')):
        os.chmod(shared, mode)
        leaf = shared / 'inner' / f'out-{mode:o}'
        got = case.run(dest=leaf)[0]
        assert got == status, f'ancestor {mode:o}: {got}, want {status}'
        assert leaf.exists() == (status == 'Published'), f'ancestor {mode:o}: leaf'
    os.chmod(shared, 0o700)


def allocation(base):
    seen = set()
    for budget in range(32):
        case = Case(base, old=True)
        status, retained = case.run(f'oom:{budget}', 'overwrite')
        seen.add(status)
        assert status in ('Out_Of_Memory', 'Failed', 'Published', 'Recovery_Required'), (budget, status)
        if status == 'Recovery_Required':
            # The exchange was undone but the bytes could not be read back, so
            # no restoration is claimed and the new bundle stays in the stage.
            assert content(case.leaf) == b'OLD\n'
            assert content(Path(retained) / 'bundle') == b'NEW\n'
        else:
            clean(case, b'NEW\n' if status == 'Published' else b'OLD\n')
    assert {'Out_Of_Memory', 'Failed', 'Published', 'Recovery_Required'} <= seen, seen


def main():
    global CONSUMER
    groups = {g.__name__: g for g in (publication, failures, races, interruption, unsafe, ancestor, allocation)}
    args = sys.argv[1:]
    only = []
    while args[:1] == ['--only']:
        assert len(args) >= 2 and args[1] in groups, f'unknown group, known: {" ".join(groups)}'
        only.append(args[1])
        args = args[2:]
    assert len(args) == 1, 'one consumer'
    CONSUMER = str(Path(args[0]).resolve(strict=True))
    # Removed at exit by the helper.
    base = private_scratch(os.environ['TMPDIR'])
    for name in only or groups:
        groups[name](base)
        print(f'ok: {name}', flush=True)
    print(f'consumer cases={CASES[0]}')


main()
