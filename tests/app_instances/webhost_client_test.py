"""Controls of webhost_client.py with a recorded fake runner. Nothing is
compiled or started.

usage: webhost_client_test.py
"""
from contextlib import redirect_stdout
import io
from pathlib import Path
import re
import subprocess
import tempfile
import unittest

import webhost_client as client


class Runner:
    def __init__(self, summary="Finished 4 tests in 1ms. All tests were successful.\n", code=0, out=""):
        self.calls, self.summary, self.code, self.out = [], summary, code, out

    def __call__(self, command, **options):
        self.calls.append((command, options))
        return subprocess.CompletedProcess(command, self.code, self.out, self.summary)


def check(runner):
    with redirect_stdout(io.StringIO()):
        client.check(tempfile.mkdtemp(), "none", runner)


class Client(unittest.TestCase):
    def test_one_compile_and_a_runtime_selection(self):
        runner = Runner()
        check(runner)
        (build, _), (start, _) = runner.calls
        self.assertEqual(build[:2], ["odin", "build"])
        self.assertIn("-build-mode:test", build)
        self.assertIn("-o:none", build)
        self.assertFalse([word for word in build if "ODIN_TEST_NAMES" in word])
        self.assertEqual(start[1:], ["-tests:webhost.workers_client_requests,webhost.workers_client_bootstrap,"
                                     "webhost.workers_client_snapshot,webhost.workers_client_faults"])
        self.assertEqual(Path(build[-1].removeprefix("-out:")).name, Path(start[0]).name)

    def test_refusals(self):
        for what, summary, code in (
                ("a missing name", 'No test found for the name: "webhost.workers_client_faults"\n'
                                   "Finished 3 tests in 1ms. All tests were successful.\n", 0),
                ("nothing selected", "No tests to run.\n", 0),
                ("the whole suite", "Finished 90 tests in 1ms. All tests were successful.\n", 0),
                ("a nonzero exit", "Finished 4 tests in 1ms. All tests were successful.\n", 1),
                ("a failure", "Finished 4 tests in 1ms. 1 test failed.\n - webhost.workers_client_faults\tx\n", 1)):
            with self.subTest(what), self.assertRaises(AssertionError):
                check(Runner(summary, code))

    def test_a_report_on_stdout(self):
        check(Runner("[INFO ] --- note\n", out="Finished 4 tests in 1ms. All tests were successful.\n"))

    def test_a_failure_row_beside_success_is_refused(self):
        clean = "Finished 4 tests in 1ms. All tests were successful.\n"
        row = " - webhost.workers_client_faults\tx\n"
        for out, err in ((clean, row), (row, clean)):
            with self.subTest(first=out[:20]), self.assertRaises(AssertionError):
                check(Runner(err, 0, out))

    def test_a_failure_row_before_success_is_refused(self):
        clean = "Finished 4 tests in 1ms. All tests were successful.\n"
        row = " - webhost.workers_client_faults\tx\n"
        for out, err in ((row + clean, ""), ("", row + clean)):
            with self.subTest(first=out[:20]), self.assertRaises(AssertionError):
                check(Runner(err, 0, out))
        check(Runner("[INFO ] --- - webhost.note\tx\n" + clean))

    def test_records_split_between_the_streams_are_refused(self):
        clean = "Finished 4 tests in 1ms. All tests were successful.\n"
        for what, out, err, code in (
                ("a split summary", clean[:25], clean[25:], 0),
                ("a summary without its LF", "", clean[:-1], 0),
                ("a failure row on the other stream", "Finished 4 tests in 1ms. 1 test failed.\n",
                 " - webhost.workers_client_faults\tx\n", 1)):
            with self.subTest(what), self.assertRaises(AssertionError):
                check(Runner(err, code, out))

    def test_the_four_names_are_tests_of_the_package(self):
        source = (client.ROOT / "odin/webhost/workers_client_test.odin").read_text()
        for name in client.NAMES:
            self.assertRegex(source, rf"(?m)^@\(test\)\n{re.escape(name)} :: ")


if __name__ == "__main__":
    unittest.main()
