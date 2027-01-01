"""Regression checks for independent proof authorship in tracked workflows."""
import json
from pathlib import Path
import unittest
from unittest import mock
import importlib.util

ROOT = Path(__file__).resolve().parents[2]
WORKFLOWS = ROOT / '.riela/workflows'
MIGRATION_BUNDLES = tuple(WORKFLOWS / f'noko-{pkg}' for pkg in (
    'adapter', 'aicli', 'cliargs', 'flowapi', 'flowgraph', 'flowrun', 'pdfcli',
))


class ProofRolesTest(unittest.TestCase):
    def test_role_checker_rejects_missing_review_obligation(self):
        spec = importlib.util.spec_from_file_location('workflow_roles', ROOT / 'scripts/check-workflow-roles.py')
        checker = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(checker)
        original = Path.read_text
        target = WORKFLOWS / 'noko-adapter/prompts/design-review.md'

        def read_text(path, *args, **kwargs):
            value = original(path, *args, **kwargs)
            return value.replace('close failure', 'close error') if path == target else value

        with mock.patch.object(Path, 'read_text', read_text):
            with self.assertRaisesRegex(SystemExit, 'missing proof obligation: close failure'):
                checker.check('adapter', WORKFLOWS)

    def test_package_specific_proof_requirements_in_each_design_role(self):
        requirements = {
            'flowgraph': ('must not use native_decide',),
            'aicli': ('at most one dispatch', 'no output on noncompletion', 'preservation of cancellation'),
            'pdfcli': ('no file effects on help or denied requests',
                       'cleanup authorization', 'at most one publication'),
            'cliargs': ('mise exec -- sh scripts/verify-design.sh cliargs',
                        'BLOCKED on its first line', 'selection and terminator behavior', 'including invalid input'),
        }
        for package, markers in requirements.items():
            for role in ('design', 'design-revision', 'design-review'):
                with self.subTest(package=package, role=role):
                    prompt = (WORKFLOWS / ('noko-' + package) / 'prompts' / (role + '.md')).read_text()
                    for marker in markers:
                        self.assertIn(marker, prompt)

    def test_reviewed_package_proof_obligations_and_rejection_heading(self):
        requirements = {
            'adapter': ('terminal evidence', 'cancellation', 'close failure', 'overflow-safe'),
            'aicli': ('unauthorized', 'help', 'invalid input'),
            'pdfcli': ('successful complete read', 'range', 'overflow'),
        }
        for package, markers in requirements.items():
            for role in ('design', 'design-revision', 'design-review'):
                with self.subTest(package=package, role=role):
                    prompt = (WORKFLOWS / f'noko-{package}/prompts/{role}.md').read_text().lower()
                    for marker in markers:
                        self.assertIn(marker, prompt)
            with self.subTest(package=package, role='rejection heading'):
                review = (WORKFLOWS / f'noko-{package}/prompts/design-review.md').read_text()
                self.assertIn('write REQUEST CHANGES alone on the first line', review)

    def test_adapter_rejection_report_heading(self):
        prompt = (WORKFLOWS / 'noko-adapter/prompts/design-review.md').read_text()
        self.assertIn('write REQUEST CHANGES alone on the first line', prompt)

    def test_each_tracked_workflow_has_revision_entry(self):
        for base in MIGRATION_BUNDLES:
            with self.subTest(workflow=base.name):
                definition = json.loads((base / 'workflow.json').read_text())
                steps = {step['id']: step for step in definition['steps']}
                self.assertTrue('design-revision' in steps, 'missing design-revision step')
                self.assertEqual([t['toStepId'] for t in steps['design-revision']['transitions']], ['design-review'])

    def test_review_does_not_claim_proof_authorship(self):
        for base in MIGRATION_BUNDLES:
            path = base / 'prompts/design-review.md'
            with self.subTest(workflow=path.parent.parent.name):
                text = path.read_text().lower()
                for conflict in ('only design review edits lean', 'no lean, implementation or tests',
                                 'write nontrivial lean theorems', 'design review + lean authoring',
                                 'proof authorship belongs only to sol'):
                    self.assertFalse(conflict in text, f'conflicting instruction: {conflict}')

    def test_shared_tasks_do_not_assign_proof_to_reviewer(self):
        # Shared task text is embedded in multiple role prompts, so it must not
        # override the role-specific instructions in any of those prompts.
        prompts = sorted(path for base in MIGRATION_BUNDLES for path in base.glob('prompts/*.md'))
        self.assertTrue(prompts)
        for path in prompts:
            with self.subTest(prompt=str(path.relative_to(ROOT))):
                text = path.read_text().lower()
                self.assertNotIn('design reviewer alone owns proofs/', text)
                self.assertNotIn('design-revision alone owns proofs/', text)
        for base in MIGRATION_BUNDLES:
            path = base / 'prompts/design.md'
            with self.subTest(prompt=str(path.relative_to(ROOT))):
                self.assertNotIn('no proof or implementation yet', path.read_text().lower())


class ResolvedPolicyTest(unittest.TestCase):
    def check_bundle(self, base, pkg):
        graph = json.loads((base / 'workflow.json').read_text())
        nodes = {n['id']: json.loads((base / n['nodeFile']).read_text()) for n in graph['nodes']}
        steps = {s['id']: s for s in graph['steps']}
        self.assertEqual(nodes['design-review']['output']['jsonSchema']['type'], 'object')
        self.assertEqual(steps['design-revision']['transitions'], [{'toStepId': 'design-review'}])
        for role, (backend, model, arg_key) in [
                ('design', ('codex-agent', 'gpt-6.3-astra', 'codexAdditionalArgs')),
                ('design-revision', ('claude-code-agent', 'claude-opus-5-6', 'claudeAdditionalArgs')),
                ('design-review', ('claude-code-agent', 'claude-opus-5-6', 'claudeAdditionalArgs')),
                ('implement', ('claude-code-agent', 'claude-sonnet-5-6', 'claudeAdditionalArgs')),
                ('test', ('claude-code-agent', 'claude-sonnet-5-6', 'claudeAdditionalArgs')),
                ('review', ('claude-code-agent', 'claude-opus-5-6', 'claudeAdditionalArgs'))]:
            node = nodes[role]
            self.assertEqual((node['executionBackend'], node['model'], node['effort']), (backend, model, 'medium'))
            self.assertEqual(node[arg_key], [])
            prompt = (base / node['promptTemplateFile']).read_text()
            for conflict in ('design reviewer alone owns proofs/', 'no proof or implementation yet',
                             'only design review edits lean', 'proof authorship belongs only to sol'):
                self.assertNotIn(conflict, prompt.lower())
            if role in ('design', 'design-revision', 'design-review', 'review'):
                self.assertNotIn('still write the implementation and verification scripts', prompt.lower())
            if role == 'design-review':
                for marker in ('executor', 'SHA-256', 'command', 'exit zero', 'positive theorem count', 'clean axiom audit', 'BLOCKED', f'.raven/noko-{pkg}/co-proof.log'):
                    self.assertIn(marker, prompt)
                self.assertIn('Review only.', prompt)
                if pkg == 'cliargs':
                    self.assertIn('mise exec -- .raven/raven lean prove odin/cliargs/proofs/Cliargs.lean', prompt)
            if role in ('design-review', 'review'):
                import durable
                self.assertEqual(prompt.partition('\n\n')[0], durable.REVIEW_POLICY)
        for role, mode in [('proof-gate', 'record'), ('proof-recheck', 'recheck')]:
            node_id = {'proof-gate': 'verify-design', 'proof-recheck': 'verify-proof'}.get(role, role) if pkg == 'cliargs' else role
            cmd = nodes[node_id]['command']
            self.assertEqual(cmd['executable'], '/bin/sh')
            self.assertEqual(cmd['arguments'], ['-ec', f'exec python3 -B scripts/migration/proof_gate.py {pkg} {mode} "$1"',
                             'noko-proof-gate', f'mise exec -- sh scripts/verify-design.sh {pkg} {mode} >&2'])
        review = steps['design-review']['transitions']
        self.assertEqual(review[0]['toStepId'], 'verify-design' if pkg == 'cliargs' else 'proof-gate')
        self.assertEqual(review[0]['label'], 'approved')

    def test_tracked_and_generated_definitions(self):
        import durable
        import tempfile
        for base in MIGRATION_BUNDLES:
            with self.subTest(bundle=base.name):
                self.check_bundle(base, base.name.removeprefix('noko-'))
        temp = tempfile.TemporaryDirectory(prefix='proof-policy-', dir=ROOT / '.raven')
        self.addCleanup(temp.cleanup)
        root = Path(temp.name)
        original = durable.JOBS
        try:
            for jobs in durable.LANES.values():
                durable.JOBS = jobs
                for pkg in jobs:
                    with self.subTest(package=pkg):
                        durable.materialize(pkg, root, '.raven/example')
                        self.check_bundle(root / ('noko-' + pkg), pkg)
        finally:
            durable.JOBS = original

if __name__ == '__main__':
    unittest.main()
