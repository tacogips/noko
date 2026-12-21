"""Regression tests for proof gate input and signed file bindings."""
import hashlib
import importlib.util
import io
import json
import os
from pathlib import Path
import unittest
from unittest import mock

ROOT = Path(__file__).resolve().parents[2]
spec = importlib.util.spec_from_file_location('proof_gate', ROOT / 'scripts/migration/proof_gate.py')
gate = importlib.util.module_from_spec(spec)
spec.loader.exec_module(gate)


def digest(data):
    return hashlib.sha256(data).hexdigest()


class ProofGatePreflight(unittest.TestCase):
    def setUp(self):
        self.design = b'design'
        self.proof = b'proof'
        self.report = ('APPROVED\nRationale: reviewed\nworkflowExecutionId: workflow-session\n'
                       'sourceStepExecutionId: design-review-attempt-1-exec-1\n'
                       f'designSha256: {digest(self.design)}\n'
                       f'proofSha256: {digest(self.proof)}\n').encode()
        self.files = dict(zip(gate.paths('flowrun'), (self.design, self.report, self.proof)))
        self.message = {'fromStepId': 'design-review', 'toStepId': 'proof-gate',
                        'transitionCondition': 'approved', 'deliveryKind': 'direct',
                        'workflowExecutionId': 'workflow-session',
                        'sourceStepExecutionId': 'design-review-attempt-1-exec-1',
                        'payload': {'approved': True, 'reportSha256': digest(self.report)}}
        self.envelope = {'input': {'_rielaInput': {'workflowExecutionId': 'workflow-session',
                                                     'messages': [self.message]}}}
        self.read = mock.patch.object(Path, 'read_bytes', lambda path: self.files[path])
        self.read.start()
        self.addCleanup(self.read.stop)

    def test_current_approval_and_file_bindings(self):
        result = gate.preflight('flowrun', 'workflow-session', self.envelope)
        self.assertEqual(result[str(gate.paths('flowrun')[1])], digest(self.report))
        for path in gate.paths('flowrun'):
            with self.subTest(path=path):
                original = self.files[path]
                self.files[path] += b'changed'
                with self.assertRaises(ValueError):
                    gate.preflight('flowrun', 'workflow-session', self.envelope)
                self.files[path] = original

    def test_accumulated_history_requires_current_delivered_review(self):
        metadata = self.envelope['input']['_rielaInput']
        old = dict(self.message, communicationId='old', createdOrder=1,
                   lifecycleStatus='delivered')
        current = dict(self.message, communicationId='current', createdOrder=2,
                       lifecycleStatus='delivered')
        metadata['messages'] = [old, current]
        metadata['latest'] = dict(current)
        gate.preflight('flowrun', 'workflow-session', self.envelope)
        metadata['latest'] = dict(old)
        with self.assertRaises(ValueError):
            gate.preflight('flowrun', 'workflow-session', self.envelope)
        metadata['latest'] = dict(current, lifecycleStatus='failed')
        with self.assertRaises(ValueError):
            gate.preflight('flowrun', 'workflow-session', self.envelope)

    def test_repeated_approval_rejects_duplicate_and_stale_identity(self):
        metadata = self.envelope['input']['_rielaInput']
        old = dict(self.message, communicationId='old', createdOrder=1, lifecycleStatus='delivered')
        current = dict(self.message, communicationId='new', createdOrder=2, lifecycleStatus='delivered')
        metadata.update(messages=[old, current], latest=dict(current))
        gate.preflight('flowrun', 'workflow-session', self.envelope)
        for messages, latest in (([old, current, current], current),
                                 ([old, current], old),
                                 ([old, current], dict(current, sourceStepExecutionId='stale'))):
            with self.subTest(messages=messages, latest=latest):
                metadata.update(messages=messages, latest=latest)
                with self.assertRaises(ValueError):
                    gate.preflight('flowrun', 'workflow-session', self.envelope)

    def test_signed_fields_alone_are_not_rationale(self):
        report = self.report.replace(b'Rationale: reviewed\n', b'')
        self.files[gate.paths('flowrun')[1]] = report
        self.message['payload']['reportSha256'] = digest(report)
        with self.assertRaisesRegex(ValueError, 'rationale'):
            gate.preflight('flowrun', 'workflow-session', self.envelope)

    def test_metadata_only_report_never_invokes_record(self):
        report = self.report.replace(b'Rationale: reviewed\n', b'')
        self.files[gate.paths('flowrun')[1]] = report
        self.message['payload']['reportSha256'] = digest(report)
        log = io.StringIO()
        log.close = lambda: None
        stdout = io.StringIO()
        with mock.patch.dict(os.environ, {'RIELA_WORKFLOW_EXECUTION_ID': 'workflow-session'}), \
             mock.patch.object(Path, 'mkdir'), \
             mock.patch.object(Path, 'open', return_value=log), \
             mock.patch.object(gate.os.path, 'lexists', return_value=False), \
             mock.patch.object(gate.json, 'load', return_value=self.envelope), \
             mock.patch.object(gate.subprocess, 'run') as run, \
             mock.patch('sys.stdout', stdout):
            status = gate.main(['gate', 'flowrun', 'record', gate.canonical_program('flowrun', 'record')])
        run.assert_not_called()
        self.assertEqual(status, 0)  # Branched workflows deliver failure as routing data.
        self.assertFalse(json.loads(stdout.getvalue())['passed'])
        self.assertIn('review report lacks rationale', log.getvalue())
        self.assertTrue(log.getvalue().endswith('exit status: 1\n'))

    def test_explicit_approval_required(self):
        for payload in ({'approved': False, 'reportSha256': digest(self.report)},
                        {'approved': 1, 'reportSha256': digest(self.report)},
                        {'reportSha256': digest(self.report)}):
            with self.subTest(payload=payload):
                self.message['payload'] = payload
                with self.assertRaises(ValueError):
                    gate.preflight('flowrun', 'workflow-session', self.envelope)

    def test_approval_route_required(self):
        for route in (None, '!(approved)', 'passed'):
            with self.subTest(route=route):
                self.message['transitionCondition'] = route
                with self.assertRaises(ValueError):
                    gate.preflight('flowrun', 'workflow-session', self.envelope)

    def test_duplicate_signed_field_cannot_validate_approval(self):
        report_path = gate.paths('flowrun')[1]
        report = self.report + b'proofSha256: ' + digest(self.proof).encode() + b'\n'
        self.files[report_path] = report
        self.message['payload']['reportSha256'] = digest(report)
        with self.assertRaises(ValueError):
            gate.preflight('flowrun', 'workflow-session', self.envelope)

    def test_review_execution_identity_required(self):
        self.message['sourceStepExecutionId'] = 'different-execution'
        with self.assertRaises(ValueError):
            gate.preflight('flowrun', 'workflow-session', self.envelope)

    def test_missing_proof_cannot_validate_an_approval(self):
        proof = gate.paths('flowrun')[2]
        def read(path):
            if path == proof:
                raise FileNotFoundError(str(path))
            return self.files[path]
        with mock.patch.object(Path, 'read_bytes', read):
            with self.assertRaises(FileNotFoundError):
                gate.preflight('flowrun', 'workflow-session', self.envelope)


class ProofGateRouting(unittest.TestCase):
    def test_failure_routing_and_evidence(self):
        for package in sorted(gate.PACKAGES):
            for mode in ('record', 'recheck'):
                for sealed in (False, True):
                    with self.subTest(package=package, mode=mode, sealed=sealed):
                        log = io.StringIO()
                        # Keep the captured evidence readable after the context closes.
                        log.close = lambda: None
                        stdout = io.StringIO()
                        with mock.patch.dict(os.environ, {'RIELA_WORKFLOW_EXECUTION_ID': 'sid'}), \
                             mock.patch.object(Path, 'mkdir'), \
                             mock.patch.object(Path, 'open', return_value=log), \
                             mock.patch.object(gate.os.path, 'lexists', return_value=sealed), \
                             mock.patch.object(gate, 'preflight', return_value={}), \
                             mock.patch.object(gate.json, 'load', return_value={}), \
                             mock.patch.object(gate.subprocess, 'run', return_value=mock.Mock(returncode=7)), \
                             mock.patch('sys.stdout', stdout):
                            status = gate.main(['gate', package, mode, gate.canonical_program(package, mode)])
                        output = json.loads(stdout.getvalue())
                        self.assertEqual(status, 7 if package in gate.LINEAR else 0)
                        self.assertFalse(output['passed'])
                        self.assertEqual(output['restartRevision'], package in gate.LINEAR or mode == 'recheck' or sealed)
                        self.assertEqual(output['workflowExecutionId'], 'sid')
                        self.assertEqual(output['gate'], mode)
                        self.assertEqual(output['log'], f'.raven/noko-{package}-{mode}-sid.log')
                        self.assertTrue(log.getvalue().endswith('exit status: 7\n'))

    def test_invalid_program_is_never_executed(self):
        with mock.patch.object(gate.subprocess, 'run') as run:
            with self.assertRaises(ValueError):
                gate.main(['gate', 'flowrun', 'record', 'false'])
            run.assert_not_called()


if __name__ == '__main__':
    unittest.main()
