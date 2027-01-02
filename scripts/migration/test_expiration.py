"""Replay Riela's terminal wall-clock events without starting a provider."""
import json
import os
from pathlib import Path
import tempfile
import unittest
from unittest import mock
import durable


def expired(entry):
    name = "noko-flowplan"
    common = dict(workflowId=name, currentStepId=entry, sessionId=name + "-session-2")
    return [
        dict(common, type="step_completed"),
        dict(common, type="budget_exceeded", loopBudgetAction="fail",
             loopBudgetDiagnostic="loop budget exceeded: session wall-clock 101ms; maximum is 100ms",
             loopBudgetElapsedMs=101, loopBudgetMaxWallClockMs=100),
        dict(common, type="session_completed", status="failed", exitCode=1),
        dict(sessionId=common["sessionId"], failureKind="budgetExceeded", target=name,
             persistedSession=True, status="failed", exitCode=1),
    ]


class Expiration(unittest.TestCase):
    def test_verify_handoff_requires_command_and_exit_diagnostic(self):
        name = '.raven/noko-flowplan-verify-session-1-attempt.log'
        marker = {'package': 'flowplan', 'workflowExecutionId': 'session-1',
                  'gate': 'verify', 'audit': True, 'exitCode': 17,
                  'command': ['mise', 'exec', '--', 'sh', 'scripts/verify-design.sh',
                              'flowplan', 'recheck']}
        end = json.dumps(marker) + '\nverification result: proof\n'
        prefix = repr(['sh', 'scripts/verify-design.sh', 'flowplan', 'recheck']) + '\nexit 17\n'
        for data, expected in ((end, False), (prefix + end, True),
                               (prefix.replace('exit 17', 'exit 1') + end, False)):
            with self.subTest(data=data), mock.patch.object(Path, 'read_text', return_value=data):
                self.assertEqual(durable.handoff_evidence('flowplan', 'session-1', 'verify', name), expected)

    def test_handoff_evidence_binds_gate_session_and_failure(self):
        name = '.raven/noko-flowplan-record-session-1.log'
        marker = {'restartRevision': True, 'package': 'flowplan', 'mode': 'record',
                  'workflowExecutionId': 'session-1', 'accepted': False,
                  'passed': False, 'log': name}
        with mock.patch.object(Path, 'read_text', return_value=json.dumps(marker) + '\nexit status: 17\n'):
            self.assertTrue(durable.handoff_evidence('flowplan', 'session-1', 'record', name))
            self.assertFalse(durable.handoff_evidence('flowplan', 'session-2', 'record', name))
            self.assertFalse(durable.handoff_evidence('flowplan', 'session-1', 'recheck', name))
        with mock.patch.object(Path, 'read_text', return_value=json.dumps(marker) + '\nexit status: 0\n'):
            self.assertFalse(durable.handoff_evidence('flowplan', 'session-1', 'record', name))

    def test_completed_handoff_rejects_unrelated_diagnostic(self):
        log = mock.MagicMock()
        log.stat.return_value.st_mtime_ns = 1
        base = mock.MagicMock()
        base.glob.return_value = [log]
        event = {'type': 'run_result', 'result': {
            'workflowId': 'noko-flowplan', 'status': 'completed', 'exitCode': 0,
            'rootOutput': {'accepted': False, 'restartRevision': True,
                           'workflowExecutionId': 'session-1', 'gate': 'record',
                           'log': '.raven/unrelated.log'}}}
        with mock.patch.object(durable.recovery, 'tail', return_value=[event]), \
             mock.patch.object(durable.recovery, 'identity', return_value='session-1'), \
             mock.patch.object(Path, 'is_file', return_value=True), \
             mock.patch.object(Path, 'read_text', return_value='unrelated successful output\nexit status: 0\n'):
            log.parent.__truediv__.return_value.is_file.return_value = False
            with self.assertRaises(SystemExit):
                durable.completed_handoff(base, 'flowplan')

    def test_completed_handoff_requires_successful_reaped_child(self):
        log = mock.MagicMock()
        log.stat.return_value.st_mtime_ns = 1
        base = mock.MagicMock()
        base.glob.return_value = [log]
        reaped = log.parent.__truediv__.return_value
        reaped.is_file.return_value = True
        event = {'type': 'run_result', 'result': {
            'workflowId': 'noko-flowplan', 'status': 'completed', 'exitCode': 0,
            'rootOutput': {'accepted': False, 'restartRevision': True,
                           'workflowExecutionId': 'session-1', 'gate': 'record',
                           'log': '.raven/noko-flowplan-record-session-1.log'}}}
        with mock.patch.object(durable.recovery, 'tail', return_value=[event]), \
             mock.patch.object(durable.recovery, 'identity', return_value='session-1'), \
             mock.patch.object(durable, 'handoff_evidence', return_value=True), \
             mock.patch.object(durable, 'handoff_bound', return_value=True):
            reaped.read_text.return_value = '17\n'
            with self.assertRaises(SystemExit):
                durable.completed_handoff(base, 'flowplan')
            # Interrupted after Riela's terminal result and before the exit
            # record was written: the completed handoff stays recoverable.
            reaped.is_file.return_value = False
            self.assertEqual(durable.completed_handoff(base, 'flowplan'),
                             ('session-1', '.raven/noko-flowplan-record-session-1.log'))
            reaped.is_file.return_value = True
            reaped.read_text.return_value = '0\n'
            self.assertEqual(durable.completed_handoff(base, 'flowplan'),
                             ('session-1', '.raven/noko-flowplan-record-session-1.log'))

    def test_resume(self):
        for entry in ("implement", "test", "design", "design-revision", "design-review", "proof-gate", "proof-recheck", "verify", "review", "accepted"):
            expected = "design-revision" if entry in ("design", "design-revision") else "design-review"
            events = expired(entry)
            self.assertEqual(durable.restart("noko-flowplan", events), ("noko-flowplan-session-2", expected))
            events[-1] = dict(type="session_failure", sessionId=events[0]["sessionId"], exitCode=1,
                              error='loopBudgetExceeded("' + events[1]["loopBudgetDiagnostic"] + '")')
            self.assertEqual(durable.restart("noko-flowplan", events)[1], expected)

    def test_mismatch(self):
        for index,key,value in [(0,"workflowId","other"),(1,"sessionId","other"),
                                (1,"loopBudgetElapsedMs",100),(1,"loopBudgetAction","pause"),
                                (1,"loopBudgetDiagnostic","steps"),(2,"status","cancelled"),
                                (3,"persistedSession",False),(3,"exitCode",0)]:
            events = expired("test")
            events[index][key] = value
            self.assertIsNone(durable.restart("noko-flowplan", events))
        self.assertIsNone(durable.restart("noko-flowplan", expired("test")[:-1]))
        self.assertIsNone(durable.restart("noko-flowplan", expired("unexpected")))

    def test_newest_only(self):
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            old = base / "flowplan.old/run.jsonl"
            old.parent.mkdir()
            old.write_text("".join(json.dumps(e)+"\n" for e in expired("review")))
            os.utime(old, (1,1))
            self.assertEqual(durable.expired_entry(base,"flowplan")[1], "design-review")
            newer = base / "flowplan.new/run.jsonl"
            newer.parent.mkdir()
            newer.write_text('{"type":"step_started"}\n')
            self.assertIsNone(durable.expired_entry(base,"flowplan"))


if __name__ == "__main__":
    unittest.main()
