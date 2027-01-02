"""Exercise the public registry roots on real built executables.

usage: check.py DEBUG_NOKO SPEED_NOKO

Every server is an owned child on 127.0.0.1 over a synthetic private Hako
SQLite catalog and a synthetic private run store. Nothing leaves the host.
"""
import json
import os
import secrets
import sqlite3
import subprocess
import sys
import tempfile
from contextlib import ExitStack
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'odin' / 'catalog'))
from check_server import Server, denied  # noqa: E402
from fixture_fds import fixture_fds, fd_env  # noqa: E402

ALL = ['--read', '--source', '--author', '--delete', '--deactivate']
ENTRY = 'workflowId originId name scope sourceKind provenance mutable activationState valid definitionRevision'
PAYLOAD = 'accepted overwritten retiredWorkflows { workflowId } errors { code message }'
REGISTER = ('mutation($d: JSONObject!) { registerMutableWorkflow(input: {definition: $d}) '
            '{ ' + PAYLOAD + ' workflow { ' + ENTRY + ' definition } } }')
UPDATE = ('mutation($d: JSONObject!, $origin: String!, $revision: String!) { updateMutableWorkflow(input: '
          '{target: {workflowId: "demo", scope: USER, originId: $origin}, definition: $d, '
          'expectedDefinitionRevision: $revision}) { ' + PAYLOAD + ' workflow { ' + ENTRY + ' } } }')
DELETE = ('mutation($origin: String!, $revision: String!) { deleteMutableWorkflow(input: {target: '
          '{workflowId: "demo", scope: USER, originId: $origin}, expectedDefinitionRevision: $revision}) '
          '{ ' + PAYLOAD + ' workflow { workflowId } } }')
DETAIL = ('query($origin: String!) { workflow(target: {workflowId: "demo", scope: USER, originId: $origin}) '
          '{ workflow { ' + ENTRY + ' definition } errors { code } } }')
LIST = '{ workflows { workflows { workflowId activationState definition definitionRevision } errors { code } } }'
EXECUTION = 'query($id: String!) { workflowExecution(workflowExecutionId: $id) { session { sessionId } } }'


def definition(ident, text):
    return {'format': 'noko-local-v1', 'id': ident, 'entryStepId': 's',
            'nodes': [{'id': 'n', 'kind': 'literal', 'text': text}],
            'steps': [{'id': 's', 'nodeId': 'n'}], 'transitions': []}


class Job:
    def __init__(self, stack, binary):
        self.binary = binary
        directory = stack.enter_context(tempfile.TemporaryDirectory(prefix='registry-roots-', dir=os.environ['TMPDIR']))
        self.path = Path(directory).resolve()
        os.chmod(self.path, 0o700)
        for name in ('config', 'store', 'project', 'cwd', 'home', 'logs', 'runs'):
            (self.path / name).mkdir(mode=0o700)
        self.fds = stack.enter_context(fixture_fds(self.path))
        self.env = {k: os.environ[k] for k in ('PATH', 'TMPDIR') if k in os.environ}
        self.env.update(HOME=str(self.path / 'home'), XDG_CONFIG_HOME=str(self.path / 'home' / '.config'))
        fd_env(self.env, self.fds)
        self.servers = 0
        self.ok('workflow', 'catalog', 'init')
        source = self.path / 'project' / 'run.json'
        source.write_text(json.dumps(definition('run', 'synthetic')))
        source.chmod(0o600)
        self.ok('workflow', 'run', '--store', str(self.path / 'runs'), '--run-id', '7', str(source))

    def ok(self, *args):
        done = subprocess.run([self.binary, *args], cwd=self.path / 'cwd', env=self.env, pass_fds=self.fds,
                              capture_output=True, timeout=60)
        assert done.returncode == 0, (args, done.returncode, done.stdout[:300], done.stderr[:300])

    def serve(self, *flags):
        self.servers += 1
        return Server(self.binary, self.env, self.fds, self.path / 'cwd', self.path / 'logs',
                      f'server{self.servers}', list(flags), secrets.token_hex(32))

    def runs(self, path=None):
        return ['--run-store', str(path or self.path / 'runs'), '--allow-run-read']

    def state(self):
        uri = (self.path / 'store' / 'catalog.sqlite').as_uri() + '?mode=ro'
        with sqlite3.connect(uri, uri=True) as con:
            names = [n for (n,) in con.execute("SELECT name FROM sqlite_master WHERE type='table' ORDER BY name")]
            return {n: sorted(con.execute(f'SELECT * FROM "{n}"').fetchall(), key=repr) for n in names}


def send(server, query, **variables):
    return server.request(json.dumps({'query': query, 'variables': variables}).encode())


def data(server, query, **variables):
    status, body = send(server, query, **variables)
    document = json.loads(body)
    assert status == 200 and not document.get('errors'), (status, body[:600])
    return document['data']


def payload(server, query, **variables):
    (value,) = data(server, query, **variables).values()
    return value


def unchanged(job, action):
    before = job.state()
    action()
    assert job.state() == before, 'refusal changed storage'


def rejected(job, server, code, query, **variables):
    def action():
        value = payload(server, query, **variables)
        assert value['accepted'] is False and value['overwritten'] is False and value['workflow'] is None, value
        assert [e['code'] for e in value['errors']] == [code], (code, value)
    unchanged(job, action)


def scenario(job):
    first = definition('demo', 'one')
    second = definition('demo', 'two')
    with job.serve(*ALL, *job.runs()) as server:
        value = payload(server, REGISTER, d=first)
        assert value['accepted'] is True and value['errors'] == [] and value['retiredWorkflows'] == [], value
        entry = value['workflow']
        assert entry['definition'] == first and entry['activationState'] == 'ACTIVE', entry
        origin, revision = entry['originId'], entry['definitionRevision']
        assert revision == origin + '/1' and origin.endswith('/demo'), entry
        rejected(job, server, 'DUPLICATE_WORKFLOW', REGISTER, d=first)
        # The historical agent definition of host_registry_provider.rs has no
        # local plan form, so it is refused instead of being emulated.
        rejected(job, server, 'INVALID_WORKFLOW', REGISTER,
                 d={'id': 'sample', 'nodes': [{'id': 'run', 'kind': 'agent', 'prompt': 'synthetic secret'}]})

        inactive = payload(server, 'mutation($d: JSONObject!) { registerMutableWorkflow(input: {definition: $d, '
                           'activationState: DEACTIVATED}) { accepted workflow { activationState } } }',
                           d=definition('other', 'x'))
        assert inactive == {'accepted': True, 'workflow': {'activationState': 'DEACTIVATED'}}, inactive

        listed = payload(server, LIST)
        assert listed['errors'] == [] and listed['workflows'] == [
            {'workflowId': 'demo', 'activationState': 'ACTIVE', 'definition': None, 'definitionRevision': None},
            {'workflowId': 'other', 'activationState': 'DEACTIVATED', 'definition': None, 'definitionRevision': None},
        ], listed
        for query, ids in (('{query: "EM"}', ['demo']), ('{activationState: DEACTIVATED}', ['other']),
                           ('{description: "one"}', [])):
            found = payload(server, '{ workflows(filter: ' + query + ') { workflows { workflowId } } }')
            assert [w['workflowId'] for w in found['workflows']] == ids, (query, found)
        bad = payload(server, '{ workflows(filter: {scope: PROJECT}) { workflows { workflowId } errors { code } } }')
        assert bad == {'workflows': [], 'errors': [{'code': 'INVALID_FILTER'}]}, bad

        detail = payload(server, DETAIL, origin=origin)
        assert detail['workflow']['definition'] == first, detail

        rejected(job, server, 'INVALID_WORKFLOW', UPDATE, d=definition('swapped', 'x'), origin=origin, revision=revision)
        rejected(job, server, 'INVALID_ORIGIN', UPDATE, d=second, origin='0' * 32 + '/demo', revision=revision)
        rejected(job, server, 'INVALID_WORKFLOW', REGISTER, d={**definition('held', 'x'), '$rielaRetain': 'h'})
        unchanged(job, lambda: denied(send(server, REGISTER, d=[1])))
        unchanged(job, lambda: denied(send(server, 'mutation { a: registerMutableWorkflow(input: {}) { accepted } '
                                           'b: registerMutableWorkflow(input: {}) { accepted } }')))

        value = payload(server, UPDATE, d=second, origin=origin, revision=revision)
        assert value['accepted'] is True and value['workflow']['definitionRevision'] == origin + '/2', value
        rejected(job, server, 'REGISTRY_CONFLICT', UPDATE, d=first, origin=origin, revision=revision)
        rejected(job, server, 'REGISTRY_CONFLICT', DELETE, origin=origin, revision=revision)
        current = origin + '/2'

        # The existing activation root still owns its strict contract.
        toggled = payload(server, 'mutation($o: String!, $r: String!) { deactivateWorkflow(input: {target: '
                          '{workflowId: "demo", scope: USER, originId: $o}, expectedDefinitionRevision: $r, '
                          'expectedActivationState: ACTIVE}) { accepted } }', o=origin, r=current)
        assert toggled == {'accepted': True}, toggled

        literal = data(server, '{ workflowExecution(workflowExecutionId: "7") { session { sessionId } } }')
        assert literal == {'workflowExecution': {'session': {'sessionId': '7'}}}, literal
        assert data(server, EXECUTION, id='7') == literal
        for absent in ('999', '07', '../7', ''):
            assert data(server, EXECUTION, id=absent) == {'workflowExecution': None}, absent
        for member in ('workflowName', 'workflowId', 'transitions { when }'):
            denied(send(server, '{ workflowExecution(workflowExecutionId: "7") { session { ' + member + ' } } }'))
        denied(send(server, '{ workflowExecution(workflowExecutionId: "7") { nodeExecutions { nodeExecId } } }'))

    # A new process reopens the committed state.
    with job.serve('--read', '--source') as server:
        detail = payload(server, DETAIL, origin=origin)['workflow']
        assert detail['definitionRevision'] == current and detail['activationState'] == 'DEACTIVATED', detail
        assert detail['definition'] == second, detail
        unchanged(job, lambda: denied(send(server, REGISTER, d=definition('new', 'x'))))
        unchanged(job, lambda: denied(send(server, EXECUTION, id='7')))

    # Author without source can write but can never read a definition back.
    with job.serve('--author') as server:
        unchanged(job, lambda: denied(send(server, REGISTER, d=definition('hidden', 'x'))))
        unchanged(job, lambda: denied(send(server, 'mutation($d: JSONObject!) { registerMutableWorkflow(input: '
                                           '{definition: $d}) { workflow { ...F } } } fragment F on '
                                           'WorkflowRegistryEntry { x: definition }', d=definition('hidden', 'x'))))
        unchanged(job, lambda: denied(send(server, DELETE, origin=origin, revision=current)))
        unchanged(job, lambda: denied(send(server, LIST)))

    with job.serve(*ALL) as server:
        value = payload(server, DELETE, origin=origin, revision=current)
        assert value['accepted'] is True and value['workflow'] is None and value['errors'] == [], value
        rejected(job, server, 'DUPLICATE_WORKFLOW', REGISTER, d=first)
        rejected(job, server, 'WORKFLOW_NOT_FOUND', UPDATE, d=second, origin=origin, revision=origin + '/3')
        assert [w['workflowId'] for w in payload(server, LIST)['workflows']] == ['other']

    with job.serve('--read', *job.runs(job.path / 'absent-runs')) as server:
        status, body = send(server, EXECUTION, id='7')
        failure = json.loads(body)
        assert status == 200 and failure == {'data': None, 'errors': [{
            'message': 'Unable to read workflow execution',
            'extensions': {'code': 'EXECUTION_READ_FAILED'}}]}, (status, body)


def main():
    assert len(sys.argv) in (2, 3), __doc__
    for binary in sys.argv[1:]:
        with ExitStack() as stack:
            scenario(Job(stack, str(Path(binary).resolve(strict=True))))
        print(f'registry roots loopback passed: {binary}')


if __name__ == '__main__':
    main()
