import importlib.util
from pathlib import Path
import unittest

spec = importlib.util.spec_from_file_location('agentusage_check', Path(__file__).parents[1] / 'check.py')
check = importlib.util.module_from_spec(spec)
spec.loader.exec_module(check)


class VectorControlTest(unittest.TestCase):
    def test_comparator_rejects_missing_reordered_and_changed_records(self):
        expected = [
            ['case', '1', 'status', 'Applied'],
            ['case', '1', 'slot.1.input.current', '5'],
        ]
        self.assertIsNone(check.compare_vectors(expected, [row[:] for row in expected]))
        self.assertEqual(check.compare_vectors(expected, expected[:1]),
                         'record count: expected 2, actual 1')
        self.assertTrue(check.compare_vectors(expected, expected[::-1]).startswith('record identity:'))
        changed = [expected[0][:], ['case', '1', 'slot.1.input.current', 'absent']]
        self.assertEqual(check.compare_vectors(expected, changed),
                         'case step 1 slot.1.input.current: expected 5, actual absent')

    def test_control_requires_shared_comparator_rejection(self):
        expected = [['mixed_routes', '8', 'summary.claude.sealed', '0']]
        mutant = [['mixed_routes', '8', 'summary.claude.sealed', '1']]
        self.assertTrue(check.wrong_result_control(True, True, expected, mutant, expected))
        self.assertFalse(check.wrong_result_control(
            True, True, expected, mutant, expected, comparator=lambda *_: None))
        self.assertFalse(check.wrong_result_control(True, False, expected, mutant, expected))
        self.assertFalse(check.wrong_result_control(False, True, expected, mutant, expected))
        self.assertFalse(check.wrong_result_control(True, True, expected, None, expected))
        self.assertFalse(check.wrong_result_control(True, True, expected, mutant, mutant))
        wrong_field = [['mixed_routes', '8', 'summary.claude.pending', '1']]
        self.assertFalse(check.wrong_result_control(True, True, expected, wrong_field, expected))


if __name__ == '__main__':
    unittest.main()
