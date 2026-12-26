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
    def __init__(self, summary="Finished 5 tests in 1ms. All tests were successful.\n", code=0, out=""):
        self.calls, self.summary, self.code, self.out = [], summary, code, out

    def __call__(self, command, **options):
        self.calls.append((command, options))
        return subprocess.CompletedProcess(command, self.code, self.out.encode(), self.summary.encode())


DECLARED = re.compile(r"^@\(test\)\s+(?:@\([^)\n]*\)\s+)*(\w+)\s*::", re.MULTILINE)


def require_inventory(sources, names, selector):
    """The workers client's tests in `sources` (file name -> text) are exactly
    `names`, each once, and `selector` selects exactly those, qualified. They are
    every test of a workers_client file and every workers_client_ test."""
    declared = sorted(name for path, text in sources.items() for name in DECLARED.findall(text)
                      if path.startswith("workers_client") or name.startswith("workers_client_"))
    client.require(declared == sorted(names), f"declared {declared}, listed {sorted(names)}")
    client.require(len(set(names)) == len(names), f"a name twice: {names}")
    client.require(selector.startswith("-tests:"), f"no selector: {selector!r}")
    chosen = sorted(selector.removeprefix("-tests:").split(","))
    client.require(chosen == sorted(f"webhost.{name}" for name in names), f"selected {chosen}")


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
                                     "webhost.workers_client_snapshot,webhost.workers_client_faults,"
                                     "webhost.workers_client_bound_send"])
        self.assertEqual(Path(build[-1].removeprefix("-out:")).name, Path(start[0]).name)

    def test_refusals(self):
        for what, summary, code in (
                ("a missing name", 'No test found for the name: "webhost.workers_client_faults"\n'
                                   "Finished 4 tests in 1ms. All tests were successful.\n", 0),
                ("nothing selected", "No tests to run.\n", 0),
                ("the whole suite", "Finished 90 tests in 1ms. All tests were successful.\n", 0),
                ("a nonzero exit", "Finished 5 tests in 1ms. All tests were successful.\n", 1),
                ("a failure", "Finished 5 tests in 1ms. 1 test failed.\n - webhost.workers_client_faults\tx\n", 1)):
            with self.subTest(what), self.assertRaises(AssertionError):
                check(Runner(summary, code))

    def test_a_report_on_stdout(self):
        check(Runner("[INFO ] --- note\n", out="Finished 5 tests in 1ms. All tests were successful.\n"))

    def test_a_failure_row_beside_success_is_refused(self):
        clean = "Finished 5 tests in 1ms. All tests were successful.\n"
        row = " - webhost.workers_client_faults\tx\n"
        for out, err in ((clean, row), (row, clean)):
            with self.subTest(first=out[:20]), self.assertRaises(AssertionError):
                check(Runner(err, 0, out))

    def test_a_failure_row_before_success_is_refused(self):
        clean = "Finished 5 tests in 1ms. All tests were successful.\n"
        row = " - webhost.workers_client_faults\tx\n"
        for out, err in ((row + clean, ""), ("", row + clean)):
            with self.subTest(first=out[:20]), self.assertRaises(AssertionError):
                check(Runner(err, 0, out))
        check(Runner("[INFO ] --- - webhost.note\tx\n" + clean))

    def test_records_split_between_the_streams_are_refused(self):
        clean = "Finished 5 tests in 1ms. All tests were successful.\n"
        for what, out, err, code in (
                ("a split summary", clean[:25], clean[25:], 0),
                ("a summary without its LF", "", clean[:-1], 0),
                ("a failure row on the other stream", "Finished 5 tests in 1ms. 1 test failed.\n",
                 " - webhost.workers_client_faults\tx\n", 1)):
            with self.subTest(what), self.assertRaises(AssertionError):
                check(Runner(err, code, out))

    def test_the_report_is_captured_as_bytes(self):
        runner = Runner()
        check(runner)
        _, (_, options) = runner.calls
        self.assertIs(options["capture_output"], True)
        self.assertFalse({"text", "encoding", "errors", "universal_newlines"} & set(options))

    def test_a_carriage_return_ends_no_line(self):
        clean = "Finished 5 tests in 1ms. All tests were successful.\n"
        failed = "Finished 5 tests in 1ms. 1 test failed.\n"
        row = " - webhost.workers_client_faults\tx\n"
        for what, out, err, code in (
                ("a summary ended by CR", "", clean[:-1] + "\r", 0),
                ("a summary with CR LF", "", clean[:-1] + "\r\n", 0),
                ("a row behind CR after success", "", clean + "x\r" + row, 0),
                ("a row behind CR before success", "", "x\r" + row + clean, 0),
                ("a row ended by CR before success", "", row[:-1] + "\r" + clean, 0),
                ("a row behind CR beside success", "x\r" + row, clean, 0),
                ("an expected failure ended by CR", "", failed + row[:-1] + "\r", 1),
                ("an expected failure with CR LF", "", failed + row[:-1] + "\r\n", 1)):
            with self.subTest(what), self.assertRaises(AssertionError):
                check(Runner(err, code, out))

    def test_no_summary_hides_behind_a_carriage_return(self):
        clean = "Finished 5 tests in 1ms. All tests were successful.\n"
        failed = "Finished 5 tests in 1ms. 1 test failed.\n"
        row = " - webhost.workers_client_faults\tx\n"
        for what, out, err, code in (
                ("a failure on stdout", "note\r" + failed, clean, 0),
                ("a failure on stderr", clean, "note\r" + failed, 0),
                ("a failure before on the same stream", "", "note\r" + failed + clean, 0),
                ("a failure after on the same stream", "", clean + "note\r" + failed, 0),
                ("behind a colour code", "note\r\x1b[31m" + failed, clean, 0),
                ("a success beside a failure", "note\r" + clean, failed + row, 1)):
            with self.subTest(what), self.assertRaisesRegex(AssertionError, "behind a carriage return"):
                check(Runner(err, code, out))
        check(Runner(clean, 0, "step 1\rstep 2\n"))

    def test_the_selection_is_the_whole_inventory(self):
        runner = Runner()
        check(runner)
        _, (start, _) = runner.calls
        sources = {path.name: path.read_text() for path in (client.ROOT / "odin/webhost").glob("*_test.odin")}
        require_inventory(sources, client.NAMES, start[1])

    def test_inventory_controls(self):
        four = ("workers_client_a", "workers_client_b", "workers_client_c", "workers_client_d")
        five = (*four, "workers_client_e")

        def declare(names):
            return "package webhost\n\n" + "".join(f"@(test)\n{name} :: proc(t: ^testing.T) {{}}\n\n" for name in names)

        def selector(names):
            return "-tests:" + ",".join(f"webhost.{name}" for name in names)

        other = {"serve_test.odin": declare(["serve_answers"])}
        for names in (four, five):
            require_inventory({"workers_client_test.odin": declare(names), **other}, names, selector(names))
        # A test of the client counts wherever it is declared, and so does any
        # test of a client file.
        require_inventory({"workers_client_test.odin": declare(four), "more_test.odin": declare(five[4:])},
                          five, selector(five))
        substituted = (*four[:3], "workers_client_other")
        refused = (
            ("an omitted declaration", {"workers_client_test.odin": declare(five)}, four, selector(four)),
            ("one declared elsewhere", {"workers_client_test.odin": declare(four), "x_test.odin": declare(five[4:])},
             four, selector(four)),
            ("another name in a client file", {"workers_client_test.odin": declare([*four, "serve_answers"])},
             four, selector(four)),
            ("a repeated name", {"workers_client_test.odin": declare(four)}, (*four, four[0]), selector((*four, four[0]))),
            ("a repeated selection", {"workers_client_test.odin": declare(four)}, four, selector((*four, four[0]))),
            ("an equal-count substitution", {"workers_client_test.odin": declare(four)}, substituted, selector(substituted)),
            ("a different selector", {"workers_client_test.odin": declare(four)}, four, selector(substituted)),
            ("a shorter selector", {"workers_client_test.odin": declare(four)}, four, selector(four[:3])),
            ("an unqualified selector", {"workers_client_test.odin": declare(four)}, four, "-tests:" + ",".join(four)),
        )
        for what, sources, names, chosen in refused:
            with self.subTest(what), self.assertRaises(AssertionError):
                require_inventory(sources, names, chosen)


if __name__ == "__main__":
    unittest.main()
