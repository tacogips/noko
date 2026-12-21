"""Recovery of durable proof handoffs using real queue and evidence readers."""
import contextlib
import hashlib
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest import mock

import durable
import recovery


class QueueHandoff(unittest.TestCase):
    def test_interrupted_stream_backoff_before_revision(self):
        temp = tempfile.TemporaryDirectory(prefix='interrupted-test-', dir=Path.cwd() / '.raven')
        self.addCleanup(temp.cleanup)
        base = Path(temp.name)
        log = base / 'run.jsonl'
        sid = 'noko-flowplan-session-42'
        snapshot = (json.dumps({'type': 'session_started', 'workflowId': 'noko-flowplan',
                                'sessionId': sid}) + '\n{"partial":').encode()
        log.write_bytes(snapshot)
        states = [('owned', None), ('unknown', None), ('running', 'design'),
                  ('running', 'design')]
        with mock.patch.object(recovery, 'inspect', side_effect=states), \
             mock.patch.object(recovery.time, 'sleep') as sleep:
            self.assertEqual(recovery.reconcile('noko-flowplan', log, reaped=True),
                             (sid, 'design-revision'))
        self.assertEqual([call.args[0] for call in sleep.call_args_list], [5, 10, 20])
        self.assertEqual(log.read_bytes(), snapshot)

    def test_live_dispatch_binds_handoff_to_log_bytes(self):
        root = Path.cwd().resolve()
        temp = tempfile.TemporaryDirectory(prefix='handoff-test-', dir=root / '.raven')
        self.addCleanup(temp.cleanup)
        base = Path(temp.name)
        original_cwd = Path.cwd()
        os.chdir(base)
        self.addCleanup(os.chdir, original_cwd)
        Path('.raven').mkdir()
        queue = Path('queue')
        queue.mkdir()
        sid = 'noko-flowplan-session-7'
        name = f'.raven/noko-flowplan-record-{sid}-1.log'
        marker = {'restartRevision': True, 'package': 'flowplan', 'mode': 'record',
                  'workflowExecutionId': sid, 'accepted': False, 'passed': False, 'log': name}
        body = json.dumps(marker) + '\nexit status: 1\n'
        digest = hashlib.sha256(body.encode()).hexdigest()
        start = {'type': 'session_started', 'workflowId': 'noko-flowplan', 'sessionId': sid}
        step = {'type': 'step_completed', 'workflowId': 'noko-flowplan', 'sessionId': sid,
                'currentStepId': 'proof-handoff'}

        def stream(sha, with_step=True):
            output = {'accepted': False, 'restartRevision': True, 'workflowExecutionId': sid,
                      'gate': 'record', 'log': name, 'logSha256': sha}
            result = {'type': 'run_result', 'result': {'workflowId': 'noko-flowplan',
                      'status': 'completed', 'exitCode': 0, 'rootOutput': output}}
            return ''.join(json.dumps(e) + '\n' for e in
                           [start] + ([step] if with_step else []) + [result])

        def attempt(text, on_sleep):
            def run(args, **kwargs):
                if args[2] == 'run':
                    kwargs['stdout'].write(text)
                    kwargs['stdout'].flush()
                return subprocess.CompletedProcess(args, 0)
            Path(name).write_text(body)
            with (queue / 'lock').open('w') as lock, \
                 mock.patch.object(durable, 'materialize'), \
                 mock.patch.object(durable.subprocess, 'run', side_effect=run), \
                 mock.patch.object(durable.time, 'sleep', side_effect=on_sleep), \
                 mock.patch.dict(os.environ, {'TMPDIR': str(base)}):
                durable.run_package(queue, lock, 'reference', 'flowplan')

        # Replaced, undigested or step-less handoffs are refused after the live run.
        for index, bad in enumerate((stream('0' * 64), stream(None),
                                     stream(digest, with_step=False))):
            with self.subTest(case=index), self.assertRaisesRegex(SystemExit, 'invalid terminal handoff'):
                attempt(bad, AssertionError('revision dispatched for unbound handoff'))
            for old in queue.glob('flowplan.*'):
                if (old / 'run.jsonl').exists():
                    (old / 'run.jsonl').rename(old / 'checked.jsonl')
        # The genuine bound handoff reaches the backoff that precedes revision dispatch.
        with self.assertRaisesRegex(RuntimeError, 'bound'):
            attempt(stream(digest), RuntimeError('bound handoff accepted'))

    def test_completed_handoff_recovery_and_reaped_conflicts(self):
        root = Path.cwd().resolve()
        temp = tempfile.TemporaryDirectory(prefix='handoff-test-', dir=root / '.raven')
        self.addCleanup(temp.cleanup)
        base = Path(temp.name)
        sid = 'noko-flowplan-session-42'
        original_cwd = Path.cwd()
        os.chdir(base)
        self.addCleanup(os.chdir, original_cwd)
        Path('.raven').mkdir()
        queue = Path('queue')
        queue.mkdir()
        start = {'type': 'session_started', 'workflowId': 'noko-flowplan', 'sessionId': sid}
        step = {'type': 'step_completed', 'workflowId': 'noko-flowplan', 'sessionId': sid,
                'currentStepId': 'proof-handoff'}
        for gate in ('verify', 'record', 'recheck'):
            with self.subTest(gate=gate):
                prior = queue / ('flowplan.' + gate)
                prior.mkdir()
                log = prior / 'run.jsonl'
                name = f'.raven/noko-flowplan-{gate}-{sid}' + ('-attempt' if gate == 'verify' else '-2') + '.log'
                evidence = Path(name)
                marker = ({'package': 'flowplan', 'workflowExecutionId': sid, 'gate': 'verify',
                           'audit': True, 'exitCode': 1, 'command': ['mise', 'exec', '--', 'sh',
                           'scripts/verify-design.sh', 'flowplan', 'recheck']} if gate == 'verify' else
                          {'restartRevision': True, 'package': 'flowplan', 'mode': gate,
                           'workflowExecutionId': sid, 'accepted': False, 'passed': False, 'log': name})
                ending = 'verification result: proof' if gate == 'verify' else 'exit status: 1'
                good = json.dumps(marker) + '\n' + ending + '\n'
                if gate == 'verify':
                    good = repr(['sh', 'scripts/verify-design.sh', 'flowplan', 'recheck']) + '\nexit 1\n' + good
                digest = hashlib.sha256(good.encode()).hexdigest()
                output = {'accepted': False, 'restartRevision': True, 'workflowExecutionId': sid,
                          'gate': gate, 'log': name, 'logSha256': digest}
                result = {'type': 'run_result', 'result': {'workflowId': 'noko-flowplan',
                          'status': 'completed', 'exitCode': 0, 'rootOutput': output}}
                snapshot = (json.dumps(start) + '\n' + json.dumps(step) + '\n'
                            + json.dumps(result) + '\n').encode()
                log.write_bytes(snapshot)
                # No gate log yet: nothing can validate the handoff.
                with self.assertRaises(SystemExit):
                    durable.completed_handoff(queue, 'flowplan')
                forged = dict(marker, workflowExecutionId='noko-flowplan-session-1')
                evidence.write_text(json.dumps(forged) + '\n' + ending + '\n')
                with self.assertRaises(SystemExit):
                    durable.completed_handoff(queue, 'flowplan')
                evidence.write_text(good.replace(ending, 'exit status: 0'))
                with self.assertRaises(SystemExit):
                    durable.completed_handoff(queue, 'flowplan')
                if gate == 'verify':
                    for invalid in (True, -1, 0):
                        evidence.write_text(json.dumps(dict(marker, exitCode=invalid)) + '\n' + ending + '\n')
                        with self.subTest(exitCode=invalid), self.assertRaises(SystemExit):
                            durable.completed_handoff(queue, 'flowplan')
                # Replaced log with a different but individually valid body.
                evidence.write_text(good + '\n')
                with self.assertRaises(SystemExit):
                    durable.completed_handoff(queue, 'flowplan')
                evidence.write_text(good)
                # Missing digest, mismatched digest, or no completed proof-handoff step.
                for bad in (dict(output, logSha256=None), dict(output, logSha256='0' * 64),
                            {k: v for k, v in output.items() if k != 'logSha256'}):
                    broken = dict(result, result=dict(result['result'], rootOutput=bad))
                    log.write_text(json.dumps(start) + '\n' + json.dumps(step) + '\n'
                                   + json.dumps(broken) + '\n')
                    with self.assertRaises(SystemExit):
                        durable.completed_handoff(queue, 'flowplan')
                log.write_text(json.dumps(start) + '\n' + json.dumps(result) + '\n')
                with self.assertRaises(SystemExit):
                    durable.completed_handoff(queue, 'flowplan')
                log.write_bytes(snapshot)
                # Interrupted after Riela exited and before the exit record: recoverable.
                self.assertEqual(durable.completed_handoff(queue, 'flowplan'), (sid, name))
                (prior / 'reaped').write_text('1\n')
                with self.assertRaises(SystemExit):
                    durable.completed_handoff(queue, 'flowplan')
                (prior / 'reaped').write_text('0\n')
                self.assertEqual(durable.completed_handoff(queue, 'flowplan'), (sid, name))
                output['accepted'] = True
                log.write_text(json.dumps(start) + '\n' + json.dumps(result) + '\n')
                with self.assertRaises(SystemExit):
                    durable.completed_handoff(queue, 'flowplan')
                log.write_bytes(snapshot)
                calls = []
                def run(args, **kwargs):
                    if args[2] == 'run':
                        calls.append(args)
                        raise RuntimeError('interrupted after dispatch')
                    return subprocess.CompletedProcess(args, 0)
                with (prior / 'lock').open('w') as lock, \
                     mock.patch.object(durable, 'materialize'), \
                     mock.patch.object(durable.subprocess, 'run', side_effect=run), \
                     mock.patch.object(durable.tempfile, 'TemporaryDirectory',
                                       return_value=contextlib.nullcontext(str(base))), \
                     mock.patch.dict(os.environ, {'TMPDIR': str(base)}):
                    with self.assertRaisesRegex(RuntimeError, 'interrupted'):
                        durable.run_package(queue, lock, 'reference', 'flowplan')
                self.assertEqual(calls[0][calls[0].index('--entry-step') + 1], 'design-revision')
                self.assertEqual(json.loads(calls[0][calls[0].index('--variables') + 1]),
                                 {'previousLog': name})
                self.assertEqual(log.read_bytes(), snapshot)
                evidence.write_text('')
