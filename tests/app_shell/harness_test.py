"""Controls of harness.py and of how the five app suites use it. The catalog
fixture controls also use real directories and an offline Python child.

usage: harness_test.py
"""
from concurrent.futures import ThreadPoolExecutor
from contextlib import redirect_stderr, redirect_stdout
from hashlib import sha256
import importlib.util
import io
import os
from pathlib import Path
import re
import stat
import subprocess
import sys
import tempfile
import threading
import tomllib
import unittest
from unittest import mock

sys.path.append(str(Path(__file__).resolve().parent))
import harness  # noqa: E402
from harness import COUNTS, ROOT  # noqa: E402
import check_modes  # noqa: E402

SUITES = ("app_shell", "app_instances", "app_runs", "app_topics", "app_workflows")
# How long a pool gets to start a job beyond its width. One that is too wide
# starts it at once.
NOT_STARTED = 0.5


def load(suite):
    spec = importlib.util.spec_from_file_location(f"{suite}_mutants", ROOT / "tests" / suite / "mutants.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def output(total, failed=(), tail=None, name="appshell"):
    """What the runner prints at the end of a run, written from core/testing."""
    if tail is None:
        if not failed:
            tail = "The test was successful." if total == 1 else "All tests were successful."
        elif len(failed) == total:
            tail = "The test failed." if total == 1 else "All tests failed."
        else:
            tail = f"{len(failed)} test{'' if len(failed) == 1 else 's'} failed."
    noun = "test" if total == 1 else "tests"
    lines = ["[ERROR] --- - a log line", f"Finished {total} {noun} in 12.5ms. \x1b[32m{tail}\x1b[0m"]
    lines += [f" - {name}.{test}    \texpected 1" for test in failed]
    if failed and len(failed) != total:
        lines += ["", "To run only the failed tests, use:", f"\t-define:ODIN_TEST_NAMES={name}.{failed[0]},"]
    return "\n".join(lines) + "\n"


def second_counts():
    """(what, a count record that contradicts output(18))."""
    return (("cut before the timing", "Finished 17 tests in "),
            ("cut at the noun", "Finished 17 tests"),
            ("cut in the noun", "Finished 17 te"),
            ("cut after the count", "Finished 17"),
            ("a whole conflict", "Finished 17 tests in 1ms. All tests were successful.\n"),
            ("a duplicate", "Finished 18 tests in 1ms. All tests were successful.\n"))


def read(text, code, out=""):
    return harness.read_summary(out, text, code, "appshell", 3, "control")


class Reader(unittest.TestCase):
    def test_complete_runs(self):
        self.assertEqual(read(output(3), 0), [])
        self.assertEqual(read(output(3, ["b", "a"]), 1), ["a", "b"])
        self.assertEqual(read(output(3, ["a", "b", "c"]), 1), ["a", "b", "c"])
        # The same reports on stdout, with other diagnostics on stderr.
        self.assertEqual(read("[INFO ] --- note\n", 0, out=output(3)), [])
        self.assertEqual(read("", 1, out=output(3, ["b"])), ["b"])

    def test_records_split_between_the_streams_are_refused(self):
        head = "Finished 3 tests in 1ms. 1 test failed.\n"
        row = " - appshell.a  \texpected 1\n"
        clean = "Finished 3 tests in 1ms. All tests were successful.\n"
        for what, out, err, code in (
                ("a split summary", clean[:12], clean[12:], 0),
                ("a summary split before its status", clean[:25], clean[25:], 0),
                ("a summary without its LF", clean[:-1], "", 0),
                ("the LF on the other stream", clean[:-1], "\n", 0),
                ("a split failure row", head + row[:18], row[18:], 1),
                ("a failure row on the other stream", head, row, 1)):
            for first, second in ((out, err), (err, out)):
                with self.subTest(what, first=first[:20]), self.assertRaises(AssertionError):
                    read(second, code, out=first)

    def test_a_failure_row_beside_a_complete_report_is_refused(self):
        for what, report, row, code in (
                ("beside success", output(3), " - appshell.a\tx\n", 0),
                ("beside another failure", output(3, ["a"]), " - appshell.b\tx\n", 1),
                ("cut, beside success", output(3), " - appshell.a", 0)):
            for out, err in ((report, row), (row, report)):
                with self.subTest(what, first=out[:20]), self.assertRaises(AssertionError):
                    read(err, code, out=out)
        # Other diagnostics beside a report stay legal.
        self.assertEqual(read(output(3, ["b"]), 1, out="[INFO ] --- - note\n"), ["b"])

    def test_a_failure_row_before_the_summary_is_refused(self):
        row = " - appshell.b\tx\n"
        for what, report, code in (("before success", output(3), 0),
                                   ("before a report of another failure", output(3, ["a"]), 1)):
            for out, err in (("", row + report), (row + report, "")):
                with self.subTest(what, first=out[:20]), self.assertRaises(AssertionError) as caught:
                    read(err, code, out=out)
                self.assertIn("before the summary", str(caught.exception))
        # A diagnostic with a prefix of its own is no record.
        self.assertEqual(read("[INFO ] --- - appshell.b\tx\n" + output(3), 0), [])
        self.assertEqual(read("note: - appshell.b\tx\n" + output(3, ["a"]), 1), ["a"])

    def test_a_cut_failure_row_before_the_summary_is_refused(self):
        for row in (" - appshell.b\n", " - appshell.b\t\n", "note\r - appshell.b\n",
                    "\x1b[31m - appshell.b\x1b[0m\n"):
            for report, code in ((output(3), 0), (output(3, ["a"]), 1)):
                for out, err in (("", row + report), (row, report), (report, row)):
                    with self.subTest(row=row, code=code, first=out[:20]), self.assertRaises(AssertionError):
                        read(err, code, out=out)
        # A diagnostic with a prefix of its own is no record.
        self.assertEqual(read("note: - appshell.b\n" + output(3), 0), [])
        self.assertEqual(read("[INFO ] --- - appshell.b\t\n" + output(3, ["a"]), 1), ["a"])

    def test_the_noun_and_the_verdict_match_the_count(self):
        def summed(total, line, rows=()):
            text = f"Finished {line}\n" + "".join(f" - appshell.{row}\tx\n" for row in rows)
            return harness.read_summary("", text, 1 if rows else 0, "appshell", total, "control")

        for total, line, rows in (
                (1, "1 test in 1ms. The test was successful.", ()),
                (1, "1 test in 1ms. The test failed.", ("a",)),
                (3, "3 tests in 1ms. All tests were successful.", ()),
                (3, "3 tests in 1ms. 1 test failed.", ("a",)),
                (3, "3 tests in 1ms. 2 tests failed.", ("a", "b")),
                (3, "3 tests in 1ms. All tests failed.", ("a", "b", "c"))):
            with self.subTest(line=line):
                self.assertEqual(summed(total, line, rows), list(rows))
        for total, line, rows in (
                (1, "1 tests in 1ms. The test was successful.", ()),
                (1, "1 test in 1ms. All tests were successful.", ()),
                (1, "1 test in 1ms. All tests failed.", ("a",)),
                (3, "3 test in 1ms. All tests were successful.", ()),
                (3, "3 tests in 1ms. The test was successful.", ()),
                (3, "3 tests in 1ms. The test failed.", ("a", "b", "c")),
                (3, "3 tests in 1ms. 1 tests failed.", ("a",)),
                (3, "3 tests in 1ms. 2 test failed.", ("a", "b"))):
            with self.subTest(line=line), self.assertRaises(AssertionError):
                summed(total, line, rows)

    def test_a_cut_failure_row_is_refused(self):
        # One failure, so the count and the exit stay right however it is cut.
        head = "Finished 3 tests in 1ms. 1 test failed.\n"
        self.assertEqual(read(head + " - appshell.a  \texpected 1\n", 1), ["a"])
        for what, row in (("cut after the name", " - appshell.a"),
                          ("cut in the padding", " - appshell.a  "),
                          ("cut after the tab", " - appshell.a  \t"),
                          ("cut in the reason", " - appshell.a  \texpec"),
                          ("a bare name", " - appshell.a\n"),
                          ("an empty reason", " - appshell.a\t\n"),
                          ("a reason without its LF", " - appshell.a\texpected 1")):
            with self.subTest(what), self.assertRaises(AssertionError):
                read(head + row, 1)
        # A bad row is refused although the good ones already make the count.
        with self.assertRaises(AssertionError):
            read(head + " - appshell.a\texpected 1\n - appshell.b", 1)

    def test_every_other_end_is_refused(self):
        seeded = output(3, ["a"])
        for what, text, code in (
                ("a shortened count", output(2, ["a"]), 1),
                ("a wrong package", output(3, ["a"], name="appmodel"), 1),
                ("a duplicate", output(3, ["a", "a"]), 1),
                ("cut output", output(3, ["a", "b"]).split(" - appshell.b")[0], 1),
                ("cut before the status", "Finished 3 tests in 1ms.", 0),
                ("no summary", "nothing", 0),
                ("two summaries", output(3) + output(3), 0),
                ("tests left undone", output(3, tail="1 test was left undone. 1 test failed."), 1),
                ("a signal", seeded, -11),
                ("an abnormal exit", seeded, 2),
                ("a failure that exits 0", seeded, 0),
                ("success that exits 1", output(3), 1)):
            with self.subTest(what), self.assertRaises(AssertionError) as caught:
                read(text, code)
            self.assertIn(text[-200:], str(caught.exception), "the diagnostics are kept")
        with self.assertRaises(AssertionError) as caught:
            read("said on stderr\n", 0, out="said on stdout\n")
        for part in ("said on stderr", "said on stdout"):
            self.assertIn(part, str(caught.exception))


    def test_a_second_count_is_refused(self):
        clean = output(18, name="appservice")
        for what, record in second_counts():
            # A fragment before the report on its own stream ends its line there.
            ended = record.rstrip("\n") + "\n"
            for out, err in (("", clean + record), ("", ended + clean), (record, clean), (clean, record),
                             ("", "note\r" + ended + clean), ("", clean + "\x1b[31m" + record + "\x1b[0m")):
                with self.subTest(what, out=out[:20], err=err[:20]), self.assertRaises(AssertionError):
                    harness.read_summary(out, err, 0, "appservice", 18, "control")
        # The same words behind a prefix are a diagnostic, not a record, and so
        # is another sentence that starts alike.
        for note in ("note: Finished 17 tests in ", "[INFO ] --- Finished 17 tests in 1ms.\n",
                     "Finished 17 jobs\n", "Finished\n"):
            with self.subTest(note=note):
                self.assertEqual(harness.read_summary(note, clean, 0, "appservice", 18, "control"), [])


class Jobs(unittest.TestCase):
    def peak(self, allowance, want):
        lock, full, over, release = threading.Lock(), threading.Event(), threading.Event(), threading.Event()
        entered, active, most, raised = [], [0], [0], []

        def job(number):
            with lock:
                entered.append(number)
                active[0] += 1
                most[0] = max(most[0], active[0])
                if active[0] >= want:
                    full.set()
                if active[0] > want:
                    over.set()
            release.wait(60)
            with lock:
                active[0] -= 1
            if number == 1:
                raise KeyError("seeded")

        def run():
            try:
                harness.each(job, range(5))
            except KeyError as error:
                # Every job has ended and been joined by now.
                raised.append((error.args[0], active[0], len(entered)))

        environment = {} if allowance is None else {"MISE_JOBS": allowance}
        with mock.patch.dict(os.environ, environment):
            if allowance is None:
                os.environ.pop("MISE_JOBS", None)
            caller = threading.Thread(target=run)
            caller.start()
            try:
                self.assertTrue(full.wait(60), "the allowed jobs never ran together")
                self.assertFalse(over.wait(NOT_STARTED), "more jobs than allowed")
            finally:
                release.set()
                caller.join(60)
        self.assertFalse(caller.is_alive())
        self.assertEqual(most[0], want)
        self.assertEqual(sorted(entered), list(range(5)))
        self.assertEqual(raised, [("seeded", 0, 5)])

    def test_budget_one(self):
        self.peak("1", 1)

    def test_budget_two(self):
        self.peak("2", 2)

    def test_a_larger_allowance_stays_at_two(self):
        self.peak("8", 2)

    def test_no_allowance_given(self):
        self.peak(None, 2)

    def test_bad_allowance(self):
        for text in ("0", "-1", "two"):
            with mock.patch.dict(os.environ, {"MISE_JOBS": text}), self.assertRaises(AssertionError):
                harness.slots()

    def test_parts(self):
        ran = []

        def bad():
            raise ValueError("seeded")

        with redirect_stdout(io.StringIO()) as said, self.assertRaisesRegex(AssertionError, r"\['bad'\]"):
            harness.run_parts("control", {"bad": bad, "a": lambda: ran.append("a"), "b": lambda: ran.append("b")})
        self.assertEqual(sorted(ran), ["a", "b"])
        self.assertIn("--- bad: ValueError: seeded", said.getvalue())


class Snapshots(unittest.TestCase):
    def setUp(self):
        self.base = Path(tempfile.mkdtemp())
        self.root = self.base / "root"
        (self.root / "nested").mkdir(parents=True)
        (self.root / "sibling").write_bytes(b"one")
        (self.root / "nested" / "file").write_bytes(b"two")
        (self.root / "link").symlink_to("sibling")
        (self.root / "owner.lock").write_bytes(b"")

    def view(self):
        return harness.content(self.root, skip=("owner.lock",))

    def test_unchanged_and_changed(self):
        before = self.view()
        self.assertEqual(sorted(before), ["link", "nested", "nested/file", "sibling"])
        self.assertEqual(self.view(), before)
        (self.root / "nested" / "file").write_bytes(b"twx")
        self.assertNotEqual(self.view(), before)

    def test_only_the_named_lock_is_left_out(self):
        namesake = self.root / "nested" / "owner.lock"
        namesake.write_bytes(b"")
        whole, without = harness.content(self.root), self.view()
        self.assertEqual((harness.content(self.root), self.view()), (whole, without))
        self.assertEqual(sorted(set(whole) - set(without)), ["owner.lock"])
        # The lock at the root: every file of a run is seen, the shell's one is not.
        (self.root / "owner.lock").write_bytes(b"held")
        self.assertNotEqual(harness.content(self.root), whole)
        self.assertEqual(self.view(), without)
        # A file of that name deeper in the tree counts for both.
        (self.root / "owner.lock").write_bytes(b"")
        namesake.write_bytes(b"held")
        self.assertNotEqual(harness.content(self.root), whole)
        self.assertNotEqual(self.view(), without)

    def test_link_targets_differ(self):
        before = self.view()
        self.assertEqual(before["link"][1], "sibling")
        (self.root / "link").unlink()
        (self.root / "link").symlink_to("nested/file")
        self.assertNotEqual(self.view(), before)

    def test_missing_or_linked_root(self):
        with self.assertRaises(FileNotFoundError):
            harness.snapshot(self.base / "none")
        (self.base / "alias").symlink_to(self.root)
        with self.assertRaises(AssertionError):
            harness.snapshot(self.base / "alias")

    def test_a_failed_listing_is_never_equality(self):
        real = os.scandir
        for failing in ((1,), (2,), (1, 2)):
            listed = []

            def scandir(folder):
                if Path(folder).name == "nested":
                    listed.append(folder)
                    if len(listed) in failing:
                        raise PermissionError("seeded")
                return real(folder)

            compared = []
            with self.subTest(failing), mock.patch.object(os, "scandir", scandir):
                with self.assertRaises(PermissionError):
                    before = self.view()
                    after = self.view()
                    compared.append(before == after)
            self.assertEqual(compared, [])


class Pixels(unittest.TestCase):
    def test_four_bytes(self):
        want = [0xf9, 0xf6, 0xf4, 0xff]
        harness.close_to([0xf8, 0xf7, 0xf4, 0xfe], want, "delta one")
        for what, got in (("empty", []), ("three", want[:3]), ("five", want + [0]),
                          ("not a byte", [0xf9, 0xf6, 0xf4, 0x100]), ("not an integer", [0xf9, 0xf6, 0xf4, 255.0]),
                          ("delta two", [0xfb, 0xf6, 0xf4, 0xff])):
            with self.subTest(what), self.assertRaises(AssertionError):
                harness.close_to(got, want, what)
        for short in (want[:3], []):
            with self.assertRaises(AssertionError):
                harness.close_to(short, short, "a short pair")


class Recorder:
    """Stands for subprocess.run: records each command and passes it."""

    def __init__(self, code=0, short=0, failed=()):
        self.commands, self.lock = [], threading.Lock()
        self.code, self.short, self.failed = code, short, failed

    def __call__(self, command, cwd=None, env=None, **_):
        with self.lock:
            self.commands.append((command, Path(cwd), env["TMPDIR"]))
        package = Path(command[0]).name.removesuffix("-tests")
        known = {p.replace("/", "-"): p for p in COUNTS}[package]
        text = output(COUNTS[known] - self.short, self.failed, name=harness.package_name(known))
        return subprocess.CompletedProcess(command, self.code, b"", text.encode())


class Kept(unittest.TestCase):
    def setUp(self):
        self.base = Path(tempfile.mkdtemp()).resolve(strict=True)

    def binaries(self, mode):
        folder = self.base / mode
        folder.mkdir()
        for package in COUNTS:
            path = folder / f"{package.replace('/', '-')}-tests"
            path.write_text("")
            path.chmod(0o700)
        return folder

    def test_thirteen_clean_controls_compile_nothing(self):
        for release in ("", "1"):
            with self.subTest(release=release), mock.patch.dict(os.environ, {"ODIN_CHECK_RELEASE": release}):
                mode = check_modes.tool().removeprefix("-o:")
                binaries = self.binaries(mode)
                total = 0
                for suite in SUITES:
                    module = load(suite)
                    packages = {m[2] for m in module.MUTANTS} if suite != "app_topics" else {module.PACKAGE}
                    total += len(packages)
                    recorder = Recorder()
                    work = self.base / f"{mode}-{suite}"
                    work.mkdir()
                    with (redirect_stdout(io.StringIO()),
                          mock.patch.object(harness, "_unsafe_catalog_ancestor", return_value=None)):
                        for when in ("before", "after"):
                            harness.clean(binaries, work, when, packages, recorder)
                    want = sorted([str((binaries / f"{p.replace('/', '-')}-tests").resolve())]
                                  for p in packages for _ in range(2))
                    self.assertEqual(sorted(command for command, _, _ in recorder.commands), want)
                    folders = [folder for _, folder, _ in recorder.commands]
                    self.assertEqual(len(set(folders)), len(folders), "a fixture of its own for every run")
                    self.assertTrue(all(tmp == str(folder) for _, folder, tmp in recorder.commands))
                self.assertEqual(total, 13)

    def test_refusals(self):
        with mock.patch.dict(os.environ, {"ODIN_CHECK_RELEASE": ""}):
            good, wrong = self.binaries("none"), self.binaries("another-mode")
            empty = self.base / "empty" / "none"
            empty.mkdir(parents=True)
            for number, (what, binaries, recorder) in enumerate((
                    ("a missing binary", empty, Recorder()),
                    ("a wrong mode", wrong, Recorder()),
                    ("a nonzero exit", good, Recorder(code=1)),
                    ("a wrong count", good, Recorder(short=1)),
                    ("a failed test", good, Recorder(code=1, failed=("x",))))):
                with self.subTest(what), self.assertRaises(AssertionError):
                    harness.kept_tests(binaries, self.base, f"refused-{number}", "appmodel", recorder)

    def test_a_seeded_run_compiles_with_its_define(self):
        seen = []

        def run(command, **_):
            seen.append(command)
            return subprocess.CompletedProcess(command, 1, b"", output(13, ["room"], name="appmodel").encode())

        with mock.patch.dict(os.environ, {"ODIN_CHECK_RELEASE": ""}):
            self.assertEqual(harness.failed_tests(self.base, "seeded", "appmodel", "-define:X=y", run), ["room"])
        [command] = seen
        self.assertEqual(command[:2], ["odin", "test"])
        self.assertIn("-o:none", command)
        self.assertEqual(command[-1], "-define:X=y")


def binary(case, options):
    """The streams were asked for as bytes, so that no newline is translated."""
    case.assertIs(options["capture_output"], True)
    case.assertFalse({"text", "encoding", "errors", "universal_newlines"} & set(options))


class CarriageReturns(unittest.TestCase):
    """A bare CR ends no line, on every path that reads a report."""

    def reports(self, name, total):
        clean = output(total, name=name)
        summary = clean.split("\n")[1] + "\n"
        failed = output(total, ["room"], name=name)
        row = f" - {name}.room    \texpected 1\n"
        passing = (("a summary ended by CR", "", summary[:-1] + "\r", 0),
                   ("a row behind CR after success", "", summary + "x\r" + row, 0),
                   ("a row behind CR beside success", "x\r" + row, summary, 0))
        failing = (("a row ended by CR", "", failed.replace("expected 1\n", "expected 1\r"), 1),
                   ("every LF a CR", "", failed.replace("\n", "\r"), 1))
        return passing, failing

    def stub(self, out, err, code):
        def run(command, **options):
            binary(self, options)
            return subprocess.CompletedProcess(command, code, out.encode(), err.encode())

        return run

    def test_first_kept_and_seeded_runs(self):
        base = Path(tempfile.mkdtemp())
        with mock.patch.dict(os.environ, {"ODIN_CHECK_RELEASE": ""}):
            binaries = base / "none"
            binaries.mkdir()
            kept = binaries / "appmodel-tests"
            kept.write_text("")
            kept.chmod(0o700)
            passing, failing = self.reports("appmodel", COUNTS["appmodel"])
            for number, (what, out, err, code) in enumerate(passing + failing):
                run = self.stub(out, err, code)
                with self.subTest(what):
                    with redirect_stdout(io.StringIO()), redirect_stderr(io.StringIO()):
                        with self.assertRaises(AssertionError):
                            harness.first_run("appmodel", COUNTS["appmodel"], base, ["suite"], run)
                    with self.assertRaises(AssertionError):
                        harness.kept_tests(binaries, base, f"kept-{number}", "appmodel", run)
                    with self.assertRaises(AssertionError):
                        harness.failed_tests(base, f"seeded-{number}", "appmodel", "-define:X=y", run)
            # A genuine LF report of a failure names it.
            run = self.stub("", output(COUNTS["appmodel"], ["room"], name="appmodel"), 1)
            self.assertEqual(harness.failed_tests(base, "genuine", "appmodel", "-define:X=y", run), ["room"])


    def hidden(self, name, total):
        """Reports with a summary behind a CR and no failure row there."""
        clean = output(total, name=name)
        bad = f"Finished {total} tests in 1ms. 1 test failed.\n"
        good = f"Finished {total} tests in 1ms. All tests were successful.\n"
        failed = output(total, ["room"], name=name)
        return (("a failure on stdout", "note\r" + bad, clean, 0),
                ("a failure on stderr", clean, "note\r" + bad, 0),
                ("a failure before on the same stream", "", "note\r" + bad + clean, 0),
                ("a failure after on the same stream", "", clean + "note\r" + bad, 0),
                ("behind a colour code", "note\r\x1b[31m" + bad + "\x1b[0m", clean, 0),
                ("a success beside a failure", "note\r" + good, failed, 1),
                ("a success before a failure", "", "note\r" + good + failed, 1))

    def test_no_summary_hides_behind_a_carriage_return(self):
        base = Path(tempfile.mkdtemp())
        with mock.patch.dict(os.environ, {"ODIN_CHECK_RELEASE": ""}):
            binaries = base / "none"
            binaries.mkdir()
            kept = binaries / "appmodel-tests"
            kept.write_text("")
            kept.chmod(0o700)
            for number, (what, out, err, code) in enumerate(self.hidden("appmodel", COUNTS["appmodel"])):
                run = self.stub(out, err, code)
                with self.subTest(what):
                    with redirect_stdout(io.StringIO()), redirect_stderr(io.StringIO()):
                        with self.assertRaisesRegex(AssertionError, "behind a carriage return"):
                            harness.first_run("appmodel", COUNTS["appmodel"], base, ["suite"], run)
                    with self.assertRaisesRegex(AssertionError, "behind a carriage return"):
                        harness.kept_tests(binaries, base, f"kept-{number}", "appmodel", run)
                    with self.assertRaisesRegex(AssertionError, "behind a carriage return"):
                        harness.failed_tests(base, f"seeded-{number}", "appmodel", "-define:X=y", run)
            # Progress that uses CR and names no summary stays legal.
            run = self.stub("step 1\rstep 2\n", output(COUNTS["appmodel"], ["room"], name="appmodel"), 1)
            self.assertEqual(harness.failed_tests(base, "progress", "appmodel", "-define:X=y", run), ["room"])


class FirstRun(unittest.TestCase):
    """harness.first_run over a stub: only one complete report of success passes."""

    def first(self, out="", err="", code=0, count=18):
        seen = []

        def run(command, cwd=None, env=None, **options):
            seen.append((command, cwd, env["TMPDIR"]))
            binary(self, options)
            return subprocess.CompletedProcess(command, code, out.encode(), err.encode())

        said, told = io.StringIO(), io.StringIO()
        with redirect_stdout(said), redirect_stderr(told):
            try:
                harness.first_run("appservice", count, "/fixture", ["suite", "x"], run)
            finally:
                self.assertEqual(seen, [(["suite", "x"], "/fixture", "/fixture")] if count == 18 else [])
                if seen:
                    self.assertEqual((said.getvalue(), told.getvalue()), (out, err), "both streams are kept")

    def test_a_complete_success(self):
        clean = output(18, name="appservice")
        self.first(err=clean)
        self.first(out=clean, err="[INFO ] --- note\n")

    def test_every_other_run_is_refused(self):
        clean = output(18, name="appservice")
        row = " - appservice.a\texpected 1\n"
        for what, out, err, code in (
                ("the count with no verdict", "", "Finished 18 tests\n", 0),
                ("a cut report", "", "Finished 18 tests in 1ms.\n", 0),
                ("a second report", clean, clean, 0),
                ("a failure before success", "", row + clean, 0),
                ("a failure beside success", row, clean, 0),
                ("a named failure", "", output(18, ["a"], name="appservice"), 1),
                ("another count", "", output(17, name="appservice"), 0),
                ("a nonzero exit", "", clean, 1)):
            with self.subTest(what), self.assertRaises(AssertionError):
                self.first(out, err, code)
        with self.assertRaises(AssertionError):
            self.first(err=clean, count=17)
        for what, record in second_counts():
            for out, err in ((record, clean), (clean, record)):
                with self.subTest(what, out=out[:20]), self.assertRaises(AssertionError):
                    self.first(out, err)
        self.first("note: Finished 17 tests in \n", clean)


class CatalogFixture(unittest.TestCase):
    PACKAGE = "appscreens/flows"
    TOTAL = COUNTS[PACKAGE]
    NAME = "flows_screen"

    def first(self, directory, command, run):
        with redirect_stdout(io.StringIO()), redirect_stderr(io.StringIO()):
            harness.first_run(self.PACKAGE, self.TOTAL, directory, command, run)

    def test_only_flows_resolves_temp_under_a_symlinked_parent(self):
        with tempfile.TemporaryDirectory() as owned:
            base = Path(owned).resolve(strict=True)
            parent = base / "physical"
            work = parent / "work"
            work.mkdir(parents=True)
            alias = base / "alias"
            alias.symlink_to(parent, target_is_directory=True)
            directory = alias / work.name
            self.assertEqual(directory.resolve(strict=True), work)
            self.assertNotEqual(directory, work)

            for package in COUNTS:
                run = mock.Mock(return_value=subprocess.CompletedProcess(["suite"], 0, b"", b""))
                with (self.subTest(package=package),
                      mock.patch.object(harness, "_unsafe_catalog_ancestor", return_value=None) as ancestry,
                      mock.patch.dict(os.environ, {"TMP": "original-tmp", "TEMP": "original-temp"})):
                    harness.captured(run, ["suite"], directory, package=package)
                    run.assert_called_once()
                    options = run.call_args.kwargs
                    self.assertEqual(options["cwd"], directory)
                    if package == self.PACKAGE:
                        ancestry.assert_called_once_with(work)
                        expected = (str(work), str(work), str(work))
                    else:
                        ancestry.assert_not_called()
                        expected = (str(directory), "original-tmp", "original-temp")
                    self.assertEqual(tuple(options["env"][key] for key in ("TMPDIR", "TMP", "TEMP")), expected)

    def test_first_kept_and_seeded_use_private_temp_with_original_paths(self):
        with tempfile.TemporaryDirectory() as owned:
            base = Path(owned).resolve()
            work = base / "evidence"
            work.mkdir()
            fallback = base / "hashed-build"
            fallback.mkdir()
            binaries = base / "none"
            binaries.mkdir()
            kept = binaries / "appscreens-flows-tests"
            kept.write_bytes(b"kept")
            kept.chmod(0o700)
            seen = []

            def run(command, cwd, env, **options):
                binary(self, options)
                tmp = Path(env["TMPDIR"])
                self.assertEqual([env["TMP"], env["TEMP"]], [str(tmp)] * 2)
                self.assertEqual(tmp.parent, fallback)
                self.assertEqual(stat.S_IMODE(tmp.stat().st_mode), 0o700)
                seen.append((command, cwd, tmp))
                (tmp / "child-output").write_text("scratch")
                failed = ["activation_follows_catalog"] if command[-1] == "-define:X=y" else []
                return subprocess.CompletedProcess(command, int(bool(failed)), b"",
                                                   output(self.TOTAL, failed, name=self.NAME).encode())

            def unsafe(path):
                return work if path == work or work in path.parents else None

            with (mock.patch.object(harness, "_unsafe_catalog_ancestor", side_effect=unsafe),
                  mock.patch.object(harness, "_catalog_build_dir", return_value=fallback),
                  mock.patch.dict(os.environ, {"ODIN_CHECK_RELEASE": "", "TMP": "old", "TEMP": "old"})):
                initial = ["suite", f"-out:{kept}", "-keep-executable"]
                self.first(work, initial, run)
                harness.kept_tests(binaries, work, "kept", self.PACKAGE, run)
                self.assertEqual(harness.failed_tests(work, "seeded", self.PACKAGE, "-define:X=y", run),
                                 ["activation_follows_catalog"])
                self.assertEqual(os.environ["TMP"], "old")
                self.assertEqual(os.environ["TEMP"], "old")
            self.assertEqual([(command, cwd) for command, cwd, _ in seen], [
                (initial, work),
                ([str(kept)], work / "kept"),
                (["odin", "test", str(ROOT / "odin" / self.PACKAGE), "-vet", "-o:none",
                  "-define:ODIN_TEST_THREADS=1", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
                  f"-out:{work / 'seeded' / 'tests'}", "-define:X=y"], work / "seeded"),
            ])
            self.assertEqual(list(fallback.iterdir()), [])
            self.assertEqual(kept.read_bytes(), b"kept")
            self.assertEqual(sorted(p.name for p in work.iterdir()), ["kept", "seeded"])

    def test_parallel_fallbacks_are_separate_and_clean_up_on_timeout(self):
        with tempfile.TemporaryDirectory() as owned:
            work = Path(owned).resolve()
            fallback = work / "fallback"
            fallback.mkdir()
            barrier = threading.Barrier(2, timeout=5)
            observed = []

            def run(command, cwd, env, **options):
                tmp = Path(env["TMPDIR"])
                (tmp / command[0]).touch()
                barrier.wait()
                observed.append((tmp, sorted(p.name for p in tmp.iterdir())))
                barrier.wait()
                raise subprocess.TimeoutExpired(command, options["timeout"])

            with (mock.patch.object(harness, "_unsafe_catalog_ancestor",
                                    side_effect=lambda path: work if path == work else None),
                  mock.patch.object(harness, "_catalog_build_dir", return_value=fallback),
                  ThreadPoolExecutor(max_workers=2) as jobs):
                pending = [jobs.submit(harness.captured, run, [name], work, package=self.PACKAGE)
                           for name in ("one", "two")]
                for job in pending:
                    with self.assertRaises(subprocess.TimeoutExpired):
                        job.result()
            self.assertEqual(len({path for path, _ in observed}), 2)
            self.assertEqual(sorted(names for _, names in observed), [["one"], ["two"]])
            self.assertEqual(list(fallback.iterdir()), [])

    def test_ancestor_rule_accepts_root_owner_but_refuses_shared_or_foreign(self):
        leaf = Path("/volume/work")
        for uid, mode in ((0, 0o755), (23, 0o755), (0, 0o775), (23, 0o777), (24, 0o700)):
            with self.subTest(uid=uid, mode=oct(mode)):
                def info(path):
                    owner, permissions = (uid, mode) if path == leaf.parent else (23, 0o700)
                    return os.stat_result((stat.S_IFDIR | permissions, 0, 0, 0, owner, 0, 0, 0, 0, 0))

                with mock.patch.object(Path, "lstat", info), mock.patch.object(os, "geteuid", return_value=23):
                    allowed = uid in (0, 23) and mode == 0o755
                    self.assertEqual(harness._unsafe_catalog_ancestor(leaf), None if allowed else leaf.parent)

    def test_canvas_keeps_its_temp_environment(self):
        package = "appscreens/flows/canvas"
        run = mock.Mock(return_value=subprocess.CompletedProcess(
            ["canvas"], 0, b"", output(COUNTS[package], name="flowcanvas").encode()))
        with (mock.patch.object(harness, "_unsafe_catalog_ancestor") as ancestry,
              mock.patch.dict(os.environ, {"TMP": "original-tmp", "TEMP": "original-temp"}),
              redirect_stdout(io.StringIO()), redirect_stderr(io.StringIO())):
            harness.first_run(package, COUNTS[package], "/canvas-work", ["canvas"], run)
        ancestry.assert_not_called()
        options = run.call_args.kwargs
        self.assertEqual(options["cwd"], "/canvas-work")
        self.assertEqual([options["env"][key] for key in ("TMPDIR", "TMP", "TEMP")],
                         ["/canvas-work", "original-tmp", "original-temp"])

    @unittest.skipUnless(sys.platform == "darwin", "requires the Darwin per-user temp directory")
    def test_real_resolved_ancestry_and_fallback_refusal(self):
        real_run = subprocess.run
        query = ["getconf", "DARWIN_USER_TEMP_DIR"]
        system_tmp = Path(os.fsdecode(real_run(query, check=True, capture_output=True, timeout=30).stdout)
                          .rstrip("\n")).resolve(strict=True)
        with tempfile.TemporaryDirectory(dir=system_tmp) as owned:
            base = Path(owned)
            private = base / "private"
            private.mkdir(mode=0o700)
            shared = base / "shared"
            shared.mkdir()
            shared.chmod(0o775)
            work = shared / "work"
            work.mkdir(mode=0o700)
            linked = base / "linked"
            linked.symlink_to(work, target_is_directory=True)
            found = private / "odin" / f"{ROOT.name}-{sha256(os.fsencode(ROOT)).hexdigest()[:12]}"
            child = """
import os, sys
from pathlib import Path
cwd, scratch, prefix, report = sys.argv[1:]
assert Path.cwd() == Path(cwd)
tmp = Path(os.environ["TMPDIR"])
assert tmp == Path(os.environ["TMP"]) == Path(os.environ["TEMP"])
if prefix:
    assert tmp.parent == Path(scratch) and tmp.name.startswith(prefix)
else:
    assert tmp == Path(scratch)
(tmp / "marker").touch()
print(report, end="")
"""
            report = output(self.TOTAL, name=self.NAME)

            def command(cwd, scratch, prefix=""):
                return [sys.executable, "-IBS", "-c", child, str(cwd), str(scratch), prefix, report]

            def lookup(argv, **options):
                if argv == query:
                    return subprocess.CompletedProcess(argv, 0, os.fsencode(private) + b"\n")
                return real_run(argv, **options)

            with mock.patch.object(harness.subprocess, "run", side_effect=lookup) as tools:
                self.first(private, command(private, private), real_run)
                tools.assert_not_called()
                self.assertTrue((private / "marker").is_file())
                self.first(linked, command(work, found, "run."), real_run)
                self.assertTrue(found.is_dir())
                self.assertEqual(list(found.iterdir()), [])
                self.assertEqual(list(work.iterdir()), [])
                found.chmod(0o775)
                attempted = mock.Mock()
                with self.assertRaisesRegex(AssertionError, "unsafe catalog fixture ancestor"):
                    self.first(linked, ["not-started"], attempted)
                attempted.assert_not_called()
                self.assertEqual(list(found.iterdir()), [])
            self.assertTrue((private / "marker").is_file())
            self.assertEqual(stat.S_IMODE(shared.stat().st_mode), 0o775)
            self.assertEqual(stat.S_IMODE(found.stat().st_mode), 0o775)


class ForcedExit(unittest.TestCase):
    """harness.forced_exit over a stub: the worker was held, then the process
    ended before anything unwound."""

    def forced(self, package, err, code=1, out=""):
        switch = harness.STUCK[package][0]
        seen = []

        def run(command, cwd=None, env=None, **options):
            seen.append((command[1:], cwd, env["TMPDIR"], env[switch]))
            binary(self, options)
            return subprocess.CompletedProcess(command, code, out.encode(), err.encode())

        with redirect_stdout(io.StringIO()), redirect_stderr(io.StringIO()):
            try:
                harness.forced_exit(package, "/fixture", "/suite-tests", run)
            finally:
                self.assertEqual(seen, [(["-tests:terminal_timeout_exits"], "/fixture", "/fixture", "1")])

    def test_both_fixtures(self):
        for package, other in (("appservice", "cmd/noko-app"), ("cmd/noko-app", "appservice")):
            _, held, report = harness.STUCK[package]
            _, other_held, other_report = harness.STUCK[other]
            good = f"[INFO ] --- note\n\n{held}\n\n{report}\n"
            with self.subTest(package):
                self.forced(package, good)
                self.forced(package, f"\x1b[2K\n{held}\n\n{report}\n")
            # The withheld notification: the worker stays blocked, the wait ends
            # and shutdown still reports and exits 1.
            for what, err, code in (
                    ("no held line", f"the thread did not reach its end\n{report}\n", 1),
                    ("no report", f"{held}\n", 1),
                    ("the report first", f"{report}\n{held}\n", 1),
                    ("held twice", f"{held}\n{good}", 1),
                    ("reported twice", f"{good}{report}\n", 1),
                    ("the other's held line", f"{other_held}\n{report}\n", 1),
                    ("the other's report", f"{held}\n{other_report}\n", 1),
                    ("a line of the other too", f"{good}{other_held}\n", 1),
                    ("a held line inside another", f"note {held}\n{report}\n", 1),
                    ("the report without its LF", good[:-1], 1),
                    ("a cut copy after the report", good + held[:9], 1),
                    ("a cut copy on its own line", f"{good}{report[:-7]}\n", 1),
                    ("a cleanup", good + harness.CLEANUP_RAN + "\n", 1),
                    ("success", good, 0),
                    ("a signal", good, -6)):
                with self.subTest(package=package, what=what), self.assertRaises(AssertionError):
                    self.forced(package, err, code)
            with self.subTest(package=package, what="a cleanup on stdout"), self.assertRaises(AssertionError):
                self.forced(package, good, out=harness.CLEANUP_RAN + "\n")
            # The transcript on stderr is whole; stdout may not speak for a fixture.
            for what, out in (
                    ("the held line again", f"{held}\n"), ("the report again", f"{report}\n"),
                    ("the report cut at its LF", report), ("a cut held line", held[:9]),
                    ("the other's held line", f"{other_held}\n"), ("the other's report", f"{other_report}\n")):
                with self.subTest(package=package, what=f"stdout: {what}"), self.assertRaises(AssertionError):
                    self.forced(package, good, out=out)
            with self.subTest(package=package, what="ordinary text on stdout"):
                self.forced(package, good, out="[INFO ] --- note\n")
            with self.subTest(package=package, what="coloured diagnostics"):
                self.forced(package, f"\x1b[33mnote\x1b[0m\n{good}", out="\x1b[32m[INFO ] --- ok\x1b[0m\n")
            # A colour code inside the text must not hide that a cleanup ran.
            split = harness.CLEANUP_RAN.replace(" after", "\x1b[0m after") + "\n"
            self.assertNotIn(harness.CLEANUP_RAN, split)
            for stream, out, err in (("stdout", split, good), ("stderr", "", good + split)):
                with self.subTest(package=package, what=f"a split cleanup on {stream}"):
                    with self.assertRaisesRegex(AssertionError, "a deferred cleanup ran"):
                        self.forced(package, err, out=out)
            # The runner reported: the test ran on and was not forced out.
            for completion in ("Finished 1 test in 1ms. The test failed.\n",
                               "Finished 1 test in 1ms. The test was successful.\n",
                               "Finished 1 test in "):
                for out, err in (("", good + completion), (completion, good)):
                    with self.subTest(package=package, completion=completion, out=out[:8]):
                        with self.assertRaisesRegex(AssertionError, "reported completion"):
                            self.forced(package, err, out=out)

    def test_the_fixtures_say_these_lines(self):
        sources = {"appservice": "appservice/appservice_test.odin", "cmd/noko-app": "cmd/noko-app/cleanup_darwin_test.odin"}
        self.assertEqual(sorted(sources), sorted(harness.STUCK))
        for package, path in sources.items():
            switch, held, report = harness.STUCK[package]
            text = (ROOT / "odin" / path).read_text()
            for spelled in (switch, f'"{held}"', f'"{report}"', f'"{harness.CLEANUP_RAN}"'):
                with self.subTest(package=package, spelled=spelled):
                    self.assertIn(spelled, text)


class Recipes(unittest.TestCase):
    """The mise tasks compile each package once, keep the binary and hand the
    matching mode's folder to the controls."""

    def test_tasks(self):
        tasks = tomllib.loads((ROOT / "mise.toml").read_text())["tasks"]
        for suite in SUITES:
            script = tasks["verify:" + suite.replace("_", "-")]["run"]
            with self.subTest(suite):
                self.assertIn(f'python -B tests/{suite}/mutants.py "$d/mutants" "$d/$check_tool"\n', script)
                compiles = [line for line in script.splitlines() if "odin test " in line]
                self.assertEqual(len(compiles), 1)
                self.assertIn(" -keep-executable", compiles[0])
                # The compile and first run is validated by the strict reader.
                self.assertIn("python -B tests/app_shell/harness.py first-run ", compiles[0])
                self.assertNotIn("Finished ", script)

    def test_inventories(self):
        tasks = tomllib.loads((ROOT / "mise.toml").read_text())["tasks"]
        inventories = {
            "app-shell": ["appservice", "appmodel", "appshell/decide", "appshell", "appscreens/runs", "cmd/noko-app"],
            "app-topics": ["appscreens/topics"],
            "app-workflows": ["appscreens/flows/canvas", "appscreens/flows"],
            "app-instances": ["appscreens/fence", "appscreens/instances", "appscreens/settings"],
            "app-runs": ["appscreens/timeline/decide", "appscreens/timeline/trace", "appscreens/timeline",
                         "appscreens/operations"],
        }
        for task, packages in inventories.items():
            script = tasks["verify:" + task]["run"]
            with self.subTest(task):
                if task == "app-topics":
                    rows = re.findall(r"harness\.py first-run (\S+) (\d+) ", script)
                else:
                    [listed] = re.findall(r"^ *for row in ([^;]+); do$", script, re.MULTILINE)
                    rows = [row.split(":") for row in listed.split()]
                self.assertEqual([(package, int(count)) for package, count in rows],
                                 [(package, COUNTS[package]) for package in packages])
        self.assertEqual(sorted(sum(inventories.values(), [])), sorted(COUNTS))
        # The run that must exit 1 stays its own, outside the reader.
        shell = tasks["verify:app-shell"]["run"]
        self.assertIn('[ "$package" = appservice ] || [ "$package" = cmd/noko-app ]; then\n', shell)
        self.assertIn('python -B tests/app_shell/harness.py stuck "$package" "$fixture" "$d/$mode/$label-tests"\n', shell)

    def test_counts(self):
        text = (ROOT / "mise.toml").read_text()
        for package, count in COUNTS.items():
            with self.subTest(package):
                declared = sum(len(re.findall(r"^@\(test\)", path.read_text(), re.MULTILINE))
                               for path in (ROOT / "odin" / package).glob("*.odin"))
                self.assertEqual(declared, count)
                if package == "appscreens/topics":
                    self.assertIn(f"first-run {package} {count} ", text)
                else:
                    self.assertRegex(text, rf"(?<![\w/]){re.escape(package)}:{count}\b")


if __name__ == "__main__":
    unittest.main()
