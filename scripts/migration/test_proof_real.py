"""Real verifier coverage for the linear proof gates."""
import contextlib
import hashlib
import importlib.util
import io
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

import run_workflow as rw

ROOT = Path(__file__).resolve().parents[2]
SPEC = importlib.util.spec_from_file_location('real_proof_gate', ROOT / 'scripts/migration/proof_gate.py')
gate = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(gate)
PACKAGES = ('adapter', 'cliargs', 'aicli', 'pdfcli', 'flowgraph')


def digest(data):
    return hashlib.sha256(data).hexdigest()


class RealProofVerifierTest(unittest.TestCase):
    def setUp(self):
        self.tempdir = tempfile.TemporaryDirectory(prefix='proof-real-', dir=ROOT / '.raven')
        self.addCleanup(self.tempdir.cleanup)
        base = Path(self.tempdir.name)
        self.work = base / 'checkout with spaces'
        configured = base / 'builds'
        (self.work / 'scripts/migration').mkdir(parents=True)
        shutil.copy2(ROOT / 'scripts/verify-design.sh', self.work / 'scripts/verify-design.sh')
        shutil.copy2(ROOT / 'scripts/migration/proof_gate.py', self.work / 'scripts/migration/proof_gate.py')
        # Raven resolves its audit helper relative to the checkout running it.
        # Use the pinned real helper, not a simulated audit.
        (self.work / 'lean-odin').symlink_to(ROOT / 'vendor/raven/lean-odin', target_is_directory=True)
        self.session = base.name
        # The fixture is outside the mise project, so a python3 shim cannot
        # discover the checkout's selected version there. Reuse the actual
        # interpreter that launched this test, including for the shell gate.
        bindir = self.work / 'bin'
        bindir.mkdir()
        for name in ('python', 'python3', 'python3.13'):
            (bindir / name).symlink_to(Path(sys.executable).resolve())
        for name in ('mise', 'lean', 'lake'):
            tool = shutil.which(name)
            if tool:
                (bindir / name).symlink_to(Path(tool).resolve())
        self.env = dict(os.environ, RIELA_WORKFLOW_EXECUTION_ID=self.session,
                        RAVEN_LEAN_SRC=str(ROOT),
                        RAVEN_BUILD_ROOT=str(configured),
                        PATH=str(bindir) + os.pathsep + os.environ.get('PATH', ''))
        exe = rw.raven_executable(ROOT)
        rw.raven_command([str(exe), 'builds', 'prepare'], self.work, env=self.env)
        output = self.work / '.raven'
        self.assertTrue(output.resolve(strict=True).is_relative_to(configured.resolve()))
        self.assertTrue(output.samefile(rw.raven_path(exe, self.work, 'home', env=self.env)))
        shutil.copy2(ROOT / '.raven/raven', self.work / '.raven/raven')

    def fixture(self, package):
        design, report, proof = (self.work / p for p in gate.paths(package))
        proof.parent.mkdir(parents=True)
        design.write_bytes(b'Reviewed design\n')
        proof.write_bytes(b'theorem fixture_identity (p : Prop) : p -> p := by\n  intro h\n  exact h\n')
        report.write_text('APPROVED\nRationale: reviewed\n'
                          f'workflowExecutionId: {self.session}\n'
                          'sourceStepExecutionId: design-review-attempt-1\n'
                          f'designSha256: {digest(design.read_bytes())}\n'
                          f'proofSha256: {digest(proof.read_bytes())}\n')
        return design, report, proof

    def envelope(self, report):
        return {'input': {'_rielaInput': {'workflowExecutionId': self.session, 'messages': [{
            'fromStepId': 'design-review', 'toStepId': 'proof-gate',
                        'transitionCondition': 'approved', 'deliveryKind': 'direct',
                        'workflowExecutionId': self.session, 'sourceStepExecutionId': 'design-review-attempt-1',
            'payload': {'approved': True, 'reportSha256': digest(report.read_bytes())}}]}}}

    def run_gate(self, package, mode, envelope):
        return subprocess.run([sys.executable, '-B', 'scripts/migration/proof_gate.py', package, mode,
                               gate.canonical_program(package, mode)], cwd=self.work, env=self.env,
                              input=json.dumps(envelope), text=True, capture_output=True)

    def test_fixture_uses_private_managed_raven_output(self):
        output = self.work / '.raven'
        self.assertTrue(output.is_symlink())
        self.assertTrue(output.resolve().is_relative_to((Path(self.tempdir.name) / 'builds').resolve()))
        self.assertEqual(digest((output / 'raven').read_bytes()), digest((ROOT / '.raven/raven').read_bytes()))
        result = subprocess.run([str(output / 'raven'), 'builds', 'prepare'], cwd=self.work,
                                env=self.env, text=True, capture_output=True)
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_real_record_recheck_and_immutable_snapshot_for_all_linear_wrappers(self):
        for package in PACKAGES:
            with self.subTest(package=package):
                design, report, proof = self.fixture(package)
                snapshot = self.work / gate.snapshot_path(package, self.session)
                result = self.run_gate(package, 'recheck', {})
                self.assertNotEqual(result.returncode, 0, result.stderr)
                self.assertFalse(json.loads(result.stdout)['passed'], result.stderr)
                result = self.run_gate(package, 'record', self.envelope(report))
                self.assertEqual(result.returncode, 0, result.stderr + (self.work / '.raven' / f'noko-{package}-record-{self.session}.log').read_text())
                original = snapshot.read_bytes()
                result = self.run_gate(package, 'recheck', {})
                self.assertEqual(result.returncode, 0, result.stderr)
                design.write_bytes(b'changed design\n')
                result = self.run_gate(package, 'recheck', {})
                self.assertNotEqual(result.returncode, 0, result.stderr)
                self.assertFalse(json.loads(result.stdout)['passed'], result.stderr)
                self.assertEqual(snapshot.read_bytes(), original)
                result = self.run_gate(package, 'record', self.envelope(report))
                self.assertNotEqual(result.returncode, 0, result.stderr)
                self.assertFalse(json.loads(result.stdout)['passed'], result.stderr)
                self.assertEqual(snapshot.read_bytes(), original)

    def test_repaired_lean_with_stale_approved_report_never_launches_verifier(self):
        for package in PACKAGES:
            with self.subTest(package=package):
                design, report, proof = self.fixture(package)
                proof.write_bytes(proof.read_bytes() + b'\n')
                log_path = self.work / '.raven' / f'noko-{package}-record-{self.session}.log'
                log_path.parent.mkdir(parents=True, exist_ok=True)
                log_path.write_text('stale log\n')
                result = self.run_gate(package, 'record', self.envelope(report))
                self.assertNotEqual(result.returncode, 0, result.stderr)
                response = json.loads(result.stdout)
                self.assertFalse(response['passed'], result.stderr)
                self.assertEqual(log_path.read_text(), 'stale log\n')
                new_log_path = self.work / response['log']
                self.assertNotEqual(new_log_path, log_path)
                log = new_log_path.read_text()
                marker = json.loads(log.splitlines()[-2])
                self.assertEqual(marker['workflowExecutionId'], self.session)
                self.assertEqual(marker['package'], package)
                self.assertEqual(log.splitlines()[-1], f'exit status: {result.returncode}')
                self.assertIn('signed review does not match', log)
                self.assertNotIn('axiom audit', log)
                self.assertFalse((self.work / gate.snapshot_path(package, self.session)).exists())

    def test_post_preflight_edit_is_rejected(self):
        package = 'adapter'
        design, report, proof = self.fixture(package)
        envelope = self.envelope(report)
        real_run = subprocess.run
        def edit_then_run(*args, **kwargs):
            proof.write_bytes(proof.read_bytes() + b'\n')
            return real_run(*args, **kwargs)
        old_cwd = Path.cwd()
        try:
            os.chdir(self.work)
            output = io.StringIO()
            with mock.patch.dict(os.environ, self.env, clear=True), mock.patch.object(gate.subprocess, 'run', side_effect=edit_then_run), mock.patch('sys.stdin', io.StringIO(json.dumps(envelope))), contextlib.redirect_stdout(output), contextlib.redirect_stderr(io.StringIO()):
                status = gate.main(['proof_gate.py', package, 'record', gate.canonical_program(package, 'record')])
        finally:
            os.chdir(old_cwd)
        self.assertNotEqual(status, 0)
        self.assertFalse(json.loads(output.getvalue())['passed'])
        log = (self.work / '.raven' / f'noko-{package}-record-{self.session}.log').read_text()
        self.assertIn('snapshot differs from approved inputs', log)
        lines = log.splitlines()
        marker = json.loads(lines[-2])
        self.assertEqual(marker, {'restartRevision': True, 'package': package, 'mode': 'record',
                                  'workflowExecutionId': self.session, 'accepted': False,
                                  'passed': False, 'log': f'.raven/noko-{package}-record-{self.session}.log'})
        self.assertEqual(lines[-1], f'exit status: {status}')

    def test_repaired_proof_records_with_older_signed_review_in_history(self):
        for package in ('flowapi', 'flowrun', 'flowplan'):
            with self.subTest(package=package):
                design, report, proof = self.fixture(package)
                # The first review cannot record an absent proof, even when its
                # report is otherwise signed and delivered by the review step.
                proof.rename(proof.with_suffix('.missing'))
                first = self.envelope(report)
                old = first['input']['_rielaInput']['messages'][0]
                old.update(communicationId='comm-1', createdOrder=1,
                           lifecycleStatus='delivered')
                first['input']['_rielaInput']['latest'] = dict(old)
                failed = self.run_gate(package, 'record', first)
                self.assertEqual(failed.returncode, 0, failed.stderr)
                self.assertFalse(json.loads(failed.stdout)['passed'])
                self.assertFalse((self.work / gate.snapshot_path(package, self.session)).exists())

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
                metadata = first['input']['_rielaInput']
                metadata['messages'].append(current)
                metadata['latest'] = dict(current)
                second_record = self.run_gate(package, 'record', first)
                response = json.loads(second_record.stdout)
                log = self.work / response['log']
                self.assertEqual(second_record.returncode, 0, second_record.stderr + log.read_text())
                self.assertTrue(response['passed'], log.read_text())
                self.assertIn('axiom audit ok:', log.read_text())
                self.assertTrue((self.work / gate.snapshot_path(package, self.session)).is_file())


if __name__ == '__main__':
    unittest.main()
