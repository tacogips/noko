"""Exercise the approval envelope through local Riela command workers."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
import shutil
import importlib.util

ROOT = Path(__file__).resolve().parents[2]
spec = importlib.util.spec_from_file_location('proof_runner', ROOT / 'scripts/migration/run_workflow.py')
runner = importlib.util.module_from_spec(spec)
spec.loader.exec_module(runner)


class RuntimeEnvelopeTest(unittest.TestCase):
    def test_real_gate_failure_handoff(self):
        temporary = tempfile.TemporaryDirectory(prefix='proof-command-', dir=(ROOT / '.raven').resolve())
        self.addCleanup(temporary.cleanup)
        base = Path(temporary.name)
        work = base / 'checkout'
        work.mkdir()
        shutil.copytree(ROOT / '.riela/workflows/noko-adapter', work / '.riela/workflows/noko-adapter')
        (work / 'scripts/migration').mkdir(parents=True)
        shutil.copy2(ROOT / 'scripts/migration/proof_gate.py', work / 'scripts/migration/proof_gate.py')
        shutil.copy2(ROOT / 'scripts/verify-design.sh', work / 'scripts/verify-design.sh')
        (work / '.raven').mkdir()
        env = dict(os.environ, ODIN_BUILD_ROOT=str(base / 'builds'))
        subprocess.run([sys.executable, '-B', str(ROOT / 'scripts/odin_paths.py')],
                       cwd=work, env=env, check=True, capture_output=True)
        env.update(HOME=str(base), XDG_CONFIG_HOME=str(base / 'config'),
                   XDG_DATA_HOME=str(base / 'data'), XDG_CACHE_HOME=str(base / 'cache'),
                   TMPDIR=str(base), TMP=str(base), TEMP=str(base))
        for step in ('proof-gate', 'proof-recheck'):
            with self.subTest(step=step):
                command = ['riela', 'workflow', 'run', 'noko-adapter',
                           '--workflow-definition-dir', str(work / '.riela/workflows'),
                           '--working-dir', str(work), '--entry-step', step, '--max-steps', '1',
                           '--session-store', str(work / ('sessions-' + step)),
                           '--artifact-root', str(work / ('artifacts-' + step)), '--output', 'jsonl']
                log = work / '.raven' / (step + '.jsonl')
                try:
                    result = subprocess.run(command, cwd=work, env=env, text=True, capture_output=True)
                except OSError as exc:
                    log.write_text(str(exc) + '\nexit status: unavailable\n')
                    self.fail(f'Riela command unavailable; evidence: {log}: {exc}')
                log.write_text(result.stdout)
                (work / '.raven' / (step + '.stderr.log')).write_text(
                    result.stderr + '\nexit status: ' + str(result.returncode) + '\n')
                self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
                events = [json.loads(line) for line in result.stdout.splitlines()]
                old = Path.cwd()
                try:
                    os.chdir(work)
                    sid, evidence = runner.linear_failure(events, 'noko-adapter', result.returncode)
                    self.assertTrue(sid)
                    original = evidence.read_text()
                    evidence.write_text(original.replace('"passed": false', '"passed": true'))
                    try:
                        with self.assertRaises(ValueError):
                            runner.linear_failure(events, 'noko-adapter', result.returncode)
                    finally:
                        evidence.write_text(original)
                    self.assertEqual(runner.linear_failure(events, 'noko-adapter', result.returncode), (sid, evidence))
                finally:
                    os.chdir(old)

    def test_approval_route_and_payload_reach_command(self):
        temporary = tempfile.TemporaryDirectory(prefix='proof-runtime-', dir=(ROOT / '.raven').resolve())
        self.addCleanup(temporary.cleanup)
        base = Path(temporary.name)
        bundle = base / 'probe'
        bundle.mkdir()
        nodes = []
        for name, code in (
            ('design-review', 'import json; print(json.dumps({"when":{"approved":True},"payload":{"approved":True,"reportSha256":"sample"}}))'),
            ('proof-gate', 'import json,sys; x=json.load(sys.stdin); print(json.dumps(x))'),
        ):
            (bundle / (name + '.json')).write_text(json.dumps({'id': name, 'nodeType': 'command', 'command': {'executable': sys.executable, 'arguments': ['-c', code]}, 'variables': {}}))
            nodes.append({'id': name, 'nodeFile': name + '.json'})
        (bundle / 'workflow.json').write_text(json.dumps({
            'workflowId': 'probe', 'description': 'Exercise approval delivery', 'defaults': {'nodeTimeoutMs': 60000, 'maxLoopIterations': 3}, 'entryStepId': 'design-review', 'nodes': nodes,
            'steps': [{'id': 'design-review', 'nodeId': 'design-review', 'role': 'worker',
                       'transitions': [{'toStepId': 'proof-gate', 'label': 'approved'}]},
                      {'id': 'proof-gate', 'nodeId': 'proof-gate', 'role': 'worker'}]}))
        command = ['riela', 'workflow', 'run', 'probe', '--workflow-definition-dir', str(base),
                   '--working-dir', str(base), '--session-store', str(base / 'sessions'),
                   '--artifact-root', str(base / 'artifacts'), '--output', 'json']
        # Keep Riela's mutable registry inside the test's managed directory.
        env = dict(os.environ, ODIN_BUILD_ROOT=str(base / 'odin-builds'))
        subprocess.run([sys.executable, '-B', str(ROOT / 'scripts/odin_paths.py')], env=env, check=True, capture_output=True)
        env.update(HOME=str(base), XDG_CONFIG_HOME=str(base / 'config'),
                   XDG_DATA_HOME=str(base / 'data'), XDG_CACHE_HOME=str(base / 'cache'))
        result = subprocess.run(command, cwd=base, env=env, text=True, capture_output=True)
        (base / 'run.log').write_text(result.stdout + '\n' + result.stderr + '\nexit status: ' + str(result.returncode) + '\n')
        self.assertEqual(result.returncode, 0, result.stdout + '\n' + result.stderr)
        data = json.loads(result.stdout)
        self.assertEqual(data['status'], 'completed')
        message = data['rootOutput']['input']['_rielaInput']['messages'][0]
        self.assertEqual(message['transitionCondition'], 'approved')
        self.assertIs(message['payload']['approved'], True)


if __name__ == '__main__':
    unittest.main()
