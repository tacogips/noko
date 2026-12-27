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
import http.client
import json
import os
from pathlib import Path
import secrets
import shutil
import select
import signal
import socket
import sqlite3
import subprocess
import sys
import tempfile
import time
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


def check_work_host(binary, probe, sanitizers=("", "address", "thread")):
    """Run counted Work host fixtures beside the real catalog socket."""
    sys.path.insert(0, str(ROOT / "tests" / "task_command"))
    import process as work

    evidence = Path(tempfile.mkdtemp(prefix="catalog-work-evidence.", dir=ROOT / ".raven")).resolve()
    print(f"Work host evidence: {evidence}", flush=True)
    checked = subprocess.run(["odin", "check", "odin/cmd/noko", "-vet", "-vet-nil-deref",
                              "-vet-uninitialized", "-vet-atomic-access",
                              "-vet-packages:main,taskcommand,reconcilestore"],
                             cwd=ROOT, capture_output=True, timeout=120)
    check_log = evidence / "vet.log"
    check_log.write_bytes(checked.stdout + checked.stderr + f"\nexit status: {checked.returncode}\n".encode())
    assert checked.returncode == 0, check_log
    with ExitStack() as stack:
        work.BASE = Path(stack.enter_context(tempfile.TemporaryDirectory(prefix="work-host-", dir=os.environ["TMPDIR"]))).resolve()
        # Use the production source tree with the one counted Work fixture.
        # Like the catalog launch gate, reuse the webcollect ASan version marker
        # without importing the independent packages' test-only markers.
        sandbox = Path(stack.enter_context(tempfile.TemporaryDirectory(prefix="work-source-", dir=os.environ["TMPDIR"])))
        shutil.copytree(ROOT / "odin", sandbox / "odin", symlinks=True,
                        ignore=shutil.ignore_patterns(".raven", "*.bin", "proofs", "*_test.odin"))
        for shared in ("vendor", "examples", "tests"):
            (sandbox / shared).symlink_to(ROOT / shared)
        package = sandbox / "odin" / "cmd" / "noko"
        # The Work fixture needs a provisioned store and listener. Stage it only
        # in this dedicated integration package, which requires its own count.
        shutil.copy2(ROOT / "tests/catalog_lifecycle/catalog_work_darwin_test.odin", package)
        shutil.copy2(ROOT / "odin/cmd/noko/records_owner_darwin_test.odin", package)
        for sanitizer in sanitizers:
            label = sanitizer or "checked"
            job = seeded(stack, binary)
            home, store = work.run_store(f"catalog-{label}", binary,
                                         [work.work_suspension_flow(), work.chain("drain", work.compose("drained", {}))])
            for ident in ("task-2", "task-3"):
                task = work.task(ident, "ready", workflow="drain")
                if ident == "task-2":
                    task["guard"]["lease"] = {"ttlMs": 4000, "heartbeatMs": 50}
                store.add(task)
            test_binary = evidence / f"work-host-{label}"
            args = ["odin", "test", str(package), *check_modes.plain(), "-vet", "-vet-nil-deref",
                    "-vet-uninitialized", "-vet-atomic-access", "-vet-packages:main,taskcommand,reconcilestore",
                    "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", "-define:ODIN_TEST_THREADS=1", "-keep-executable",
                    "-define:NOKO_WORK_HOST_TEST=true", "-define:NOKO_CATALOG_DURABILITY_PROBE=true",
                    "-define:ODIN_TEST_NAMES=catalog_work_counts_host_custody_and_reopen", f"-out:{test_binary}"]
            if sanitizer:
                args += ["-debug", f"-sanitize:{sanitizer}"]
            env = dict(os.environ, **{k: v for k, v in job.env.items() if k != "PATH"})
            env["NOKO_TEST_WORK_DATABASE"] = str(store.path)
            env["ASAN_OPTIONS"] = "detect_stack_use_after_return=1"
            token = "a" * 64
            log = evidence / f"{label}.log"
            child = subprocess.Popen(args, cwd=ROOT, env=env, pass_fds=job.fds, stdin=subprocess.PIPE,
                                     stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
            consumed = bytearray()
            port = None
            try:
                child.stdin.write((token + "\n").encode())
                child.stdin.close()
                child.stdin = None
                deadline = time.monotonic() + 140
                while b"work-held\n" not in consumed:
                    if not select.select([child.stdout], [], [], max(0, deadline - time.monotonic()))[0]:
                        raise AssertionError(f"work host fixture timed out, log {log}")
                    data = os.read(child.stdout.fileno(), 65536)
                    if not data:
                        raise AssertionError(f"work host exited before the custody barrier, log {log}")
                    consumed.extend(data)
                candidates = [line for line in consumed.splitlines() if line.startswith(b"http://127.0.0.1:")]
                assert len(candidates) == 1, candidates
                port = int(candidates[0].split(b":")[2].split(b"/")[0])
                assert store.sql("SELECT state FROM work_attempts ORDER BY task_id") == [("running",), ("running",)]
                registrations = store.sql("SELECT json_extract(payload_json,'$.registration') FROM work_evidence "
                                          "WHERE json_extract(payload_json,'$.kind')='workflow' ORDER BY task_id")
                assert registrations == [("delivered",), ("queued",)], registrations
                assert work.task_row(store) == ("running", 2, 1)
                connection = http.client.HTTPConnection("127.0.0.1", port, timeout=10)
                try:
                    connection.request("POST", "/graphql", json.dumps({"query": "{ __typename }"}),
                                       {"Content-Type": "application/json", "Authorization": f"Bearer {token}"})
                    response = connection.getresponse()
                    response.read()
                    assert response.status == 200, response.status
                finally:
                    connection.close()
                tail, _ = child.communicate(timeout=30)
                consumed.extend(tail)
                assert child.returncode == 0 and b"Finished 1 test" in consumed and b"work-drained" in consumed, log
            finally:
                if child.poll() is None:
                    child.kill()
                    tail, _ = child.communicate(timeout=20)
                    consumed.extend(tail)
                log.write_bytes(bytes(consumed) + f"\nexit status: {child.returncode}\n".encode())
            with socket.socket() as port_check:
                port_check.settimeout(3)
                assert port_check.connect_ex(("127.0.0.1", port)) != 0, "catalog ingress remained open"
            assert store.sql("SELECT id,state,version,fence FROM work_tasks ORDER BY id") == [
                ("task-1", "waiting", 3, 2), ("task-2", "succeeded", 3, 2), ("task-3", "ready", 1, 0)]
            assert store.sql("SELECT COUNT(*) FROM work_attempts") == [(2,)]
            assert store.sql("SELECT COUNT(*) FROM workflow_runtime_executions") == [(3,)]
            source_id = store.sql("SELECT session_id FROM work_attempts WHERE task_id='task-1'")[0][0]
            work.check_signed_suspension(store, source_id)
            if not sanitizer:
                check_work_report_cuts(binary, probe, test_binary, evidence)
                check_work_orphan_mutants(probe, sandbox, evidence)


def check_work_orphan_mutants(probe, source_tree, evidence):
    import process as work

    source = source_tree / "odin/taskcommand/run_custody.odin"
    original = source.read_text()
    variants = (
        ("overbroad-orphan-refusal", "return f.registration == .Delivered && f.mode == .Foreground",
         "return f.registration == .Stopped && f.mode == .Foreground"),
        ("unverified-orphan-release", "f.process == .Absent && f.in_process_tree", "f.in_process_tree"),
    )
    try:
        for name, guard, mutant in variants:
            assert original.count(guard) == 1, name
            source.write_text(original.replace(guard, mutant))
            binary = evidence / f"work-mutant-{name}"
            build = subprocess.run(["odin", "build", str(source_tree / "odin/cmd/noko"), *check_modes.plain(),
                                    "-vet", "-vet-packages:main,taskcommand,reconcilestore",
                                    "-define:NOKO_CATALOG_DURABILITY_PROBE=true", f"-out:{binary}"],
                                   cwd=ROOT, capture_output=True, timeout=180)
            log = evidence / f"mutant-{name}.log"
            log.write_bytes(build.stdout + build.stderr + f"\nexit status: {build.returncode}\n".encode())
            assert build.returncode == 0 and binary.is_file(), log
            if name == "overbroad-orphan-refusal":
                for story in ("exec-killed", "exec-killed-reject"):
                    home, store, child = work.start_long_run(f"{story}-mutant", binary)
                    try:
                        child.kill()
                        code, _, _ = work.finished(child)
                        assert code == -signal.SIGKILL, code
                    finally:
                        if child.poll() is None:
                            child.kill()
                            child.communicate(timeout=20)
                    _, result = work.expire_run(home, store)
                    assert result[0] == 1 and result[1] == "" and "custody could not be verified" in result[2], result
                    assert work.task_row(store) == ("running", 2, 1)
                    with log.open("a") as out:
                        print(f"{story}: first difference at committed-prefix reconciliation: {result!r}", file=out)
            else:
                home, store = work.run_store("unverified-release-mutant", binary,
                                             [work.chain("held", work.compose("prefix", {}), work.compose("late", {}))])
                with work.held_work(binary, home.env, "work-second-result", ["task", "run", "task-1"]) as (child, control):
                    session, result = work.expire_run(home, store)
                    assert result == (0, work.compact([session]) + "\n", ""), result
                    assert work.task_row(store) == ("running", 3, 2)
                    os.write(control, b"R")
                    code, _, _ = work.finished(child)
                    assert code == 1, code
                    with log.open("a") as out:
                        print(f"held live worker: first difference at reconciliation: {result!r}", file=out)
    finally:
        source.write_text(original)
    assert source.read_text() == original, "mutant changed the restored source"
    log = evidence / "restored-orphan.log"
    separate = work.BASE
    work.BASE = separate / "restored"
    work.BASE.mkdir(mode=0o700)
    try:
        work.check_interruptions(probe)
        work.check_live_custody(probe)
        log.write_text(f"{probe}\nrestored killed and live foreground reconciliation passed\nexit status: 0\n")
    finally:
        work.BASE = separate


def check_work_report_cuts(binary, probe, reporter, evidence):
    import process as work

    work.check_live_custody(probe)
    work.check_work_pending_report_cancel(probe)
    work.check_work_contention_and_delivery_cuts(probe)
    for cut in ("work-suspend-before", "work-suspend-after", "work-report-before", "work-report-after"):
        home, store = work.run_store(cut, binary, [work.work_suspension_flow()])
        work.interrupt_work(probe, home.env, cut, ["task", "run", "task-1"])
        source_id = store.sql("SELECT session_id FROM work_attempts")[0][0]
        if cut == "work-suspend-before":
            work.check_session(store, source_id, "running", [{"value": 7}])
            assert not store.sql("SELECT id FROM work_handovers")
            assert store.sql("SELECT phase FROM workflow_session_claims") == [("active",)]
            assert work.task_row(store) == ("running", 2, 1)
            continue
        already = cut == "work-report-after"
        work.check_signed_suspension(store, source_id, packet_expected=already)
        snapshot = work.session_rows(store, source_id)
        if cut == "work-suspend-after":
            check_work_report_bindings(home, store, reporter, evidence, source_id)
        if cut == "work-report-before":
            env = dict(home.env, NOKO_TEST_WORK_DATABASE=str(store.path), NOKO_TEST_WORK_SOURCE=source_id,
                       NOKO_TEST_WORK_EXPECT="race")
            children = []
            try:
                for _ in range(2):
                    children.append(subprocess.Popen([str(reporter)], env=env, stdin=subprocess.DEVNULL,
                                                     stdout=subprocess.PIPE, stderr=subprocess.PIPE))
                reports = []
                for index, child in enumerate(children):
                    out, err = child.communicate(timeout=30)
                    (evidence / f"report-race-{index}.log").write_bytes(
                        out + err + f"\nexit status: {child.returncode}\n".encode())
                    assert child.returncode == 0 and b"Finished 1 test" in out + err
                    reports.append(b"work-report-published" in out)
                assert sorted(reports) == [False, True], reports
                already = True
            finally:
                for child in children:
                    if child.poll() is None:
                        child.kill()
                        child.communicate(timeout=15)
        for attempt in range(2):
            publishes = not already and attempt == 0
            env = dict(home.env, NOKO_TEST_WORK_DATABASE=str(store.path), NOKO_TEST_WORK_SOURCE=source_id,
                       NOKO_TEST_WORK_EXPECT="publish" if publishes else "observe")
            done = subprocess.run([str(reporter)], env=env, stdin=subprocess.DEVNULL, capture_output=True, timeout=30)
            report = evidence / f"{cut}-reopen-{attempt}.log"
            report.write_bytes(done.stdout + done.stderr + f"\nexit status: {done.returncode}\n".encode())
            assert done.returncode == 0 and b"Finished 1 test" in done.stdout + done.stderr, report
            assert work.session_rows(store, source_id) == snapshot
            work.check_signed_suspension(store, source_id)
            rows = work.run_rows(store)
            if attempt == 1:
                assert rows == previous_rows, "reopen repeated the report"
            previous_rows = rows
        work.ok(home, ("answer", "task-1", "--question", "q", "--answer-json", "{}"),
                '{"state":"scheduled","taskId":"task-1"}\n')
        work.refused(home, store, ("run", "task-1"), "task reservation is pending")


def check_work_report_bindings(home, store, reporter, evidence, source):
    import process as work

    # Keep the committed report unchanged and corrupt one observed fact at a time.
    work_evidence = "WHERE session_id=? AND json_extract(payload_json,'$.kind')='workflow'"
    registration = store.sql("SELECT payload_json FROM work_evidence " + work_evidence, (source,))[0][0]
    header = store.sql("SELECT header_json FROM workflow_runtime_snapshots WHERE session_id=?", (source,))[0][0]
    task = store.sql("SELECT payload_json FROM work_tasks WHERE id='task-1'")[0][0]
    expiry = store.sql("SELECT expires_at FROM work_leases WHERE session_id=?", (source,))[0][0]
    for name, change, restore, original in (
        ("key", "UPDATE work_evidence SET payload_json=json_set(payload_json,'$.custody.reportKey','0') " + work_evidence,
         "UPDATE work_evidence SET payload_json=? " + work_evidence, registration),
        ("signature", "UPDATE work_evidence SET payload_json=json_set(payload_json,'$.report.signature','0') " + work_evidence,
         "UPDATE work_evidence SET payload_json=? " + work_evidence, registration),
        ("question", "UPDATE workflow_runtime_snapshots SET header_json=json_set(header_json,'$.handover.question.text','no') WHERE session_id=?",
         "UPDATE workflow_runtime_snapshots SET header_json=? WHERE session_id=?", header),
        ("step", "UPDATE workflow_runtime_snapshots SET header_json=json_set(header_json,'$.currentStepId','prefix') WHERE session_id=?",
         "UPDATE workflow_runtime_snapshots SET header_json=? WHERE session_id=?", header),
        ("guard", "UPDATE work_tasks SET payload_json=json_set(payload_json,'$.guard.onViolation','wait') WHERE id='task-1' AND ? IS NOT NULL",
         "UPDATE work_tasks SET payload_json=? WHERE id='task-1' AND ? IS NOT NULL", task),
        ("expired", "UPDATE work_leases SET expires_at='2000-01-01T00:00:00Z' WHERE session_id=?",
         "UPDATE work_leases SET expires_at=? WHERE session_id=?", expiry),
    ):
        store.sql(change, (source,))
        before = work.run_rows(store)
        env = dict(home.env, NOKO_TEST_WORK_DATABASE=str(store.path), NOKO_TEST_WORK_SOURCE=source,
                   NOKO_TEST_WORK_EXPECT="refuse")
        done = subprocess.run([str(reporter)], env=env, stdin=subprocess.DEVNULL, capture_output=True, timeout=30)
        log = evidence / f"report-reject-{name}.log"
        log.write_bytes(done.stdout + done.stderr + f"\nexit status: {done.returncode}\n".encode())
        assert done.returncode == 0 and b"Finished 1 test" in done.stdout + done.stderr, log
        assert work.run_rows(store) == before, f"invalid {name} changed custody"
        store.sql(restore, (original, source))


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
    check_work_host(debug, probe)
    print('ok: check_work_host', flush=True)
    print(f'catalog lifecycle: {len(check_modes.given((debug, speed)))} executables passed')


if __name__ == '__main__':
    main()
