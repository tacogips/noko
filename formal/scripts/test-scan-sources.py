#!/usr/bin/env python3
"""Regression tests for forbidden Lean tactics in the source scanner."""
import pathlib
import subprocess
import tempfile
import unittest

SCANNER = pathlib.Path(__file__).with_name('scan-sources.py').resolve()


class ScannerTests(unittest.TestCase):
    def scan(self, source):
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            (root / 'NokoSpec').mkdir()
            (root / 'Oracle').mkdir()
            for name in ('NokoSpec.lean', 'Oracle.lean', 'Audit.lean'):
                (root / name).write_text('')
            (root / 'NokoSpec' / 'Fixture.lean').write_text(source)
            return subprocess.run(
                ['python3', str(SCANNER)], cwd=root, capture_output=True, text=True,
                check=False,
            )

    def test_tactic_alternative_and_trailing_comment_are_rejected(self):
        for tactic in ('first | admit | rfl', 'admit -- forbidden tactic', 'admit <|> rfl'):
            with self.subTest(tactic=tactic):
                result = self.scan(f'theorem example : True := by\n  {tactic}\n')
                self.assertEqual(result.returncode, 1, result.stderr)
                self.assertIn('forbidden admit', result.stderr)

    def test_model_identifiers_and_comments_are_allowed(self):
        result = self.scan('def admit (x : Nat) := x\n#check admit 1\n-- admit | ignored\n')
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_real_sorry_and_admit_are_rejected(self):
        for tactic in ('sorry', 'admit'):
            with self.subTest(tactic=tactic):
                result = self.scan(f'theorem example : True := by\n  {tactic}\n')
                self.assertEqual(result.returncode, 1, result.stderr)
                self.assertIn(f'forbidden {tactic}', result.stderr)

    def test_identifiers_comments_and_strings_are_allowed(self):
        result = self.scan('''-- sorry admit unsafe
/- nested /- sorry -/ admit -/
def admission := 1
def admitted := 2
def unsafe_name := 3
def sorry_name := 4
def «sorry» := 5
#check Namespace.sorry
#check Namespace.admit
def text := "sorry admit"
''')
        self.assertEqual(result.returncode, 0, result.stderr)


if __name__ == '__main__':
    unittest.main()
