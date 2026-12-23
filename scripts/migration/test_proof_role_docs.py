"""Operator guidance must name exactly the roles the checker enforces."""
import importlib.util
from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[2]
_spec = importlib.util.spec_from_file_location('workflow_roles', ROOT / 'scripts/check-workflow-roles.py')
checker = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(checker)

ROWS = {
    'First design only': checker.PROFILES['design'],
    'design-review and independent final review (P0/P1 only)': checker.PROFILES['review'],
    'design-revision and its design proof repairs (editor, never approver)': checker.PROFILES['design-revision'],
    'implement, test and any other edit': checker.PROFILES['implement'],
}


class AgentsGuidance(unittest.TestCase):
    def test_role_table_matches_checker_profiles(self):
        text = (ROOT / 'AGENTS.md').read_text()
        rows = {}
        for line in text.splitlines():
            cells = [c.strip() for c in line.strip().strip('|').split('|')]
            if len(cells) == 3 and cells[0] in ROWS:
                rows[cells[0]] = (cells[1], cells[2])
        self.assertEqual(set(rows), set(ROWS))
        for role, (backend, model) in rows.items():
            self.assertEqual((backend, model), ROWS[role][:2], role)

    def test_reviewers_share_one_profile_and_repairs_share_another(self):
        p = checker.PROFILES
        self.assertEqual(p['design-review'], p['review'])
        self.assertEqual(p['design-revision'], checker.NEON)
        for role in ('implement', 'test'):
            self.assertEqual(p[role], checker.SONNET)
        self.assertEqual(len({v[2] for v in p.values()}), 3)


if __name__ == '__main__':
    unittest.main()
