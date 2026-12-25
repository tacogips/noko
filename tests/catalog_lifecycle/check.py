#!/usr/bin/env python3
"""Cross-feature lifecycle of one private catalog with real executables.

usage: check.py DEBUG_NOKO SPEED_NOKO PROBE_NOKO

The third binary is built with NOKO_CATALOG_DURABILITY_PROBE and is used only
for the interruption cuts of the upgrade paths.

Every child is owned and bounded. Fixtures are synthetic and live below TMPDIR.
Servers listen on 127.0.0.1 only. Each CLI call is a new process, so every
readback also proves a reopen.
"""
import fcntl
import json
import os
from pathlib import Path
import secrets
import select
import signal
import sqlite3
import subprocess
import sys
import tempfile
from contextlib import ExitStack

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'odin' / 'catalog'))
from check_server import Server, denied  # noqa: E402
from fixture_fds import fixture_fds, fd_env  # noqa: E402
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402


def source(ident, text):
    return ('{"format":"noko-local-v1","id":"%s","entryStepId":"s","nodes":[{"id":"n","kind":"literal",'
            '"text":"%s"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}\n' % (ident, text)).encode()


class Job:
    def __init__(self, stack, binary):
        self.binary = binary
        self.path = Path(stack.enter_context(tempfile.TemporaryDirectory(prefix='lifecycle-',
                                                                         dir=os.environ['TMPDIR']))).resolve()
        for name in ('config', 'store', 'project', 'cwd', 'home', 'logs'):
            (self.path / name).mkdir(mode=0o700)
        self.fds = stack.enter_context(fixture_fds(self.path))
        self.env = {'PATH': '/usr/bin:/bin', 'TMPDIR': os.environ['TMPDIR'], 'HOME': str(self.path / 'home'),
                    'XDG_CONFIG_HOME': str(self.path / 'home' / '.config')}
        fd_env(self.env, self.fds)
        self.requests = 0

    def file(self, name, data):
        path = self.path / 'project' / name
        path.write_bytes(data)
        path.chmod(0o600)

    def key(self):
        self.requests += 1
        return f'{self.requests:032x}'

    def call(self, *args):
        return subprocess.run([self.binary, 'workflow', *args], cwd=self.path / 'cwd', env=self.env,
                              pass_fds=self.fds, capture_output=True, timeout=60)

    def ok(self, *args):
        done = self.call(*args)
        assert done.returncode == 0, (args, done.returncode, done.stdout[:300], done.stderr[:600])
        return done.stdout

    def state(self):
        db = sqlite3.connect((self.path / 'store' / 'catalog.sqlite').as_uri() + '?mode=ro', uri=True)
        try:
            schema = db.execute('SELECT type, name, sql FROM sqlite_master ORDER BY name').fetchall()
            return schema, {name: sorted(db.execute(f'SELECT * FROM "{name}"').fetchall(), key=repr)
                            for kind, name, _ in schema if kind == 'table'}
        finally:
            db.close()

    def refused(self, word, *args):
        before = self.state()
        done = self.call(*args)
        assert done.returncode == 1 and done.stdout == b'' and word in done.stderr, \
            (args, done.returncode, done.stdout[:300], done.stderr[:600])
        assert self.state() == before, ('a refusal wrote', args)

    def edit(self, verb, version, revision, *extra):
        return ('definition', verb, 'demo', '--expected-version', str(version), '--expected-revision', str(revision),
                '--request-id', self.key(), '--yes', '--output', 'json', *extra)

    def bits(self):
        return {row[0]: row[6] for row in self.state()[1]['heads']}


def data_of(response, field):
    status, body = response
    assert status == 200, (field, status, body[:300])
    document = json.loads(body)
    assert not document.get('errors'), (field, document)
    return document['data'][field]


def scenario(stack, binary):
    job = Job(stack, binary)
    job.ok('catalog', 'init')
    for ident in ('demo', 'other', 'third'):
        job.file(ident + '.json', source(ident, ident + ' output'))
        job.ok('catalog', 'import', ident, ident + '.json', '--request', job.key(), '--reason', 'seed')
    authority = json.loads(job.ok('catalog', 'show', 'demo'))['originId'].split('/')[0]

    def snapshot(ident, sequence):
        return f'{authority}/{ident}/{sequence}'

    def run_text(ident, sequence):
        return job.ok('catalog', 'run', ident, '--expected', snapshot(ident, sequence)).strip()

    job.ok('deactivate', 'demo')
    job.refused(b'Inactive', 'catalog', 'run', 'demo', '--expected', snapshot('demo', 1))
    job.ok('activate', 'demo')
    assert run_text('demo', 1) == b'demo output'

    # The first edit of an activation store upgrades to the joint layout.
    edited = json.loads(job.ok(*job.edit('update-prompt', 1, 1, '--node', 'n', '--text', 'edited')))
    assert (edited['version'], edited['revision'], edited['snapshot']) == ('2', 2, snapshot('demo', 2)), edited
    version, = job.state()[1]['meta']
    assert version[2] == 3, version
    assert job.ok('catalog', 'export', 'demo') == source('demo', 'edited')
    job.refused(b'Conflict', *job.edit('update-prompt', 1, 1, '--node', 'n', '--text', 'stale'))
    undone = json.loads(job.ok(*job.edit('undo', 2, 2)))
    assert (undone['version'], undone['revision']) == ('1', 3), undone
    assert job.ok('catalog', 'export', 'demo') == source('demo', 'demo output')
    redone = json.loads(job.ok(*job.edit('redo', 1, 3)))
    assert (redone['version'], redone['revision']) == ('2', 4), redone
    assert run_text('demo', 4) == b'edited'
    job.refused(b'Conflict', 'deactivate', 'demo', '--expected', snapshot('demo', 1))
    job.ok('deactivate', 'demo', '--expected', snapshot('demo', 4))

    job.file('merged.json', source('merged', 'merged output'))
    token = secrets.token_hex(32)

    def server(name, *flags):
        return Server(job.binary, job.env, job.fds, job.path / 'cwd', job.path / 'logs', name,
                      ('--lifecycle', *flags), token)

    query = '{ workflowDefinition(workflowName: "demo") { version { versionId revision %s } } }'
    with server('shared', '--read', '--author', '--activate', '--deactivate', '--consolidate',
                '--replacement-bundle', 'bundle=merged.json') as srv:
        before = job.state()
        denied(srv.gql(query % 'documentJson'))
        denied(srv.gql('{ a: workflowDefinition(workflowName: "demo") { ...F } } '
                       'fragment F on DefinitionNavigationPayload { version { d: documentJson } }'))
        shown = data_of(srv.gql(query % ''), 'workflowDefinition')['version']
        assert shown == {'versionId': '2', 'revision': 4}, shown
        listed = json.loads(data_of(srv.gql('{ catalogList { bytes } }'), 'catalogList')['bytes'])
        assert len(listed['entries']) == 3, listed
        assert job.state() == before

        activate = ('mutation { activateWorkflow(input: {target: {workflowId: "demo", scope: USER, originId: "%s/demo"}, '
                    'expectedDefinitionRevision: "%s", expectedActivationState: DEACTIVATED}) '
                    '{ accepted workflow { originId definitionRevision activationState } errors { code } } }'
                    % (authority, snapshot('demo', 4)))
        accepted = data_of(srv.gql(activate), 'activateWorkflow')
        assert accepted['accepted'] is True and accepted['workflow']['definitionRevision'] == snapshot('demo', 4), accepted

        undo = ('mutation { undoWorkflowDefinition(input: {workflowName: "demo", expectedVersionId: "2", '
                'expectedRevision: 4}) { version { versionId revision } } }')
        moved = data_of(srv.gql(undo), 'undoWorkflowDefinition')['version']
        assert moved == {'versionId': '1', 'revision': 5}, moved
        stale = job.state()
        denied(srv.gql(undo))
        assert job.state() == stale

        targets = ', '.join('{workflowId: "%s", scope: USER, originId: "%s/%s"}' % (i, authority, i)
                            for i in ('other', 'third'))
        merge = ('mutation { consolidateWorkflows(input: {sources: [%s], replacement: {kind: MANAGED_REFERENCE, '
                 'value: "bundle"}, retireMode: DEACTIVATE, request: "%s"}) { accepted workflow { originId '
                 'definitionRevision } errors { code } } }' % (targets, job.key()))
        merged = data_of(srv.gql(merge), 'consolidateWorkflows')
        assert merged == {'accepted': True, 'errors': [],
                          'workflow': {'originId': f'{authority}/merged',
                                       'definitionRevision': snapshot('merged', 1)}}, merged
        # An exact retry of a stable origin returns the original commit.
        committed = job.state()
        assert data_of(srv.gql(merge), 'consolidateWorkflows') == merged
        assert job.state() == committed

        # A mutation that selects source without the grant is refused before it runs.
        redo = ('mutation { redoWorkflowDefinition(input: {workflowName: "demo", expectedVersionId: "1", '
                'expectedRevision: 5}) { version { versionId revision %s } } }')
        denied(srv.gql(redo % 'd: documentJson'))
        assert job.state() == committed
        moved = data_of(srv.gql(redo % ''), 'redoWorkflowDefinition')['version']
        assert moved == {'versionId': '2', 'revision': 6}, moved

        update = ('mutation { updateWorkflowDefinitionPrompt(input: {workflowName: "demo", expectedVersionId: "2", '
                  'expectedRevision: 6, nodeId: "n", field: "prompt", text: "wired"}) '
                  '{ version { versionId revision } } }')
        moved = data_of(srv.gql(update), 'updateWorkflowDefinitionPrompt')['version']
        assert moved == {'versionId': '7', 'revision': 7}, moved
        stale = job.state()
        denied(srv.gql(update))
        assert job.state() == stale

        deactivate = ('mutation { deactivateWorkflow(input: {target: {workflowId: "demo", scope: USER, '
                      'originId: "%s/demo"}, expectedDefinitionRevision: "%s", expectedActivationState: ACTIVE}) '
                      '{ accepted workflow { originId definitionRevision activationState } errors { code } } }'
                      % (authority, snapshot('demo', 7)))
        stopped = data_of(srv.gql(deactivate), 'deactivateWorkflow')
        assert stopped == {'accepted': True, 'errors': [],
                           'workflow': {'originId': f'{authority}/demo', 'definitionRevision': snapshot('demo', 7),
                                        'activationState': 'DEACTIVATED'}}, stopped

    assert job.bits() == {'demo': 0, 'other': 0, 'third': 0, 'merged': 1}
    job.refused(b'Inactive', 'catalog', 'run', 'demo', '--expected', snapshot('demo', 7))
    job.ok('activate', 'demo')
    assert run_text('demo', 7) == b'wired'
    assert run_text('merged', 1) == b'merged output'
    job.refused(b'Inactive', 'catalog', 'run', 'other', '--expected', snapshot('other', 2))
    assert job.ok('catalog', 'export', 'other') == source('other', 'other output')

    with server('source', '--read', '--source') as srv:
        shown = data_of(srv.gql(query % 'documentJson'), 'workflowDefinition')['version']
        assert shown['documentJson'].encode() == source('demo', 'wired'), shown
        # Without the grant the mutation is never accepted and writes nothing.
        before = job.state()
        status, body = srv.gql(activate.replace('"%s/demo"' % authority, '"%s/third"' % authority)
                               .replace('workflowId: "demo"', 'workflowId: "third"')
                               .replace(snapshot('demo', 4), snapshot('third', 2)))
        document = json.loads(body) if status == 200 else {}
        assert not ((document.get('data') or {}).get('activateWorkflow') or {}).get('accepted'), (status, body[:300])
        assert job.state() == before


ACTIVATION_UPGRADE_CUTS = ('activation-after-column-v1', 'activation-after-marker-table-v1',
                           'activation-after-marker-v1')
TOGGLE_CUTS = ('activation-before-begin-v1', *ACTIVATION_UPGRADE_CUTS, 'activation-after-update-v1',
               'activation-before-commit-v1', 'activation-after-commit-v1')
CONSOLIDATE_CUTS = ('consolidate-before-begin-v1', 'consolidate-after-replacement-v1',
                    'consolidate-between-sources-v1', 'consolidate-before-receipt-v1',
                    'consolidate-after-receipt-v1', 'consolidate-before-commit-v1',
                    'consolidate-after-commit-v1')
EDIT_CUTS = ('apply-between-items-v1', 'apply-after-receipt-v1', 'apply-before-commit-v1',
             'apply-after-commit-v1')
# Every write that moves a single-extension store to the joint layout, with each
# cut that write reaches. A listed cut that is not reached fails the run.
UPGRADES = (
    ('consolidate', 'toggle', TOGGLE_CUTS),
    ('edit', 'toggle', TOGGLE_CUTS),
    ('toggle', 'consolidate', CONSOLIDATE_CUTS),
    ('edit', 'consolidate', CONSOLIDATE_CUTS + ACTIVATION_UPGRADE_CUTS),
    ('consolidate', 'edit', EDIT_CUTS + ACTIVATION_UPGRADE_CUTS),
    ('toggle', 'edit', EDIT_CUTS),
)


def seeded(stack, binary):
    job = Job(stack, binary)
    job.ok('catalog', 'init')
    for ident in ('demo', 'other', 'third'):
        job.file(ident + '.json', source(ident, ident + ' output'))
        job.ok('catalog', 'import', ident, ident + '.json', '--request', job.key(), '--reason', 'seed')
    job.authority = json.loads(job.ok('catalog', 'show', 'demo'))['originId'].split('/')[0]
    return job


def write_args(job, kind):
    """One effective write. The same argument vector is also the exact retry."""
    if kind == 'toggle':
        return ('deactivate', 'demo')
    if kind == 'edit':
        return job.edit('update-prompt', 1, 1, '--node', 'n', '--text', 'edited')
    job.file('merged.json', source('merged', 'merged output'))
    sources = [word for ident in ('other', 'third')
               for word in ('--source', ident, '--source-origin', f'{ident}={job.authority}/{ident}')]
    return ('consolidate', *sources, '--replacement', 'merged.json', '--retire', 'deactivate',
            '--request', job.key())


def version_of(state):
    meta, = state[1]['meta']
    return meta[2]


def interrupt(job, probe, point, args, stack):
    """Kill an owned probe child while it is stopped at one durability cut."""
    sr, sw = os.pipe()
    cr, cw = os.pipe()
    for fd in (sr, sw, cr, cw):
        stack.callback(os.close, fd)
    safe = tuple(fcntl.fcntl(fd, fcntl.F_DUPFD, 20) for fd in job.fds)
    sw2, cr2 = (fcntl.fcntl(fd, fcntl.F_DUPFD, 10) for fd in (sw, cr))
    for fd in (*safe, sw2, cr2):
        stack.callback(os.close, fd)
        os.set_inheritable(fd, True)
    env = dict(job.env, NOKO_CATALOG_DURABILITY_TEST=point)
    fd_env(env, safe)

    def setup():
        os.dup2(sw2, 3)
        os.dup2(cr2, 4)

    child = subprocess.Popen([probe, 'workflow', *args], cwd=job.path / 'cwd', env=env, close_fds=False,
                             preexec_fn=setup, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    try:
        os.write(cw, b'NOKODUR1')
        assert select.select([sr], [], [], 15)[0], (point, args, 'cut timeout')
        assert os.read(sr, 2) == b'D\n', (point, args)
        child.kill()
        child.communicate(timeout=30)
        assert child.returncode == -signal.SIGKILL, (point, child.returncode)
    finally:
        if child.poll() is None:
            child.kill()
            child.communicate(timeout=15)


def check_upgrade_interruption(binary, probe):
    for first, second, cuts in UPGRADES:
        for point in cuts:
            with ExitStack() as stack:
                job = seeded(stack, binary)
                job.ok(*write_args(job, first))
                old = job.state()
                assert version_of(old) in (1, 2), (first, version_of(old))
                args = write_args(job, second)
                interrupt(job, probe, point, args, stack)
                # The product reopens first, which completes any rollback.
                job.ok('catalog', 'list')
                observed = job.state()
                if point.endswith('-after-commit-v1'):
                    assert observed != old and version_of(observed) == 3, (first, second, point)
                    # The reply was lost. An exact retry changes nothing.
                    job.ok(*args)
                    assert job.state() == observed, (first, second, point)
                else:
                    assert observed == old, ('partial upgrade', first, second, point)
                    job.ok(*args)
                    assert version_of(job.state()) == 3, (first, second, point)


def together(job, commands):
    """Start owned children at once and reap every one."""
    children, results = [], []
    try:
        for args in commands:
            children.append(subprocess.Popen([job.binary, 'workflow', *args], cwd=job.path / 'cwd', env=job.env,
                                             pass_fds=job.fds, stdout=subprocess.PIPE, stderr=subprocess.PIPE))
        for child in children:
            out, err = child.communicate(timeout=60)
            results.append((child.returncode, out, err))
    finally:
        for child in children:
            if child.poll() is None:
                child.kill()
                child.communicate(timeout=15)
    return results


def check_edit_race(stack, binary):
    """Writers at one definition fence publish at most once."""
    job = seeded(stack, binary)
    job.ok(*write_args(job, 'edit'))
    before = job.state()
    results = together(job, [job.edit('undo', 2, 2) for _ in range(6)])
    winners = [r for r in results if r[0] == 0]
    assert len(winners) <= 1, results
    for code, out, err in results:
        assert code == 0 or (code == 1 and out == b'' and (b'Conflict' in err or b'Busy' in err)), results
    if not winners:
        assert job.state() == before, results
        job.ok(*job.edit('undo', 2, 2))
    after = job.state()
    for table in ('history', 'receipts', 'definition_events'):
        assert len(after[1][table]) == len(before[1][table]) + 1, (table, results)


def check_selection_race(stack, binary):
    """Selection against deactivation leaves only a serial outcome."""
    job = seeded(stack, binary)
    run = ('catalog', 'run', 'demo', '--expected', f'{job.authority}/demo/1')
    for _ in range(8):
        selected, toggled = together(job, (run, ('deactivate', 'demo')))
        code, out, err = selected
        assert (code == 0 and out.strip() == b'demo output') or \
            (code == 1 and out == b'' and any(w in err for w in (b'Inactive', b'Busy', b'In_Use'))), selected
        code, out, err = toggled
        assert code == 0 or (code == 1 and (b'Busy' in err or b'In_Use' in err)), toggled
        if code != 0:
            job.ok('deactivate', 'demo')
        job.refused(b'Inactive', *run)
        job.ok('activate', 'demo')


def check_damage(binary):
    """An unfamiliar object in a joint store refuses reads and writes unchanged."""
    for statement in ('CREATE TABLE extra (x)', 'CREATE INDEX extra_index ON receipts(reason)',
                      'CREATE VIEW extra_view AS SELECT id FROM heads',
                      'CREATE TRIGGER extra_trigger AFTER INSERT ON history BEGIN SELECT 1; END'):
        with ExitStack() as stack:
            job = seeded(stack, binary)
            for kind in ('toggle', 'consolidate', 'edit'):
                job.ok(*write_args(job, kind))
            assert version_of(job.state()) == 3
            db = sqlite3.connect(job.path / 'store' / 'catalog.sqlite')
            try:
                db.execute(statement)
                db.commit()
            finally:
                db.close()
            job.refused(b'Corrupt', 'catalog', 'list')
            job.refused(b'Corrupt', 'activate', 'demo')


def main():
    if len(sys.argv) != 4:
        raise SystemExit(__doc__)
    debug, speed, probe = (str(Path(p).resolve(strict=True)) if p else "" for p in sys.argv[1:])
    for binary in check_modes.given((debug, speed)):
        for check in (scenario, check_edit_race, check_selection_race):
            with ExitStack() as stack:
                check(stack, binary)
            print(f'ok: {check.__name__} {binary}', flush=True)
        check_damage(binary)
        print(f'ok: check_damage {binary}', flush=True)
    check_upgrade_interruption(debug, probe)
    print('ok: check_upgrade_interruption', flush=True)
    print(f'catalog lifecycle: {len(check_modes.given((debug, speed)))} executables passed')


if __name__ == '__main__':
    main()
