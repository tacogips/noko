"""Regression cases for public and private Odin probe diagnostics."""
import sys
from unittest.mock import patch
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "odin/runhost"))
# Importing the diagnostic parser must work before Raven storage is initialized.
with patch.object(Path, "mkdir", side_effect=AssertionError("mkdir during import")), \
     patch("tempfile.mkdtemp", side_effect=AssertionError("mkdtemp during import")):
    from check import REMOVED_RELEASE_FIELDS, field_refusals, private_refusals


class Visibility(unittest.TestCase):
    names = ["advance", "deliver"]
    first = "main.odin(4:6) Error: 'advance' is not exported by 'runhost'\n"
    second = "main.odin(5:6) Error: 'deliver' is not exported by 'runhost'\n"

    def test_complete_rejection_in_either_order(self):
        self.assertTrue(private_refusals(1, self.second + self.first, self.names))

    def test_unrelated_or_partial_diagnostics(self):
        missing = "main.odin(2:1) Syntax Error: Path does not exist: noko:runhost\n"
        for log in (missing, self.first, self.first * 2, self.first + self.second + missing,
                    self.first + self.second.replace("deliver", "other")):
            with self.subTest(log=log):
                self.assertFalse(private_refusals(1, log, self.names))

    def test_compiler_must_exit_normally_with_failure(self):
        for code in (0, -9, 127):
            self.assertFalse(private_refusals(code, self.first + self.second, self.names))


class Fields(unittest.TestCase):
    lines = [f"main.odin({8 + i}:6) Error: '{name}' of type '{kind}' has no field '{field}' \n"
             for i, (name, kind, field) in enumerate(REMOVED_RELEASE_FIELDS * 2)]

    def test_every_field_refused_twice(self):
        self.assertEqual(len(self.lines), 10)
        self.assertTrue(field_refusals(1, "".join(reversed(self.lines))))

    def test_one_missing_extra_or_unrelated_diagnostic(self):
        other = "main.odin(2:1) Syntax Error: Path does not exist: noko:runstore\n"
        for log in (other, "".join(self.lines[1:]), "".join(self.lines) + other,
                    "".join(self.lines[:-1]) + other, "".join(self.lines[:1] * 10)):
            with self.subTest(log=log):
                self.assertFalse(field_refusals(1, log))

    def test_compiler_must_exit_normally_with_failure(self):
        for code in (0, -9, 127):
            self.assertFalse(field_refusals(code, "".join(self.lines)))


if __name__ == "__main__":
    unittest.main()
