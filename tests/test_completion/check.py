"""Transcript controls of scripts/test_completion.py, through its command line,
and of the mise tasks that decide with it. The task scripts run as written, with
every tool replaced by a fake: no Odin, Raven or noko process starts.

usage: python -B tests/test_completion/check.py
"""
from pathlib import Path
import os
import re
import shutil
import subprocess
import sys
import tempfile
import tomllib
import unittest

ROOT = Path(__file__).resolve().parents[2]
READER = ROOT / "scripts" / "test_completion.py"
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
    "plural count, singular verdict": CLEAN.replace("All tests were", "The test was"),
    "singular noun, plural verdict": CLEAN.replace("30 tests", "30 test"),
    "singular noun and verdict": CLEAN.replace("30 tests", "30 test").replace("All tests were", "The test was"),
    "padded total": CLEAN.replace("30 tests", "030 tests"),
    "Unicode total": CLEAN.replace("30 tests", "３０ tests"),
    "malformed duration": CLEAN.replace("12.5ms", "12.5"),
}
# The same crossings for one test.
REFUSED_ONE = (
    "Finished 1 test in 650µs. All tests were successful.\n",
    "Finished 1 tests in 650µs. The test was successful.\n",
    "Finished 1 tests in 650µs. All tests were successful.\n",
    "Finished 01 tests in 650µs. All tests were successful.\n",
    "Finished １ tests in 650µs. All tests were successful.\n",
    "Finished ٠١ tests in 650µs. All tests were successful.\n",
    ONE.replace("1 test", "01 test"),
    ONE.replace("1 test", "１ test"),
)


def invoke(text, expected, status):
    return subprocess.run([sys.executable, "-IB", str(READER), str(expected), str(status)],
                          input=text.encode(), capture_output=True)


def run(text, expected, status):
    return invoke(text, expected, status).returncode


class Transcripts(unittest.TestCase):
    def test_accepted(self):
        for text, expected in ((CLEAN, 30), (COLOR, 30), (ONE, 1),
                               (ONE.replace("650µs", "1h2m3s9µs").rstrip("\n"), 1),
                               (COLOR.replace("\n", "\r\n"), 30)):
            self.assertEqual(run(text, expected, 0), 0, text)

    def test_refused(self):
        for name, text in REFUSED.items():
            self.assertEqual(run(text, 30, 0), 1, name)

    def test_one_test_forms(self):
        for text in REFUSED_ONE:
            self.assertEqual(run(text, 1, 0), 1, text)

    def test_exit_status_is_independent(self):
        for status in (1, 2, 134, -9, 124):
            self.assertEqual(run(CLEAN, 30, status), 1, status)


# These call sites still own their shell verdicts. Exercise the standalone CLI
# for each independently, including packages that happen to have equal totals.
SHELL_SELECTIONS = {
    "connector-base": (("secret", 3), ("registry", 2), ("transport", 7), ("auth", 6), ("canceller", 1)),
    "google-auth": (("google", 11), ("registry", 2), ("auth", 6)),
    "gdocs-read": (("googledocs", 26), ("registry", 2)),
    "gdocs-write": (("googledocs", 26), ("registry", 2)),
    "web-fetch": (("web", 16),),
    "package-github": (("pkgregistry", 4), ("pkgarchive", 9), ("pkgstore", 5),
                       ("pkgstore/local", 5), ("connectors/github", 3), ("connectors/registry", 2)),
    "s3-live": (("connectors/s3", 16),),
    "apple-read": (("apple", 28), ("registry", 2)),
    "apple-write": (("apple", 28), ("registry", 2)),
    "notion-read": (("notion", 28), ("registry", 2), ("transport", 7)),
    "notion-write": (("notion", 28), ("registry", 2), ("transport", 7),
                     ("main.notion_wipes_its_token_storage_before_it_reports", 1)),
    "calendar": (("calendar", 10), ("registry", 2)),
    "gmail-read": (("gmail", 62), ("gmailcli", 7)),
    "gmail-write": (("gmailwrite", 31), ("gmailcli", 7)),
    "storage-soko": (("storagecli", 23),),
    "prompt-receipt": (("runstore", 7), ("runhost CLI", 8), ("consumer", 14)),
    "prompt-turns": (("runprogress repair", 8), ("adapter frame", 3),
                     ("runhost input", 3), ("native runhost", 7)),
}


class ReservedShellSelections(unittest.TestCase):
    def test_each_selection_through_the_standalone_cli(self):
        for task_name, selections in SHELL_SELECTIONS.items():
            for package, count in selections:
                clean = ONE if count == 1 else report(count)
                cases = (
                    (clean, 0, None),
                    ("note: " + clean, 0, b"not a successful runner report"),
                    ('"' + clean.rstrip() + '"\n', 0, b"not a successful runner report"),
                    (clean.split(" in ", 1)[0], 0, b"not a successful runner report"),
                    (clean + "1 test failed.\n", 0, b"contradicts itself"),
                    (clean + report(2 if count != 2 else 3), 0, b"found 2"),
                    (clean + clean, 0, b"found 2"),
                    (clean + "Finished 2 tests in 1ms. All tests failed.\n", 0, b"found 2"),
                    (clean, 1, b"exit status 1"),
                )
                for text, status, reason in cases:
                    with self.subTest(task=task_name, package=package, count=count, text=text, status=status):
                        done = invoke(text, count, status)
                        self.assertEqual(done.returncode, int(reason is not None), done.stderr)
                        if reason is not None:
                            self.assertIn(reason, done.stderr)


def fake(path, body):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text("#!/bin/sh\n" + body)
    path.chmod(0o755)


# The test binary of a task: records its arguments, prints the given log.
BINARY = 'printf "%s\\n" "$@" >> "$FAKE_CALLS"\ncat "$FAKE_LOG"\nexit "$FAKE_STATUS"\n'
# odin test prints the log of its package; odin build leaves the test binary.
ODIN = """
if [ "$1" = test ]; then
  case "$2" in
    */odin/sandbox/cli) cat "$FAKE_LOGS/cli"; exit "$FAKE_CLI_STATUS" ;;
    *) cat "$FAKE_LOGS/sandbox"; exit "$FAKE_STATUS" ;;
  esac
fi
case "$*" in
  *-build-mode:test*)
    for word in "$@"; do
      case "$word" in -out:*) cp "$FAKE_BINARY" "${word#-out:}" ;; esac
    done ;;
esac
exit 0
"""


def task(name, logs, status=0, cli_status=0):
    """Runs the script of one mise task; returns its exit status, output and
    the arguments of its test binary."""
    script = tomllib.loads((ROOT / "mise.toml").read_text())["tasks"][name]["run"]
    with tempfile.TemporaryDirectory() as scratch:
        tree = Path(scratch)
        for relative in ("scripts/check-modes.sh", "scripts/test_completion.py"):
            (tree / relative).parent.mkdir(exist_ok=True)
            shutil.copyfile(ROOT / relative, tree / relative)
        fake(tree / ".raven/raven", "exit 0\n")
        fake(tree / "bin/odin", ODIN)
        fake(tree / "bin/python", "exit 0\n")
        fake(tree / "bin/python3", f'exec "{sys.executable}" "$@"\n')
        fake(tree / "binary", BINARY)
        (tree / "logs").mkdir()
        (tree / "run").mkdir()
        for label, text in logs.items():
            (tree / "logs" / label).write_text(text)
        env = {"PATH": f"{tree / 'bin'}:/usr/bin:/bin", "HOME": scratch, "TMPDIR": scratch,
               "RAVEN_RUN_DIR": str(tree / "run"), "FAKE_LOGS": str(tree / "logs"),
               "FAKE_LOG": str(tree / "logs" / "binary"), "FAKE_BINARY": str(tree / "binary"),
               "FAKE_CALLS": str(tree / "calls"), "FAKE_STATUS": str(status),
               "FAKE_CLI_STATUS": str(cli_status)}
        done = subprocess.run(["/bin/sh", "-e", "-c", script], cwd=tree, env=env,
                              capture_output=True, timeout=1800)
        calls = tree / "calls"
        return (done.returncode, done.stdout.decode("utf-8", "replace"),
                calls.read_text().splitlines() if calls.exists() else [])


def report(count):
    """The runner line of a passing run of count tests."""
    return f"Finished {count} tests in 2.5s. All tests were successful.\n"


def wrong(count):
    """Logs that must not count as a passing run of count tests."""
    whole = report(count)
    return {
        "quoted": f'note: "{whole.strip()}"\n',
        "cut": f"Finished {count} tests in 2.5s. All tests were\n",
        "crossed verdict": whole.replace("All tests were", "The test was"),
        "repeated": whole + whole,
        "contradicted": whole + " 1 test failed.\n",
        "failed run": f"Finished {count} tests in 2.5s. 1 test failed.\n",
        "one missing": report(count - 1),
        "one extra": report(count + 1),
    }


def colored(count):
    return report(count).replace("successful.", "\x1b[32msuccessful.\x1b[0m")


class GraphqlDiffTask(unittest.TestCase):
    NAME = "verify:graphql-diff"

    def test_the_seventeen_named_tests_are_selected_at_run_time(self):
        status, out, calls = task(self.NAME, {"binary": colored(17)})
        self.assertEqual(status, 0, out)
        self.assertEqual(len(calls), 1, calls)
        flag, _, names = calls[0].partition(":")
        self.assertEqual(flag, "-tests")
        names = names.split(",")
        self.assertEqual(len(set(names)), 17, names)
        sources = "".join(path.read_text() for path in (ROOT / "odin/cmd/noko").glob("*_test.odin"))
        for name in names:
            self.assertRegex(sources, rf"(?m)^{re.escape(name.removeprefix('main.'))} :: proc")

    def test_wrong_runs_are_refused(self):
        for label, log in wrong(17).items():
            status, out, _ = task(self.NAME, {"binary": log})
            self.assertNotEqual(status, 0, label)
            # The whole log stays in the task output.
            self.assertIn(log.strip(), out, label)
        self.assertNotEqual(task(self.NAME, {"binary": report(17)}, status=1)[0], 0)


class SandboxTask(unittest.TestCase):
    NAME = "verify:sandbox-run"
    COUNTS = {"sandbox": 17, "cli": 5}

    def logs(self, **changed):
        return {**{label: colored(count) for label, count in self.COUNTS.items()}, **changed}

    def test_both_suites_pass(self):
        status, out, _ = task(self.NAME, self.logs())
        self.assertEqual(status, 0, out)

    def test_each_suite_refuses_wrong_runs(self):
        for suite, count in self.COUNTS.items():
            for label, log in wrong(count).items():
                status, out, _ = task(self.NAME, self.logs(**{suite: log}))
                self.assertNotEqual(status, 0, (suite, label))
                self.assertIn(log.strip(), out, (suite, label))
        self.assertNotEqual(task(self.NAME, self.logs(), status=1)[0], 0)
        self.assertNotEqual(task(self.NAME, self.logs(), cli_status=1)[0], 0)


if __name__ == "__main__":
    unittest.main()
