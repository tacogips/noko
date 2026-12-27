"""Offline coordinator regression using the tracked linear workflow commands."""
import json
import importlib.util
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

ROOT = Path(__file__).resolve().parents[2]

WORKER = r'''import json, sys
from pathlib import Path
step = sys.argv[1]
with Path('history.jsonl').open('a') as history:
    print(json.dumps(step), file=history)
if step == 'design-review':
    reviews = Path('history.jsonl').read_text().count('design-review')
    if reviews == 1:
        print(json.dumps({'when': {'approved': False}, 'payload': {'approved': False}}))
    else:
        sys.exit(17)
else:
    print('{}')
'''


class LinearCoordinatorTest(unittest.TestCase):
    def test_contradictory_final_verdict_rejected_after_real_proof_checks(self):
        spec = importlib.util.spec_from_file_location(
            'linear_real_fixture', ROOT / 'scripts/migration/test_proof_real.py')
        fixture_module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(fixture_module)
        fixture = fixture_module.RealProofVerifierTest('test_fixture_uses_private_managed_raven_output')
        fixture.setUp()
        self.addCleanup(fixture.doCleanups)
        _, report, _ = fixture.fixture('adapter')
        for mode, envelope in (('record', fixture.envelope(report)), ('recheck', {})):
            result = fixture.run_gate('adapter', mode, envelope)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertTrue(json.loads(result.stdout)['passed'])

        spec = importlib.util.spec_from_file_location(
            'linear_coordinator', ROOT / 'scripts/migration/run_workflow.py')
        coordinator = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(coordinator)
        session = fixture.session
        events = [
            {'type': 'session_started', 'workflowId': 'noko-adapter', 'sessionId': session},
            {'type': 'step_completed', 'workflowId': 'noko-adapter', 'sessionId': session,
             'currentStepId': 'review'},
            {'type': 'run_result', 'result': {'workflowId': 'noko-adapter',
             'status': 'completed', 'exitCode': 0,
             'rootOutput': {'accepted': True, 'verdict': 'REJECTED'}}},
        ]
        real_run = subprocess.run

        def offline_run(command, stdout=None, **kwargs):
            if command[:3] != ['riela', 'workflow', 'run']:
                if stdout is not None:
                    kwargs['stdout'] = stdout
                return real_run(command, **kwargs)
            stdout.write(''.join(json.dumps(event) + '\n' for event in events))
            return subprocess.CompletedProcess(command, 0)

        old = Path.cwd()
        try:
            os.chdir(fixture.work)
            with mock.patch.object(sys, 'argv', ['run_workflow.py', 'noko-adapter']), \
                 mock.patch.dict(os.environ, fixture.env), \
                 mock.patch.object(coordinator.subprocess, 'run', side_effect=offline_run):
                self.assertEqual(coordinator.main(), 1)
        finally:
            os.chdir(old)

    def test_role_checker_rejects_audit_argument_bypasses(self):
        spec = importlib.util.spec_from_file_location(
            'linear_role_checker', ROOT / 'scripts/check-workflow-roles.py')
        checker = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(checker)
        workflows = ROOT / '.riela/workflows'
        # Establish that the actual tracked workflow is accepted before mutation.
        checker.check('adapter', workflows)
        graph = json.loads((workflows / 'noko-adapter/workflow.json').read_text())
        original_read = Path.read_text
        for gate in ('proof-gate', 'proof-recheck'):
            node_id = next(step['nodeId'] for step in graph['steps'] if step['id'] == gate)
            node_file = next(node['nodeFile'] for node in graph['nodes'] if node['id'] == node_id)
            target = workflows / 'noko-adapter' / node_file
            for mutation in ('omitted', 'altered', 'ignored'):
                with self.subTest(gate=gate, mutation=mutation):
                    def read_text(path, *args, **kwargs):
                        text = original_read(path, *args, **kwargs)
                        if path != target:
                            return text
                        node = json.loads(text)
                        arguments = node['command']['arguments']
                        if mutation == 'omitted':
                            arguments.pop()
                        elif mutation == 'altered':
                            arguments[-1] += ' altered'
                        else:
                            arguments[1] = arguments[1].replace('"$1"', '"ignored"')
                        return json.dumps(node)
                    with mock.patch.object(Path, 'read_text', read_text):
                        with self.assertRaisesRegex(SystemExit, 'missing blocking audit'):
                            checker.check('adapter', workflows)

    def test_rejected_design_reaches_revision_without_acceptance(self):
        temporary = tempfile.TemporaryDirectory(prefix='proof-linear-', dir=(ROOT / '.raven').resolve())
        self.addCleanup(temporary.cleanup)
        base = Path(temporary.name)
        work = base / 'checkout'
        bundle = work / '.riela/workflows/noko-adapter'
        shutil.copytree(ROOT / '.riela/workflows/noko-adapter', bundle)
        (work / 'scripts/migration').mkdir(parents=True)
        for name in ('run_workflow.py', 'proof_gate.py'):
            shutil.copy2(ROOT / 'scripts/migration' / name, work / 'scripts/migration' / name)
        (work / 'scripts').mkdir(exist_ok=True)
        shutil.copy2(ROOT / 'scripts/verify-design.sh', work / 'scripts/verify-design.sh')
        (work / '.raven').mkdir()
        (work / 'worker.py').write_text(WORKER)
        for name in ('design', 'design-review', 'design-revision'):
            node = {'id': name, 'nodeType': 'command', 'command': {
                'executable': sys.executable, 'arguments': ['-B', 'worker.py', name]}}
            (bundle / 'nodes' / ('node-' + name + '.json')).write_text(json.dumps(node))
        env = dict(os.environ, ODIN_BUILD_ROOT=str(base / 'builds'))
        subprocess.run([sys.executable, '-B', str(ROOT / 'scripts/odin_paths.py')],
                       cwd=work, env=env, check=True, capture_output=True)
        env.update(HOME=str(base), XDG_CONFIG_HOME=str(base / 'config'),
                   XDG_DATA_HOME=str(base / 'data'), XDG_CACHE_HOME=str(base / 'cache'),
                   TMPDIR=str(base), TMP=str(base), TEMP=str(base))
        result = subprocess.run([sys.executable, '-B', 'scripts/migration/run_workflow.py',
                                 'noko-adapter'], cwd=work, env=env,
                                text=True, capture_output=True)
        log = base / 'coordinator.log'
        log.write_text(result.stdout + '\n' + result.stderr + '\nexit status: ' + str(result.returncode) + '\n')
        self.assertNotEqual(result.returncode, 0, str(log))
        history = [json.loads(line) for line in (work / 'history.jsonl').read_text().splitlines()]
        self.assertEqual(history, ['design', 'design-review', 'design-revision', 'design-review'], str(log))
        self.assertFalse(list((work / '.raven').glob('noko-adapter-record-*.log')), str(log))
        self.assertNotIn('"accepted": true', result.stdout.lower())


if __name__ == '__main__':
    unittest.main()
