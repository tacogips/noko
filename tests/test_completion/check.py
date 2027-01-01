"""Transcript controls of scripts/test_completion.py, through its command line,
and of the mise tasks that decide with it. The task scripts run as written, with
every tool replaced by a fake: no Odin, Raven or noko process starts.

usage: python -B tests/test_completion/check.py
"""
from pathlib import Path
import json
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
import tomllib
import unittest
from dataclasses import dataclass

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
import check_modes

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


# Keep each shell selection accountable, including packages with equal totals.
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

# Named selections pinned from the reviewed base task bodies.
PROMPT_TEST_NAMES = {
    "store": (
        "runstore.prompt_charge_boundary_vectors",
        "runstore.prompt_header_and_receipt_are_canonical_and_versioned",
        "runstore.prompt_chain_refuses_broken_links",
        "runstore.prompt_create_cuts_never_acknowledge",
        "runstore.prompt_append_cuts_select_one_whole_prefix",
        "runstore.prompt_receipt_offsets_are_pinned",
        "runstore.prompt_older_formats_keep_golden_bytes",
    ),
    "cli": (
        "runhost.prompt_cli_paths_read_cancel_and_never_resume",
        "runhost.prompt_busy_cancel_marks_nothing_on_invalid_history",
        "runhost.prompt_busy_cancel_marks_a_verified_history",
        "runhost.prompt_busy_cancel_follows_a_changing_owner",
        "runhost.prompt_busy_cancel_refuses_a_history_damaged_while_waiting",
        "runhost.prompt_snapshot_refuses_a_history_that_moves_during_the_walk",
        "runhost.prompt_other_readers_refuse_without_effects",
        "runhost.prompt_cli_output_holds_no_grant_or_prompt_text",
    ),
    "repair": (
        "runprogress.repair_accepts_a_strictly_smaller_fitting_replacement",
        "runprogress.repair_denies_unchanged_equal_and_oversized_input",
        "runprogress.repair_requires_a_definitive_parent",
        "runprogress.repair_requires_fresh_matching_authority",
        "runprogress.repair_charges_need_explicit_renewal_only_when_depleted",
        "runprogress.repair_request_identity_returns_history_or_conflicts",
        "runprogress.repair_rejects_each_missing_parent_and_input_fact",
        "runprogress.repair_boundary_vectors_match_the_lean_definition",
    ),
    "frame": (
        "adapter.claude_frame_counts_each_escape_class",
        "adapter.claude_frame_refuses_a_record_above_the_driver_cap",
        "adapter.claude_frame_matches_the_pinned_driver_record",
    ),
    "input": (
        "runhost.prompt_admission_handover_is_fixed_and_never_trims",
        "runhost.prompt_admission_grant_commitment_covers_route_and_effort",
        "runhost.prompt_admission_measures_the_assembled_repair_at_the_limit",
    ),
    "turns": (
        "runhost.prompt_turns_grammar_is_exact",
        "runhost.prompt_turns_typed_request_is_closed",
        "runhost.prompt_turns_paths_and_model_are_bounded",
        "runhost.prompt_turns_turn_bound_uses_the_original_deadline",
        "runhost.prompt_turns_blank_input_is_never_measured",
        "runhost.prompt_turns_only_clean_refusal_classifies",
        "runhost.prompt_turns_issue_is_consumed_once",
    ),
}


NOTION_TEST = "main.notion_wipes_its_token_storage_before_it_reports"
MEMORY = "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true"
THREADS = "-define:ODIN_TEST_THREADS=1"
MODES = check_modes.select(("none", "speed"))

# Independent expected command and fixture shapes, keyed by task and selection.
@dataclass(frozen=True)
class Selection:
    label: str
    count: int
    command: tuple
    fixture: str = ""
    fixture_tmp: bool = False
    log: str = ""
    peer: bool = False


def prompt_selection(label, count, mode):
    package, names, stem, fixture = {
        "runstore": ("{root}/odin/runstore", "store", "receipt-store", "receipt-fixture"),
        "runhost CLI": ("{root}/odin/runhost", "cli", "receipt-cli", "receipt-fixture"),
        "consumer": ("{root}/tests/prompt_receipt", "", "receipt-consumer", "receipt-fixture"),
        "runprogress repair": ("odin/runprogress", "repair", "turns-repair", ""),
        "adapter frame": ("odin/adapter", "frame", "turns-frame", ""),
        "runhost input": ("{root}/odin/runhost", "input", "turns-input", "turns-input"),
        "native runhost": ("{root}/odin/runhost", "turns", "turns-native", "turns-fixture"),
    }[label]
    stem = f"{stem}-{mode}"
    named = (f"-define:ODIN_TEST_NAMES={','.join(PROMPT_TEST_NAMES[names])}",) if names else ()
    if label == "native runhost":
        flags = ("-vet", f"-o:{mode}", MEMORY, THREADS, *named, f"-out:{{run}}/{stem}")
    else:
        flags = (f"-o:{mode}", *named, f"-out:{{run}}/{stem}", "-vet", MEMORY, THREADS)
    return Selection(label, count, ("odin", "test", package, *flags),
                     f"{fixture}.XXXXXXXX" if fixture else "", log=f"{stem}.log")


def task_selections(task_name):
    fixed = task_name in {"web-fetch", "apple-read", "apple-write"}
    modes = MODES[:1] if fixed else MODES
    for mode in modes:
        for label, count in SHELL_SELECTIONS[task_name]:
            if task_name.startswith("prompt-"):
                yield prompt_selection(label, count, mode)
                continue
            if task_name == "connector-base" and label == "canceller":
                continue
            package = f"{{root}}/odin/connectors/{label}"
            fixture = f"{mode}/{label}-fixture.XXXXXXXX"
            output = f"{{run}}/{mode}/{label}-tests"
            flags = ("-vet", f"-o:{mode}", MEMORY, THREADS)
            if task_name == "connector-base":
                fixture, output = f"{label}-fixture.XXXXXXXX", f"{{run}}/{label}-{mode}"
            elif fixed:
                fixture, output = f"{label}-tests.XXXXXXXX", f"{{run}}/{label}-tests"
            elif task_name == "package-github":
                package, fixture, output = f"{{root}}/odin/{label}", f"{mode}/fixture.XXXXXXXX", "{cwd}/tests"
            elif task_name == "s3-live":
                package = f"{{root}}/odin/{label}"
                fixture, output = f"{mode}/s3-fixture.XXXXXXXX", f"{{run}}/{mode}/s3-tests"
            elif label == NOTION_TEST:
                yield Selection(label, count, (f"{{run}}/{mode}/notion-cmd-tests", f"-tests:{label}"),
                                f"{mode}/notion-cmd-fixture.XXXXXXXX", True)
                continue
            elif task_name == "storage-soko":
                package, fixture, output = "odin/storagecli", "", f"{{run}}/storagecli-{mode}"
                flags = ("-vet", "-vet-packages:storagecli,storage", f"-o:{mode}", MEMORY, THREADS)
            yield Selection(label, count, ("odin", "test", package, *flags, f"-out:{output}"),
                            fixture, bool(fixture))
        if task_name == "storage-soko":
            for package, stem, vet, count in (("cmd/noko-storage", "noko-storage-test", "main,storage", 30),
                                              ("testfd", "testfd", "testfd", 2)):
                yield Selection(package, count, ("odin", "test", f"odin/{package}", "-vet",
                                                f"-vet-packages:{vet}", f"-o:{mode}", MEMORY, THREADS,
                                                f"-out:{{run}}/{stem}-{mode}"), peer=True)
    if task_name == "connector-base":
        yield Selection("canceller", 1, ("odin", "test", "{root}/tests/connector_base/canceller",
                                         "-vet", *check_modes.plain(), MEMORY, THREADS,
                                         "-out:{run}/canceller-tests"), "canceller-fixture.XXXXXXXX", True)


# Exact dispatch for unrelated checks. The task body still runs its own shell
# predicates and inline Python. The double logs every call before dispatch.
PYTHON_CHECKS = {
    "tests/connector_base/check.py": ["proofs", "run"],
    "tests/google_auth/check.py": ["model", "run"],
    "tests/google_docs/check.py": ["run"],
    "tests/google_docs/write_check.py": ["proofs", "run"],
    "tests/web_fetch/check.py": ["proofs", "fuzz", "run"],
    "tests/package_github/check.py": ["run"],
    "tests/storage_s3/check.py": ["source", "run"],
    "tests/apple_read/check.py": ["run"],
    "tests/apple_write/check.py": ["run"],
    "tests/notion_read/check.py": ["run"],
    "tests/notion_write/cases.py": ["proofs", "run"],
    "tests/calendar/check.py": ["model", "run"],
    "tests/gmail_read/check.py": ["run"],
    "tests/gmail_write/check.py": ["run"],
    "tests/storage_soko/local/run.py": ["--noko", "--bin-dir"],
}
for suite in ("connector_base", "google_auth", "google_docs", "web_fetch", "package_github",
              "storage_s3", "apple_read", "apple_write", "notion_read", "notion_write",
              "calendar", "gmail_read", "gmail_write"):
    PYTHON_CHECKS[f"tests/{suite}/mutants.py"] = None
for script in ("tests/google_docs/write_mutants.py", "tests/test_completion/check.py",
               "tests/storage_soko/proofs/check.py", "tests/prompt_receipt/private_check.py",
               "odin/runhost/prompt_check.py", "tests/prompt_turns/check.py",
               "odin/runhost/prompt_turns_check.py"):
    PYTHON_CHECKS[script] = None

TERMINAL_CALL = {
    "connector-base": "tests/connector_base/mutants.py",
    "google-auth": "tests/google_auth/mutants.py",
    "gdocs-read": "tests/google_docs/mutants.py",
    "gdocs-write": "tests/google_docs/write_mutants.py",
    "web-fetch": "tests/web_fetch/mutants.py",
    "package-github": "tests/package_github/mutants.py",
    "s3-live": "tests/storage_s3/mutants.py",
    "apple-read": "tests/apple_read/mutants.py",
    "apple-write": "tests/apple_write/mutants.py",
    "notion-read": "tests/notion_read/mutants.py",
    "notion-write": "tests/notion_write/mutants.py",
    "calendar": "tests/calendar/mutants.py",
    "gmail-read": "tests/gmail_read/mutants.py",
    "gmail-write": "tests/gmail_write/mutants.py",
    "storage-soko": "tests/storage_soko/s3/check.sh",
    "prompt-receipt": "odin/runhost/prompt_check.py",
    "prompt-turns": "odin/runhost/prompt_turns_check.py",
}

BUILD_OUTPUTS = {
    "tests/connector_base/vectors": ("vectors",),
    "odin/connectors/auth/replay": ("replay",),
    "tests/connector_base/driver": ("driver-debug", *(f"driver-{mode}" for mode in MODES[1:])),
    "odin/connectors/google/replay": ("replay",),
    "tests/google_auth/driver": ("driver",),
    "tests/google_docs/vectors": ("vectors",),
    "tests/google_docs/driver": ("driver",),
    "tests/web_fetch/vectors": ("vectors",),
    "tests/web_fetch/fuzz": ("fuzz",),
    "tests/web_fetch/driver": ("driver",),
    "tests/package_github/driver": ("driver",),
    "tests/storage_s3/driver": ("driver",),
    "tests/apple_read/driver": ("driver",),
    "tests/notion_read/driver": ("driver",),
    "tests/notion_write/vectors": ("vectors",),
    "odin/connectors/calendar/replay": ("replay",),
    "tests/calendar/driver": ("driver",),
    "tests/gmail_read/driver": ("driver",),
    "tests/gmail_write/vectors": ("vectors",),
    "odin/cmd/noko-storage": ("noko-storage",),
    "odin/cmd/noko": ("noko", "notion-cmd-tests", *(f"noko-turns-{mode}" for mode in MODES)),
    "odin/runstore/prompt_vectors": ("odin-vectors",),
    "odin/runhost/prompt_turns_replay": ("odin-vectors",),
}
RAVEN_CALLS = (
    ("lean", "prove", "odin/connectors/transport/proofs/Hop.lean"),
    ("quint", "check", "odin/connectors/auth/refresh.qnt"),
    ("quint", "check", "odin/connectors/google/signin.qnt"),
    ("lean", "prove", "odin/connectors/googledocs/proofs/Upload.lean"),
    ("lean", "prove", "odin/connectors/transport/proofs/Address.lean"),
    ("lean", "prove", "odin/connectors/notion/proofs/Publish.lean"),
    ("quint", "check", "odin/connectors/calendar/change.qnt"),
    ("lean", "prove", "odin/connectors/gmailwrite/proofs/Upload.lean"),
    ("quint", "check", "odin/runhost/prompt_receipt.qnt"),
    ("quint", "check", "odin/runhost/prompt_turns.qnt"),
    ("quint", "test", "odin/runhost/prompt_receipt.qnt", "safe", "1000", "60", "12345"),
    ("quint", "test", "odin/runhost/prompt_turns.qnt", "safe", "1000", "60", "12345"),
)

# A single executable serves the shell tools and the fake build outputs. It
# sends real bytes down both descriptors and records the real reader exchange.
SHELL_DOUBLE = r"""
import json
import os
from pathlib import Path
import subprocess
import sys

tree = Path(os.environ["SHELL_TEST_TREE"])
run = tree / "run"
invoked = sys.argv[1]
name = Path(invoked).name
args = sys.argv[2:]
cwd = Path.cwd()
config = json.loads((tree / "config").read_text())
journal = tree / "events"


def record(**event):
    with journal.open("a") as out:
        print(json.dumps(dict(command=name, args=args, cwd=str(cwd), **event)), file=out)


def unexpected():
    record(kind="unexpected")
    sys.exit(f"unexpected offline command: {name} {args!r}")


if name in {"python", "python3"}:
    if args[:2] == ["-B", "-"]:
        if args != ["-B", "-", str(run / "pkgstore-deps"), "odin/pkgstore/local",
                    "odin/connectors", "odin/connectors/secret", "odin/connectors/transport"]:
            unexpected()
        record(kind="inline")
        os.execv(sys.executable, [sys.executable, *args])
    if len(args) < 2:
        unexpected()
    script = args[1]
    if script in {"scripts/test_completion.py", str(tree / "scripts/test_completion.py")}:
        if name != "python3" or args[0] != "-B" or len(args) != 4:
            unexpected()
        data = sys.stdin.buffer.read()
        if config["force_accept"] and args[3] == "37":
            status, diagnostic = 0, b""
        else:
            result = subprocess.run([sys.executable, *args], input=data, capture_output=True)
            sys.stdout.buffer.write(result.stdout)
            status, diagnostic = result.returncode, result.stderr
        record(kind="reader", data=data.decode(), status=status, diagnostic=diagnostic.decode())
        sys.stderr.buffer.write(diagnostic)
        sys.exit(status)
    record(kind="check")
    if script == "scripts/noko_artifact.py" and args[:6] == ["-IB", script, "build", "--", "odin", "build"]:
        os.execv(str(tree / "bin/odin"), args[4:])
    if args[0] != "-B":
        unexpected()
    if args[:3] == ["-B", "scripts/migration/formal.py", ".raven/raven"]:
        os.execv(str(tree / args[2]), args[2:])
    if script == ".agents/skills/odin-package-design/scripts/deps.py" and len(args) >= 5:
        if args[2] == "odin/pkgstore/local":
            print(tree / "odin/connectors/secret")
            print(tree / "odin/connectors/transport")
        sys.exit(0)
    checks = config["python_checks"]
    if script not in checks or (checks[script] and args[2:3] not in [[v] for v in checks[script]]):
        unexpected()
    if script == "tests/prompt_turns/check.py":
        print("prompt turns: scenarios=12 checked=42 failures=0 offline")
    sys.exit(0)

if name == "notion-cmd-tests" or (name == "odin" and args[:1] == ["test"]):
    index = sum(json.loads(line)["kind"] == "producer" for line in journal.read_text().splitlines()) if journal.exists() else 0
    if index >= len(config["streams"]):
        unexpected()
    first, second, last, status = config["streams"][index]
    record(kind="producer", index=index, data=first + second + last, status=status,
           tmpdir=os.environ["TMPDIR"], home=os.environ["HOME"],
           fixture_raven=(cwd / ".raven").is_dir(), path=invoked)
    os.write(1, first.encode())
    os.write(2, second.encode())
    os.write(1, last.encode())
    sys.exit(status)

if name == "odin" and args[:1] == ["build"] and len(args) >= 3:
    out = [Path(a[5:]) for a in args if a.startswith("-out:")]
    if len(out) != 1 or not out[0].is_relative_to(run) or out[0].name not in config["build_outputs"].get(args[1], []):
        unexpected()
    record(kind="build", output=str(out[0]))
    out[0].symlink_to(tree / "double")
    sys.exit(0)

if name == "raven":
    if tuple(args) in map(tuple, config["raven_calls"]):
        record(kind="proof")
        sys.exit(0)
    for source in ("odin/runstore/proofs/PromptReceipt.lean", "odin/runhost/proofs/PromptTurns.lean"):
        if args == ["lean", "prove", source]:
            record(kind="proof")
            sys.exit(0)
        for directory in ("lean-control", "lean-mutant"):
            if args == ["lean", "prove", str(run / directory / Path(source).name)]:
                record(kind="proof")
                if directory == "lean-mutant":
                    sys.exit("error: seeded proof rejected")
                sys.exit(0)
    unexpected()

if name == "storage-s3" and config["task"] == "storage-soko" and not args:
    record(kind="check")
    sys.exit(0)

if name == "mise" and args == ["where", "github:leanprover/lean4"]:
    record(kind="lookup")
    print(tree / "lean")
    sys.exit(0)

task = config["task"]
if task == "gmail-write" and (
    (name == "vectors" and not args) or
    (name == "lean" and args == ["--run", "odin/connectors/gmailwrite/proofs/Upload.lean"])
):
    record(kind="vectors")
    for i in range(352):
        print(f"vector {i}")
    sys.exit(0)

if task in {"prompt-receipt", "prompt-turns"} and (
    (name == "odin-vectors" and args == (["vectors"] if task == "prompt-turns" else [])) or
    (name == "lean" and args == [str(run / "vectors/Vectors.lean")])
):
    record(kind="vectors")
    for i in range(280 if task == "prompt-receipt" else 3466):
        print(f"V {i}")
    sys.exit(0)

unexpected()
"""


def shell_variants(count):
    clean = ONE if count == 1 else report(count)
    malformed = {
        "quote": '"' + clean.rstrip() + '"\n',
        "prefix": "note: " + clean,
        "cut": clean.split(" in ", 1)[0] + "\n",
    }
    yield "clean", clean, 0, None
    for case, text in malformed.items():
        yield case, text, 0, f"not a successful runner report: {text.rstrip()!r}"
    yield "contradiction", clean + "1 test failed.\n", 0, "the report contradicts itself"
    for case, extra in (("same report", clean), ("other count", report(2 if count != 2 else 3)),
                        ("second failed report", "Finished 2 tests in 1ms. All tests failed.\n")):
        yield case, clean + extra, 0, "expected one runner report, found 2"
    yield "producer failure", clean, 37, "exit status 37"
    yield "forced acceptance", clean, 37, None


SCANNED_SOURCES = {
    "gdocs-write": ("odin/connectors/googledocs/proofs/Upload.lean",),
    "web-fetch": ("odin/connectors/transport/proofs/Address.lean",),
    "gmail-write": ("odin/connectors/gmailwrite/proofs/Upload.lean",),
    "prompt-receipt": ("odin/runhost/prompt_host_darwin.odin", "odin/runstore/*.odin",
                       "odin/runstore/proofs/PromptReceipt.lean", "odin/runstore/proofs/PromptVectors.lean.in"),
    "prompt-turns": ("odin/runprogress/*.odin", "odin/runhost/proofs/PromptTurns.lean",
                     "odin/runhost/proofs/PromptTurnsVectors.lean.in"),
    "package-github": ("odin/pkgstore/local/*.odin",),
}


def run_shell_case(task_name, script, selections, target, text, status, force_accept):
    with tempfile.TemporaryDirectory(prefix="shell-") as scratch:
        tree = Path(scratch).resolve()
        for relative in ("scripts/check-modes.sh", "scripts/test_completion.py",
                         *SCANNED_SOURCES.get(task_name, ())):
            for source in ROOT.glob(relative):
                dest = tree / source.relative_to(ROOT)
                dest.parent.mkdir(parents=True, exist_ok=True)
                shutil.copyfile(source, dest)
        for path in ("home", "tmp", "run", "bin", ".raven", "lean/.mise-bins"):
            (tree / path).mkdir(parents=True, exist_ok=True)
        double = tree / "double"
        fake(double, 'exec "$SHELL_TEST_PYTHON" -B "$SHELL_TEST_TREE/double.py" "$0" "$@"\n')
        (tree / "double.py").write_text(SHELL_DOUBLE)
        for path in ("bin/odin", "bin/python", "bin/python3", "bin/lean", "bin/mise",
                     "bin/storage-s3", ".raven/raven", "lean/.mise-bins/lean"):
            (tree / path).symlink_to(double)
        fake(tree / "tests/storage_soko/s3/check.sh", 'exec "$SHELL_TEST_TREE/bin/storage-s3"\n')
        fake(tree / check_modes.noko().relative_to(ROOT), "exit 96\n")

        streams = []
        for index, selection in enumerate(selections):
            output = ONE if selection.count == 1 else report(selection.count)
            if index == target:
                output = text
            streams.append((f"stdout {index} before\n", f"stderr {index} before\n",
                            output + f"stdout {index} after\n\n\n", status if index == target else 0))
        (tree / "config").write_text(json.dumps(dict(task=task_name, streams=streams,
                                                    force_accept=force_accept, python_checks=PYTHON_CHECKS,
                                                    build_outputs=BUILD_OUTPUTS, raven_calls=RAVEN_CALLS)))
        env = {
            "PATH": f"{tree / 'bin'}:/usr/bin:/bin",
            "HOME": str(tree / "home"),
            "TMPDIR": str(tree / "tmp"),
            "TMP": str(tree / "tmp"),
            "TEMP": str(tree / "tmp"),
            "RAVEN_RUN_DIR": str(tree / "run"),
            "SHELL_TEST_TREE": str(tree),
            "SHELL_TEST_PYTHON": sys.executable,
        }
        if check_modes.release():
            env[check_modes.VARIABLE] = "1"
        process = subprocess.run(["/bin/sh", "-e", "-c", script], cwd=tree, env=env,
                                 capture_output=True, timeout=90)
        done = subprocess.CompletedProcess(process.args, process.returncode,
                                           process.stdout.decode(), process.stderr.decode())
        journal = tree / "events"
        events = [json.loads(line) for line in journal.read_text().splitlines()] if journal.exists() else []
        logs = {str(path.relative_to(tree / "run")): path.read_bytes().decode()
                for pattern in ("unit.*", "receipt-*.log", "turns-*.log")
                for path in (tree / "run").glob(pattern)}
        return done, tree, events, logs, streams


class ShellTaskBodies(unittest.TestCase):
    def test_wrapped_build_routes_only_the_exact_prefix(self):
        task_name = "google-auth"
        tasks = tomllib.loads((ROOT / "mise.toml").read_text())["tasks"]
        separator = "build -- odin build"
        wrappers = [line.strip() for line in tasks[f"verify:{task_name}"]["run"].splitlines()
                    if line.lstrip().startswith("python -IB ") and f"{separator} odin/cmd/noko " in line]
        self.assertEqual(len(wrappers), 1, wrappers)
        wrapper = wrappers[0]
        self.assertEqual(wrapper.count(separator), 1)
        helper = shlex.split(wrapper)[2]
        malformed = wrapper.replace(separator, "build --bad odin build", 1)
        self.assertNotEqual(malformed, wrapper)
        mode = MODES[0]
        setup = f'd="$RAVEN_RUN_DIR"\nmode={mode}\nmkdir "$d/$mode"\n'
        for line, delimiter in ((wrapper, "--"), (malformed, "--bad")):
            with self.subTest(delimiter=delimiter):
                done, tree, events, _, _ = run_shell_case(
                    task_name, setup + line + "\n", (), 0, "", 0, force_accept=False)
                output = str(tree / "run" / mode / "noko")
                build_args = ["build", "odin/cmd/noko", "-vet", "-vet-packages:main,connector_google",
                              f"-o:{mode}", f"-out:{output}"]
                args = ["-IB", helper, "build", delimiter, "odin", *build_args]
                check = dict(command="python", args=args, cwd=str(tree), kind="check")
                if delimiter == "--":
                    self.assertEqual(done.returncode, 0, (done.stdout, done.stderr, events))
                    self.assertEqual(events, [check, dict(command="odin", args=build_args, cwd=str(tree),
                                                          kind="build", output=output)])
                    self.assertEqual(done.stderr, "")
                else:
                    self.assertNotEqual(done.returncode, 0, events)
                    self.assertEqual(events, [check, dict(check, kind="unexpected")])
                    self.assertEqual(done.stderr, f"unexpected offline command: python {args!r}\n")

    def assert_traversal(self, task_name, selections, observed, expected_exit, reached, terminal):
        done, tree, events, _, streams = observed
        self.assertEqual(done.returncode, expected_exit, (done.stdout, done.stderr, events))
        self.assertFalse([e for e in events if e["kind"] == "unexpected"], events)
        self.assertNotIn("unexpected offline command", done.stdout + done.stderr)
        producers = [e for e in events if e["kind"] == "producer"]
        self.assertEqual(len(producers), reached, events)
        for index, (selection, event) in enumerate(zip(selections, producers)):
            run = tree / "run"
            cwd = Path(event["cwd"])
            if selection.fixture:
                template = re.escape(str(run / selection.fixture))
                self.assertRegex(str(cwd), "^" + template.replace("XXXXXXXX", "[A-Za-z0-9]{8}") + "$")
            else:
                self.assertEqual(cwd, tree)
            if task_name.startswith("prompt-") and selection.fixture:
                self.assertTrue(event["fixture_raven"])
            self.assertEqual(event["tmpdir"], str(cwd if selection.fixture_tmp else tree / "tmp"))
            self.assertEqual(event["home"], str(tree / "home"))
            command, *args = [arg.format(root=tree, run=run, cwd=cwd) for arg in selection.command]
            self.assertEqual(event["command"], Path(command).name)
            self.assertEqual(event["args"], args)
            if selection.label == NOTION_TEST:
                mode = Path(command).parent.name
                build = ["build", "odin/cmd/noko", "-build-mode:test", "-vet", "-vet-packages:main",
                         f"-o:{mode}", MEMORY, THREADS, f"-out:{command}"]
                self.assertEqual(event["path"], command)
                earlier = events[:events.index(event)]
                self.assertEqual([e["args"] for e in earlier if e.get("output") == command], [build])
            first, second, last, status = streams[index]
            self.assertEqual((event["index"], event["data"], event["status"]),
                             (index, first + second + last, status))
        terminal_script = TERMINAL_CALL[task_name]
        endings = [e for e in events if e["args"][1:2] == [terminal_script] or
                   e["command"] == "storage-s3"]
        self.assertEqual(len(endings), int(terminal), events)
        if terminal:
            self.assertEqual(events[-1], endings[0])

    def assert_verdicts(self, selections, observed, target, reason, canary=False):
        done, tree, events, logs, streams = observed
        routing = [event for event in events if event["kind"] in {"producer", "reader"}]
        self.assertEqual([e["kind"] for e in routing], ["producer", "reader"] * (len(routing) // 2))
        next_output = 0
        retained = set()
        diagnostics = []
        for producer, reader in zip(routing[::2], routing[1::2]):
            index = producer["index"]
            selection = selections[index]
            first, second, last, status = streams[index]
            stream = first + second + last
            if selection.peer:
                path = "scripts/test_completion.py"
                stream = stream.rstrip("\n") + "\n"
            else:
                path = str(tree / "scripts/test_completion.py")
                matches = [log for log, data in logs.items() if data == stream and
                           (log == selection.log if selection.log else re.fullmatch(r"unit\.[A-Za-z0-9]{8}", log))]
                self.assertEqual(len(matches), 1, (selection, matches))
                retained.add(matches[0])
            next_output = done.stdout.index(stream, next_output) + len(stream)
            self.assertEqual(reader["args"], ["-B", path, str(selection.count), str(status)])
            reader_in_fixture = selection.fixture and selection.log and selection.label != "native runhost"
            self.assertEqual(reader["cwd"], producer["cwd"] if reader_in_fixture else str(tree))
            self.assertEqual(reader["data"], stream)
            expected = f"test-completion: {reason}\n" if index == target and reason else ""
            self.assertEqual(reader["diagnostic"], expected)
            self.assertEqual(reader["status"], int(bool(expected)))
            if expected:
                diagnostics.append(expected)
            if index == target and (status or expected):
                self.assertIn(f"failed, complete log {tree / 'run' / matches[0]}\n", done.stderr)
                diagnostics.append(f"failed, complete log {tree / 'run' / matches[0]}\n")
        self.assertEqual(retained, {log for log in logs if not log.startswith("turns-cli-")})
        if canary:
            diagnostics.append("canary in a test log\n")
        self.assertEqual(done.stderr, "".join(diagnostics))

    def test_every_selection_owns_its_verdict(self):
        tasks = tomllib.loads((ROOT / "mise.toml").read_text())["tasks"]
        for task_name in SHELL_SELECTIONS:
            script = tasks[f"verify:{task_name}"]["run"]
            selections = tuple(task_selections(task_name))
            for target, selection in enumerate(selections):
                if selection.peer:
                    continue
                for case, text, status, reason in shell_variants(selection.count):
                    with self.subTest(task=task_name, selection=selection.label, target=target, case=case):
                        observed = run_shell_case(task_name, script, selections, target, text, status,
                                                  force_accept=case == "forced acceptance")
                        passed = case == "clean"
                        reached = len(selections) if passed else target + 1
                        self.assert_traversal(task_name, selections, observed, int(not passed), reached, passed)
                        self.assert_verdicts(selections, observed, target, reason)

    def test_receipt_canary_still_refuses_clean_report(self):
        task_name = "prompt-receipt"
        tasks = tomllib.loads((ROOT / "mise.toml").read_text())["tasks"]
        selections = tuple(task_selections(task_name))
        observed = run_shell_case(task_name, tasks[f"verify:{task_name}"]["run"], selections,
                                  0, report(7) + "canary-7f3a91\n", 0, force_accept=False)
        self.assert_traversal(task_name, selections, observed, 1, len(selections), False)
        self.assert_verdicts(selections, observed, 0, None, canary=True)


if __name__ == "__main__":
    unittest.main()
