"""Run branched proof commands through Riela with local command workers."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

import test_proof_real as proof_real

digest = proof_real.digest
gate = proof_real.gate

ROOT = Path(__file__).resolve().parents[2]

WORKER = r'''import hashlib, json, os
from pathlib import Path
import sys
step, scenario = sys.argv[1:]
if scenario == 'sealed':
    Path('.raven/design-flowapi-' + os.environ['RIELA_WORKFLOW_EXECUTION_ID'] + '.sha256').write_text('sealed\n')
history = Path('history.jsonl')
with history.open('a') as f:
    print(json.dumps({'step': step}), file=f)
if step == 'design-review':
    if len(history.read_text().splitlines()) > 1:
        sys.exit(17)
    else:
        report = Path('odin/flowapi/design-review.md')
        report.parent.mkdir(parents=True, exist_ok=True)
        (report.parent / 'design.md').write_text('fixture design')
        report.write_text('APPROVED\nFixture rationale\n')
        print(json.dumps({'approved': True, 'reportSha256': hashlib.sha256(report.read_bytes()).hexdigest()}))
elif step == 'design-revision':
    print('{}')
else:
    print('{}')
'''


class BranchRuntimeTest(unittest.TestCase):
    def run_branch(self, entry, sealed=False):
        temporary = tempfile.TemporaryDirectory(prefix='proof-branch-', dir=(ROOT / '.raven').resolve())
        self.addCleanup(temporary.cleanup)
        base = Path(temporary.name)
        work = base / 'checkout'
        bundle = work / '.riela/workflows/noko-flowapi'
        shutil.copytree(ROOT / '.riela/workflows/noko-flowapi', bundle)
        (work / 'scripts/migration').mkdir(parents=True)
        shutil.copy2(ROOT / 'scripts/migration/proof_gate.py', work / 'scripts/migration/proof_gate.py')
        (work / '.raven').mkdir()
        (work / 'worker.py').write_text(WORKER)
        definition = json.loads((bundle / 'workflow.json').read_text())
        # Only workers are replaced; proof-gate, proof-recheck and handoff retain
        # their production command definitions and transitions.
        for name in ('design-review', 'design-revision', 'test'):
            node = {'id': name, 'nodeType': 'command', 'command': {
                'executable': sys.executable, 'arguments': ['-B', 'worker.py', name, 'sealed' if sealed else 'fixture']}}
            (bundle / 'nodes' / ('node-' + name + '.json')).write_text(json.dumps(node))
        env = dict(os.environ, ODIN_BUILD_ROOT=str(base / 'builds'))
        subprocess.run([sys.executable, '-B', str(ROOT / 'scripts/odin_paths.py')],
                       cwd=work, env=env, check=True, capture_output=True)
        env.update(HOME=str(base), XDG_CONFIG_HOME=str(base / 'config'),
                   XDG_DATA_HOME=str(base / 'data'), XDG_CACHE_HOME=str(base / 'cache'),
                   TMPDIR=str(base), TMP=str(base), TEMP=str(base))
        cmd = ['riela', 'workflow', 'run', 'noko-flowapi', '--workflow-definition-dir',
               str(work / '.riela/workflows'), '--working-dir', str(work), '--entry-step', entry,
               '--session-store', str(base / 'sessions'),
               '--artifact-root', str(base / 'artifacts'), '--output', 'json']
        result = subprocess.run(cmd, cwd=work, env=env, text=True, capture_output=True)
        log = base / 'riela.log'
        log.write_text(result.stdout + '\n' + result.stderr + '\nexit status: ' + str(result.returncode) + '\n')
        if not sealed:
            self.assertNotEqual(result.returncode, 0, f'expected fixture review to stop; complete log: {log}')
        else:
            self.assertEqual(result.returncode, 0, f'Riela failed; complete log: {log}\n{result.stdout}\n{result.stderr}')
        return work, json.loads(result.stdout), log

    def test_missing_proof_returns_to_revision_and_second_review(self):
        work, result, log = self.run_branch('design-review')
        history = [json.loads(line)['step'] for line in (work / 'history.jsonl').read_text().splitlines()]
        self.assertEqual(history, ['design-review', 'design-revision', 'design-review'], str(log))
        self.assertNotEqual(result['status'], 'completed')
        gate_logs = list((work / '.raven').glob('noko-flowapi-record-*.log'))
        self.assertEqual(len(gate_logs), 1)
        failure = gate_logs[0].read_text()
        # The first attempt must fail because the proof is absent, before a
        # snapshot can seal the session. A generic nonzero result could hide a
        # broken workflow or a different preflight failure.
        self.assertIn('Flowapi.lean', failure)
        self.assertIn('No such file or directory', failure)
        self.assertIn('exit status: 1', failure)
        self.assertFalse(list((work / '.raven').glob('design-flowapi-*.sha256')))

    def test_sealed_record_and_recheck_handoff(self):
        for entry in ('design-review', 'test'):
            with self.subTest(entry=entry):
                work, result, log = self.run_branch(entry, sealed=True)
                self.assertEqual(result['status'], 'completed', str(log))
                output = result['rootOutput']
                self.assertIs(output['accepted'], False)
                self.assertIs(output['restartRevision'], True)
                mode = 'record' if entry == 'design-review' else 'recheck'
                self.assertEqual(output['gate'], mode)
                evidence = work / output['log']
                self.assertTrue(evidence.is_file())
                self.assertIn('exit status:', evidence.read_text())
                self.assertEqual(evidence.name, 'noko-flowapi-' + mode + '-' + output['workflowExecutionId'] + '.log')


class SignedRepairEvidenceTest(unittest.TestCase):
    setUp = proof_real.RealProofVerifierTest.setUp
    fixture = proof_real.RealProofVerifierTest.fixture
    envelope = proof_real.RealProofVerifierTest.envelope
    run_gate = proof_real.RealProofVerifierTest.run_gate

    def test_post_audit_rejects_changed_proof_after_real_recheck(self):
        for package in ('flowapi', 'flowrun', 'flowplan'):
            with self.subTest(package=package):
                design, report, proof = self.fixture(package)
                recorded = self.run_gate(package, 'record', self.envelope(report))
                self.assertTrue(json.loads(recorded.stdout)['passed'], recorded.stderr)
                checked = self.run_gate(package, 'recheck', {})
                self.assertTrue(json.loads(checked.stdout)['passed'], checked.stderr)
                snapshot = self.work / gate.snapshot_path(package, self.session)
                original = snapshot.read_bytes()
                proof.write_bytes(proof.read_bytes() + b'\n')
                audit = subprocess.run(
                    ['sh', 'scripts/verify-design.sh', package, 'recheck'],
                    cwd=self.work, env=self.env, text=True, capture_output=True)
                log = self.work / '.raven' / (package + '-post-audit.log')
                log.write_text(audit.stdout + '\n' + audit.stderr +
                               '\nexit status: ' + str(audit.returncode) + '\n')
                self.assertNotEqual(audit.returncode, 0, str(log))
                self.assertEqual(snapshot.read_bytes(), original)
                # Pass the actual failed audit evidence through the production
                # handoff, preserving the session identity and log digest.
                message = {'deliveryKind': 'direct', 'lifecycleStatus': 'delivered',
                           'workflowExecutionId': self.session, 'toStepId': 'proof-handoff',
                           'fromStepId': 'verify',
                           'payload': {'passed': False, 'proofFailed': True,
                                       'log': str(log)}}
                envelope = {'input': {'_rielaInput': {
                    'workflowExecutionId': self.session, 'messages': [message]}}}
                handoff = subprocess.run(
                    [sys.executable, '-B', str(ROOT / '.riela/workflows/noko-flowapi/handoff.py')],
                    cwd=self.work, input=json.dumps(envelope), text=True, capture_output=True)
                self.assertEqual(handoff.returncode, 0, handoff.stderr)
                result = json.loads(handoff.stdout)
                self.assertFalse(result['accepted'])
                self.assertTrue(result['restartRevision'])
                self.assertEqual(result['logSha256'], digest(log.read_bytes()))

    def test_repaired_second_record_preserves_failed_attempt_evidence(self):
        for package in ('flowapi', 'flowrun', 'flowplan'):
            with self.subTest(package=package):
                design, report, proof = self.fixture(package)
                proof.rename(proof.with_suffix('.missing'))
                envelope = self.envelope(report)
                metadata = envelope['input']['_rielaInput']
                old = metadata['messages'][0]
                old.update(communicationId='comm-1', createdOrder=1, lifecycleStatus='delivered')
                metadata['latest'] = dict(old)
                first = self.run_gate(package, 'record', envelope)
                self.assertEqual(first.returncode, 0, first.stderr)
                failure = json.loads(first.stdout)
                self.assertFalse(failure['passed'])
                failure_log = self.work / failure['log']
                original = failure_log.read_bytes()
                self.assertIn(b'No such file or directory', original)

                proof.write_text('theorem repaired_identity (p : Prop) : p -> p := by\n  intro h\n  exact h\n')
                review_id = 'design-review-attempt-2-exec-4'
                report.write_text('APPROVED\nRationale: reviewed repaired proof\n'
                                  f'workflowExecutionId: {self.session}\n'
                                  f'sourceStepExecutionId: {review_id}\n'
                                  f'designSha256: {digest(design.read_bytes())}\n'
                                  f'proofSha256: {digest(proof.read_bytes())}\n')
                current = dict(old, communicationId='comm-2', createdOrder=2,
                               sourceStepExecutionId=review_id,
                               payload={'approved': True, 'reportSha256': digest(report.read_bytes())})
                metadata['messages'].append(current)
                metadata['latest'] = dict(current)
                second_record = self.run_gate(package, 'record', envelope)
                self.assertEqual(second_record.returncode, 0, second_record.stderr)
                result = json.loads(second_record.stdout)
                self.assertTrue(result['passed'], (self.work / result['log']).read_text())
                self.assertNotEqual(result['log'], failure['log'])
                self.assertEqual(failure_log.read_bytes(), original)
                self.assertIn('axiom audit ok:', (self.work / result['log']).read_text())
                self.assertTrue((self.work / gate.snapshot_path(package, self.session)).is_file())
                recheck = self.run_gate(package, 'recheck', {})
                self.assertEqual(recheck.returncode, 0, recheck.stderr)
                checked = json.loads(recheck.stdout)
                self.assertTrue(checked['passed'], (self.work / checked['log']).read_text())
                self.assertIn('axiom audit ok:', (self.work / checked['log']).read_text())
                self.assertEqual(failure_log.read_bytes(), original)


if __name__ == '__main__':
    unittest.main()
