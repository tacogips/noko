"""Exercise the session boundary used to return failed proofs to review."""
import importlib.util
import json
from pathlib import Path
import unittest
from unittest import mock

ROOT = Path(__file__).resolve().parents[2]
spec = importlib.util.spec_from_file_location('run_workflow', ROOT / 'scripts/migration/run_workflow.py')
runner = importlib.util.module_from_spec(spec)
spec.loader.exec_module(runner)


class HandoffTest(unittest.TestCase):
    def test_failed_proof_restarts_at_revision_and_requires_acceptance(self):
        for gate in ('record', 'recheck'):
            with self.subTest(gate=gate):
                calls = []
                def run(command, stdout, **kwargs):
                    calls.append(command)
                    sid = 'session-' + str(len(calls))
                    output = ({'accepted': False, 'restartRevision': True,
                               'workflowExecutionId': sid, 'gate': gate, 'log': '.raven/gate.log'}
                              if len(calls) == 1 else {'accepted': True})
                    for event in ({'type': 'session_started', 'workflowId': 'noko-flowrun', 'sessionId': sid},
                                  {'type': 'run_result', 'result': {'workflowId': 'noko-flowrun', 'status': 'completed', 'exitCode': 0, 'rootOutput': output}}):
                        stdout.write(json.dumps(event) + '\n')
                    return mock.Mock(returncode=0)
                # Keep this test entirely in memory: the runner's owned logs are mocked.
                files = {}
                class Log:
                    def __init__(self, path): self.path = str(path)
                    def __enter__(self):
                        import io
                        self.stream = files.setdefault(self.path, io.StringIO())
                        self.stream.seek(0)
                        return self.stream
                    def __exit__(self, *args): pass
                with mock.patch.object(runner.sys, 'argv', ['run_workflow.py', 'noko-flowrun']), \
                     mock.patch.object(Path, 'mkdir'), mock.patch.object(Path, 'is_file', return_value=True), \
                     mock.patch.object(Path, 'open', lambda path, *args, **kwargs: Log(path)), \
                     mock.patch.object(runner.subprocess, 'run', side_effect=run), \
                     mock.patch.object(runner.uuid, 'uuid4', side_effect=[mock.Mock(hex='one'), mock.Mock(hex='two')]):
                    self.assertEqual(runner.main(), 1)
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
