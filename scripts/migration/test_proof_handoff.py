"""Exercise the session boundary used to return failed proofs to review."""
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

import test_proof_session as session

ROOT = Path(__file__).resolve().parents[2]
spec = importlib.util.spec_from_file_location('run_workflow', ROOT / 'scripts/migration/run_workflow.py')
runner = importlib.util.module_from_spec(spec)
spec.loader.exec_module(runner)

HANDOFF = {
    'record': ['design', 'design-review', 'proof-gate', 'proof-handoff'],
    'recheck': ['design', 'design-review', 'proof-gate', 'implement', 'test', 'proof-recheck',
                'proof-handoff'],
}


class HandoffTest(unittest.TestCase):
    def run_handoff(self, gate, second, log_text=None):
        temporary = tempfile.TemporaryDirectory(prefix='proof-handoff-', dir=(ROOT / '.raven').resolve())
        self.addCleanup(temporary.cleanup)
        work = Path(temporary.name).resolve()
        (work / '.raven').mkdir()
        name = f'.raven/noko-flowrun-{gate}-session-1.log'
        marker = {'restartRevision': True, 'package': 'flowrun', 'mode': gate,
                  'workflowExecutionId': 'session-1', 'accepted': False, 'passed': False, 'log': name}
        data = (log_text if log_text is not None
                else 'diagnostic line\n' + json.dumps(marker) + '\nexit status: 1\n').encode('utf-8')
        calls = []

        def run(command, stdout, **kwargs):
            calls.append((command, kwargs))
            if len(calls) == 1:
                (work / name).write_bytes(data)
                output = {'accepted': False, 'restartRevision': True, 'workflowExecutionId': 'session-1',
                          'gate': gate, 'log': name, 'logSha256': hashlib.sha256(data).hexdigest()}
                events = session.build('noko-flowrun', HANDOFF[gate], output=output)
            else:
                events = second(len(calls))
            stdout.write(session.encode(events).decode('utf-8'))
            return subprocess.CompletedProcess(command, 0)

        old = Path.cwd()
        os.chdir(work)
        try:
            with mock.patch.object(runner.sys, 'argv', ['run_workflow.py', 'noko-flowrun']), \
                 mock.patch.object(runner.subprocess, 'run', side_effect=run), \
                 mock.patch.object(runner.sys, 'stderr'):
                code = runner.main()
        finally:
            os.chdir(old)
        return code, calls, name

    def test_failed_proof_restarts_at_revision_and_requires_acceptance(self):
        for gate in ('record', 'recheck'):
            with self.subTest(gate=gate):
                def accepted(number):
                    return session.build('noko-flowrun', sid='session-2', entry=True)
                code, calls, name = self.run_handoff(gate, accepted)
                self.assertEqual(code, 0)
                self.assertEqual(len(calls), 2)
                command = calls[1][0]
                self.assertEqual(command[command.index('--entry-step') + 1], 'design-revision')
                self.assertEqual(json.loads(command[command.index('--variables') + 1]), {'previousLog': name})
                self.assertTrue(all(kwargs['stdin'] is subprocess.DEVNULL for _, kwargs in calls))

    def test_unverified_retry_is_not_accepted(self):
        def unverified(number):
            # Bare acceptance with no review or verification executed.
            full = session.build('noko-flowrun', sid='session-2', entry=True)
            return [full[0], full[-2], full[-1]]
        for gate in ('record', 'recheck'):
            with self.subTest(gate=gate):
                code, calls, _ = self.run_handoff(gate, unverified)
                self.assertEqual(code, 1)
                self.assertEqual(len(calls), 2)

    def test_corrupt_handoff_stops_before_restart(self):
        for gate in ('record', 'recheck'):
            with self.subTest(gate=gate):
                code, calls, _ = self.run_handoff(gate, lambda n: [], log_text='not evidence\n')
                self.assertEqual(code, 1)
                self.assertEqual(len(calls), 1)


class LinearHandoffTest(unittest.TestCase):
    def test_linear_failure_evidence_is_bound_to_present_gate(self):
        for package in ('adapter', 'aicli', 'cliargs', 'flowgraph', 'pdfcli'):
            for mode in ('record', 'recheck'):
                with self.subTest(package=package, mode=mode):
                    workflow = 'noko-' + package
                    step = ({'record': 'verify-design', 'recheck': 'verify-proof'} if package == 'cliargs'
                            else {'record': 'proof-gate', 'recheck': 'proof-recheck'})[mode]
                    log = '.raven/' + workflow + '-' + mode + '-session-1.log'
                    marker = {'restartRevision': True, 'package': package, 'mode': mode,
                              'accepted': False, 'passed': False, 'workflowExecutionId': 'session-1', 'log': log}
                    events = [{'type': 'session_started', 'workflowId': workflow, 'sessionId': 'session-1'},
                              {'type': 'step_started', 'currentStepId': step, 'sessionId': 'session-1', 'executionId': 'gate-1'},
                              {'type': 'session_completed', 'workflowId': workflow, 'sessionId': 'session-1',
                               'currentStepId': step, 'status': 'failed', 'exitCode': 1},
                              {'sessionId': 'session-1', 'target': workflow, 'status': 'failed',
                               'exitCode': 1, 'failureKind': 'adapterFailure', 'childExitCode': 7}]
                    with mock.patch.object(Path, 'is_file', return_value=True), \
                         mock.patch.object(Path, 'read_text', return_value=json.dumps(marker) + '\nexit status: 7\n'):
                        self.assertEqual(runner.linear_failure(events, workflow, 1), ('session-1', Path(log)))
                        for field, value in [('mode', 'other'), ('workflowExecutionId', 'old'), ('passed', True)]:
                            changed = dict(marker, **{field: value})
                            with mock.patch.object(Path, 'read_text', return_value=json.dumps(changed) + '\nexit status: 7\n'):
                                with self.assertRaises(ValueError):
                                    runner.linear_failure(events, workflow, 1)
                        with self.assertRaises(ValueError):
                            runner.linear_failure(events, workflow, 0)
                        cancelled = [*events[:2], dict(events[2], status='cancelled'), events[-1]]
                        with self.assertRaises(ValueError):
                            runner.linear_failure(cancelled, workflow, 1)
                    with mock.patch.object(Path, 'read_text', return_value=json.dumps(marker) + '\nexit status: 1\n'):
                        with self.assertRaises(ValueError):
                            runner.linear_failure(events, workflow, 1)
                    with mock.patch.object(Path, 'is_file', return_value=False):
                        with self.assertRaises(ValueError):
                            runner.linear_failure(events, workflow, 1)


if __name__ == '__main__':
    unittest.main()
