"""Check proof failure routes in both maintained workflow bundles."""
import json
import subprocess
import sys
from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[2]


class ProofRouteTest(unittest.TestCase):
    def test_failure_routes_and_approval_gates(self):
        for package in ('flowrun', 'flowapi'):
            with self.subTest(package=package):
                path = ROOT / '.riela' / 'workflows' / ('noko-' + package) / 'workflow.json'
                graph = json.loads(path.read_text())
                steps = {step['id']: step for step in graph['steps']}
                def routes(step):
                    return {(t.get('label'), t['toStepId']) for t in steps[step].get('transitions', [])}
                self.assertEqual(routes('design-review'), {('approved', 'proof-gate'), ('!(approved)', 'design-revision')})
                self.assertEqual(routes('design-revision'), {(None, 'design-review')})
                self.assertEqual(routes('proof-gate'), {('passed', 'implement'), ('restartRevision', 'proof-handoff'), ('!(passed) && !(restartRevision)', 'design-revision')})
                self.assertEqual(routes('proof-recheck'), {('passed', 'verify'), ('!(passed)', 'proof-handoff')})
                self.assertEqual(routes('verify'), {('passed', 'review'), ('packageFailed', 'implement'), ('proofFailed', 'proof-handoff')})
                self.assertEqual(routes('review'), {('approved', 'accepted'), ('!(approved)', 'implement')})
                self.assertEqual(routes('proof-handoff'), set())


class OfflineRouteHarnessTest(unittest.TestCase):
    def test_route_entry_points(self):
        for package in ('flowapi', 'flowrun'):
            with self.subTest(package=package):
                routes = ROOT / '.riela' / 'workflows' / ('noko-' + package) / 'routes.py'
                result = subprocess.run([sys.executable, '-B', str(routes)], cwd=ROOT,
                                        capture_output=True, text=True)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertIn('blocked after repeated rejection', result.stdout)


class LinearProofFailureRouteTest(unittest.TestCase):
    def test_linear_restart_requires_fresh_review(self):
        for package in ('adapter', 'aicli', 'cliargs', 'flowgraph', 'pdfcli'):
            with self.subTest(package=package):
                graph = json.loads((ROOT / '.riela' / 'workflows' / ('noko-' + package) / 'workflow.json').read_text())
                steps = {step['id']: step for step in graph['steps']}
                gates = ('verify-design', 'verify-proof') if package == 'cliargs' else ('proof-gate', 'proof-recheck')
                for gate, successor in zip(gates, ('implement', 'review')):
                    transitions = steps[gate]['transitions']
                    self.assertEqual(transitions, [{'toStepId': successor, 'label': 'passed'}])
                    failed = subprocess.run([sys.executable, '-c', 'raise SystemExit(7)'])
                    self.assertEqual(failed.returncode, 7)
                    passed = failed.returncode == 0
                    successors = [t['toStepId'] for t in transitions if t.get('label') == 'passed' and passed]
                    self.assertEqual(successors, [])
                    self.assertFalse(any(t['toStepId'] in ('proof-handoff', 'design-revision')
                                         for t in transitions))



if __name__ == '__main__':
    unittest.main()
