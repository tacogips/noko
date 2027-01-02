"""Exercise workflow activation on real built executables.

usage: check.py DEBUG_NOKO SPEED_NOKO PROBE_NOKO

Every process is an owned foreground child over synthetic fixtures in private
temporary directories. Servers listen on 127.0.0.1 only and are reaped. The
third binary is built with NOKO_CATALOG_DURABILITY_PROBE and is used for the
interruption cuts.
"""
import fcntl
import json
import os
import secrets
import select
import signal
import sqlite3
import subprocess
import sys
import tempfile
from contextlib import ExitStack, contextmanager
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'odin' / 'catalog'))
from check_server import Server, denied  # noqa: E402
from fixture_fds import fixture_fds, fd_env  # noqa: E402
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402

CUTS = ('activation-before-begin-v1', 'activation-after-column-v1', 'activation-after-marker-table-v1',
        'activation-after-marker-v1', 'activation-after-update-v1', 'activation-before-commit-v1',
        'activation-after-commit-v1')
PAYLOAD_FIELDS = ('accepted overwritten workflow { workflowId originId definitionRevision activationState } '
                  'retiredWorkflows { workflowId } errors { code message }')


def workflow(ident, text):
    return json.dumps({'format': 'noko-local-v1', 'id': ident, 'entryStepId': 's',
                       'nodes': [{'id': 'n', 'kind': 'literal', 'text': text}],
                       'steps': [{'id': 's', 'nodeId': 'n'}], 'transitions': []},
                      separators=(',', ':')).encode()


class Job:
    """One private catalog with two imported workflows."""

    def __init__(self, stack, binary, seed=True):
        self.binary = binary
        directory = stack.enter_context(tempfile.TemporaryDirectory(prefix='activation-', dir=os.environ['TMPDIR']))
        self.path = Path(directory).resolve()
        os.chmod(self.path, 0o700)
        for name in ('config', 'store', 'project', 'cwd', 'home', 'logs'):
            (self.path / name).mkdir(mode=0o700)
        self.fds = stack.enter_context(fixture_fds(self.path))
        self.env = {k: os.environ[k] for k in ('PATH', 'TMPDIR') if k in os.environ}
        self.env.update(HOME=str(self.path / 'home'), XDG_CONFIG_HOME=str(self.path / 'home' / '.config'))
        fd_env(self.env, self.fds)
        self.db = self.path / 'store' / 'catalog.sqlite'
        self.snapshots = {}
        self.requests = 0
        if not seed:
            return
        self.ok('workflow', 'catalog', 'init')
        for ident in ('demo', 'other'):
            source = self.path / 'project' / (ident + '.json')
            source.write_bytes(workflow(ident, ident + ' output'))
            source.chmod(0o600)
            self.requests += 1
            receipt = json.loads(self.ok('workflow', 'catalog', 'import', ident, ident + '.json', '--request',
                                         f'{self.requests:032x}', '--reason', 'seed'))
            self.snapshots[ident] = receipt['snapshots'][0]
        self.authority = self.snapshots['demo'].split('/')[0]

    def call(self, *args, binary=None):
        return subprocess.run([binary or self.binary, *args], cwd=self.path / 'cwd', env=self.env,
                              pass_fds=self.fds, capture_output=True, timeout=30)

    def ok(self, *args):
        done = self.call(*args)
        assert done.returncode == 0, (args, done.returncode, done.stdout[:300], done.stderr[:300])
        return done.stdout

    def refused(self, word, *args, code=1):
        before = self.state() if self.db.exists() else None
        done = self.call(*args)
        assert done.returncode == code and done.stdout == b'' and word in done.stderr, \
            (args, done.returncode, done.stdout[:300], done.stderr[:300])
        if before is not None:
            assert self.state() == before, ('refusal changed storage', args)

    def state(self):
        with sqlite3.connect(self.db.as_uri() + '?mode=ro', uri=True) as con:
            names = [n for (n,) in con.execute("SELECT name FROM sqlite_master WHERE type='table' ORDER BY name")]
            return {n: sorted(con.execute(f'SELECT * FROM "{n}"').fetchall(), key=repr) for n in names}

    def origin(self, ident):
        return f'{self.authority}/{ident}'

    def toggle(self, verb, ident, *flags):
        return self.ok('workflow', verb, ident, *flags)

    def run_workflow(self, ident):
        return self.ok('workflow', 'catalog', 'run', ident, '--expected', self.snapshots[ident]).strip()

    def refused_run(self, ident):
        self.refused(b'Inactive', 'workflow', 'catalog', 'run', ident, '--expected', self.snapshots[ident])

    def show(self, ident):
        return json.loads(self.ok('workflow', 'catalog', 'show', ident))


def definitions(state):
    """Everything that activation must preserve."""
    heads = sorted((row[:6] for row in state['heads']), key=repr)
    return heads, {n: state[n] for n in ('meta', 'history', 'content', 'receipts', 'receipt_items')}


def bits(state):
    return {row[0]: (row[6] if len(row) == 7 else 1) for row in state['heads']}


def check_help(job):
    bare = {k: os.environ[k] for k in ('PATH', 'TMPDIR') if k in os.environ}
    for verb in ('activate', 'deactivate'):
        done = subprocess.run([job.binary, 'workflow', verb, '--help'], cwd=job.path / 'cwd', env=bare,
                              capture_output=True, timeout=30)
        assert done.returncode == 0 and verb.encode() in done.stdout and done.stderr == b'', (verb, done)
    done = subprocess.run([job.binary, 'workflow', 'catalog', '--help'], cwd=job.path / 'cwd', env=bare,
                          capture_output=True, timeout=30)
    assert done.returncode == 0 and b'deactivate' in done.stdout, done


def check_cli(job):
    check_help(job)
    seeded = job.state()
    assert len(seeded) == 6
    for flags in (('--scope', 'project'), ('--expected-active', 'maybe'), ('--reason', 'x'), ('--output', 'yaml'),
                  ('--expected', job.snapshots['other']), ('--scope', 'auto', '--scope', 'auto')):
        job.refused(b'usage', 'workflow', 'deactivate', 'demo', *flags, code=2)
    job.refused(b'usage', 'workflow', 'deactivate', code=2)
    # An effective no-op keeps the legacy layout.
    assert job.toggle('activate', 'demo').strip() == b'demo'
    assert job.state() == seeded
    job.refused(b'Missing', 'workflow', 'deactivate', 'absent')
    job.refused(b'Conflict', 'workflow', 'deactivate', 'demo', '--expected-active', 'false')
    job.refused(b'Conflict', 'workflow', 'deactivate', 'demo', '--expected', f'{job.authority}/demo/2')
    job.refused(b'Invalid_Target', 'workflow', 'deactivate', 'demo', '--origin-id', job.origin('other'))
    foreign = ('0' if job.authority[0] != '0' else '1') + job.authority[1:]
    job.refused(b'Invalid_Target', 'workflow', 'deactivate', 'demo', '--origin-id', f'{foreign}/demo')

    result = json.loads(job.toggle('deactivate', 'demo', '--output', 'json', '--origin-id', job.origin('demo'),
                                   '--expected', job.snapshots['demo'], '--expected-active', 'true'))
    assert result == {'id': 'demo', 'workflow_id': 'demo', 'active': False, 'revision': 1,
                      'snapshot': job.snapshots['demo'], 'originId': job.origin('demo')}, result
    after = job.state()
    assert len(after) == 7 and 'activation_format' in after
    assert definitions(after) == definitions(seeded)
    assert bits(after) == {'demo': 0, 'other': 1}
    job.refused_run('demo')
    assert job.run_workflow('other') == b'other output'
    shown = job.show('demo')
    assert shown['activationState'] == 'DEACTIVATED' and shown['originId'] == job.origin('demo'), shown
    assert job.show('other')['activationState'] == 'ACTIVE'
    assert job.ok('workflow', 'catalog', 'export', 'demo') == workflow('demo', 'demo output')
    # A retried import still replays its original receipt after the upgrade.
    receipt = json.loads(job.ok('workflow', 'catalog', 'import', 'demo', 'demo.json', '--request', f'{1:032x}',
                                '--reason', 'seed'))
    assert receipt['snapshots'] == [job.snapshots['demo']] and job.state() == after, receipt
    # Stale and already desired still conflicts. The unconditional repeat succeeds.
    job.refused(b'Conflict', 'workflow', 'deactivate', 'demo', '--expected-active', 'true')
    job.toggle('deactivate', 'demo')
    assert job.state() == after
    job.toggle('activate', 'demo', '--expected-active', 'false')
    assert job.run_workflow('demo') == b'demo output'
    assert definitions(job.state()) == definitions(seeded)


def mutation(job, field, ident, state, *, scope='USER', origin=None, alias=''):
    return (f'{alias}{field}(input: {{target: {{workflowId: "{ident}", scope: {scope}, '
            f'originId: "{origin or job.origin(ident)}"}}, expectedDefinitionRevision: "{job.snapshots[ident]}", '
            f'expectedActivationState: {state}}}) {{ {PAYLOAD_FIELDS} }}')


def payload(response, field):
    status, body = response
    assert status == 200, (field, status, body[:300])
    document = json.loads(body)
    assert not document.get('errors'), document
    return document['data'][field]


def check_graphql(job):
    token = secrets.token_hex(32)

    def server(name, *flags):
        return Server(job.binary, job.env, job.fds, job.path / 'cwd', job.path / 'logs', name, flags, token)

    # CLI deactivation observed and reversed over GraphQL.
    job.toggle('deactivate', 'demo')
    with server('activate', '--activate') as srv:
        before = job.state()
        denied(srv.gql('mutation { ' + mutation(job, 'deactivateWorkflow', 'demo', 'ACTIVE') + ' }'))
        denied(srv.gql('{ workflowActivationOnly }'))
        denied(srv.gql('{ catalogList { bytes } }'))
        one = mutation(job, 'activateWorkflow', 'demo', 'DEACTIVATED')
        denied(srv.gql('mutation { ' + mutation(job, 'activateWorkflow', 'demo', 'DEACTIVATED', alias='a: ') + ' }'))
        denied(srv.gql(f'mutation {{ {one} {one} }}'))
        denied(srv.gql(f'mutation {{ {one} unknownField }}'))
        denied(srv.gql('mutation { ' + one + ' }', auth=[]))
        for query, code in (
            (mutation(job, 'activateWorkflow', 'demo', 'ACTIVE'), 'REGISTRY_CONFLICT'),
            (mutation(job, 'activateWorkflow', 'demo', 'DEACTIVATED', scope='PROJECT'), 'INVALID_ORIGIN'),
            (mutation(job, 'activateWorkflow', 'demo', 'DEACTIVATED', origin=job.origin('other')), 'INVALID_ORIGIN'),
        ):
            refused = payload(srv.gql(f'mutation {{ {query} }}'), 'activateWorkflow')
            assert refused['accepted'] is False and refused['workflow'] is None, refused
            assert [e['code'] for e in refused['errors']] == [code], (code, refused)
        assert job.state() == before
        accepted = payload(srv.gql(f'mutation {{ {one} }}'), 'activateWorkflow')
        assert accepted == {'accepted': True, 'overwritten': False, 'retiredWorkflows': [], 'errors': [],
                            'workflow': {'workflowId': 'demo', 'originId': job.origin('demo'),
                                         'definitionRevision': job.snapshots['demo'],
                                         'activationState': 'ACTIVE'}}, accepted
    assert job.run_workflow('demo') == b'demo output'

    # GraphQL deactivation observed and reversed by the CLI, across restarts.
    with server('deactivate', '--deactivate', '--read') as srv:
        denied(srv.gql('mutation { ' + mutation(job, 'activateWorkflow', 'other', 'DEACTIVATED') + ' }'))
        done = payload(srv.gql('mutation { ' + mutation(job, 'deactivateWorkflow', 'other', 'ACTIVE') + ' }'),
                       'deactivateWorkflow')
        assert done['accepted'] is True and done['workflow']['activationState'] == 'DEACTIVATED', done
    job.refused_run('other')
    assert job.run_workflow('demo') == b'demo output'
    with server('read', '--read') as srv:
        denied(srv.gql('mutation { ' + mutation(job, 'activateWorkflow', 'other', 'DEACTIVATED') + ' }'))
        status, body = srv.gql('{ catalogShow(id: "other") { bytes } }')
        assert status == 200, (status, body)
        shown = json.loads(json.loads(body)['data']['catalogShow']['bytes'])
        assert shown['activationState'] == 'DEACTIVATED', shown
    job.toggle('activate', 'other')
    assert job.run_workflow('other') == b'other output'


def check_race(job):
    args = [job.binary, 'workflow', 'deactivate', 'demo', '--expected-active', 'true']
    children = [subprocess.Popen(args, cwd=job.path / 'cwd', env=job.env, pass_fds=job.fds,
                                 stdout=subprocess.PIPE, stderr=subprocess.PIPE) for _ in range(6)]
    results = []
    try:
        for child in children:
            out, err = child.communicate(timeout=30)
            results.append((child.returncode, out, err))
    finally:
        for child in children:
            if child.poll() is None:
                child.kill()
                child.communicate(timeout=15)
    winners = [r for r in results if r[0] == 0]
    assert len(winners) <= 1, results
    for code, _, err in results:
        assert code == 0 or (code == 1 and (b'Conflict' in err or b'Busy' in err)), results
    if not winners:
        job.toggle('deactivate', 'demo', '--expected-active', 'true')
    assert bits(job.state()) == {'demo': 0, 'other': 1}


def server_for(job, token, name, *flags):
    return Server(job.binary, job.env, job.fds, job.path / 'cwd', job.path / 'logs', name, flags, token)


def alter(job, statement):
    """Arrange a stored head state that no activation surface can produce."""
    con = sqlite3.connect(job.db)
    try:
        con.execute(statement)
        con.commit()
    finally:
        con.close()


@contextmanager
def held(path, operation):
    """Hold a real catalog lock file from this process, apart from every child."""
    fd = os.open(path, os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600)
    try:
        fcntl.flock(fd, operation | fcntl.LOCK_NB)
        yield
    finally:
        os.close(fd)


def refused_mutation(job, srv, field, ident, state, code):
    before = job.state()
    refused = payload(srv.gql(f'mutation {{ {mutation(job, field, ident, state)} }}'), field)
    assert refused['accepted'] is False and refused['workflow'] is None, refused
    assert [e['code'] for e in refused['errors']] == [code], (field, ident, code, refused)
    assert job.state() == before, ('refusal changed storage', field, ident)


def check_contention(job):
    """A selection pin or a writer held by another process refuses both setters."""
    token = secrets.token_hex(32)
    store = job.path / 'store'
    # The first import has ordinal one, which names its pin file.
    with server_for(job, token, 'contention', '--activate', '--deactivate') as srv:
        with held(store / '0001', fcntl.LOCK_SH):
            # A second selection shares the pin. A matching state is still fenced.
            assert job.run_workflow('demo') == b'demo output'
            job.refused(b'In_Use', 'workflow', 'deactivate', 'demo')
            job.refused(b'In_Use', 'workflow', 'activate', 'demo')
            refused_mutation(job, srv, 'deactivateWorkflow', 'demo', 'ACTIVE', 'WORKFLOW_REGISTRY_UNAVAILABLE')
            job.toggle('deactivate', 'other')
            assert bits(job.state()) == {'demo': 1, 'other': 0}
        with held(store / 'catalog.lock', fcntl.LOCK_EX):
            job.refused(b'Busy', 'workflow', 'deactivate', 'demo')
            refused_mutation(job, srv, 'deactivateWorkflow', 'demo', 'ACTIVE', 'WORKFLOW_REGISTRY_UNAVAILABLE')
        job.toggle('deactivate', 'demo')
    assert bits(job.state()) == {'demo': 0, 'other': 0}


def check_visibility(job):
    """Absent and hidden targets look alike and both win over claim and revision."""
    token = secrets.token_hex(32)
    job.snapshots['absent'] = f'{job.authority}/absent/1'
    stale = ('--expected', f'{job.authority}/demo/9', '--expected-active', 'false')
    with server_for(job, token, 'visibility', '--activate', '--deactivate') as srv:
        refused_mutation(job, srv, 'deactivateWorkflow', 'absent', 'ACTIVE', 'WORKFLOW_NOT_FOUND')
        alter(job, "UPDATE heads SET claim=1 WHERE id='demo'")
        for verb in ('activate', 'deactivate'):
            job.refused(b'Reserved', 'workflow', verb, 'demo')
            job.refused(b'Reserved', 'workflow', verb, 'demo', *stale)
        refused_mutation(job, srv, 'deactivateWorkflow', 'demo', 'ACTIVE', 'REGISTRY_CONFLICT')
        alter(job, "UPDATE heads SET ownership=0 WHERE id='demo'")
        for verb in ('activate', 'deactivate'):
            job.refused(b'Missing', 'workflow', verb, 'demo')
            job.refused(b'Missing', 'workflow', verb, 'demo', *stale)
        refused_mutation(job, srv, 'deactivateWorkflow', 'demo', 'ACTIVE', 'WORKFLOW_NOT_FOUND')
    assert len(job.state()) == 6, 'a refusal upgraded the store'


def check_envelope(job):
    """Variables follow the literal rules and operationName selects one root."""
    token = secrets.token_hex(32)
    query = (f'mutation First($input: SetWorkflowActivationInput!) '
             f'{{ deactivateWorkflow(input: $input) {{ {PAYLOAD_FIELDS} }} }} '
             f'mutation Second($input: SetWorkflowActivationInput!) '
             f'{{ deactivateWorkflow(input: $input) {{ {PAYLOAD_FIELDS} }} }}')
    good = {'target': {'workflowId': 'other', 'scope': 'USER', 'originId': job.origin('other')},
            'expectedDefinitionRevision': job.snapshots['other'], 'expectedActivationState': 'ACTIVE'}

    def send(srv, value, operation='Second'):
        envelope = {'query': query, 'variables': {'input': value}}
        if operation is not None:
            envelope['operationName'] = operation
        return srv.request(json.dumps(envelope).encode())

    with server_for(job, token, 'envelope', '--deactivate') as srv:
        before = job.state()
        denied(send(srv, good, None))
        denied(send(srv, good, 'Third'))
        denied(send(srv, None))
        denied(send(srv, dict(good, expectedActivationState=None)))
        denied(send(srv, dict(good, expectedActivationState='PAUSED')))
        denied(send(srv, dict(good, principal='local')))
        denied(send(srv, {k: v for k, v in good.items() if k != 'expectedDefinitionRevision'}))
        assert job.state() == before
        for blank, code in (('', 'INVALID_WORKFLOW'), ('other', 'INVALID_WORKFLOW')):
            refused = payload(send(srv, dict(good, expectedDefinitionRevision=blank)), 'deactivateWorkflow')
            assert refused['accepted'] is False and [e['code'] for e in refused['errors']] == [code], refused
        assert job.state() == before
        done = payload(send(srv, good), 'deactivateWorkflow')
        assert done['accepted'] is True and done['workflow']['workflowId'] == 'other', done
    assert bits(job.state()) == {'demo': 1, 'other': 0}


def check_update_race(job):
    """An update racing a toggle leaves only a serial outcome."""
    source = job.path / 'project' / 'next.json'
    source.write_bytes(workflow('demo', 'next output'))
    source.chmod(0o600)
    commands = (
        ('workflow', 'catalog', 'update', 'demo', 'next.json', '--expected', job.snapshots['demo'],
         '--request', f'{100:032x}', '--reason', 'race'),
        ('workflow', 'deactivate', 'demo', '--expected', job.snapshots['demo']),
    )
    children, results = [], []
    try:
        for args in commands:
            children.append(subprocess.Popen([job.binary, *args], cwd=job.path / 'cwd', env=job.env,
                                             pass_fds=job.fds, stdout=subprocess.PIPE, stderr=subprocess.PIPE))
        for child in children:
            out, err = child.communicate(timeout=30)
            results.append((child.returncode, out, err))
    finally:
        for child in children:
            if child.poll() is None:
                child.kill()
                child.communicate(timeout=15)
    update, toggle = results
    assert update[0] == 0 or (update[0] == 1 and b'Busy' in update[2]), results
    assert toggle[0] == 0 or (toggle[0] == 1 and (b'Busy' in toggle[2] or b'Conflict' in toggle[2])), results
    state = job.state()
    heads = {row[0]: row[1] for row in state['heads']}
    assert heads == {'demo': 2 if update[0] == 0 else 1, 'other': 1}, (results, heads)
    assert bits(state) == {'demo': 0 if toggle[0] == 0 else 1, 'other': 1}, results


def check_damage(binary):
    damages = (
        ('PRAGMA ignore_check_constraints=ON', 'UPDATE heads SET active=2'),
        ('DELETE FROM activation_format',),
        ('CREATE TABLE extra (x)',),
        ('CREATE INDEX extra_index ON heads(active)',),
    )
    for statements in damages:
        with ExitStack() as stack:
            job = Job(stack, binary)
            job.toggle('deactivate', 'demo')
            con = sqlite3.connect(job.db)
            try:
                for statement in statements:
                    con.execute(statement)
                con.commit()
            finally:
                con.close()
            for args in (('workflow', 'activate', 'demo'), ('workflow', 'catalog', 'list')):
                done = job.call(*args)
                assert done.returncode == 1 and done.stdout == b'' and b'Corrupt' in done.stderr, (statements, done)


def interrupt(job, probe, point, stack):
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

    child = subprocess.Popen([probe, 'workflow', 'deactivate', 'demo'], cwd=job.path / 'cwd', env=env,
                             close_fds=False, preexec_fn=setup, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    try:
        os.write(cw, b'NOKODUR1')
        assert select.select([sr], [], [], 15)[0], (point, 'cut timeout')
        assert os.read(sr, 2) == b'D\n', point
        child.kill()
        child.communicate(timeout=30)
        assert child.returncode == -signal.SIGKILL, (point, child.returncode)
    finally:
        if child.poll() is None:
            child.kill()
            child.communicate(timeout=15)


def check_interruption(binary, probe):
    for point in CUTS:
        with ExitStack() as stack:
            job = Job(stack, binary)
            old = job.state()
            interrupt(job, probe, point, stack)
            observed = job.state()
            job.ok('workflow', 'catalog', 'list')
            assert job.state() == observed, point
            if point == 'activation-after-commit-v1':
                assert bits(observed) == {'demo': 0, 'other': 1} and definitions(observed) == definitions(old)
                job.refused(b'Conflict', 'workflow', 'deactivate', 'demo', '--expected-active', 'true')
            else:
                assert observed == old, point
            job.toggle('deactivate', 'demo')
            job.refused_run('demo')
            assert definitions(job.state()) == definitions(old), point


def check_imports(work):
    """The public setter compiles outside the package and the SQL writer does not."""
    head = 'package main\nimport catalog "{}"\nmain :: proc() {{\n {}\n}}\n'
    probes = {
        'public': ('_ = catalog.set_activation; _ = catalog.launch_admission; _ = catalog.decide_activation', True),
        'private_write': ('_ = catalog.write_activation', False),
        'private_schema': ('_ = catalog.ACTIVATION_ADD_COLUMN', False),
    }
    for name, (body, accepted) in probes.items():
        directory = work / name
        directory.mkdir()
        relative = os.path.relpath(ROOT / 'odin' / 'catalog', directory)
        (directory / 'main.odin').write_text(head.format(relative, body))
        done = subprocess.run(['odin', 'check', str(directory)], cwd=ROOT, capture_output=True, text=True, timeout=300)
        text = done.stdout + done.stderr
        assert (done.returncode == 0) == accepted, (name, text[-2000:])
        if not accepted:
            assert body.rsplit('.', 1)[1] in text, (name, text[-2000:])


def main():
    if len(sys.argv) != 4:
        raise SystemExit(__doc__)
    debug, speed, probe = (str(Path(p).resolve(strict=True)) if p else "" for p in sys.argv[1:])
    for binary in check_modes.given((debug, speed)):
        for check in (check_cli, check_graphql, check_race, check_update_race, check_contention,
                      check_visibility, check_envelope):
            with ExitStack() as stack:
                check(Job(stack, binary))
            print(f'ok: {check.__name__} {binary}', flush=True)
        check_damage(binary)
        print(f'ok: check_damage {binary}', flush=True)
    check_interruption(debug, probe)
    print('ok: check_interruption', flush=True)
    with tempfile.TemporaryDirectory(prefix='activation-imports-', dir=os.environ['TMPDIR']) as directory:
        check_imports(Path(directory).resolve())
    print('workflow activation check passed')


if __name__ == '__main__':
    main()
