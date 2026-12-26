"""Transcript controls of scripts/test_completion.py, through its command line.

usage: python -B tests/test_completion/check.py
"""
from pathlib import Path
import subprocess
import sys
import unittest

READER = Path(__file__).resolve().parents[2] / "scripts" / "test_completion.py"
# Written as core:testing prints them, plain and with its default colors.
CLEAN = "[INFO ] --- Starting test runner\n\nFinished 30 tests in 12.5ms. All tests were successful.\n"
COLOR = "warning: unused\n\nFinished 30 tests in 1.2s. All tests were \x1b[32msuccessful.\x1b[0m\ntrailing note\n"
ONE = "Finished 1 test in 650µs. The test was successful.\n"
REFUSED = {
    "empty": "",
    "quoted": 'note: "Finished 30 tests in 1ms. All tests were successful."\n',
    "indented quote": "  Finished 30 tests in 1ms. All tests were successful.\n",
    "cut before the verdict": "Finished 30 tests in 12.5ms.\n",
    "cut in the verdict": "Finished 30 tests in 12.5ms. All tests were\n",
    "fragment": "Finished 30 tests\n",
    "twice": CLEAN + CLEAN,
    "a second count": CLEAN + "Finished 29 tests in 1ms. All tests were successful.\n",
    "failed": "Finished 30 tests in 1ms. 1 test failed.\n",
    "all failed": "Finished 30 tests in 1ms. All tests failed.\n",
    "contradicted": CLEAN + " 2 tests failed.\n",
    "skipped": "Finished 30 tests in 1ms. 2 tests were left undone. All tests were successful.\n",
    "too few": CLEAN.replace("30 tests", "29 tests"),
    "too many": CLEAN.replace("30 tests", "31 tests"),
    "a longer count": CLEAN.replace("30 tests", "130 tests"),
}


def run(text, expected, status):
    return subprocess.run([sys.executable, "-IB", str(READER), str(expected), str(status)],
                          input=text.encode(), capture_output=True).returncode


class Transcripts(unittest.TestCase):
    def test_accepted(self):
        for text, expected in ((CLEAN, 30), (COLOR, 30), (ONE, 1)):
            self.assertEqual(run(text, expected, 0), 0, text)

    def test_refused(self):
        for name, text in REFUSED.items():
            self.assertEqual(run(text, 30, 0), 1, name)

    def test_exit_status_is_independent(self):
        for status in (1, 2, 134):
            self.assertEqual(run(CLEAN, 30, status), 1, status)


if __name__ == "__main__":
    unittest.main()
