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

# Every verdict here is an assert. Refused before any setup.
if not __debug__:
    sys.exit('tests/workflow_copy/consumer_check.py: assertions are disabled, run without -O')

sys.path.append(str(Path(__file__).resolve().parents[1]))
from private_scratch import private_scratch  # noqa: E402

CONSUMER = ''  # set by main, after the options
CASES = [0]
# The bound on one consumer process.
PROCESS_LIMIT = 1800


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
        result = subprocess.run(args, capture_output=True, timeout=PROCESS_LIMIT)
        if action.removeprefix('nested+').startswith('kill:'):
            assert result.returncode == -signal.SIGKILL, (action, result)
            return None, None
        assert result.returncode == 0, (action, result.returncode, result.stdout, result.stderr)
        status, retained, memory, counters, teardown = result.stdout.decode().split('\n')[:5]
        assert memory == 'leaks=0 bad_frees=0', (action, memory)
        # Both trackers released their own bookkeeping.
        assert teardown == 'teardown=0 bad=0', (action, teardown)
        self.counters = {key: int(value) for key, value in (part.split('=') for part in counters.split())}
        assert self.counters['fds'] == 0, (action, counters)
        # The large fixture is released once. A borrowed tree releases nothing.
        owned = 1 if action.startswith('big:') else 0
        fixture = tuple(self.counters[f'fixture_{key}'] for key in ('allocs', 'frees', 'live', 'bad'))
        assert fixture == (owned, owned, 0, 0), (action, counters)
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


def ownership(base):
    """Without overwrite a present target is refused before its history is read."""
    for data in (b'OLD\n', b'edited\n'):
        case = Case(base)
        bundle(case.leaf, data)
        assert case.run()[0] == 'Exists' and case.counters['owned'] == 0, (data, case.counters)
        assert case.run('stale:now')[0] == 'Stale' and case.counters['owned'] == 0, (data, case.counters)
        clean(case, data)
    # Overwrite proves ownership once: an older export is replaced, foreign bytes stay.
    case = Case(base, old=True)
    assert case.run(mode='overwrite')[0] == 'Published' and case.counters['owned'] == 1, case.counters
    clean(case, b'NEW\n')
    case = Case(base)
    bundle(case.leaf, b'edited\n')
    assert case.run(mode='overwrite')[0] == 'Foreign' and case.counters['owned'] == 1, case.counters
    clean(case, b'edited\n')
    case = Case(base, old=True)
    assert case.run(forbidden=case.leaf)[0] == 'Unsafe_Destination' and case.counters['owned'] == 0
    case = Case(base)
    bundle(case.parent / 'OUT', b'OLD\n')
    if case.leaf.exists():  # a case insensitive volume
        assert case.run()[0] == 'Unsafe_Destination' and case.counters['owned'] == 0


def proof(base):
    """The checked ownership result, beside a Boolean callback that claims every tree."""
    # outcome: (status, the bytes afterwards)
    outcomes = {
        'Unavailable': ('Failed', b'edited\n'),
        'Out_Of_Memory': ('Out_Of_Memory', b'edited\n'),
        'Mismatch': ('Foreign', b'edited\n'),
        'Match': ('Published', b'NEW\n'),
    }
    for name, (status, after) in outcomes.items():
        case = Case(base)
        bundle(case.leaf, b'edited\n')
        assert case.run(f'prove:{name}', 'overwrite')[0] == status, (name, status)
        assert (case.counters['owned'], case.counters['legacy']) == (1, 0), (name, case.counters)
        # Every boundary follows the proof: none is reached unless it matched.
        assert (case.counters['points'] > 0) == (name == 'Match'), (name, case.counters)
        clean(case, after)
        case = Case(base)
        bundle(case.leaf, b'edited\n')
        assert case.run(f'prove:{name}')[0] == 'Exists', name
        assert (case.counters['owned'], case.counters['legacy']) == (0, 0), (name, case.counters)
        clean(case, b'edited\n')
    case = Case(base, old=True)
    assert case.run('prove:Neither', 'overwrite')[0] == 'Invalid_Bundle'
    clean(case, b'OLD\n')


def releases(base):
    """Each release of an observation or a held descriptor fails after the real close.
    The descriptor count of every run is zero (Case.run)."""
    # An overwrite of an existing tree. Ordinals in publisher order: the remnant scan,
    # the old tree, the staged tree, the gate, the two readbacks after the exchange,
    # then the retirement.
    case = Case(base, old=True)
    assert case.run('fault:Held_Close@1000', 'overwrite')[0] == 'Published'
    count = {kind: case.counters[kind] for kind in ('read', 'stream', 'dir', 'walk', 'retire', 'held')}
    walk = count.pop('walk')
    assert count == {'read': 6, 'stream': 8, 'dir': 6, 'retire': 1, 'held': 2}, count
    assert walk > 0 and walk % 2 == 0, walk  # the first walk and the gate's walk
    # fault: the status. All of these end with the old bytes and no residue.
    before_commit = {
        'Walk_Close@1': 'Unsafe_Destination',
        'Stream_Close@1': 'Unsafe_Destination',
        'Stream_Close@2': 'Foreign',
        'Read_Close@1': 'Foreign',
        'Dir_Close@1': 'Foreign',
        f'Walk_Close@{walk // 2 + 1}': 'Failed',
        'Stream_Close@3': 'Failed', 'Read_Close@2': 'Failed',
        'Dir_Close@2': 'Failed', 'Dir_Close@3': 'Failed', 'Dir_Close@4': 'Failed',
        'Stream_Close@4': 'Failed', 'Stream_Close@5': 'Failed', 'Read_Close@3': 'Failed', 'Read_Close@4': 'Failed',
    }
    # The readbacks after the exchange: the exact old tree is restored.
    restored = ('Stream_Close@6', 'Stream_Close@7', 'Read_Close@5', 'Read_Close@6', 'Dir_Close@5', 'Dir_Close@6')
    for fault, status in [*before_commit.items(), *((f, 'Failed') for f in restored)]:
        case = Case(base, old=True)
        assert case.run(f'fault:{fault}', 'overwrite')[0] == status, fault
        clean(case, b'OLD\n')
        # Nothing before the gate reaches the rename: no boundary after Before_Publish.
        assert case.counters['points'] <= (3 if fault in before_commit else 5), (fault, case.counters)
    # The inverse exchange cannot be confirmed either: both trees stay.
    case = Case(base, old=True)
    status, retained = case.run('fault:Read_Close@5+Dir_Close@6', 'overwrite')
    assert status == 'Recovery_Required' and content(case.leaf) == b'OLD\n', (status, retained)
    assert retained == str(case.stages()[0]) and content(Path(retained) / 'bundle') == b'NEW\n'

    # Retirement fails after commit: the stage is what remains.
    for fault in ('Retire_Close@1', 'Stream_Close@8'):
        case = Case(base, old=True)
        status, retained = case.run(f'fault:{fault}', 'overwrite')
        assert status == 'Committed_Unclean' and content(case.leaf) == b'NEW\n', (fault, status)
        assert retained == str(case.stages()[0]), (fault, retained)
        assert case.counters['held'] == 2, (fault, case.counters)
    # An unpublished stage whose retirement fails is reported and kept.
    case = Case(base, old=True)
    status, retained = case.run('fault:Retire_Close@1+Bundle_Close@1', 'overwrite')
    assert status == 'Recovery_Required' and retained == str(case.stages()[0]), (status, retained)
    assert content(case.leaf) == b'OLD\n'

    # The final sync fails after the stage is gone: the parent is the place to inspect.
    for old in (False, True):
        case = Case(base, old=old)
        assert case.run('fault:Final_Sync@1', 'overwrite') == ('Committed_Unclean', str(case.parent)), old
        clean(case, b'NEW\n')

    # Each held descriptor, with nested parents: walked ancestor, a, b and the stage.
    for call in range(1, 5):
        case = Case(base)
        deep = case.parent / 'a' / 'b' / 'out'
        got = case.run(f'fault:Held_Close@{call}', dest=deep)
        assert got == ('Committed_Unclean', str(deep.parent)), (call, got)
        assert case.counters['held'] == 4 and content(deep) == b'NEW\n', (call, case.counters)
        assert case.stages(deep.parent) == []
    # A refusal keeps its own status, and a kept stage its location.
    case = Case(base, old=True)
    assert case.run('fault:Held_Close@1')[0] == 'Exists' and case.counters['held'] == 1, case.counters
    clean(case, b'OLD\n')
    case = Case(base, old=True)
    status, retained = case.run('fault:Retire_Close@1+Bundle_Close@1+Held_Close@1', 'overwrite')
    assert status == 'Recovery_Required' and retained == str(case.stages()[0]), (status, retained)


def acquisition(base):
    """A directory that was created but not acquired is reported and kept."""
    for kind in ('Reopen', 'Chmod', 'Private'):
        # The stage (call 1) and the bundle inside it (call 2).
        for call in (1, 2):
            for old in (False, True):
                case = Case(base, old=old)
                status, retained = case.run(f'fault:{kind}@{call}', 'overwrite')
                stages = case.stages()
                assert status == 'Recovery_Required' and len(stages) == 1, (kind, call, status, stages)
                assert retained == str(stages[0]), (kind, call, retained)
                assert content(case.leaf) == b'OLD\n' if old else not case.leaf.exists()
                assert case.sentinel.read_bytes() == b'outside the leaf'
                # A later run refuses again and touches nothing, also a replacement.
                before = tree(case.parent)
                assert case.run(mode='overwrite') == ('Recovery_Required', retained)
                assert tree(case.parent) == before
                stages[0].rename(case.root / 'taken')
                stages[0].mkdir(mode=0o700)
                (stages[0] / 'mine').write_bytes(b'M')
                assert case.run(mode='overwrite') == ('Recovery_Required', retained)
                assert (stages[0] / 'mine').read_bytes() == b'M'
        # A parent that was not acquired: the report is its own path, never a stage.
        for call, names in ((1, ('a',)), (2, ('a', 'b'))):
            case = Case(base)
            status, retained = case.run(f'fault:{kind}@{call}', dest=case.parent / 'a' / 'b' / 'out')
            kept = case.parent.joinpath(*names)
            assert (status, retained) == ('Recovery_Required', str(kept)), (kind, call, status, retained)
            assert kept.is_dir() and list(kept.iterdir()) == [], (kind, call)
        # A retained stage inside created parents is the evidence that is reported.
        case = Case(base)
        status, retained = case.run(f'fault:{kind}@3', dest=case.parent / 'a' / 'b' / 'out')
        stages = case.stages(case.parent / 'a' / 'b')
        assert status == 'Recovery_Required' and [retained] == [str(p) for p in stages], (kind, status, retained)
    # The owned stage is removed; an unexpected entry keeps the parent that is named.
    case = Case(base)
    deep = case.parent / 'a' / 'b'
    assert case.run('strand:Staged', dest=deep / 'out') == ('Recovery_Required', str(deep))
    assert sorted(p.name for p in deep.iterdir()) == ['unexpected']


def closing(base):
    """A failed close before publication refuses with no rename and no residue."""
    for kind in ('File_Close', 'Bundle_Close'):
        for old in (False, True):
            case = Case(base, old=old)
            assert case.run(f'fault:{kind}@1', 'overwrite')[0] == 'Failed', (kind, old)
            clean(case, b'OLD\n' if old else None)
            assert case.run(mode='overwrite')[0] == 'Published'
            clean(case, b'NEW\n')


def comparison(base):
    """One owned copy of the old payload; every later observation compares in place."""
    limit = 1024 * 1024
    old, new = b'OLD\n' * (limit // 4), b'NEW\n' * (limit // 4)

    def big():
        case = Case(base)
        bundle(case.leaf, old)
        return case

    case = big()
    assert case.run('big:x', 'overwrite')[0] == 'Published' and case.counters['payload'] == 1, case.counters
    clean(case, new)
    # The publisher refuses: the fixture is released all the same (Case.run).
    case = big()
    assert case.run('big:x')[0] == 'Exists'
    clean(case, old)
    # A failed fixture allocation ends the consumer before any publication.
    case = big()
    result = subprocess.run([CONSUMER, str(case.leaf), 'big:denied', 'overwrite'],
                            capture_output=True, timeout=PROCESS_LIMIT)
    assert (result.returncode, result.stdout) == (3, b''), result
    clean(case, old)
    # The first and the last byte, before the rename and after it.
    for action in ('flipfirst', 'fliplast'):
        for point in ('Before_Publish', 'Published'):
            case = Case(base, old=True)
            assert case.run(f'{action}:{point}', 'overwrite')[0] == 'Failed', (action, point)
            clean(case, b'OLD\n')
    # The displaced old bytes changed: the exchange back cannot be confirmed.
    case = Case(base, old=True)
    status, retained = case.run('flipold:Published', 'overwrite')
    assert status == 'Recovery_Required' and content(Path(retained) / 'bundle') == b'NEW\n', (status, retained)
    # Zero length on both sides.
    case = Case(base)
    bundle(case.leaf, b'')
    assert case.run('empty:x', 'overwrite')[0] == 'Published'
    clean(case, b'')
    # A short read, growth and a failed end probe, at each observation of an
    # exchange: the old snapshot, the staged tree, both gate reads, both reads
    # after the rename. An unreadable old tree is foreign; later ones fail.
    for kind in ('Short_Read', 'Growth', 'Probe'):
        for call in range(1, 7):
            case = Case(base, old=True)
            status = case.run(f'fault:{kind}@{call}', 'overwrite')[0]
            assert status == ('Foreign' if call == 1 else 'Failed'), (kind, call, status)
            clean(case, b'OLD\n')
        case = Case(base, old=True)
        assert case.run(f'fault:{kind}@7', 'overwrite')[0] == 'Published'
        clean(case, b'NEW\n')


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


def nested_entries(old):
    return {
        '': (0o700, None), 'a': (0o700, None), 'a.txt': (0o600, b'sibling'),
        'a/x': (0o600, b'prior' if old else b'current'),
        'bin': (0o700, None), 'bin/tool': (0o700, b'\x00\xff'),
        'old-empty' if old else 'new-empty': (0o700, None),
        'workflow.json': (0o600, b'OLD\n' if old else b'NEW\n'), 'zzz': (0o600, b''),
    }


def nested_place(path, expected):
    for name, (mode, data) in sorted(expected.items()):
        p = path / name
        if data is None:
            p.mkdir(mode=mode)
        else:
            p.write_bytes(data)
        p.chmod(mode)


def nested_expect(path, expected):
    found = {}
    for p in (path, *path.rglob('*')):
        info = p.lstat()
        assert stat.S_ISDIR(info.st_mode) or stat.S_ISREG(info.st_mode), p
        name = '' if p == path else p.relative_to(path).as_posix()
        found[name] = (stat.S_IMODE(info.st_mode), p.read_bytes() if stat.S_ISREG(info.st_mode) else None)
    assert found == expected, (found, expected)


def nested(base):
    old, new = nested_entries(True), nested_entries(False)

    def seeded():
        case = Case(base)
        nested_place(case.leaf, old)
        return case

    def run(case, action='none', dest=None):
        result = case.run('nested+' + action, 'overwrite', dest=dest)
        sentinel = case.root / 'work.moved' / 'sentinel' if action.startswith('parent:') else case.sentinel
        assert sentinel.read_bytes() == b'outside the leaf'
        return result

    for case in (Case(base), seeded()):
        assert run(case, 'limits:paths') == ('Published', '')
        nested_expect(case.leaf, new)
        assert not case.stages()
        assert run(case) == ('Published', '')
        nested_expect(case.leaf, new)
    for invalid in ('order', 'alias', 'parent', 'prefix', 'dot', 'separator', 'other', 'mode', 'content'):
        case = seeded()
        assert run(case, f'invalid:{invalid}') == ('Invalid_Bundle', '')
        nested_expect(case.leaf, old)
        assert not case.stages()
    for make in (lambda p, target: os.link(target, p), lambda p, target: p.symlink_to(target),
                 lambda p, _: os.mkfifo(p, 0o600)):
        case = seeded()
        asset = case.leaf / 'a/x'
        asset.unlink()
        make(asset, case.sentinel)
        saved = asset.lstat()
        assert run(case) == ('Foreign', '')
        assert asset.lstat() == saved and not case.stages()
    for fault in ('Short_Read', 'Read_Close', 'Stream_Close'):
        case = seeded()
        call = 2 if fault == 'Stream_Close' else 1
        assert run(case, f'fault:{fault}@{call}') == ('Foreign', '')
        nested_expect(case.leaf, old)
        assert not case.stages()
    for fault, call in (('File_Close', 2), ('Bundle_Close', 1), ('Dir_Close', 5)):
        case = seeded()
        assert run(case, f'fault:{fault}@{call}') == ('Failed', '')
        nested_expect(case.leaf, old)
        assert not case.stages()
    case = seeded()
    assert run(case, 'stale:Before_Publish') == ('Stale', '')
    nested_expect(case.leaf, old)
    assert not case.stages()
    case = seeded()
    assert run(case, 'parent:Before_Publish') == ('Failed', '')
    nested_expect(case.root / 'work.moved' / 'out', old)
    assert sorted(case.parent.iterdir()) == []
    assert not list((case.root / 'work.moved').glob('.noko-copy-*'))

    for action, point in (('nested-swap', 'Before_Publish'), ('nested-swap', 'Before_Commit'),
                          ('nested-directory', 'Before_Publish'), ('nested-extra', 'Before_Publish')):
        case = seeded()
        status, retained = run(case, f'{action}:{point}')
        assert status == 'Recovery_Required' and case.stages() == [Path(retained)], (action, point, status)
        saved = dict(new)
        if action == 'nested-extra':
            saved['a/extra'] = (0o600, b'foreign')
        nested_expect(Path(retained) / 'bundle', saved)
        if action == 'nested-swap':
            assert (case.parent / 'out.aside').read_bytes() == b'current'
        if action == 'nested-directory':
            assert (case.parent / 'out.aside' / 'x').read_bytes() == b'current'
        nested_expect(case.leaf, old)
        assert run(case) == ('Recovery_Required', retained)
    case = seeded()
    status, retained = run(case, 'nested-old:Committed')
    assert status == 'Committed_Unclean'
    nested_expect(case.leaf, new)
    changed = dict(old)
    changed['a/x'] = (0o600, b'Prior')
    nested_expect(Path(retained) / 'bundle', changed)
    assert run(case) == ('Recovery_Required', retained)
    case = seeded()
    status, retained = run(case, 'block:Published')
    assert status == 'Recovery_Required'
    assert sorted(p.name for p in case.leaf.iterdir()) == ['foreign']
    nested_expect(case.parent / 'out.moved', new)
    nested_expect(Path(retained) / 'bundle', old)
    assert run(case) == ('Recovery_Required', retained)

    for point in ('Validated', 'Staged', 'Before_Publish', 'Published', 'Before_Commit', 'Committed'):
        case = seeded()
        assert run(case, f'kill:{point}') == (None, None)
        visible_new = point in ('Published', 'Before_Commit', 'Committed')
        nested_expect(case.leaf, new if visible_new else old)
        if point == 'Validated':
            assert not case.stages()
        else:
            stage, = case.stages()
            nested_expect(stage / 'bundle', old if visible_new else new)
            assert run(case) == ('Recovery_Required', str(stage))
    case = Case(base)
    target = case.parent / 'deep' / 'out'
    assert run(case, 'kill:Parents_Created', dest=target) == (None, None)
    assert target.parent.is_dir() and not target.exists() and not case.stages(target.parent)
    assert run(case, dest=target) == ('Published', '')
    nested_expect(target, new)

    results = set()
    for budget in range(80):
        case = seeded()
        status, retained = run(case, f'oom:{budget}')
        results.add(status)
        if status == 'Published':
            nested_expect(case.leaf, new)
            assert not case.stages()
            break
        if status == 'Committed_Unclean':
            nested_expect(case.leaf, new)
            nested_expect(Path(retained) / 'bundle', old)
        elif status == 'Recovery_Required':
            nested_expect(case.leaf, old)
            nested_expect(Path(retained) / 'bundle', new)
        else:
            assert status in ('Out_Of_Memory', 'Failed'), (budget, status, retained)
            nested_expect(case.leaf, old)
            assert not case.stages()
    assert {'Out_Of_Memory', 'Failed', 'Published'} <= results, results


def main():
    global CONSUMER
    # acquisition, closing, comparison and releases need a consumer built with WFC_FAULTS.
    groups = {g.__name__: g for g in (publication, failures, races, interruption, unsafe, ancestor, ownership,
                                      acquisition, closing, comparison, allocation, proof, releases, nested)}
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
