"""Operator role policy: mutation controls, offline simulation and queue launch.

Nothing here starts a provider. Agent nodes are replaced by deterministic
local /bin/echo commands before any simulated run, and the queue launch is
exercised with a mocked process runner.
"""
import importlib.util
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import unittest
from unittest import mock

import completion
import durable
import run_workflow

ROOT = Path(__file__).resolve().parents[2]
WORKFLOWS = ROOT / '.riela/workflows'
_spec = importlib.util.spec_from_file_location('workflow_roles', ROOT / 'scripts/check-workflow-roles.py')
checker = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(checker)


def scratch(case):
    temp = tempfile.TemporaryDirectory(prefix='role-policy-', dir=ROOT / '.raven')
    case.addCleanup(temp.cleanup)
    return Path(temp.name)


def edit_json(path, change):
    value = json.loads(path.read_text())
    change(value)
    path.write_text(json.dumps(value, indent=2) + '\n')


class CurrentTargets(unittest.TestCase):
    def test_all_checked_in_and_generated_targets_pass(self):
        for pkg in checker.CHECKED_IN:
            with self.subTest(pkg=pkg):
                base = WORKFLOWS / f'noko-{pkg}'
                self.assertTrue((base / 'workflow.json').is_file())
                if pkg in checker.LINEAR:
                    checker.check(pkg, WORKFLOWS)
                else:
                    checker.check_branching(pkg, base)
        checker.check_generated(scratch(self))

    def test_completion_targets_pass(self):
        for bundle in ('noko-completion-plan', 'noko-completion-slice'):
            with self.subTest(bundle=bundle):
                checker.check_completion(bundle, WORKFLOWS)

    def test_every_lane_is_covered_whatever_lane_is_selected(self):
        _, jobs = checker.generated_jobs()
        self.assertEqual(set(jobs), set(checker.GENERATED))
        self.assertEqual(len(jobs), 10)


class MutationControls(unittest.TestCase):
    def copy(self, pkg):
        root = scratch(self)
        shutil.copytree(WORKFLOWS / f'noko-{pkg}', root / f'noko-{pkg}')
        return root, root / f'noko-{pkg}'

    def reject(self, pkg, pattern, change, linear=None):
        root, base = self.copy(pkg)
        change(base)
        linear = pkg in checker.LINEAR if linear is None else linear
        with self.assertRaisesRegex(SystemExit, pattern):
            checker.check(pkg, root) if linear else checker.check_branching(pkg, base)

    def node(self, base, role, change):
        edit_json(base / f'nodes/node-{role}.json', change)

    def test_stale_template_cannot_start_or_generate_an_agent_job(self):
        fixture = scratch(self)
        base = fixture / '.riela/workflows/noko-flowrun'
        shutil.copytree(WORKFLOWS / base.name, base)
        run_workflow.check_agent_profiles(base)
        self.node(base, 'review', lambda n: n.update(executionBackend='claude-code-agent'))
        with self.assertRaisesRegex(SystemExit, 'review must use antigravity-agent'):
            run_workflow.check_agent_profiles(base)
        with mock.patch.object(durable, 'ROOT', fixture):
            with self.assertRaisesRegex(SystemExit, 'review must use antigravity-agent'):
                durable.materialize(next(iter(durable.JOBS)), fixture / 'definitions', 'evidence')

    def test_completion_rejects_old_sessions_and_copied_workflows_before_launch(self):
        cwd = scratch(self)
        name = 'noko-completion-slice'
        base = cwd / '.riela/workflows' / name
        shutil.copytree(WORKFLOWS / name, base)
        log = cwd / 'slice.jsonl'
        marker = log.with_suffix('.session.json')
        marker.write_text(json.dumps({'id': 'old', 'cwd': str(cwd)}))
        with mock.patch.object(subprocess, 'run') as run, mock.patch.object(subprocess, 'Popen') as spawn:
            with self.assertRaisesRegex(RuntimeError, 'role policy'):
                completion.riela(name, cwd, log)
            self.assertEqual(json.loads(marker.read_text())['id'], 'old')
            self.node(base, 'implementation-review', lambda n: n.update(model='claude-opus-5-6'))
            with self.assertRaisesRegex(SystemExit, 'invalid models'):
                completion.riela(name, cwd, log)
            run.assert_not_called()
            spawn.assert_not_called()

    def test_completion_retry_uses_only_a_current_session(self):
        name = 'noko-completion-slice'
        log = scratch(self) / 'slice.jsonl'
        started = mock.Mock(stdout=['{"sessionId":"current"}\n'])
        started.wait.return_value = 0
        with mock.patch.object(subprocess, 'run', return_value=mock.Mock(stdout='[]')), \
                mock.patch.object(subprocess, 'Popen', return_value=started) as spawn:
            self.assertTrue(completion.riela(name, ROOT, log))
            self.assertEqual(spawn.call_args.args[0][:4], ['riela', 'workflow', 'run', name])
            self.assertTrue(completion.riela(name, ROOT, log))
            self.assertEqual(spawn.call_args.args[0][:4], ['riela', 'session', 'resume', 'current'])

    def test_stale_and_wrong_profiles(self):
        for pkg in ('adapter', 'flowrun'):
            with self.subTest(pkg=pkg, case='stale reviewer'):
                self.reject(pkg, 'design-review must use antigravity-agent/gemini-4-neon',
                            lambda b: self.node(b, 'design-review', lambda n: n.update(
                                executionBackend='codex-agent', model='gpt-6.2-sol')))
            with self.subTest(pkg=pkg, case='stale implementer'):
                self.reject(pkg, 'implement must use codex-agent/gpt-6.2-sol',
                            lambda b: self.node(b, 'implement', lambda n: n.update(
                                executionBackend='codex-agent', model='gpt-6.1-terra')))
            with self.subTest(pkg=pkg, case='wrong repair model'):
                self.reject(pkg, 'design-revision must use antigravity-agent/gemini-4-neon',
                            lambda b: self.node(b, 'design-revision', lambda n: n.update(
                                executionBackend='codex-agent', model='gpt-6.3-astra')))
            with self.subTest(pkg=pkg, case='wrong repair backend'):
                self.reject(pkg, 'design-revision must use antigravity-agent',
                            lambda b: self.node(b, 'design-revision', lambda n: n.update(
                                executionBackend='claude-code-agent')))
            with self.subTest(pkg=pkg, case='first design not astra'):
                self.reject(pkg, 'design must use codex-agent/gpt-6.3-astra',
                            lambda b: self.node(b, 'design', lambda n: n.update(
                                executionBackend='claude-code-agent', model='claude-sonnet-5-6')))
            with self.subTest(pkg=pkg, case='final review uses sonnet'):
                self.reject(pkg, 'review must use antigravity-agent/gemini-4-neon',
                            lambda b: self.node(b, 'review', lambda n: n.update(model='claude-sonnet-5-6')))

    def test_former_revision_profile_is_rejected(self):
        def former(node):
            node.update(model='claude-sonnet-5-6')
        for pkg in checker.CHECKED_IN:
            with self.subTest(pkg=pkg):
                self.reject(pkg, 'design-revision must use antigravity-agent/gemini-4-neon, '
                            'found antigravity-agent/claude-sonnet-5-6',
                            lambda b: self.node(b, 'design-revision', former))

    def test_retired_claude_profiles_are_rejected(self):
        for pkg in ('adapter', 'flowrun'):
            for role, (backend, model, key) in checker.PROFILES.items():
                def retired(node):
                    node.pop(key)
                    old = 'claude-sonnet-5-6' if role in ('implement', 'test') else 'claude-opus-5-6'
                    node.update(executionBackend='claude-code-agent', model=old, claudeAdditionalArgs=[])

                with self.subTest(pkg=pkg, role=role):
                    self.reject(pkg, f'{role} must use {backend}/{model}',
                                lambda b: self.node(b, role, retired))

    def test_completion_review_mutations(self):
        bundle = 'noko-completion-slice'
        cases = (
            ('invalid models', {'model': 'claude-opus-5-6'}),
            ('backend', {'executionBackend': 'claude-code-agent'}),
            ('misplaced arguments', {'claudeAdditionalArgs': []}),
            ('carries an override', {'variables': {'antigravityAdditionalArgs': [],
                                                  'claudeAdditionalArgs': []}}),
            ('effort or arguments', {'variables': {'antigravityAdditionalArgs': ['--fast']}}),
            ('carries an override', {'variables': {'antigravityAdditionalArgs': [],
                                                  'fallbackModel': 'claude-sonnet-5-6'}}),
        )
        for role in ('design-review', 'implementation-review'):
            for pattern, change in cases:
                with self.subTest(role=role, change=change):
                    root = scratch(self)
                    base = root / bundle
                    shutil.copytree(WORKFLOWS / bundle, base)
                    self.node(base, role, lambda n: n.update(change))
                    with self.assertRaisesRegex(SystemExit, pattern):
                        checker.check_completion(bundle, root)

    def test_editor_and_reviewer_write_permissions(self):
        for pkg in ('adapter', 'flowrun'):
            for role in ('design-revision', 'design-review', 'review'):
                with self.subTest(pkg=pkg, role=role):
                    self.reject(pkg, f'{role} requires the workspace-write sandbox',
                                lambda b: self.node(b, role, lambda n: n.update(
                                    agentSandbox='read-only')))

    def test_argument_vectors_and_overrides(self):
        cases = {
            'missing key': ('requires an empty codexAdditionalArgs',
                            'test', lambda n: n.pop('codexAdditionalArgs')),
            'foreign key': ('foreign argument key',
                            'test', lambda n: n.update(antigravityAdditionalArgs=[])),
            'retired provider key': ('foreign argument key',
                                     'design-review', lambda n: n.update(claudeAdditionalArgs=[])),
            'retired provider key in variables': ('arguments or overrides in variables',
                                                  'review', lambda n: n.update(
                                                      variables={'claudeAdditionalArgs': []})),
            'foreign flag': ('requires an empty codexAdditionalArgs',
                             'implement', lambda n: n.update(codexAdditionalArgs=['--fast'])),
            'speed mode': ('carries override', 'implement', lambda n: n.update(speed='fast')),
            'service tier': ('carries override', 'design', lambda n: n.update(serviceTier='fast')),
            'high effort': ('expected medium effort', 'design-review', lambda n: n.update(effort='high')),
            'fast effort': ('expected medium effort', 'review', lambda n: n.update(effort='fast')),
            'fallback': ('carries override', 'review', lambda n: n.update(fallbackModel='gpt-6.2-sol')),
        }
        for name, (pattern, role, change) in cases.items():
            for pkg in ('cliargs', 'flowapi'):
                with self.subTest(case=name, pkg=pkg):
                    self.reject(pkg, pattern, lambda b: self.node(b, role, change))

    def test_swapped_node_bindings(self):
        def swap(base):
            def change(graph):
                steps = {s['id']: s for s in graph['steps']}
                steps['implement']['nodeId'], steps['review']['nodeId'] = (
                    steps['review']['nodeId'], steps['implement']['nodeId'])
            edit_json(base / 'workflow.json', change)
        self.reject('flowrun', 'unexpected agent step', swap)
        self.reject('pdfcli', 'unexpected agent step', swap)

    def test_reviewer_policy_and_stale_prompt_text(self):
        def drop_policy(base):
            path = base / 'prompts/review.md'
            path.write_text(path.read_text().replace('P0/P1', 'P2'))

        def stale(base):
            path = base / 'prompts/implement.md'
            path.write_text(path.read_text() + '\nTerra 6.1 owns this.\n')

        def opus(base):
            path = base / 'prompts/review.md'
            path.write_text(path.read_text() + '\nOpus performs final review.\n')

        for pkg in ('aicli', 'flowrun'):
            with self.subTest(pkg=pkg):
                self.reject(pkg, 'lacks the P0/P1 review-only policy', drop_policy)
                self.reject(pkg, 'stale role or model', stale)
                self.reject(pkg, 'stale role or model', opus)

    def test_approval_bypass_and_missing_approval_routes(self):
        def skip_review(base):
            def change(graph):
                for step in graph['steps']:
                    if step['id'] == 'design-review':
                        step['transitions'] = [{'toStepId': 'implement'}]
            edit_json(base / 'workflow.json', change)

        def unlabeled_accept(base):
            def change(graph):
                for step in graph['steps']:
                    if step['id'] == 'review':
                        step['transitions'] = [{'toStepId': 'accepted'}]
            edit_json(base / 'workflow.json', change)
        self.reject('flowrun', 'invalid routing at design-review', skip_review)
        self.reject('flowrun', 'invalid routing at review', unlabeled_accept)
        self.reject('cliargs', 'invalid approved review path|invalid routing', lambda b: edit_json(
            b / 'workflow.json', lambda g: [s.update(transitions=[{'toStepId': 'implement'}])
                                            for s in g['steps'] if s['id'] == 'design-review']))

    def test_generated_job_mutations(self):
        root = scratch(self)
        jobs = {'agentpolicy': checker.generated_jobs()[1]['agentpolicy']}
        original = durable.JOBS
        durable.JOBS = jobs
        try:
            durable.materialize('agentpolicy', root, 'evidence')
        finally:
            durable.JOBS = original
        base = root / 'noko-agentpolicy'
        checker.check_branching('agentpolicy', base)
        self.node(base, 'design-revision', lambda n: n.update(model='gpt-6.2-sol'))
        with self.assertRaisesRegex(SystemExit, 'design-revision must use'):
            checker.check_branching('agentpolicy', base)


GUARD = re.compile(r'[A-Za-z_]\w*')


def holds(label, flags):
    if label is None:
        return True
    text = label.replace('&&', ' and ').replace('||', ' or ').replace('!', ' not ')
    text = GUARD.sub(lambda m: m.group(0) if m.group(0) in ('and', 'or', 'not')
                     else repr(bool(flags.get(m.group(0), False))), text)
    return bool(eval(text, {'__builtins__': {}}, {}))


class Simulation:
    """Run a bundle with every node replaced by a deterministic local command."""

    def __init__(self, base):
        graph = json.loads((base / 'workflow.json').read_text())
        nodes = {n['id']: json.loads((base / n['nodeFile']).read_text()) for n in graph['nodes']}
        self.entry = graph['entryStepId']
        self.steps = {s['id']: s for s in graph['steps']}
        self.roles = {}
        for step_id, step in self.steps.items():
            node = nodes[step['nodeId']]
            if node.get('nodeType') != 'command':
                self.roles[step_id] = (node['executionBackend'], node['model'])
        self.nodes = {k: {'nodeType': 'command'} for k in nodes}

    def assert_offline(self):
        if any('executionBackend' in n or n.get('nodeType') != 'command' for n in self.nodes.values()):
            raise AssertionError('provider remained in simulation')

    def command(self, output, code):
        line = json.dumps(output, separators=(',', ':'))
        return ['/bin/sh', '-c', f"/bin/echo '{line}'; exit {code}"]

    def run(self, scenario, max_steps=60):
        self.assert_offline()
        seen = {}
        visited, current = [], self.entry
        status = 'open'
        while current:
            if len(visited) >= max_steps:
                return visited, 'open', False
            visited.append(current)
            index = seen.get(current, 0)
            seen[current] = index + 1
            outputs = scenario.get(current, [{}])
            output = dict(outputs[min(index, len(outputs) - 1)])
            code = output.pop('_exit', 0)
            result = subprocess.run(self.command(output, code), capture_output=True, text=True, check=False)
            if result.returncode != 0:
                return visited, 'failed', False
            flags = json.loads(result.stdout)
            edges = self.steps[current].get('transitions', [])
            nxt = next((e['toStepId'] for e in edges if holds(e.get('label'), flags)), None)
            if edges and nxt is None:
                return visited, 'stuck', False
            if not edges:
                status = 'terminal'
            current = nxt
        return visited, status, visited[-1] == 'accepted'


FULL = {
    'design-review': [{'approved': False}, {'approved': True}],
    'proof-gate': [{'passed': False}, {'passed': True}],
    'proof-recheck': [{'passed': True}],
    'verify': [{'packageFailed': True}, {'passed': True}],
    'review': [{'approved': False}, {'approved': True}],
}


class OfflineSimulation(unittest.TestCase):
    def bases(self):
        generated = scratch(self)
        jobs = {'agentpolicy': checker.generated_jobs()[1]['agentpolicy']}
        original = durable.JOBS
        durable.JOBS = jobs
        try:
            durable.materialize('agentpolicy', generated, 'evidence')
        finally:
            durable.JOBS = original
        return [WORKFLOWS / 'noko-flowrun', generated / 'noko-agentpolicy']

    def test_full_path_visits_only_assigned_roles_and_accepts_once(self):
        for base in self.bases():
            with self.subTest(base=base.name):
                sim = Simulation(base)
                visited, status, accepted = sim.run(FULL)
                self.assertTrue(accepted)
                self.assertEqual(visited[-1], 'accepted')
                self.assertEqual(visited.count('design'), 1)
                self.assertEqual(sim.roles['design'], ('codex-agent', 'gpt-6.3-astra'))
                for step in ('implement', 'test'):
                    self.assertEqual(sim.roles[step], ('codex-agent', 'gpt-6.2-sol'))
                for step in ('design-revision', 'design-review', 'review'):
                    self.assertEqual(sim.roles[step], ('antigravity-agent', 'gemini-4-neon'))
                # rejection, proof repair, package retry and final rejection all happened
                self.assertGreaterEqual(visited.count('design-revision'), 2)
                self.assertGreaterEqual(visited.count('implement'), 3)
                self.assertEqual(visited.count('review'), 2)
                self.assertLess(visited.index('design-review'), visited.index('implement'))
                # no revision edge ever returns to first design
                self.assertNotIn(('design-revision', 'design'),
                                 list(zip(visited, visited[1:])))

    def test_step_limit_and_missing_approval_leave_job_open(self):
        sim = Simulation(WORKFLOWS / 'noko-flowrun')
        never = dict(FULL, review=[{'approved': False}])
        for name, scenario in (('rejecting', never), ('absent', dict(FULL, review=[{}]))):
            with self.subTest(case=name):
                visited, status, accepted = sim.run(scenario, max_steps=40)
                self.assertFalse(accepted)
                self.assertEqual(status, 'open')
                self.assertNotIn('accepted', visited)
        # a budget reached right before the approval is also open
        visited, status, accepted = sim.run(FULL, max_steps=len(sim.run(FULL)[0]) - 1)
        self.assertEqual((status, accepted), ('open', False))

    def test_command_failure_despite_success_output_stops_the_job(self):
        sim = Simulation(WORKFLOWS / 'noko-flowrun')
        for gate in ('proof-gate', 'proof-recheck', 'verify'):
            with self.subTest(gate=gate):
                scenario = dict(FULL, **{gate: [{'passed': True, 'approved': True, '_exit': 3}]})
                visited, status, accepted = sim.run(scenario)
                self.assertEqual((status, accepted), ('failed', False))
                self.assertNotIn('review', visited[visited.index(gate):])

    def test_stale_evidence_and_invalid_handoff_never_accept(self):
        sim = Simulation(WORKFLOWS / 'noko-flowrun')
        stale = dict(FULL, **{'proof-gate': [{'passed': False, 'restartRevision': False}]})
        visited, status, accepted = sim.run(stale, max_steps=30)
        self.assertFalse(accepted)
        self.assertNotIn('implement', visited)
        self.assertIn('design-revision', visited)
        for scenario in (dict(FULL, **{'proof-gate': [{'restartRevision': True}]}),
                         dict(FULL, **{'verify': [{'proofFailed': True}]}),
                         dict(FULL, **{'proof-recheck': [{'passed': False}]})):
            visited, status, accepted = sim.run(scenario)
            self.assertEqual(visited[-1], 'proof-handoff')
            self.assertEqual((status, accepted), ('terminal', False))

    def test_simulation_refuses_a_remaining_provider(self):
        sim = Simulation(WORKFLOWS / 'noko-flowrun')
        sim.nodes['design'] = {'nodeType': 'agent', 'executionBackend': 'codex-agent'}
        with self.assertRaisesRegex(AssertionError, 'provider remained'):
            sim.run(FULL)


class QueueLaunch(unittest.TestCase):
    def launch(self, output, existing_design=True):
        base = scratch(self)
        cwd = Path.cwd()
        os.chdir(base)
        self.addCleanup(os.chdir, cwd)
        (base / '.raven').mkdir()
        (base / 'queue').mkdir()
        if existing_design:
            (base / 'odin/flowplan').mkdir(parents=True)
            (base / 'odin/flowplan/design.md').write_text('fixture')
        launched = []
        start = {'type': 'session_started', 'workflowId': 'noko-flowplan', 'sessionId': 'noko-flowplan-session-1'}
        result = {'type': 'run_result', 'result': {'workflowId': 'noko-flowplan', 'status': 'completed',
                                                   'exitCode': 0, 'rootOutput': output}}

        def run(args, **kwargs):
            if args[2] == 'validate':
                definitions = Path(args[args.index('--workflow-definition-dir') + 1])
                checker.check_branching('flowplan', definitions / 'noko-flowplan')
            else:
                launched.append(list(args))
                for event in (start, result):
                    kwargs['stdout'].write(json.dumps(event) + '\n')
                kwargs['stdout'].flush()
            return subprocess.CompletedProcess(args, 0)
        # Jobs of every lane are available whichever lane the environment selects.
        jobs = {'flowplan': checker.generated_jobs()[1]['flowplan']}
        with (base / 'queue/lock').open('w') as lock, \
                mock.patch.object(durable, 'JOBS', jobs), \
                mock.patch.object(durable.subprocess, 'run', side_effect=run), \
                mock.patch.object(durable.time, 'sleep'), \
                mock.patch.dict(os.environ, {'TMPDIR': str(base)}):
            try:
                durable.run_package(base / 'queue', lock, 'evidence', 'flowplan')
                return launched, True
            except SystemExit:
                return launched, False

    def test_retry_enters_revision_and_only_explicit_acceptance_passes(self):
        launched, passed = self.launch({'accepted': True})
        self.assertTrue(passed)
        self.assertEqual(len(launched), 1)
        args = launched[0]
        self.assertEqual(args[args.index('--entry-step') + 1], 'design-revision')
        for output in ({'accepted': False}, {}, {'accepted': 'true'}):
            with self.subTest(output=output):
                launched, passed = self.launch(output)
                self.assertFalse(passed)
                self.assertEqual(len(launched), 1)

    def test_launch_validates_current_profiles_before_running(self):
        launched, passed = self.launch({'accepted': True}, existing_design=False)
        self.assertTrue(passed)
        self.assertNotIn('--entry-step', launched[0])


if __name__ == '__main__':
    unittest.main()
