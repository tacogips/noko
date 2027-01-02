"""Strict JSONL framing and whole-session acceptance for run_workflow.py.

Everything here is offline: the outer Riela command is replaced by a controlled
event writer, and all files live in private directories under .raven.
"""
import copy
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

ROOT = Path(__file__).resolve().parents[2]
spec = importlib.util.spec_from_file_location('run_workflow_session', ROOT / 'scripts/migration/run_workflow.py')
runner = importlib.util.module_from_spec(spec)
spec.loader.exec_module(runner)

SEPARATORS = '  \u0085'
SESSION = 'session-1'


def gates(workflow):
    return (('verify-design', 'verify-proof') if workflow == 'noko-cliargs'
            else ('proof-gate', 'proof-recheck'))


def names_for(workflow, retry=False, entry=False):
    head = ['design-revision'] if entry else ['design']
    if workflow in runner.LINEAR:
        record, check = gates(workflow)
        return head + ['design-review', record, 'implement', 'test', check, 'review']
    body = ['implement', 'test', 'proof-recheck', 'verify', 'review']
    return head + ['design-review', 'proof-gate'] + body + (body if retry else []) + ['accepted']


def build(workflow, names=None, sid=SESSION, output=None, entry=False):
    names = names or names_for(workflow, entry=entry)
    events = [{'type': 'session_started', 'workflowId': workflow, 'sessionId': sid}]
    for number, name in enumerate(names, 1):
        xid = f'{name}-attempt-1-exec-{number}'
        following = names[number] if number < len(names) else name
        events.append({'type': 'step_started', 'workflowId': workflow, 'sessionId': sid,
                       'currentStepId': name, 'executionId': xid})
        events.append({'type': 'step_completed', 'workflowId': workflow, 'sessionId': sid,
                       'currentStepId': following, 'executionId': xid})
    if output is None:
        output = ({'accepted': True, 'verdict': 'APPROVED'} if workflow in runner.LINEAR
                  else {'accepted': True})
    events.append({'type': 'session_completed', 'workflowId': workflow, 'sessionId': sid,
                   'currentStepId': names[-1], 'status': 'completed', 'exitCode': 0})
    events.append({'type': 'run_result', 'result': {
        'workflowId': workflow, 'status': 'completed', 'exitCode': 0, 'rootOutput': output}})
    return events


def encode(events, newline='\n'):
    return ''.join(json.dumps(e, ensure_ascii=False) + newline for e in events).encode('utf-8')


ALL = sorted(runner.LINEAR) + ['noko-flowapi', 'noko-flowrun']


class ReaderTest(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix='proof-session-', dir=(ROOT / '.raven').resolve())
        self.addCleanup(self.temporary.cleanup)
        self.base = Path(self.temporary.name)

    def write(self, data, name='events.jsonl'):
        path = self.base / name
        path.write_bytes(data)
        return path

    def test_literal_separators_stay_inside_strings_for_lf_and_crlf(self):
        events = build('noko-adapter')
        events[0]['note'] = 'a' + SEPARATORS + 'b'
        for newline in ('\n', '\r\n'):
            with self.subTest(newline=repr(newline)):
                read = runner.read_jsonl(self.write(encode(events, newline)))
                self.assertEqual(read, events)
                self.assertEqual(read[0]['note'], 'a' + SEPARATORS + 'b')
        # str.splitlines() is what formerly broke this capture.
        self.assertGreater(len(encode(events).decode().splitlines()), len(events))

    def test_malformed_streams_are_refused_without_salvage(self):
        good = encode(build('noko-adapter'))
        first = good.split(b'\n')[0]
        cases = {
            'empty': b'',
            'truncated': good[:-1],
            'no final newline': good.rstrip(b'\n'),
            'blank record': first + b'\n\n' + good,
            'invalid utf-8': first + b'\n' + b'{"x": "\xff"}\n',
            'bom': b'\xef\xbb\xbf' + good,
            'nan': first + b'\n{"x": NaN}\n',
            'infinity': first + b'\n{"x": Infinity}\n',
            'trailing junk': first + b'\n{"x": 1} junk\n',
            'diagnostic text': b'riela: warning\n' + good,
            'not an object': first + b'\n[1]\n',
            'truncated json': first + b'\n{"x": \n',
            'bare cr separator': first + b'\r' + first + b'\n',
        }
        for name, data in cases.items():
            with self.subTest(case=name), self.assertRaises(ValueError):
                runner.read_jsonl(self.write(data))

    def test_physical_lines_keep_unicode_separators(self):
        self.assertEqual(runner.physical_lines('a b\r\nc\u0085 \n'), ['a b', 'c\u0085 '])


class SessionTest(unittest.TestCase):
    def test_every_checked_in_shape_accepts_its_real_route(self):
        for workflow in ALL:
            for entry in (False, True):
                with self.subTest(workflow=workflow, entry=entry):
                    self.assertEqual(runner.check_session(
                        build(workflow, entry=entry), workflow, entry, 'accepted'), SESSION)
        for workflow in ('noko-flowapi', 'noko-flowrun'):
            with self.subTest(workflow=workflow, retry=True):
                names = names_for(workflow, retry=True)
                runner.check_session(build(workflow, names), workflow, False, 'accepted')

    def test_workflow_graphs_match_checked_in_bundles(self):
        for workflow in ALL:
            with self.subTest(workflow=workflow):
                definition = json.loads((ROOT / '.riela/workflows' / workflow / 'workflow.json').read_text())
                edges = {step['id']: {t['toStepId'] for t in step.get('transitions', [])}
                         for step in definition['steps']}
                self.assertEqual(runner.graph(workflow), edges)

    def test_bare_branched_acceptance_and_unexecuted_review_fail(self):
        for workflow in ('noko-flowapi', 'noko-flowrun'):
            bare = [build(workflow)[0], build(workflow)[-2], build(workflow)[-1]]
            with self.subTest(workflow=workflow), self.assertRaises(ValueError):
                runner.check_session(bare, workflow, False, 'accepted')
        for workflow in sorted(runner.LINEAR):
            # The recheck completion names review as successor, but review never ran.
            names = names_for(workflow)[:-1]
            events = build(workflow, names)
            for event in events:
                if event.get('currentStepId') == names[-1] and event['type'] == 'step_completed':
                    event['currentStepId'] = 'review'
            with self.subTest(workflow=workflow), self.assertRaises(ValueError):
                runner.check_session(events, workflow, False, 'accepted')

    def test_mutations_are_rejected_one_at_a_time(self):
        def drop(predicate):
            return lambda ev: [e for e in ev if not predicate(e)]

        def edit(predicate, **changes):
            def apply(ev):
                ev = copy.deepcopy(ev)
                for e in ev:
                    if predicate(e):
                        e.update(changes)
                return ev
            return apply

        def step(kind, name):
            return lambda e: e.get('type') == kind and e.get('currentStepId') == name

        def swap(first, second):
            def apply(ev):
                ev = copy.deepcopy(ev)
                a =[i for i, e in enumerate(ev) if e.get('type') == 'step_started' and e['currentStepId'] == first][0]
                b = [i for i, e in enumerate(ev) if e.get('type') == 'step_started' and e['currentStepId'] == second][0]
                ev[a:a + 2], ev[b:b + 2] = ev[b:b + 2], ev[a:a + 2]
                return ev
            return apply

        def duplicate_execution(ev):
            ev = copy.deepcopy(ev)
            starts = [e for e in ev if e.get('type') == 'step_started']
            starts[-1]['executionId'] = starts[-2]['executionId']
            return ev

        def insert(extra):
            def apply(ev):
                ev = copy.deepcopy(ev)
                ev.insert(len(ev) - 2, extra)
                return ev
            return apply

        def result(**changes):
            def apply(ev):
                ev = copy.deepcopy(ev)
                ev[-1]['result'].update(changes)
                return ev
            return apply

        for workflow in ALL:
            record, check = gates(workflow)
            final = 'review' if workflow in runner.LINEAR else 'accepted'
            mutations = {
                'missing review completion': drop(step('step_completed', 'review')) if workflow in runner.LINEAR
                else drop(lambda e: e.get('type') == 'step_completed' and e.get('executionId', '').startswith('review-')),
                'missing recheck': drop(lambda e: e.get('currentStepId') == check and e.get('type') == 'step_started'),
                'skipped implement': drop(lambda e: e.get('executionId', '').startswith('implement-')),
                'skipped record': drop(lambda e: e.get('executionId', '').startswith(record + '-')),
                'reordered': swap('implement', 'test'),
                'duplicate execution id': duplicate_execution,
                'foreign session': edit(lambda e: e.get('executionId', '').startswith('test-'), sessionId='other'),
                'foreign workflow': edit(lambda e: e.get('executionId', '').startswith('test-'), workflowId='noko-pdfcli'
                                         if workflow != 'noko-pdfcli' else 'noko-adapter'),
                'missing terminal': drop(lambda e: e.get('type') == 'session_completed'),
                'missing run result': drop(lambda e: e.get('type') == 'run_result'),
                'failed terminal': edit(lambda e: e.get('type') == 'session_completed', status='failed'),
                'wrong terminal code': edit(lambda e: e.get('type') == 'session_completed', exitCode=1),
                'boolean terminal code': edit(lambda e: e.get('type') == 'session_completed', exitCode=False),
                'failed result': result(status='failed'),
                'nonzero result': result(exitCode=2),
                'foreign result': result(workflowId='other'),
                'failed step': edit(step('step_completed', final), status='failed'),
                'rejected review': edit(lambda e: e.get('type') == 'step_completed'
                                        and e.get('executionId', '').startswith('review-'),
                                        output={'approved': False}),
                'budget exit': insert({'type': 'budget_exceeded', 'sessionId': SESSION, 'workflowId': workflow,
                                       'loopBudgetDiagnostic': 'loop budget exceeded: steps'}),
                'loop guard exit': insert({'type': 'loop_guard_exit', 'sessionId': SESSION, 'workflowId': workflow}),
                'unfinished step': drop(lambda e: e.get('type') == 'step_completed'
                                        and e.get('executionId', '').startswith(final + '-')),
            }
            for name, mutate in mutations.items():
                events = build(workflow)
                with self.subTest(workflow=workflow, mutation=name), self.assertRaises(ValueError):
                    runner.check_session(mutate(events), workflow, False, 'accepted')

    def test_retry_requires_fresh_downstream_steps(self):
        for workflow in ('noko-flowapi', 'noko-flowrun'):
            names = names_for(workflow, retry=True)
            # A rejected review that returns to implement but is then accepted directly.
            stale = names[:names.index('review') + 1] + ['implement', 'accepted']
            with self.subTest(workflow=workflow), self.assertRaises(ValueError):
                runner.check_session(build(workflow, stale), workflow, False, 'accepted')

    def test_handoff_must_come_from_the_failed_gate(self):
        for workflow in ('noko-flowapi', 'noko-flowrun'):
            for gate, step in (('proof-gate', 'proof-gate'), ('proof-recheck', 'proof-recheck'), ('verify', 'verify')):
                names = {'proof-gate': ['design', 'design-review', 'proof-gate', 'proof-handoff'],
                         'proof-recheck': ['design', 'design-review', 'proof-gate', 'implement', 'test',
                                           'proof-recheck', 'proof-handoff'],
                         'verify': ['design', 'design-review', 'proof-gate', 'implement', 'test',
                                    'proof-recheck', 'verify', 'proof-handoff']}[gate]
                events = build(workflow, names, output={'accepted': False, 'restartRevision': True})
                with self.subTest(workflow=workflow, gate=gate):
                    self.assertEqual(runner.check_session(events, workflow, False, step), SESSION)
                    other = 'verify' if step != 'verify' else 'proof-gate'
                    with self.assertRaises(ValueError):
                        runner.check_session(events, workflow, False, other)


class TerminalAndEvidenceTest(unittest.TestCase):
    def test_step_after_terminal_completion_and_stale_trailing_events_fail(self):
        for workflow in ALL:
            events = build(workflow)
            late = {'type': 'step_started', 'workflowId': workflow, 'sessionId': SESSION,
                    'currentStepId': 'review', 'executionId': 'late-exec'}
            for name, bad in (('late step', events[:-2] + [late] + events[-2:]),
                              ('event after run result', events + [dict(late, type='step_completed')])):
                with self.subTest(workflow=workflow, case=name), self.assertRaises(ValueError):
                    runner.check_session(bad, workflow, False, 'accepted')

    def test_handoff_evidence_with_unicode_separators_is_validated_by_physical_lines(self):
        with tempfile.TemporaryDirectory(prefix='proof-session-', dir=(ROOT / '.raven').resolve()) as scratch:
            work = Path(scratch).resolve()
            (work / '.raven').mkdir()
            name = f'.raven/noko-flowapi-record-{SESSION}.log'
            marker = {'restartRevision': True, 'package': 'flowapi', 'mode': 'record',
                      'workflowExecutionId': SESSION, 'accepted': False, 'passed': False, 'log': name}
            body = ('diag ' + SEPARATORS + ' text\n' + json.dumps(marker, ensure_ascii=False)
                    + '\nexit status: 1\n').encode('utf-8')
            (work / name).write_bytes(body)
            output = {'log': name, 'gate': 'record', 'logSha256': __import__('hashlib').sha256(body).hexdigest()}
            old = Path.cwd()
            os.chdir(work)
            try:
                self.assertEqual(runner.validate_handoff('noko-flowapi', SESSION, output, set()), Path(name))
                with self.assertRaises(ValueError):
                    runner.validate_handoff('noko-flowapi', SESSION, dict(output, logSha256='0' * 64), set())
            finally:
                os.chdir(old)


class CoordinatorTest(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix='proof-session-', dir=(ROOT / '.raven').resolve())
        self.addCleanup(self.temporary.cleanup)
        self.work = Path(self.temporary.name).resolve()
        (self.work / '.raven').mkdir()

    def run_main(self, argv, writer):
        calls = []

        def fake(command, **kwargs):
            calls.append((command, kwargs))
            kwargs['stdout'].write(writer(len(calls)).decode('utf-8'))
            kwargs['stdout'].flush()
            return subprocess.CompletedProcess(command, 0)

        old = Path.cwd()
        os.chdir(self.work)
        try:
            with mock.patch.object(sys, 'argv', ['run_workflow.py', *argv]), \
                 mock.patch.object(runner.subprocess, 'run', side_effect=fake), \
                 mock.patch('sys.stderr'):
                code = runner.main()
        finally:
            os.chdir(old)
        return code, calls

    def test_branched_bare_accepted_true_returns_nonzero_and_outer_stdin_is_closed(self):
        bare = [{'type': 'session_started', 'workflowId': 'noko-flowapi', 'sessionId': SESSION},
                {'type': 'session_completed', 'workflowId': 'noko-flowapi', 'sessionId': SESSION,
                 'status': 'completed', 'exitCode': 0},
                {'type': 'run_result', 'result': {'workflowId': 'noko-flowapi', 'status': 'completed',
                                                  'exitCode': 0, 'rootOutput': {'accepted': True}}}]
        code, calls = self.run_main(['noko-flowapi'], lambda n: encode(bare))
        self.assertEqual(code, 1)
        self.assertIs(calls[0][1]['stdin'], subprocess.DEVNULL)

    def test_branched_full_trace_is_accepted_with_separators_in_strings(self):
        events = build('noko-flowapi')
        events[0]['note'] = SEPARATORS
        code, _ = self.run_main(['noko-flowapi'], lambda n: encode(events))
        self.assertEqual(code, 0)

    def test_live_capture_with_blank_or_invalid_record_is_refused(self):
        events = encode(build('noko-flowapi'))
        for data in (events + b'\n', b'{bad}\n' + events, events[:-1]):
            code, _ = self.run_main(['noko-flowapi'], lambda n, data=data: data)
            self.assertEqual(code, 1)

    def test_previous_linear_failure_with_u2028_resumes_and_is_not_modified(self):
        workflow, sid = 'noko-adapter', 'session-1'
        log = f'.raven/noko-adapter-record-{sid}.log'
        marker = {'restartRevision': True, 'package': 'adapter', 'mode': 'record',
                  'workflowExecutionId': sid, 'accepted': False, 'passed': False, 'log': log}
        (self.work / log).write_bytes(
            ('diagnostic     \u0085 text\n' + json.dumps(marker, ensure_ascii=False)
             + '\nexit status: 7\n').encode('utf-8'))
        failure = [{'type': 'session_started', 'workflowId': workflow, 'sessionId': sid, 'note': SEPARATORS},
                   {'type': 'step_started', 'currentStepId': 'proof-gate', 'sessionId': sid, 'executionId': 'gate-1'},
                   {'type': 'session_completed', 'workflowId': workflow, 'sessionId': sid,
                    'currentStepId': 'proof-gate', 'status': 'failed', 'exitCode': 1},
                   {'sessionId': sid, 'target': workflow, 'status': 'failed', 'exitCode': 1,
                    'failureKind': 'adapterFailure', 'childExitCode': 7}]
        previous = self.work / 'previous.jsonl'
        previous.write_bytes(encode(failure))
        before = previous.read_bytes()
        code, calls = self.run_main([workflow, '--entry-step', 'design-revision',
                                     '--previous-log', str(previous)], lambda n: b'')
        self.assertEqual(code, 1)  # the empty replacement capture is refused, after launch
        self.assertEqual(len(calls), 1)
        command = calls[0][0]
        self.assertEqual(command[command.index('--entry-step') + 1], 'design-revision')
        self.assertEqual(json.loads(command[command.index('--variables') + 1])['previousLog'], log)
        self.assertEqual(previous.read_bytes(), before)
        # The same file with a malformed record never reaches Riela.
        previous.write_bytes(before + b'garbage\n')
        with self.assertRaises(SystemExit):
            self.run_main([workflow, '--entry-step', 'design-revision', '--previous-log', str(previous)],
                          lambda n: b'')

    def test_missing_raven_uses_source_cli_and_fails_closed(self):
        source = self.work / 'trusted source'
        exe = source / 'bin/raven'
        exe.parent.mkdir(parents=True)
        build_config = source / 'mise.toml'
        setup = source / 'scripts/raven-setup.py'
        setup.parent.mkdir()
        setup.touch()
        old = Path.cwd()
        self.addCleanup(os.chdir, old)

        scenarios = {
            'success': [('builds', 'prepare'), ('home',)],
            'local reuse': [],
            'bootstrap': [('mise', 'run', 'build:cli'), ('builds', 'prepare'), ('home',)],
            'unsafe bootstrap': [],
            'copied fixture without build inputs': [],
            'failed build': [('mise', 'run', 'build:cli')],
            'missing executable': [('mise', 'run', 'build:cli')],
            'non-executable': [('mise', 'run', 'build:cli')],
            'failed prepare': [('builds', 'prepare')],
            'launch error': [('builds', 'prepare')],
            'absent output': [('builds', 'prepare')],
            'failed home': [('builds', 'prepare'), ('home',)],
            'relative home': [('builds', 'prepare'), ('home',)],
            'multi-line home': [('builds', 'prepare'), ('home',)],
            'blank home': [('builds', 'prepare'), ('home',)],
            'NUL home': [('builds', 'prepare'), ('home',)],
            'different home': [('builds', 'prepare'), ('home',)],
        }
        for scenario, actions in scenarios.items():
            with self.subTest(scenario=scenario):
                exe.unlink(missing_ok=True)
                if scenario == 'copied fixture without build inputs':
                    build_config.unlink()
                else:
                    build_config.touch()
                target = self.work / ('bare target ' + scenario)
                decoy = target / 'bin/raven'
                helper = target / 'vendor/raven/cli/build_paths.py'
                for path in (decoy, helper):
                    path.parent.mkdir(parents=True)
                    path.write_text('#!/bin/sh\nexit 99\n')
                    path.chmod(0o700)
                output, home = target / '.raven', target / 'active home '
                other = target / 'different home'
                other.mkdir()
                if actions and actions[0] == ('builds', 'prepare'):
                    exe.touch()
                    exe.chmod(0o700)
                if scenario == 'unsafe bootstrap':
                    (source / '_apalache-out').symlink_to(other)
                if scenario == 'local reuse':
                    output.mkdir()
                expected = [([*action] if action[0] == 'mise' else [str(exe), *action],
                             source if action[0] == 'mise' else target) for action in actions]
                calls = []

                def fake(command, **kwargs):
                    self.assertEqual((command, kwargs['cwd']), expected[len(calls)])
                    self.assertEqual(kwargs['stdin'], subprocess.DEVNULL)
                    calls.append((command, kwargs['cwd']))
                    if command[0] == 'mise':
                        if scenario in ('bootstrap', 'non-executable'):
                            exe.touch()
                            exe.chmod(0o700 if scenario == 'bootstrap' else 0o600)
                        status = int(scenario == 'failed build')
                        return subprocess.CompletedProcess(command, status, '', 'build conflict')
                    if command[1:] == ['builds', 'prepare']:
                        if scenario == 'launch error':
                            raise OSError('cannot launch executable')
                        if scenario not in ('absent output', 'failed prepare'):
                            home.mkdir()
                            output.symlink_to(home)
                        return subprocess.CompletedProcess(command, int(scenario == 'failed prepare'),
                                                           str(home), 'prepare conflict')
                    reply = {'relative home': 'relative', 'multi-line home': f'{home}\nextra',
                             'blank home': '', 'NUL home': f'{home}\0', 'different home': str(other)}
                    return subprocess.CompletedProcess(command, int(scenario == 'failed home'),
                                                       reply.get(scenario, str(home)) + '\n', 'home conflict')

                os.chdir(target)
                with mock.patch.object(runner.subprocess, 'run', side_effect=fake):
                    if scenario in ('success', 'bootstrap', 'local reuse'):
                        runner.prepare_raven(source)
                        self.assertTrue(output.is_dir())
                        self.assertEqual(output.is_symlink(), scenario != 'local reuse')
                    else:
                        with mock.patch.object(sys, 'argv', ['run_workflow.py', 'noko-flowapi']), \
                                mock.patch.object(runner, '__file__', str(source / 'scripts/migration/run_workflow.py')):
                            self.assertEqual(runner.main(), 1)
                        self.assertFalse((output / 'workflow-runs').exists())
                        if ('home',) not in actions:
                            self.assertFalse(os.path.lexists(output))
                self.assertEqual(calls, expected)
                if scenario == 'unsafe bootstrap':
                    (source / '_apalache-out').unlink()


if __name__ == '__main__':
    unittest.main()
