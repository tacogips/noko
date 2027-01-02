"""Transcript controls of scripts/test_completion.py, through its command line,
and of the mise tasks that decide with it. The task scripts run as written, with
every tool replaced by a fake: no Odin, Raven or noko process starts.

usage: python -B tests/test_completion/check.py
"""
from pathlib import Path
import ast
import json
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
import tomllib
import unittest
from dataclasses import asdict, dataclass
from functools import cache

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
import check_modes

sys.path.insert(0, str(ROOT / "tests"))
import native_tests

READER = ROOT / "scripts" / "test_completion.py"
ADAPTER = ROOT / "tests" / "cli_selection_counts.py"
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
    "gdocs-read": (("googledocs", 28), ("registry", 2)),
    "gdocs-write": (("googledocs", 28), ("registry", 2)),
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
        historical = ("gdocs-historical", (("googledocs", 26),))
        for task_name, selections in (*SHELL_SELECTIONS.items(), historical):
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
STATE_LOG = "-define:ODIN_TEST_LOG_STATE_CHANGES=true"
MODES = check_modes.select(("none", "speed"))

# Independent fixture inventory. The shell double can pass the real reader
# only if its transcripts agree with the separately maintained adapter.
ROSTER_FIXTURES = {
    "guides": ("guides", (
        "table_is_sorted_and_unique every_body_has_the_form bodies_name_no_machine_or_model "
        "help_words_route skill_is_exact render_writes_front_matter render_refuses_one_byte_short "
        "root_lists_every_command_once_and_fits",
        "productivity_help_preserves_exact_families_and_suffixes",
    )),
    "main": ("main", (
        "guides_match_the_dispatch guides_name_every_registered_operation guide_branch_precedes_the_model_defaults "
        "model_help_selects_its_text model_help_names_every_route_and_source",
    )),
    "googledocs": ("connector_googledocs", (
        "routes arguments numbers unknown_commands family_matches_the_commands scan_values scan_finds_the_token "
        "reasons scan_without_memory scan_wipes_what_it_decodes messages provider_cursor_rules "
        "no_request_without_the_starting_cursor page_envelope_keeps_every_byte unsynced_download_is_named "
        "pages_build_each_url_once large_pages_are_held_once an_early_end_is_not_a_whole_upload "
        "write_routes write_arguments guards documents batch_requests a_document_is_walked_once "
        "upload_steps write_messages",
        "sheets_saved_rows_match_direct_and_registry sheets_saved_batch_formula_mode_and_receipt",
    )),
    "registry": ("connector_registry", ("shipped_table_is_valid bad_tables_grant_nothing",)),
}
CLI_TASKS = {"help-guides", "gdocs-read", "gdocs-write"}


def roster_groups(key):
    package, groups = ROSTER_FIXTURES[key]
    return tuple(tuple(f"{package}.{name}" for name in group.split()) for group in groups)


def state_line(index, name, state):
    return f"[INFO ] --- [2027-01-01 01:35:13] Test #{index} {name} changed state to {state}.\n"


def states(names):
    return "".join(state_line(index, name, state) for index, name in enumerate(names)
                   for state in ("Running", "Successful"))


class CLISelectionTranscripts(unittest.TestCase):
    def verdict(self, key, count, output, status=0):
        data = output.encode("utf-8") if isinstance(output, str) else output
        return subprocess.run([sys.executable, "-B", str(ADAPTER), key, str(count), str(status)],
                              input=data, capture_output=True)

    def test_frozen_groups_accept_clean_permutations(self):
        for key, sizes in (("guides", (8, 1)), ("main", (5,)), ("googledocs", (26, 2)), ("registry", (2,))):
            groups = roster_groups(key)
            self.assertEqual(tuple(map(len, groups)), sizes)
            names = sum(groups, ())
            native_tests.controls(names)
            native_tests.clean_controls(names)
            count = sum(sizes)
            reverse = tuple(reversed(names))
            interleaved = ("".join(state_line(i, name, "Running") for i, name in enumerate(names))
                           + "".join(state_line(i, names[i], "Successful") for i in reversed(range(count))))
            for output in (states(names) + report(count), states(reverse) + report(count),
                           (interleaved + report(count)).replace("[INFO ]", "\x1b[32m[INFO ]\x1b[0m")
                           .replace("\n", "\r\n")):
                with self.subTest(key=key, output=output):
                    result = self.verdict(key, count, output)
                    self.assertEqual((result.returncode, result.stderr), (0, b""))

    def test_count_cannot_replace_a_frozen_member(self):
        for key in ROSTER_FIXTURES:
            groups = roster_groups(key)
            names = sum(groups, ())
            count = len(names)
            cases = {
                f"equal-count substitute in group {i}": (names[:names.index(group[0])]
                                                          + (group[0].split(".")[0] + ".substitute",)
                                                          + names[names.index(group[0]) + 1:])
                for i, group in enumerate(groups)
            }
            if len(groups) == 2:
                cases["duplicate across groups"] = (*names[:-1], names[0])
            for label, changed in cases.items():
                with self.subTest(key=key, case=label):
                    output = states(changed) + report(count)
                    self.assertEqual(run(output, count, 0), 0)
                    result = self.verdict(key, count, output)
                    self.assertEqual(result.returncode, 1)
                    self.assertIn(b"did not run exactly", result.stderr)
            if len(groups) == 2:
                old = len(groups[0])
                output = states(groups[0]) + report(old)
                self.assertEqual(run(output, old, 0), 0)
                self.assertIn(f"finished {old} tests, expected {count}".encode(),
                              invoke(output, count, 0).stderr)
                result = self.verdict(key, count, output)
                self.assertEqual(result.returncode, 1)
                self.assertIn(f"finished ['{old}']".encode(), result.stderr)

    def test_complete_paired_transitions_are_required(self):
        for key in ROSTER_FIXTURES:
            names = sum(roster_groups(key), ())
            count = len(names)
            start = state_line(0, names[0], "Running")
            end = state_line(0, names[0], "Successful")
            rest = states(names).removeprefix(start + end)
            body, summary = start + end + rest, report(count)
            cases = {
                "unlisted start alone": (state_line(count, "other.test", "Running") + body + summary,
                                         b"unexpected runner name"),
                "missing start": (end + rest + summary, b"unexpected runner transition"),
                "extra start": (start + body + summary, b"unexpected runner transition"),
                "wrong terminal ID": (start + end.replace("#0 ", "#99 ", 1) + rest + summary,
                                      b"unexpected runner transition"),
                "reused ID": (start + end + rest.replace("#1 ", "#0 ", 2) + summary,
                              b"unexpected runner transition"),
                "reversed order": (end + start + rest + summary, b"unexpected runner transition"),
                "unfinished at summary": (start + rest + summary + end, b"summary without exactly"),
                "unknown state": (body + state_line(0, names[0], "Skipped") + summary,
                                  b"unexpected runner transition"),
                "post-summary event": (body + summary + start, b"malformed or late"),
                "quoted terminal": (start + '"' + end.rstrip("\n") + '"\n' + rest + summary,
                                    b"malformed or late"),
                "partial marker": (body + "unexpected changed state to\n" + summary, b"malformed or late"),
                "malformed ID": (start.replace("#0 ", "#X ", 1) + end + rest + summary, b"malformed or late"),
            }
            for label, (output, diagnostic) in cases.items():
                with self.subTest(key=key, case=label):
                    self.assertEqual(run(output, count, 0), 0)
                    native_tests.clean(names, 0, output)
                    result = self.verdict(key, count, output)
                    self.assertEqual(result.returncode, 1)
                    self.assertIn(diagnostic, result.stderr)
            for output in (body.replace(end, "", 1) + summary, body + end + summary,
                           body.replace(end, end.replace("Successful", "Failed"), 1) + summary):
                self.assertEqual(run(output, count, 0), 0)
                result = self.verdict(key, count, output)
                self.assertEqual(result.returncode, 1)
                self.assertIn(b"did not run exactly", result.stderr)

    def test_argument_and_byte_boundaries(self):
        key, count = "registry", 2
        output = states(roster_groups(key)[0]) + report(count)
        for bad_key, bad_count, bad_status in (
            ("other", 2, 0), (key, "02", 0), (key, "２", 0), (key, 2, "00"),
            (key, 2, -1), (key, 2, 256), (key, " 2", 0),
        ):
            result = self.verdict(bad_key, bad_count, output, bad_status)
            self.assertEqual(result.returncode, 2)
            self.assertTrue(result.stderr.startswith(b"usage: "))
        self.assertIn(b"registry count 1, expected 2", self.verdict(key, 1, output).stderr)
        for incomplete in (output.rstrip("\n"), output + "\0\n", output.encode() + b"\xff\n"):
            result = self.verdict(key, count, incomplete)
            self.assertEqual(result.returncode, 1)
            self.assertTrue(result.stderr.startswith(b"cli-selection-counts: "))
        self.assertEqual(self.verdict(key, count, output, 255).returncode, 1)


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
    roster: str = ""
    unread: bool = False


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
    if task_name == "help-guides":
        names = ",".join(roster_groups("main")[0])
        for mode in MODES:
            flags = ("-vet", MEMORY, THREADS, STATE_LOG)
            yield Selection("guides", 9, ("odin", "test", "odin/guides", f"-o:{mode}",
                                          f"-out:{{run}}/guides-{mode}", *flags), roster="guides")
            yield Selection("main", 5, ("odin", "test", "odin/cmd/noko", "-vet-packages:main",
                                        f"-o:{mode}", f"-define:ODIN_TEST_NAMES={names}",
                                        f"-out:{{run}}/noko-help-{mode}", *flags), roster="main")
        yield Selection("flowgraph", 1, ("odin", "test", "odin/flowgraph", "-vet", "-o:none",
                                          MEMORY, THREADS, "-out:{run}/flowgraph"), unread=True)
        return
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
            roster = label if task_name in CLI_TASKS else ""
            if roster:
                flags += (STATE_LOG,)
            yield Selection(label, count, ("odin", "test", package, *flags, f"-out:{output}"),
                            fixture, bool(fixture), roster=roster)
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
    "help-guides": "tests/help_guides/check.py",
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

FORMAL = ("python", "-B", "scripts/migration/formal.py")
RAVEN = ".raven/raven"
CONNECTORS = "odin/connectors"
GROUP_PROOFS = {
    "verify:connector-base": (("proof", f"{CONNECTORS}/transport/proofs/Hop.lean"),),
    "verify:notion-write": (("proof", f"{CONNECTORS}/notion/proofs/Publish.lean"),),
}
GMAIL_PROOF = f"{CONNECTORS}/gmailwrite/proofs/Upload.lean"
GMAIL_THEOREMS = ("unsure_latched lost_is_unsure refused_is_certain offset_grows offset_inside "
                  "requests_bounded stalls_bounded admit_bounded run_refused_certain").split()
HOLES = "sorry|admit|native_decide|unsafe|partial|^axiom"
ADAPTER_IMPORT = r'^[[:space:]]*import[[:space:]].*"(\.\./)+adapter"'
CANARY = "canary-(7f3a91|2b9d40)"
OFFLINE_ERROR_LINE = "error: offline mutant fixture\n"
VECTOR_ROWS = {"gmail-write": 352, "prompt-receipt": 280, "prompt-turns": 3466}


@dataclass(frozen=True)
class PromptProof:
    proof: str
    template: str
    model: str
    runner: str
    vectors: str
    args: tuple
    original: str
    mutation: str


PROMPTS = {
    "prompt-receipt": PromptProof(
        "odin/runstore/proofs/PromptReceipt.lean", "odin/runstore/proofs/PromptVectors.lean.in",
        "odin/runhost/prompt_receipt.qnt", "odin/runhost/prompt_replay", "odin/runstore/prompt_vectors",
        (), "decide (renewal ≤ ceiling)", "decide (renewal ≤ ceiling + 1)",
    ),
    "prompt-turns": PromptProof(
        "odin/runhost/proofs/PromptTurns.lean", "odin/runhost/proofs/PromptTurnsVectors.lean.in",
        "odin/runhost/prompt_turns.qnt", "odin/runhost/prompt_turns_replay", "odin/runhost/prompt_turns_replay",
        ("vectors",), "o.evidence == cleanEvidence", "(o.evidence == cleanEvidence || o.evidence == 511)",
    ),
}
SINGLE_PROOFS = {
    "connector-base": ("quint", "check", f"{CONNECTORS}/auth/refresh.qnt"),
    "google-auth": ("quint", "check", f"{CONNECTORS}/google/signin.qnt"),
    "web-fetch": ("lean", "prove", f"{CONNECTORS}/transport/proofs/Address.lean"),
    "calendar": ("quint", "check", f"{CONNECTORS}/calendar/change.qnt"),
    "gmail-write": ("lean", "prove", GMAIL_PROOF),
}
PROOF_TASKS = (*SINGLE_PROOFS, "notion-write", *PROMPTS)


@dataclass(frozen=True)
class Route:
    argv: tuple
    lean_src: str | None = None
    runner: str | None = None
    reply: str = "ok"


def proof_routes(task, tree):
    routes = []
    gate = f"verify:{task}"
    if gate in GROUP_PROOFS:
        routes.append(Route((*FORMAL, "group", gate)))
    if task in SINGLE_PROOFS:
        routes.append(Route((*FORMAL, RAVEN, *SINGLE_PROOFS[task])))
    if task == "gmail-write":
        routes.append(Route((*FORMAL, "--stdout", "lean", "--run", GMAIL_PROOF), reply=task))
    if task in PROMPTS:
        prompt = PROMPTS[task]
        work = tree / "run"
        name = Path(prompt.proof).name
        routes.extend((
            Route((*FORMAL, RAVEN, "lean", "prove", prompt.proof), lean_src=str(tree)),
            Route((*FORMAL, RAVEN, "lean", "prove", str(work / "lean-control" / name)),
                  lean_src=str(work / "lean-control")),
            Route((*FORMAL, RAVEN, "lean", "prove", str(work / "lean-mutant" / name)),
                  lean_src=str(work / "lean-mutant"), reply="mutant"),
            Route((*FORMAL, "--input", prompt.proof, "--input", prompt.template,
                   str(tree / "lean/.mise-bins/lean"), str(work / "vectors/Vectors.lean")), reply=task),
            Route((*FORMAL, RAVEN, "quint", "check", prompt.model)),
            Route((*FORMAL, RAVEN, "quint", "test", prompt.model, "safe", "1000", "60", "12345"),
                  runner=prompt.runner),
        ))
    return tuple(routes)


@cache
def artifact_wrapper():
    tasks = tomllib.loads((ROOT / "mise.toml").read_text())["tasks"]
    separator = "build -- odin build"
    wrappers = [line.strip() for line in tasks["verify:google-auth"]["run"].splitlines()
                if line.lstrip().startswith("python -IB ") and f"{separator} odin/cmd/noko " in line]
    if len(wrappers) != 1 or wrappers[0].count(separator) != 1:
        raise AssertionError(f"expected one Google Auth build wrapper: {wrappers!r}")
    return wrappers[0], shlex.split(wrappers[0])[2]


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
task = config["task"]


def record(**event):
    with journal.open("a") as out:
        print(json.dumps(dict(command=name, args=args, cwd=str(cwd), **event)), file=out)


def unexpected():
    record(kind="unexpected")
    sys.exit(f"unexpected offline command: {name} {args!r}")


def emit_grid(reply):
    prefix = "vector" if reply == "gmail-write" else "V"
    for i in range(config["vector_rows"]):
        print(f"{prefix} {i}")


def expect_product(path, expected):
    if not path.is_file() or path.read_bytes() != expected:
        record(kind="invalid_product", product=str(path))
        sys.exit(f"invalid offline product: {path}")


def private_formal_environment():
    return (invoked == str(tree / "bin/python") and cwd == tree
            and all(os.environ.get(k) == v for k, v in config["formal_env"].items()))


def formal():
    lean_src = os.environ.get("RAVEN_LEAN_SRC")
    runner = os.environ.get("RAVEN_RUNNER")
    routes = [r for r in config["routes"]
              if r["argv"] == [name, *args] and r["lean_src"] == lean_src and r["runner"] == runner]
    if len(routes) != 1 or not private_formal_environment():
        unexpected()
    reply = routes[0]["reply"]
    if config["prompt"]:
        proof = config["prompt"]
        source = tree / proof["proof"]
        original = bytes.fromhex(proof["bytes"])
        expect_product(source, original)
        if lean_src and Path(lean_src) != tree:
            expected = original
            if reply == "mutant":
                old, new = proof["original"].encode(), proof["mutation"].encode()
                if original.count(old) != 1:
                    sys.exit("expected one offline mutation site")
                expected = original.replace(old, new, 1)
            expect_product(Path(lean_src) / source.name, expected)
        if reply == task:
            expect_product(run / "vectors/Vectors.lean", original + bytes.fromhex(proof["template_bytes"]))
    status, diagnostic = (1, "error: offline mutant fixture\n") if reply == "mutant" else (0, "")
    record(kind="proof_wrapper", argv=[name, *args], lean_src=lean_src, runner=runner,
           reply=reply, status=status)
    if reply == task:
        emit_grid(reply)
    sys.stderr.write(diagnostic)
    sys.exit(status)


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
    if task == "gdocs-write" and script == "scripts/migration/formal.py":
        inner = ["lean", "prove", "odin/connectors/googledocs/proofs/Upload.lean"]
        if (not private_formal_environment()
                or "RAVEN_LEAN_SRC" in os.environ or "RAVEN_RUNNER" in os.environ
                or args != ["-B", script, ".raven/raven", *inner] or inner not in config["raven_calls"]):
            unexpected()
        record(kind="proof_wrapper")
        sys.exit(0)
    if ("scripts/migration/formal.py" in args
            or args[2:3] in [[".raven/raven"], ["group"], ["--input"], ["--stdout"]]):
        formal()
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
    if script == str(tree / "tests/cli_selection_counts.py"):
        producers = [e for e in map(json.loads, journal.read_text().splitlines()) if e["kind"] == "producer"]
        if not producers or name != "python3" or cwd != tree:
            unexpected()
        row = producers[-1]
        key, count = config["rosters"][row["index"]]
        if not key or args != ["-B", script, key, str(count), str(row["status"])]:
            unexpected()
        data = sys.stdin.buffer.read()
        result = subprocess.run([sys.executable, *args], input=data, capture_output=True)
        sys.stdout.buffer.write(result.stdout)
        status, diagnostic = result.returncode, result.stderr
        if row["index"] == config["force_adapter"] and status == 0:
            status, diagnostic = 1, b"forced roster rejection\n"
        record(kind="adapter", data=data.decode(), status=status, real_status=result.returncode,
               diagnostic=diagnostic.decode())
        sys.stderr.buffer.write(diagnostic)
        sys.exit(status)
    record(kind="check")
    if script == "tests/help_guides/check.py":
        if task != "help-guides" or name != "python" or args not in (
            ["-B", script, "source"],
            ["-B", script, "run", config["check_noko"], str(run / "run")],
            ["-B", script, "controls", str(run / "controls")],
        ):
            unexpected()
        sys.exit(0)
    if script == "scripts/noko_artifact.py" and args[:6] == ["-IB", script, "build", "--", "odin", "build"]:
        os.execv(str(tree / "bin/odin"), args[4:])
    if args[0] != "-B":
        unexpected()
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

if name == "grep" and task == "gdocs-write":
    if args != ["-nwE", "sorry|admit|native_decide|unsafe|partial|^axiom",
                "odin/connectors/googledocs/proofs/Upload.lean"]:
        unexpected()
    record(kind="proof_scan")
    os.execv("/usr/bin/grep", ["grep", *args])

if name in {"raven", "lean", "quint", "lake"}:
    unexpected()

if name in {"grep", "cmp", "wc"}:
    if cwd != tree or [name, *args] not in config["predicates"]:
        unexpected()
    status = subprocess.run([f"/usr/bin/{name}", *args]).returncode
    record(kind="predicate", status=status)
    sys.exit(status)

if name == "storage-s3" and task == "storage-soko" and not args:
    record(kind="check")
    sys.exit(0)

if name == "mise" and task in {"prompt-receipt", "prompt-turns"} and args == ["where", "github:leanprover/lean4"]:
    record(kind="lookup")
    print(tree / "lean")
    sys.exit(0)

if [invoked, *args] in config["native_vectors"] and cwd == tree:
    record(kind="vectors", path=invoked)
    emit_grid(task)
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


# Top-level scan inputs at the reviewed revision. A partial sparse checkout
# must fail before entering any shell predicate.
SCAN_NAMES = {
    "odin/runprogress/*.odin": """
        access_test admission admission_test attempt_watch_budget attempt_watch_budget_test
        attempt_watch_ingress attempt_watch_policy evidence job_outcome_test outcome policy replace
        runprogress_test
    """,
    "odin/runstore/*.odin": """
        acl_darwin acl_test acquire_darwin acquire_test append_darwin attempt_watch_append_darwin
        attempt_watch_codec attempt_watch_codec_test attempt_watch_delta
        attempt_watch_inspect_darwin attempt_watch_manifest attempt_watch_replay_darwin
        barrier_darwin barrier_test binding_darwin binding_test candidate candidate_test
        cleanup_pending_darwin cleanup_pending_test codec codec_test command_test committed_darwin
        committed_replay_darwin committed_test contract_matrix_test create_darwin
        create_driver_darwin create_test cursor_public cuts_test data_replay_test derived_test
        dynamic_test existing_lock_test family_codec family_cursor family_darwin family_disk_test
        family_rebuild_darwin family_stream_darwin fanout_reverse_test frame_block frame_block_test
        image inspect_darwin inspect_test io_darwin io_test local_darwin lock_darwin lock_test
        metadata metadata_test monitor monitor_pair monitor_pair_test monitor_pair_timed_test
        monitor_replace_test monitor_tag_test monitor_test monitor_time_test name_darwin name_test
        open_image_darwin open_image_test open_lock_darwin open_run_darwin oversized_public_test
        owner_bound_darwin owner_release_darwin owner_release_test ownership ownership_test
        pending_darwin pending_test prepare_pending_darwin prepare_pending_test probe_darwin
        prompt_receipt prompt_receipt_test prompt_refusal_test prompt_store_darwin rebuild_darwin
        reconcile_darwin reconcile_test record_codec recover_darwin recovery recovery_test
        release_probe replay replay_stream_darwin replay_test reserve_darwin reserve_test
        resolve_darwin review_codec review_codec_test review_findings review_skip_test
        review_store_darwin review_store_test review_target_codec_test review_target_golden_test
        review_target_store_test selected_darwin selected_test stage_append_darwin
        stage_append_test stage_coverage_test stage_initial_darwin stage_initial_failure_test
        stage_initial_test stat_darwin stat_test storage_darwin storage_test stream_darwin
        stream_test types validate_append validate_append_test verified_prefix_darwin_test
        verified_tail_test wait wait_test window_darwin window_image window_image_test
        window_store_test
    """,
    "odin/pkgstore/local/*.odin": """
        commit_darwin durability_darwin_test faults_darwin_test fs_darwin local_darwin_test
        lock_darwin memory_darwin moves_darwin_test release_darwin release_darwin_test run_darwin
        services_darwin source_darwin sqlite_darwin sync_darwin types_darwin verbs_darwin
        visible_darwin
    """,
}


def source_paths(root, pattern):
    paths = sorted(root.glob(pattern))
    if not paths:
        raise AssertionError(f"missing offline source: {pattern}")
    expected = {pattern}
    if pattern in SCAN_NAMES:
        directory = Path(pattern).parent
        expected = {str(directory / f"{name}.odin") for name in SCAN_NAMES[pattern].split()}
    actual = {str(path.relative_to(root)) for path in paths if path.is_file() and not path.is_symlink()}
    if actual != expected:
        raise AssertionError(f"incomplete offline source inventory for {pattern}: "
                             f"missing={sorted(expected - actual)}, extra={sorted(actual - expected)}")
    return paths


def stage_sources(root, tree, patterns, edits):
    edited = set()
    for pattern in patterns:
        for source in source_paths(root, pattern):
            relative = str(source.relative_to(root))
            dest = tree / relative
            dest.parent.mkdir(parents=True, exist_ok=True)
            data = source.read_bytes()
            if relative in edits:
                old, new = edits[relative]
                data = replace_once(data, old, new)
                edited.add(relative)
            dest.write_bytes(data)
        source_paths(tree, pattern)
    if edited != edits.keys():
        raise AssertionError(f"unapplied offline source edits: {sorted(edits.keys() - edited)}")


def replace_once(text, old, new):
    if text.count(old) != 1 or old == new:
        raise AssertionError(f"expected exactly one replacement of {old!r}")
    return text.replace(old, new, 1)


def log_names(task, tree):
    return sorted(str(tree / "run" / row.log) for row in task_selections(task))


def predicate_calls(task, tree):
    run = tree / "run"
    if task == "web-fetch":
        return [("grep", "-nwE", HOLES, SINGLE_PROOFS[task][-1])]
    if task == "gmail-write":
        return [("grep", "-Enw", "sorry|admit|axiom|native_decide|partial|unsafe", GMAIL_PROOF),
                *(("grep", "-q", f"^theorem {name}", GMAIL_PROOF) for name in GMAIL_THEOREMS),
                *(call for mode in MODES for call in
                  (("wc", "-l"), ("cmp", run / "lean.txt", run / mode / "odin.txt")))]
    if task not in PROMPTS:
        return []
    proof = PROMPTS[task].proof
    vectors = run / "vectors"
    common = [
        ("cmp", "-s", proof, run / "lean-mutant" / Path(proof).name),
        ("grep", "-Eq", r"error:|error\(", run / "lean-mutant.log"),
        ("grep", "^V ", vectors / "lean.log"),
        ("grep", "-c", "^V ", vectors / "odin.txt"),
        ("cmp", vectors / "lean.txt", vectors / "odin.txt"),
    ]
    if task == "prompt-receipt":
        sources = sorted(f"odin/runstore/{name}.odin" for name in SCAN_NAMES["odin/runstore/*.odin"].split())
        return [("grep", "-Eq", ADAPTER_IMPORT, "odin/runhost/prompt_host_darwin.odin"),
                ("grep", "-En", ADAPTER_IMPORT, *sources), *common,
                ("grep", "-Eq", CANARY, run / "canary.control"),
                ("grep", "-E", CANARY, *log_names(task, tree))]
    return [("grep", "-v", r"_test\.odin"), *common,
            *(("grep", "-Eq", "^prompt turns: scenarios=12 checked=[0-9]+ failures=0 ",
               run / f"turns-cli-{mode}.log") for mode in MODES)]


class CaseLogs(dict):
    """Keep unit logs and other products independently after the fixture exits."""

    def __init__(self, logs, products):
        super().__init__(logs)
        self.products = products


def run_shell_case(task_name, script, selections, target, text, status, force_accept, *,
                   force_adapter=False, source_edits=None, double_edit=None):
    with tempfile.TemporaryDirectory(prefix="shell-") as scratch:
        tree = Path(scratch).resolve()
        stage_sources(ROOT, tree, (
            "scripts/check-modes.sh", "scripts/test_completion.py",
            *(("tests/cli_selection_counts.py", "tests/native_tests.py") if task_name in CLI_TASKS else ()),
            *SCANNED_SOURCES.get(task_name, ()),
        ), source_edits or {})
        for path in ("home", "tmp", "run", "bin", ".raven", "lean/.mise-bins", "lean/bin"):
            (tree / path).mkdir(parents=True, exist_ok=True)
        double = tree / "double"
        fake(double, 'exec "$SHELL_TEST_PYTHON" -B "$SHELL_TEST_TREE/double.py" "$0" "$@"\n')
        (tree / "double.py").write_text(replace_once(SHELL_DOUBLE, *double_edit) if double_edit else SHELL_DOUBLE)
        for path in ("bin/odin", "bin/python", "bin/python3", "bin/lean", "bin/mise",
                     "bin/storage-s3", "bin/quint", "bin/raven", "bin/lake", ".raven/raven",
                     "lean/.mise-bins/lean", "lean/bin/lean"):
            (tree / path).symlink_to(double)
        if task_name == "gdocs-write":
            (tree / "bin/grep").symlink_to(double)
        predicates = predicate_calls(task_name, tree)
        for command in sorted({call[0] for call in predicates}):
            (tree / "bin" / command).symlink_to(double)
        fake(tree / "tests/storage_soko/s3/check.sh", 'exec "$SHELL_TEST_TREE/bin/storage-s3"\n')
        fake(tree / check_modes.noko().relative_to(ROOT), "exit 96\n")

        streams = []
        for index, selection in enumerate(selections):
            output = ONE if selection.count == 1 else report(selection.count)
            if index == target:
                output = text
            if selection.roster:
                output = states(sum(roster_groups(selection.roster), ())) + output
            streams.append((f"stdout {index} before\n", f"stderr {index} before\n",
                            output + f"stdout {index} after\n\n\n", status if index == target else 0))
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
        prompt = None
        native_vectors = []
        if task_name in PROMPTS:
            spec = PROMPTS[task_name]
            prompt = dict(asdict(spec), bytes=(tree / spec.proof).read_bytes().hex(),
                          template_bytes=(tree / spec.template).read_bytes().hex())
            native_vectors = [[str(tree / "run/vectors/odin-vectors"), *spec.args]]
        if task_name == "gmail-write":
            native_vectors = [[str(tree / "run" / mode / "vectors")] for mode in MODES]
        (tree / "config").write_text(json.dumps(dict(
            task=task_name, streams=streams, force_accept=force_accept,
            force_adapter=target if force_adapter else None,
            rosters=[(row.roster, row.count) for row in selections],
            check_noko=str(check_modes.noko().relative_to(ROOT)), python_checks=PYTHON_CHECKS,
            build_outputs=BUILD_OUTPUTS, raven_calls=RAVEN_CALLS, prompt=prompt,
            routes=[asdict(route) for route in proof_routes(task_name, tree)],
            formal_env={key: env.get(key) for key in ("RAVEN_RUN_DIR", "HOME", "TMPDIR", "TMP", "TEMP",
                                                      check_modes.VARIABLE)},
            predicates=[list(map(str, call)) for call in predicates],
            native_vectors=native_vectors, vector_rows=VECTOR_ROWS.get(task_name),
        )))
        process = subprocess.run(["/bin/sh", "-e", "-c", script], cwd=tree, env=env,
                                 capture_output=True, timeout=90)
        done = subprocess.CompletedProcess(process.args, process.returncode,
                                           process.stdout.decode(), process.stderr.decode())
        journal = tree / "events"
        events = [json.loads(line) for line in journal.read_text().splitlines()] if journal.exists() else []
        logs = {str(path.relative_to(tree / "run")): path.read_bytes().decode()
                for pattern in ("unit.*", "receipt-*.log", "turns-*.log")
                for path in (tree / "run").glob(pattern)}
        products = {str(path.relative_to(tree / "run")): path.read_bytes()
                    for pattern in ("lean-*/*.lean", "lean-mutant.log", "vectors/*", "*/odin.txt",
                                    "lean.txt", "canary.control")
                    for path in (tree / "run").glob(pattern) if path.is_file() and not path.is_symlink()}
        return done, tree, events, CaseLogs(logs, products), streams


# Each token after the package is an ordered --require (+) or --forbid (-).
# A colon denotes a connector package.
PROOF_DEPS = {
    "connector-base": (
        ":secret -:auth -:transport -vendor -odin/cmd",
        ":registry -:auth -:transport -:gmail -vendor -odin/cmd",
        ":transport +:secret +vendor/odin-http-client -:auth -:registry -vendor/miko -vendor/raven -odin/cmd",
        ":auth +:secret -:transport -:registry -vendor -odin/cmd",
        ":gmail +:transport +:registry -:auth -odin/cmd",
    ),
    "google-auth": (
        ":google +:auth +:transport +:secret -:registry -:gmail -odin/approot -odin/cmd -vendor/miko -vendor/raven",
        ":registry -:google -:auth -:transport -vendor",
        "odin/cmd/noko +:google",
    ),
    "web-fetch": (
        ":web +:transport +:registry -:auth -:gmail -odin/cmd -vendor/miko -vendor/raven",
        ":registry -:transport -vendor -odin/cmd",
    ),
    "notion-write": (
        ":notion +:auth +:transport +:secret -:google -:gmail -:web -odin/approot -odin/cmd -vendor/miko -vendor/raven",
    ),
    "calendar": (
        ":calendar +:google +:registry +:transport -:gmail -:web -odin/approot -odin/cmd -vendor/miko -vendor/raven",
        ":registry -:calendar -:google -:transport -vendor -odin/cmd",
        "odin/cmd/noko +:calendar",
    ),
    "gmail-write": (
        ":gmailwrite +:gmail +:transport +:registry -:auth -:google -odin/approot -odin/cmd -vendor/miko -vendor/raven",
        ":gmail -:gmailwrite -:auth -odin/cmd",
        ":gmailcli +:gmailwrite -odin/approot -odin/cmd",
        "odin/cmd/noko +:gmailwrite",
    ),
    "prompt-receipt": (
        "odin/runstore +odin/runstate +odin/flowcore -odin/flowrun -odin/adapter -odin/runhost "
        "-odin/recovery -odin/runprogress -odin/cmd",
        "odin/runhost/prompt_replay +odin/runhost +vendor/raven/quint-odin -odin/cmd",
        "tests/prompt_receipt +odin/runhost +odin/runstore -odin/cmd -vendor/raven",
    ),
    "prompt-turns": (
        "odin/runhost +odin/agentpolicy +odin/flowrun +odin/runstore -odin/cmd -vendor/raven",
        "odin/agentpolicy -odin/runhost -odin/runstore -odin/cmd",
        "odin/runprogress +odin/flowrun -odin/runhost -odin/runstore -odin/cmd",
        "odin/runhost/prompt_turns_replay +odin/runhost +vendor/raven/quint-odin -odin/cmd",
    ),
}


def expected_proof_journal(task, tree, reached, terminal, *, canary=False):
    """The reviewed sequence through the selected reader or terminal check."""
    run = tree / "run"
    routes = iter(proof_routes(task, tree))
    predicates = iter(predicate_calls(task, tree))
    events = []

    def append(kind, command, *args, **fields):
        events.append(dict(kind=kind, command=command, args=list(map(str, args)), cwd=str(tree), **fields))

    def check(script, *args):
        append("check", "python", "-B", script, *args)

    def deps(row):
        package, *edges = row.replace(":", f"{CONNECTORS}/").split()
        args = [arg for edge in edges for arg in ("--require" if edge[0] == "+" else "--forbid", edge[1:])]
        check(".agents/skills/odin-package-design/scripts/deps.py", package, *args)

    def formal():
        route = next(routes)
        append("proof_wrapper", route.argv[0], *route.argv[1:], argv=list(route.argv),
               lean_src=route.lean_src, runner=route.runner, reply=route.reply, status=int(route.reply == "mutant"))

    def predicate(status):
        tool, *args = next(predicates)
        append("predicate", tool, *args, status=status)

    def build(package, output, *flags, wrapped=False):
        args = ("build", package, *flags, f"-out:{output}")
        if wrapped:
            append("check", "python", "-IB", artifact_wrapper()[1], "build", "--", "odin", *args)
        append("build", "odin", *args, output=str(output))

    def vectors(output, *args):
        append("vectors", output.name, *args, path=str(output))

    edges = PROOF_DEPS[task]
    if task == "prompt-receipt":
        deps(edges[0])
        predicate(0)
        predicate(1)
        edges = edges[1:]
    if task == "prompt-turns":
        deps(edges[0])
        deps(edges[1])
        predicate(0)
        edges = edges[2:]
    for row in edges:
        deps(row)

    if task in {"google-auth", "calendar"}:
        formal()
        package, suite = (("google", "google_auth") if task == "google-auth" else ("calendar", "calendar"))
        build(f"{CONNECTORS}/{package}/replay", run / "replay", "-vet", "-o:none")
        check(f"tests/{suite}/check.py", "model", run / "replay", run / "model")
    elif task == "web-fetch":
        predicate(1)
        formal()
        build("tests/web_fetch/vectors", run / "vectors", "-vet", "-o:none")
        check("tests/web_fetch/check.py", "proofs", run / "vectors", run / "proofs")
    elif task == "notion-write":
        formal()
        build("tests/notion_write/vectors", run / "vectors", *check_modes.plain(), "-vet")
        check("tests/notion_write/cases.py", "proofs", run / "vectors")
    elif task == "gmail-write":
        formal()
        predicate(1)
        for _ in GMAIL_THEOREMS:
            predicate(0)
        formal()
    elif task in PROMPTS:
        prompt = PROMPTS[task]
        formal()
        predicate(1)
        formal()
        formal()
        predicate(0)
        append("lookup", "mise", "where", "github:leanprover/lean4")
        formal()
        predicate(0)
        output = run / "vectors/odin-vectors"
        build(prompt.vectors, output, "-vet", check_modes.tool())
        vectors(output, *prompt.args)
        predicate(0)
        predicate(0)
        if task == "prompt-receipt":
            check("tests/prompt_receipt/private_check.py", run)

    selections = tuple(task_selections(task))
    mode_size = len(SHELL_SELECTIONS[task])
    for index, row in enumerate(selections[:reached]):
        mode = MODES[0] if task == "web-fetch" else MODES[min(index // mode_size, len(MODES) - 1)]
        # Connector-base has four rows per mode and a final canceller. Its
        # mode is already pinned by assert_traversal and has no in-loop builds.
        output = run / mode
        if task == "gmail-write" and index % mode_size == 0:
            build("tests/gmail_write/vectors", output / "vectors", "-vet", f"-o:{mode}")
            vectors(output / "vectors")
            predicate(0)
            predicate(0)
        if row.label == NOTION_TEST:
            build("odin/cmd/noko", output / "notion-cmd-tests", "-build-mode:test", "-vet",
                  "-vet-packages:main", f"-o:{mode}", MEMORY, THREADS)
        events.extend((dict(kind="producer", command=Path(row.command[0]).name),
                       dict(kind="reader", command="python3")))
        if index + 1 == reached and not (terminal or canary):
            return events
        if (index + 1) % mode_size:
            continue
        if task in {"google-auth", "calendar", "gmail-write"}:
            suite, driver, vet = {
                "google-auth": ("google_auth", "google_auth", "connector_google"),
                "calendar": ("calendar", "calendar", "connector_calendar"),
                "gmail-write": ("gmail_write", "gmail_read", "connector_gmailcli,connector_gmailwrite,gmail"),
            }[task]
            build(f"tests/{driver}/driver", output / "driver", "-vet", f"-o:{mode}")
            build("odin/cmd/noko", output / "noko", "-vet", f"-vet-packages:main,{vet}", f"-o:{mode}", wrapped=True)
            check(f"tests/{suite}/check.py", "run", output / "driver", output / "noko", output / "run")
        elif task == "notion-write":
            build("tests/notion_read/driver", output / "driver", "-vet", f"-o:{mode}")
            check("tests/notion_write/cases.py", "run", output / "driver",
                  tree / check_modes.noko().relative_to(ROOT), output / "run")
        elif task == "prompt-turns":
            noko = run / f"noko-turns-{mode}"
            build("odin/cmd/noko", noko, "-vet", "-vet-packages:main,flowrun,runhost", f"-o:{mode}", wrapped=True)
            check("tests/prompt_turns/check.py", noko, run)
            predicate(0)

    if task == "connector-base":
        formal()
        formal()
        build("tests/connector_base/vectors", run / "vectors", *check_modes.plain(), "-vet")
        build(f"{CONNECTORS}/auth/replay", run / "replay", *check_modes.plain(), "-vet")
        build("tests/connector_base/driver", run / "driver-debug", "-vet", "-debug")
        if check_modes.release():
            build("tests/connector_base/driver", run / "driver-speed", "-vet", "-o:speed")
        build("odin/cmd/noko", run / "noko", "-vet", "-debug")
        check("tests/connector_base/check.py", "proofs", run / "vectors", run / "replay", run / "proofs")
        check("tests/connector_base/check.py", "run", run / "driver-debug", run / "noko", run / "run-debug")
        if check_modes.release():
            check("tests/connector_base/check.py", "run", run / "driver-speed", run / "noko", run / "run-speed")
    elif task == "web-fetch":
        build("tests/web_fetch/fuzz", run / "fuzz", "-vet", "-o:none")
        check("tests/web_fetch/check.py", "fuzz", run / "fuzz")
        build("tests/web_fetch/driver", run / "driver", "-vet", "-o:none")
        build("odin/cmd/noko", run / "noko", "-vet", "-vet-packages:main,connector_web", "-o:none")
        check("tests/web_fetch/check.py", "run", run / "driver", run / "noko", run / "run")
    if task == "prompt-receipt":
        predicate(0)
        predicate(int(not canary))
        if canary:
            return events
    if task in PROMPTS:
        formal()
        formal()
        check(TERMINAL_CALL[task], run)
    else:
        check(TERMINAL_CALL[task], run / "mutants")
    return events


class ShellTaskBodies(unittest.TestCase):
    def test_wrapped_build_routes_only_the_exact_prefix(self):
        task_name = "google-auth"
        wrapper, helper = artifact_wrapper()
        separator = "build -- odin build"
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
        if task_name == "help-guides":
            endings = [e for e in endings if e["args"][2:3] == ["controls"]]
        self.assertEqual(len(endings), int(terminal), events)
        if terminal:
            self.assertEqual(events[-1], endings[0])

    def assert_cli_order(self, task_name, selections, observed, reached, passed, target, eligible):
        _, tree, events, _, _ = observed
        run = tree / "run"
        deps = ".agents/skills/odin-package-design/scripts/deps.py"
        docs = "odin/connectors/googledocs"
        registry = "odin/connectors/registry"
        suite = "tests/google_docs"
        proof = f"{docs}/proofs/Upload.lean"
        help_check = "tests/help_guides/check.py"
        expected = []

        def check(script, *args, flags="-B"):
            expected.append(("check", "python", [flags, script, *map(str, args)]))

        if task_name == "help-guides":
            check(deps, "odin/guides", "--forbid", "odin/operator", "--forbid", "odin/cmd",
                  "--forbid", "odin/pdfcli", "--forbid", "vendor")
            check(deps, "odin/cmd/noko", "--require", "odin/guides", "--require", "odin/flowgraph",
                  "--require", "odin/operator")
            check(help_check, "source")
        else:
            check(deps, docs, "--require", "odin/connectors/google", "--require", "odin/connectors/auth",
                  "--require", "odin/connectors/transport", "--forbid", registry, "--forbid",
                  "odin/connectors/gmail", "--forbid", "odin/approot", "--forbid", "odin/cmd",
                  "--forbid", "vendor/miko", "--forbid", "vendor/raven")
            if task_name == "gdocs-read":
                check(deps, registry, "--forbid", docs, "--forbid", "odin/connectors/google",
                      "--forbid", "odin/connectors/transport", "--forbid", "vendor")
                check(deps, "odin/cmd/noko", "--require", docs)
            else:
                expected.extend([
                    ("proof_scan", "grep", ["-nwE", "sorry|admit|native_decide|unsafe|partial|^axiom", proof]),
                    ("proof_wrapper", "python", ["-B", "scripts/migration/formal.py", ".raven/raven",
                                                 "lean", "prove", proof]),
                    ("build", "odin", ["build", f"{suite}/vectors", "-vet", "-o:none", f"-out:{run}/vectors"]),
                ])
                check(f"{suite}/write_check.py", "proofs", run / "vectors", run / "proofs")
        for index, row in enumerate(selections[:reached]):
            expected.append(("producer", "odin", None))
            if row.unread:
                continue
            expected.append(("reader", "python3", None))
            if index != target or eligible:
                expected.append(("adapter", "python3", None))
            if task_name != "help-guides" and row.label == "registry" and (passed or index < reached - 1):
                mode = MODES[index // 2]
                output = run / mode
                build = ["build", "odin/cmd/noko", "-vet", "-vet-packages:main,connector_googledocs",
                         f"-o:{mode}", f"-out:{output}/noko"]
                expected.append(("build", "odin", ["build", f"{suite}/driver", "-vet", f"-o:{mode}",
                                                    f"-out:{output}/driver"]))
                check(artifact_wrapper()[1], "build", "--", "odin", *build, flags="-IB")
                expected.append(("build", "odin", build))
                script = "check.py" if task_name == "gdocs-read" else "write_check.py"
                check(f"{suite}/{script}", "run", output / "driver", output / "noko", output / "run")
        if passed:
            if task_name == "help-guides":
                check(help_check, "run", check_modes.noko().relative_to(ROOT), run / "run")
                check(help_check, "controls", run / "controls")
            else:
                check(TERMINAL_CALL[task_name], run / "mutants")
        self.assertEqual(len(events), len(expected), events)
        for event, (kind, command, args) in zip(events, expected):
            self.assertEqual((event["kind"], event["command"]), (kind, command), events)
            if args is not None:
                self.assertEqual(event["args"], args)
                self.assertEqual(event["cwd"], str(tree))

    def assert_verdicts(self, selections, observed, target, reason, canary=False, *, force_adapter=False):
        done, tree, events, logs, streams = observed
        routing = iter(event for event in events if event["kind"] in {"producer", "reader", "adapter"})
        next_output = 0
        retained = set()
        diagnostics = []
        for producer in routing:
            self.assertEqual(producer["kind"], "producer", events)
            index = producer["index"]
            selection = selections[index]
            first, second, last, status = streams[index]
            if selection.unread:
                # The final flowgraph invocation inherits both descriptors.
                self.assertEqual(done.stdout[next_output:], first + last, selection.label)
                diagnostics.append(second)
                continue
            stream = first + second + last
            reader = next(routing, {})
            self.assertEqual(reader.get("kind"), "reader", events)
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
            adapter_failed = False
            if selection.roster and not (status or expected):
                adapter = next(routing, {})
                self.assertEqual(adapter.get("kind"), "adapter", events)
                self.assertEqual(adapter["args"], ["-B", str(tree / "tests/cli_selection_counts.py"),
                                                  selection.roster, str(selection.count), str(status)])
                self.assertEqual(adapter["cwd"], str(tree))
                self.assertEqual(adapter["data"], stream)
                self.assertEqual(adapter["real_status"], 0, adapter)
                adapter_failed = index == target and force_adapter
                self.assertEqual(adapter["status"], int(adapter_failed))
                self.assertEqual(adapter["diagnostic"], "forced roster rejection\n" if adapter_failed else "")
                if adapter_failed:
                    diagnostics.append(adapter["diagnostic"])
            if index == target and (status or expected or adapter_failed):
                self.assertIn(f"failed, complete log {tree / 'run' / matches[0]}\n", done.stderr)
                diagnostics.append(f"failed, complete log {tree / 'run' / matches[0]}\n")
        self.assertEqual(retained, {log for log in logs if not log.startswith("turns-cli-")})
        if canary:
            diagnostics.append("canary in a test log\n")
        self.assertEqual(done.stderr, "".join(diagnostics))

    def assert_journal(self, events, expected):
        self.assertEqual(len(events), len(expected), (events, expected))
        for index, (actual, wanted) in enumerate(zip(events, expected)):
            compared = actual
            if wanted["kind"] in {"producer", "reader"}:
                # Full row fields are independently checked by traversal and verdicts.
                compared = {key: actual[key] for key in wanted}
            self.assertEqual(compared, wanted, f"journal event {index}")

    def assert_proof_order(self, task, observed, reached, terminal, *, canary=False):
        done, tree, events, logs, streams = observed
        expected = expected_proof_journal(task, tree, reached, terminal, canary=canary)
        self.assert_journal(events, expected)
        stdout = []
        for event in events:
            if event["kind"] == "producer":
                stdout.extend(streams[event["index"]][:3])
            if event["kind"] == "predicate" and "scenarios=12" in " ".join(event["args"]):
                log = Path(event["args"][-1]).name
                stdout.append(logs[log])
        if canary:
            source = tree / "run" / next(task_selections(task)).log
            stdout.append(f"{source}:canary-7f3a91\n")
        self.assertEqual(done.stdout, "".join(stdout))
        products = logs.products
        if task in PROMPTS:
            proof = PROMPTS[task]
            original = (ROOT / proof.proof).read_bytes()
            template = (ROOT / proof.template).read_bytes()
            name = Path(proof.proof).name
            self.assertEqual(products[f"lean-control/{name}"], original)
            self.assertEqual(products[f"lean-mutant/{name}"],
                             replace_once(original, proof.original.encode(), proof.mutation.encode()))
            self.assertEqual(products["lean-mutant.log"], OFFLINE_ERROR_LINE.encode())
            self.assertEqual(products["vectors/Vectors.lean"], original + template)
            grid = self.grid(task)
            for product in ("lean.log", "lean.txt", "odin.txt"):
                self.assertEqual(products[f"vectors/{product}"], grid)
        if task == "gmail-write":
            grid = self.grid(task)
            self.assertEqual(products["lean.txt"], grid)
            for mode in MODES[:(reached + 1) // 2]:
                self.assertEqual(products[f"{mode}/odin.txt"], grid)
        if task == "prompt-receipt" and (terminal or canary):
            self.assertEqual(products["canary.control"], b"canary-7f3a91 canary-2b9d40\n")

    def grid(self, task):
        prefix = "vector" if task == "gmail-write" else "V"
        return "".join(f"{prefix} {index}\n" for index in range(VECTOR_ROWS[task])).encode()

    def assert_group_sources(self, source):
        module = ast.parse(source)
        references = [node for node in ast.walk(module)
                      if isinstance(node, ast.Name) and node.id == "GROUPS"]
        self.assertEqual(len(references), 1, "GROUPS must have one unambiguous assignment")
        assignments = [node for node in module.body if isinstance(node, ast.Assign)
                       and node.targets == references]
        self.assertEqual(len(assignments), 1, "GROUPS must have one literal assignment")
        mapping = assignments[0].value
        self.assertIsInstance(mapping, ast.Dict)
        self.assertNotIn(None, mapping.keys, "GROUPS must not expand another mapping")
        keys = [ast.literal_eval(key) for key in mapping.keys]
        self.assertTrue(all(isinstance(key, str) for key in keys))
        self.assertEqual(len(set(keys)), len(keys), "duplicate GROUPS key")
        actual = {key: ast.literal_eval(value) for key, value in zip(keys, mapping.values)
                  if key in GROUP_PROOFS}
        self.assertEqual(actual, GROUP_PROOFS)

    def test_group_primaries_and_individual_tails_are_pinned(self):
        source = (ROOT / "scripts/migration/formal_gates.py").read_text()
        self.assert_group_sources(source)
        hop, publish = (GROUP_PROOFS[f"verify:{task}"][0][1] for task in ("connector-base", "notion-write"))
        for name, changed in (
            ("swapped", replace_once(replace_once(replace_once(source, hop, "offline-hop"), publish, hop),
                                     "offline-hop", publish)),
            ("kind", replace_once(source, f'("proof", "{hop}")', f'("model", "{hop}")')),
            ("omitted primary", replace_once(source, f'(("proof", "{hop}"),)', "()")),
            ("extra primary", replace_once(source, f'(("proof", "{hop}"),)',
                                           f'(("proof", "{hop}"), ("proof", "{publish}"))')),
            ("expansion", replace_once(source, "\nGROUPS = {", "\nGROUPS = {**other,")),
            ("rebinding", source + "\nGROUPS = {}\n"),
            ("duplicate key", replace_once(source, '"verify:connector-base":',
                                          '"verify:connector-base": (), "verify:connector-base":')),
        ):
            with self.subTest(mutation=name):
                with self.assertRaises(AssertionError):
                    self.assert_group_sources(changed)
        tails = [route.argv[4:] for task in PROOF_TASKS for route in proof_routes(task, Path("/fixture"))
                 if route.argv[3] == RAVEN and route.lean_src is None]
        tails.extend(("lean", "prove", proof) for ((_, proof),) in GROUP_PROOFS.values())
        tails.append(("lean", "prove", f"{CONNECTORS}/googledocs/proofs/Upload.lean"))
        self.assertCountEqual(tails, RAVEN_CALLS)

    def report_case(self, task, selection, target, case, reached, observed):
        if "-v" not in sys.argv and "--verbose" not in sys.argv:
            return
        done, _, events, _, streams = observed
        readers = [e for e in events if e["kind"] == "reader"]
        mode = next((arg[3:] for arg in selection.command if arg.startswith("-o:")), None)
        if selection.label == NOTION_TEST:
            mode = Path(selection.command[0]).parent.name
        print("selection-case " + json.dumps(dict(
            task=task, selection=selection.label, target=target, mode=mode, release=check_modes.release(),
            case=case, reached=reached,
            producer_status=streams[target][3], reader_status=readers[target]["status"],
            reader_diagnostic=readers[target]["diagnostic"], task_status=done.returncode,
            last_event=events[-1]["kind"],
        )), flush=True)

    def assert_selection_variants(self, task_name, script):
        selections = tuple(task_selections(task_name))
        for target, selection in enumerate(selections):
            if selection.peer or selection.unread:
                continue
            for case, output, status, reason in shell_variants(selection.count):
                with self.subTest(task=task_name, selection=selection.label, target=target, case=case):
                    observed = run_shell_case(task_name, script, selections, target, output, status,
                                              force_accept=case == "forced acceptance")
                    passed = case == "clean"
                    reached = len(selections) if passed else target + 1
                    self.assert_traversal(task_name, selections, observed, int(not passed), reached, passed)
                    self.assert_verdicts(selections, observed, target, reason)
                    if task_name in PROOF_TASKS:
                        self.assert_proof_order(task_name, observed, reached, passed)
                    if task_name in CLI_TASKS:
                        self.assert_cli_order(task_name, selections, observed, reached, passed,
                                              target, not (status or reason))
                    self.report_case(task_name, selection, target, case, reached, observed)

    def test_every_selection_owns_its_verdict(self):
        tasks = tomllib.loads((ROOT / "mise.toml").read_text())["tasks"]
        for task_name in SHELL_SELECTIONS:
            if task_name not in CLI_TASKS:
                self.assert_selection_variants(task_name, tasks[f"verify:{task_name}"]["run"])

    def test_help_and_docs_bodies_own_their_rosters(self):
        tasks = tomllib.loads((ROOT / "mise.toml").read_text())["tasks"]
        for task_name in sorted(CLI_TASKS):
            self.assert_selection_variants(task_name, tasks[f"verify:{task_name}"]["run"])

    def test_help_flowgraph_failure_keeps_output_and_stops_traversal(self):
        task_name = "help-guides"
        script = tomllib.loads((ROOT / "mise.toml").read_text())["tasks"][f"verify:{task_name}"]["run"]
        selections = tuple(task_selections(task_name))
        target = len(selections) - 1
        self.assertEqual(selections[target].label, "flowgraph")
        observed = run_shell_case(task_name, script, selections, target, "flowgraph failed\n", 37,
                                  force_accept=False)
        self.assert_traversal(task_name, selections, observed, 37, len(selections), False)
        self.assert_verdicts(selections, observed, target, None)
        self.assert_cli_order(task_name, selections, observed, len(selections), False, target, False)

    def test_adapter_rejection_stops_each_task_after_a_clean_completion(self):
        tasks = tomllib.loads((ROOT / "mise.toml").read_text())["tasks"]
        for task_name in sorted(CLI_TASKS):
            with self.subTest(task=task_name):
                selections = tuple(task_selections(task_name))
                script = tasks[f"verify:{task_name}"]["run"]
                observed = run_shell_case(task_name, script, selections, 0, report(selections[0].count), 0,
                                          force_accept=False, force_adapter=True)
                self.assert_traversal(task_name, selections, observed, 1, 1, False)
                self.assert_verdicts(selections, observed, 0, None, force_adapter=True)
                self.assert_cli_order(task_name, selections, observed, 1, False, 0, True)

    def test_full_roster_command_witness_refuses_a_selector(self):
        task_name = "gdocs-read"
        script = tomllib.loads((ROOT / "mise.toml").read_text())["tasks"][f"verify:{task_name}"]["run"]
        filtered = script.replace('odin test "$root/odin/connectors/$package"',
                                  'odin test "$root/odin/connectors/$package" '
                                  '-define:ODIN_TEST_NAMES=connector_googledocs.routes', 1)
        self.assertNotEqual(filtered, script)
        selections = tuple(task_selections(task_name))
        observed = run_shell_case(task_name, filtered, selections, 0, report(28), 0, force_accept=False)
        self.assert_verdicts(selections, observed, 0, None)
        self.assert_cli_order(task_name, selections, observed, len(selections), True, 0, True)
        with self.assertRaisesRegex(AssertionError, "ODIN_TEST_NAMES"):
            self.assert_traversal(task_name, selections, observed, 0, len(selections), True)

    def test_write_proof_wrapper_is_exact_and_ordered(self):
        task_name = "gdocs-write"
        script = tomllib.loads((ROOT / "mise.toml").read_text())["tasks"][f"verify:{task_name}"]["run"]
        selections = tuple(task_selections(task_name))
        call = 'python -B scripts/migration/formal.py .raven/raven lean prove "$proof"\n'
        vectors = 'odin build "$suite/vectors" -vet -o:none -out:"$d/vectors"\n'
        self.assertEqual(script.count(call + vectors), 1)
        for replacement in (vectors, call + call + vectors, vectors + call):
            with self.subTest(replacement=replacement):
                observed = run_shell_case(task_name, script.replace(call + vectors, replacement),
                                          selections, 0, report(28), 0, force_accept=False)
                self.assert_traversal(task_name, selections, observed, 0, len(selections), True)
                self.assert_verdicts(selections, observed, 0, None)
                with self.assertRaises(AssertionError):
                    self.assert_cli_order(task_name, selections, observed, len(selections), True, 0, True)
        for altered in ('.raven/raven lean prove "$proof"\n', call.replace("python ", "python3 ", 1),
                        call.replace("-B ", "-IB ", 1), call.replace(".raven/raven", "raven", 1),
                        call.replace('"$proof"', '"$proof" extra', 1)):
            with self.subTest(altered=altered):
                done, _, events, _, _ = run_shell_case(task_name, script.replace(call, altered),
                                                       selections, 0, report(28), 0, force_accept=False)
                self.assertNotEqual(done.returncode, 0)
                self.assertIn("unexpected offline command:", done.stderr)
                self.assertEqual([e["kind"] for e in events], ["check", "proof_scan", "unexpected"])

    def proof_case(self, task, script, **kwargs):
        selections = tuple(task_selections(task))
        return run_shell_case(task, script, selections, 0, report(selections[0].count), 0,
                              force_accept=False, **kwargs)

    def proof_commands(self, task, script):
        """Locate edit sites only. Expectations never come from these lines."""
        commands = []
        lines = script.splitlines()
        for i, line in enumerate(lines):
            if " ".join(FORMAL) not in line:
                continue
            excerpt = line.strip().removeprefix("if ")
            if excerpt.endswith("\\"):
                excerpt += "\n" + lines[i + 1]
            command = excerpt.split(" >", 1)[0].rstrip()
            self.assertEqual(script.count(command), 1, command)
            commands.append(command)
        self.assertEqual(len(commands), len(proof_routes(task, Path("/fixture"))))
        return commands

    def proof_site(self, task, observed, ordinal):
        _, tree, events, _, _ = observed
        expected = expected_proof_journal(task, tree, len(tuple(task_selections(task))), True)
        sites = [i for i, event in enumerate(expected) if event["kind"] == "proof_wrapper"]
        preceding = sites[ordinal]
        self.assert_journal(events[:preceding], expected[:preceding])
        return preceding, expected

    def test_wrapper_omissions_and_duplicates_are_observable(self):
        tasks = tomllib.loads((ROOT / "mise.toml").read_text())["tasks"]
        for task in PROOF_TASKS:
            script = tasks[f"verify:{task}"]["run"]
            for ordinal, command in enumerate(self.proof_commands(task, script)):
                for edit in ("omitted", "duplicated"):
                    with self.subTest(task=task, site=ordinal, mutation=edit):
                        if edit == "omitted":
                            changed = replace_once(script, command, ":")
                        else:
                            guard = f"if {command}" if f"if {command}" in script else command
                            changed = replace_once(script, guard, f"{command} >/dev/null 2>&1 || :\n{guard}")
                        observed = self.proof_case(task, changed)
                        done, _, events, logs, _ = observed
                        index, expected = self.proof_site(task, observed, ordinal)
                        entry = expected[index]
                        if edit == "duplicated":
                            self.assertEqual(done.returncode, 0, done.stderr)
                            self.assertEqual(events[index:index + 2], [entry, entry])
                            self.assert_journal(events[:index] + events[index + 1:], expected)
                        elif entry["reply"] == "mutant":
                            self.assertEqual(done.returncode, 1)
                            self.assertEqual(events, events[:index])
                            self.assertEqual(logs.products["lean-mutant.log"], b"")
                            subject = "charge" if task == "prompt-receipt" else "refusal"
                            self.assertEqual(done.stderr, f"mutated {subject} rule was accepted\n")
                        elif entry["reply"] == task:
                            self.assertEqual(done.returncode, 1)
                            if task in PROMPTS:
                                self.assertEqual(logs.products["vectors/lean.log"], b"")
                                stop = dict(expected[index + 1], status=1)
                                self.assert_journal(events[index:], [stop])
                            else:
                                self.assertEqual(logs.products["lean.txt"], b"")
                                self.assert_journal(events[index:], [
                                    *expected[index + 1:index + 4], dict(expected[index + 4], status=1),
                                ])
                        else:
                            self.assertEqual(done.returncode, 0, done.stderr)
                            self.assert_journal(events, expected[:index] + expected[index + 1:])
                        with self.assertRaises(AssertionError):
                            self.assert_journal(events, expected)

    def test_wrapper_route_rejects_wrong_invocations(self):
        tasks = tomllib.loads((ROOT / "mise.toml").read_text())["tasks"]
        for task in PROOF_TASKS:
            script = tasks[f"verify:{task}"]["run"]
            for ordinal, command in enumerate(self.proof_commands(task, script)):
                prefix = " ".join(FORMAL)
                edits = {
                    "python3": command.replace("python ", "python3 ", 1),
                    "interpreter flags": command.replace("-B ", "-IB ", 1),
                    "wrong script": command.replace(FORMAL[-1], "scripts/offline-typo.py", 1),
                    "wrapper option": command.replace(prefix, f"{prefix} --always-run", 1),
                    "extra argument": command + " extra",
                    "source root": command.replace('RAVEN_LEAN_SRC="$PWD" ', "RAVEN_LEAN_SRC= ", 1)
                    if command.startswith('RAVEN_LEAN_SRC="$PWD" ')
                    else command.replace(prefix, f'RAVEN_RUN_DIR="$PWD" {prefix}', 1),
                }
                edits["empty runner"] = re.sub(r"^RAVEN_RUNNER=\S+ ", "", command)
                edits["empty runner"] = f'RAVEN_RUNNER= {edits["empty runner"]}'
                if command.startswith("RAVEN_LEAN_SRC="):
                    edits["missing source root"] = command.split(" ", 1)[1]
                    edits["different source root"] = re.sub(r"^RAVEN_LEAN_SRC=\S+ ",
                                                            'RAVEN_LEAN_SRC="$work" ', command)
                else:
                    edits["empty source root"] = f"RAVEN_LEAN_SRC= {command}"
                if f"{prefix} {RAVEN}" in command:
                    edits.update({
                        "direct Raven": command.replace(f"{prefix} ", "", 1),
                        "Raven spelling": command.replace(RAVEN, "raven", 1),
                        "wrong action": re.sub(r" (prove|check|test) ", " refute ", command, count=1),
                        "foreign proof": command[:command.index(prefix)] + f"{prefix} {RAVEN} lean prove "
                        + (GMAIL_PROOF if task != "gmail-write" else SINGLE_PROOFS["web-fetch"][-1]),
                    })
                elif f"{prefix} group" in command:
                    other = "notion-write" if task == "connector-base" else "connector-base"
                    edits["foreign group"] = command.replace(f"verify:{task}", f"verify:{other}")
                    edits["wrong group action"] = command.replace(" group ", " verify ", 1)
                elif task == "gmail-write":
                    edits["no stdout option"] = command.replace(" --stdout", "", 1)
                    edits["direct Lean"] = command.replace(f"{prefix} --stdout ", "", 1)
                else:
                    spec = PROMPTS[task]
                    left = '--input "$proof"'
                    right = f"--input {spec.template}"
                    edits.update({
                        "missing proof input": command.replace(f"{left} ", "", 1),
                        "missing template input": command.replace(f"{right} ", "", 1),
                        "swapped inputs": command.replace(f"{left} {right}", f"{right} {left}", 1),
                        "generated path": command.replace("Vectors.lean", "Wrong.lean", 1),
                        "Lean executable": command.replace('"$lean"', '"$lean_root/bin/lean"', 1),
                        "direct Lean": command[command.index('"$lean"'):],
                    })
                if command.startswith("RAVEN_RUNNER="):
                    for value, replacement in (("safe", "safety"), ("1000", "999"), ("60", "59"), ("12345", "12344"),
                                               (PROMPTS[task].model, PROMPTS[
                                                   "prompt-turns" if task == "prompt-receipt" else "prompt-receipt"
                                               ].model), (PROMPTS[task].runner, "odin/runhost/other_replay")):
                        edits[f"changed {value}"] = command.replace(value, replacement, 1)
                for edit, replacement in edits.items():
                    with self.subTest(task=task, site=ordinal, mutation=edit):
                        changed = replace_once(script, command, replacement)
                        observed = self.proof_case(task, changed)
                        done, _, events, logs, _ = observed
                        index, expected = self.proof_site(task, observed, ordinal)
                        self.assertGreater(len(events), index, events)
                        stop = events[index]
                        self.assertEqual(stop["kind"], "unexpected")
                        self.assertEqual(done.returncode, 1)
                        diagnostic = f"unexpected offline command: {stop['command']} {stop['args']!r}\n"
                        if expected[index]["reply"] == "mutant":
                            # The guarded command's exit 1 reaches the diagnostic check.
                            # The fixture refusal must fail that check and stop traversal.
                            self.assert_journal(events[index + 1:], [dict(expected[index + 1], status=1)])
                            self.assertEqual(logs.products["lean-mutant.log"], diagnostic.encode())
                            self.assertEqual((done.stdout, done.stderr), ("", diagnostic))
                        else:
                            self.assertEqual(len(events), index + 1, events)
                            self.assertIn(diagnostic, done.stdout + done.stderr)
        task = "gdocs-read"
        injected = " ".join((*FORMAL, RAVEN, *SINGLE_PROOFS["web-fetch"]))
        done, _, events, _, _ = self.proof_case(task, injected + "\n" + tasks[f"verify:{task}"]["run"])
        self.assertEqual([e["kind"] for e in events], ["unexpected"])
        self.assertEqual(done.returncode, 1)
        self.assertEqual(done.stderr, f"unexpected offline command: python {events[0]['args']!r}\n")

    def test_wrapper_positions_are_independently_pinned(self):
        tasks = tomllib.loads((ROOT / "mise.toml").read_text())["tasks"]
        for task in PROOF_TASKS:
            script = tasks[f"verify:{task}"]["run"]
            commands = self.proof_commands(task, script)
            selections = tuple(task_selections(task))
            # (name, edited script, start/end of the moved journal slice,
            # position where the slice is reinserted, first formality index).
            changes = []
            single_build = {
                "google-auth": "odin build odin/connectors/google/replay ",
                "web-fetch": 'odin build "$suite/vectors" ',
                "notion-write": "odin build tests/notion_write/vectors ",
                "calendar": "odin build odin/connectors/calendar/replay ",
            }
            if task in single_build:
                build, = [line for line in script.splitlines() if line.startswith(single_build[task])]
                changed = replace_once(script, f"{commands[0]}\n{build}", f"{build}\n{commands[0]}")
                changes.append(("across build", changed, 0, 1, 1, 0))
            if task == "connector-base":
                first, second = commands
                changed = replace_once(script, f"{first}\n{second}", f"{second}\n{first}")
                changes.append(("swap group and refresh", changed, 0, 1, 1, 0))
            if task == "gmail-write":
                proof, evaluation = commands
                last_dep = 'python -B "$deps" odin/cmd/noko --require odin/connectors/gmailwrite'
                assignment = f"lean={GMAIL_PROOF}"
                changed = replace_once(script, f"{last_dep}\n{assignment}\n{proof}",
                                       f"{assignment}\n{proof}\n{last_dep}")
                changes.append(("prove before last dependency", changed, 0, 1, -1, 0))
                line, = [line for line in script.splitlines() if line.startswith(evaluation)]
                theorem, = [line for line in script.splitlines() if line.startswith("for theorem ")]
                changed = replace_once(replace_once(script, line + "\n", ""), theorem, f"{line}\n{theorem}")
                changes.append(("evaluation before theorems", changed, 0, 1, -len(GMAIL_THEOREMS), 1))
            if task in PROMPTS:
                original, control, mutant, evaluation, check, test = commands
                comparison, = [line for line in script.splitlines() if line.startswith("if cmp -s ")]
                changed = replace_once(replace_once(script, original + "\n", ""),
                                       comparison, f"{comparison}\n{original}")
                changes.append(("original after cmp", changed, 0, 1, 1, 0))
                changed = replace_once(replace_once(script, control + "\n", ""),
                                       comparison, f"{control}\n{comparison}")
                changes.append(("control before cmp", changed, 0, 1, -1, 1))
                lookup = "lean_root=$(mise where github:leanprover/lean4)"
                changed = replace_once(replace_once(script, lookup + "\n", ""),
                                       f"if {mutant}", f"{lookup}\nif {mutant}")
                changes.append(("mutant after lookup", changed, 2, 3, 0, 2))
                changed = replace_once(script, f"{check}\n{test}", f"{test}\n{check}")
                changes.append(("swap Quint check and test", changed, 0, 1, 1, 4))
                # The grep has no input if evaluation moves below it.
                start = script.index(evaluation)
                stop = script.index("\n", start + len(evaluation))
                evaluation_line = script[start:stop]
                grep_line = 'grep \'^V \' "$work/vectors/lean.log" > "$work/vectors/lean.txt"'
                altered = replace_once(script, f"{evaluation_line}\n{grep_line}",
                                       f"{grep_line}\n{evaluation_line}")
                with self.subTest(task=task, mutation="evaluation after its consumer"):
                    observed = self.proof_case(task, altered)
                    done, _, events, logs, _ = observed
                    index, expected = self.proof_site(task, observed, 3)
                    self.assert_journal(events[index:], [dict(expected[index + 1], status=2)])
                    self.assertEqual(done.returncode, 2)
                    self.assertIn("vectors/lean.log", done.stderr)
                    self.assertNotIn("vectors/lean.log", logs.products)
                    self.assertEqual(logs.products["vectors/lean.txt"], b"")
            for name, changed, begin, end, destination, ordinal in changes:
                with self.subTest(task=task, mutation=name):
                    observed = self.proof_case(task, changed)
                    done, tree, events, _, _ = observed
                    self.assertEqual(done.returncode, 0, (done.stderr, events))
                    self.assert_traversal(task, selections, observed, 0, len(selections), True)
                    self.assert_verdicts(selections, observed, 0, None)
                    expected = expected_proof_journal(task, tree, len(selections), True)
                    index = [i for i, event in enumerate(expected) if event["kind"] == "proof_wrapper"][ordinal]
                    first, last, insert = index + begin, index + end, index + destination
                    moved = expected[first:last]
                    remainder = expected[:first] + expected[last:]
                    self.assert_journal(events, remainder[:insert] + moved + remainder[insert:])
                    with self.assertRaises(AssertionError):
                        self.assert_journal(events, expected)

    def test_prompt_products_and_mutant_failure_are_validated(self):
        tasks = tomllib.loads((ROOT / "mise.toml").read_text())["tasks"]
        for task, spec in PROMPTS.items():
            script = tasks[f"verify:{task}"]["run"]
            name = Path(spec.proof).name
            control = f'cp "$proof" "$work/lean-control/{name}"'
            substitute = (spec.mutation.replace(" + 1", " + 2") if task == "prompt-receipt"
                          else spec.mutation.replace("511", "510"))
            cat = f'cat "$proof" {spec.template}'
            for case, ordinal, changed, relative in (
                ("changed control bytes", 1,
                 replace_once(script, control, f'{control}\nprintf x >>"$work/lean-control/{name}"'),
                 f"lean-control/{name}"),
                ("changed mutant bytes", 2, replace_once(script, spec.mutation, substitute),
                 f"lean-mutant/{name}"),
                ("changed generated bytes", 3, replace_once(script, cat, f'cat {spec.template} "$proof"'),
                 "vectors/Vectors.lean"),
            ):
                with self.subTest(task=task, mutation=case):
                    observed = self.proof_case(task, changed)
                    done, tree, events, logs, _ = observed
                    index, expected = self.proof_site(task, observed, ordinal)
                    product = str(tree / "run" / relative)
                    self.assertEqual(done.returncode, 1)
                    stop = [dict(command="python", args=expected[index]["args"], cwd=str(tree),
                                 kind="invalid_product", product=product)]
                    diagnostic = f"invalid offline product: {product}\n"
                    output = ("", diagnostic)
                    if expected[index]["reply"] == "mutant":
                        stop.append(dict(expected[index + 1], status=1))
                        self.assertEqual(logs.products["lean-mutant.log"], diagnostic.encode())
                    elif expected[index]["reply"] == task:
                        self.assertEqual(logs.products["vectors/lean.log"], diagnostic.encode())
                        output = (diagnostic + "lean vectors failed\n", "")
                    self.assert_journal(events[index:], stop)
                    self.assertEqual((done.stdout, done.stderr), output)
                    self.assertIn(relative, logs.products)
            reply_line = '    status, diagnostic = (1, "error: offline mutant fixture\\n") if reply == "mutant" else (0, "")'
            for status, diagnostic in ((0, OFFLINE_ERROR_LINE), (1, ""), (2, OFFLINE_ERROR_LINE), (1, OFFLINE_ERROR_LINE)):
                with self.subTest(task=task, status=status, diagnostic=diagnostic):
                    double_edit = None
                    good = (status, diagnostic) == (1, OFFLINE_ERROR_LINE)
                    if not good:
                        double_edit = (reply_line, f'    status, diagnostic = ({status}, {diagnostic!r}) '
                                                   'if reply == "mutant" else (0, "")')
                    observed = self.proof_case(task, script, double_edit=double_edit)
                    done, _, events, logs, _ = observed
                    self.assertEqual(logs.products["lean-mutant.log"], diagnostic.encode())
                    index, expected = self.proof_site(task, observed, 2)
                    if good:
                        selections = tuple(task_selections(task))
                        self.assert_traversal(task, selections, observed, 0, len(selections), True)
                        self.assert_verdicts(selections, observed, 0, None)
                        self.assert_proof_order(task, observed, len(selections), True)
                    else:
                        self.assertEqual(done.returncode, 1)
                        stop = [dict(expected[index], status=status)]
                        if status == 1:
                            stop.append(dict(expected[index + 1], status=1))
                        self.assert_journal(events[index:], stop)
                        if status == 0:
                            subject = "charge" if task == "prompt-receipt" else "refusal"
                            self.assertEqual(done.stderr, f"mutated {subject} rule was accepted\n")
                            self.assertEqual(done.stdout, diagnostic)
                        else:
                            self.assertEqual(done.stderr, diagnostic)
                            self.assertEqual(done.stdout, "")

    def test_ordinary_proof_failure_stops_before_replay(self):
        task = "calendar"
        script = tomllib.loads((ROOT / "mise.toml").read_text())["tasks"][f"verify:{task}"]["run"]
        old = '    record(kind="proof_wrapper", argv=[name, *args], lean_src=lean_src, runner=runner,'
        new = '    status, diagnostic = 7, "offline proof failure\\n"\n' + old
        observed = self.proof_case(task, script, double_edit=(old, new))
        done, _, events, _, _ = observed
        index, expected = self.proof_site(task, observed, 0)
        self.assertEqual((done.returncode, done.stdout, done.stderr), (7, "", "offline proof failure\n"))
        self.assert_journal(events[index:], [dict(expected[index], status=7)])

    def test_missing_and_partial_sources_are_refused_before_dispatch(self):
        with tempfile.TemporaryDirectory(prefix="scan-inventory-") as directory:
            root = Path(directory)
            staged = root / "staged"
            pattern = "odin/runprogress/*.odin"
            with self.assertRaisesRegex(AssertionError, "missing offline source"):
                stage_sources(root, staged, (pattern,), {})
            source = root / "odin/runprogress/admission.odin"
            source.parent.mkdir(parents=True)
            shutil.copyfile(ROOT / source.relative_to(root), source)
            with self.assertRaisesRegex(AssertionError, r"incomplete offline source inventory.*evidence\.odin"):
                stage_sources(root, staged, (pattern,), {})
            self.assertFalse(staged.exists())

    def test_proof_and_import_scans_stop_at_real_predicates(self):
        tasks = tomllib.loads((ROOT / "mise.toml").read_text())["tasks"]
        marker = b"-- Which resolved addresses are public:"
        for task, relative, old, replacement, stop, predicate_status in (
            ("web-fetch", SINGLE_PROOFS["web-fetch"][-1], marker, b"-- sorry\n" + marker, 2, 0),
            ("gmail-write", GMAIL_PROOF, b"theorem unsure_latched (", b"theorem renamed (", 6, 1),
            ("prompt-receipt", "odin/runhost/prompt_host_darwin.odin", b'import "../adapter"',
             b'import "../other_adapter"', 1, 1),
            ("prompt-receipt", "odin/runstore/prompt_receipt.odin", b"package runstore",
             b'package runstore\nimport "../adapter"', 2, 0),
            ("prompt-turns", "odin/runprogress/evidence.odin", b'import rs "../runstate"',
             b'import rs "../other_runstate"', 2, 0),
        ):
            with self.subTest(task=task, source=relative):
                done, tree, events, _, _ = self.proof_case(task, tasks[f"verify:{task}"]["run"],
                                                           source_edits={relative: (old, replacement)})
                expected = expected_proof_journal(task, tree, len(tuple(task_selections(task))), True)
                self.assertEqual(done.returncode, 1)
                self.assert_journal(events, [*expected[:stop], dict(expected[stop], status=predicate_status)])
                stdout, stderr = "", ""
                if task == "web-fetch":
                    line = (ROOT / relative).read_bytes().split(marker, 1)[0].count(b"\n") + 1
                    stdout = f"{line}:-- sorry\nproof hole or new axiom\n"
                if task == "prompt-receipt" and stop == 2:
                    stdout = f'{relative}:2:import "../adapter"\n'
                    stderr = "runstore imports adapter directly\n"
                self.assertEqual((done.stdout, done.stderr), (stdout, stderr))

    def test_turns_bad_scenario_summary_stops_before_replay(self):
        task = "prompt-turns"
        script = tomllib.loads((ROOT / "mise.toml").read_text())["tasks"][f"verify:{task}"]["run"]
        observed = self.proof_case(task, script, double_edit=(
            'print("prompt turns: scenarios=12 checked=42 failures=0 offline")',
            'print("prompt turns: scenarios=12 checked=42 failures=1 offline")',
        ))
        done, tree, events, logs, _ = observed
        selected = tuple(task_selections(task))
        expected = expected_proof_journal(task, tree, len(selected), True)
        stop = next(i for i, event in enumerate(expected) if event["kind"] == "predicate"
                    and "scenarios=12" in " ".join(event["args"]))
        self.assertEqual(done.returncode, 1)
        self.assert_journal(events, [*expected[:stop], dict(expected[stop], status=1)])
        self.assert_traversal(task, selected, observed, 1, 4, False)
        self.assert_verdicts(selected, observed, 0, None)
        summary = "prompt turns: scenarios=12 checked=42 failures=1 offline\n"
        self.assertEqual(logs[f"turns-cli-{MODES[0]}.log"], summary)
        self.assertTrue(done.stdout.endswith(summary))

    def test_real_grid_count_and_comparison_refuse_each_bad_side(self):
        tasks = tomllib.loads((ROOT / "mise.toml").read_text())["tasks"]
        for task in VECTOR_ROWS:
            script = tasks[f"verify:{task}"]["run"]
            modes = MODES if task == "gmail-write" else (None,)
            for position, mode in enumerate(modes):
                earlier_grids = tuple(f"{earlier_mode}/odin.txt" for earlier_mode in modes[:position])
                native = ('name == "odin-vectors"' if mode is None
                          else f'invoked == str(run / "{mode}/vectors")')
                native_file = "vectors/odin.txt" if mode is None else f"{mode}/odin.txt"
                wrapper_file = "vectors/lean.txt" if mode is None else "lean.txt"
                grid = self.grid(task)
                first, second = grid.splitlines(keepends=True)[:2]
                altered = grid.replace(first, second, 1)
                for case, condition, body in (
                    ("native short", f'{native} and i == config["vector_rows"] - 1', "continue"),
                    ("native value", f"{native} and i == 0", "i = 1"),
                    ("wrapper value", 'name == "python" and i == 0', "i = 1"),
                ):
                    with self.subTest(task=task, mode=mode, mutation=case):
                        old = '        print(f"{prefix} {i}")'
                        new = f"        if {condition}:\n            {body}\n{old}"
                        delayed_wrapper_mutation = position > 0 and case == "wrapper value"
                        if delayed_wrapper_mutation:
                            # Gmail shares one wrapper grid. Let the earlier modes compare it first.
                            old = "    emit_grid(task)"
                            new = (f"    if {native}:\n"
                                   f"        wrapper = run / {wrapper_file!r}\n"
                                   f"        original = (run / {earlier_grids[0]!r}).read_bytes()\n"
                                   f"        for earlier_grid in {earlier_grids[1:]!r}:\n"
                                   "            expect_product(run / earlier_grid, original)\n"
                                   "        expect_product(wrapper, original)\n"
                                   f"        wrapper.write_bytes(original.replace({first!r}, {second!r}, 1))\n"
                                   f"{old}")
                        done, tree, events, logs, _ = self.proof_case(task, script, double_edit=(old, new))
                        expected = expected_proof_journal(task, tree, len(tuple(task_selections(task))), True)
                        path = str(tree / "run" / native_file)
                        stop = next(index for index, event in enumerate(expected)
                                    if event["command"] == "cmp" and event["args"][-1] == path)
                        self.assertEqual(done.returncode, 1)
                        if case == "native short":
                            self.assert_journal(events, expected[:stop])
                            self.assertEqual(logs.products[native_file], grid[:grid.rfind(b"\n", 0, -1) + 1])
                            self.assertEqual(logs.products[wrapper_file], grid)
                            self.assertEqual(done.stderr, "")
                        else:
                            self.assert_journal(events, [*expected[:stop], dict(expected[stop], status=1)])
                            self.assertEqual(logs.products[native_file], altered if case == "native value" else grid)
                            self.assertEqual(logs.products[wrapper_file], altered if case == "wrapper value" else grid)
                            self.assertIn(path, done.stdout + done.stderr)
                            if delayed_wrapper_mutation:
                                for earlier_grid in earlier_grids:
                                    self.assertEqual(logs.products[earlier_grid], grid)

    def test_docs_helper_path_cannot_change(self):
        tasks = tomllib.loads((ROOT / "mise.toml").read_text())["tasks"]
        _, helper = artifact_wrapper()
        for task in ("gdocs-read", "gdocs-write"):
            with self.subTest(task=task):
                script = tasks[f"verify:{task}"]["run"]
                changed = replace_once(script, helper, "scripts/offline-helper.py")
                done, tree, events, _, _ = self.proof_case(task, changed)
                self.assertEqual(done.returncode, 1)
                self.assertEqual([e["kind"] for e in events[-2:]], ["check", "unexpected"])
                self.assertEqual(len([e for e in events if e["kind"] == "reader"]), 2)
                check, stop = events[-2:]
                self.assertEqual(stop, dict(check, kind="unexpected"))
                output = tree / "run" / MODES[0] / "noko"
                self.assertEqual(stop["args"], ["-IB", "scripts/offline-helper.py", "build", "--", "odin", "build",
                                                "odin/cmd/noko", "-vet", "-vet-packages:main,connector_googledocs",
                                                f"-o:{MODES[0]}", f"-out:{output}"])
                self.assertEqual(done.stderr, f"unexpected offline command: python {stop['args']!r}\n")

    def test_receipt_canary_still_refuses_clean_report(self):
        task_name = "prompt-receipt"
        tasks = tomllib.loads((ROOT / "mise.toml").read_text())["tasks"]
        selections = tuple(task_selections(task_name))
        observed = run_shell_case(task_name, tasks[f"verify:{task_name}"]["run"], selections,
                                  0, report(7) + "canary-7f3a91\n", 0, force_accept=False)
        self.assert_traversal(task_name, selections, observed, 1, len(selections), False)
        self.assert_verdicts(selections, observed, 0, None, canary=True)
        self.assert_proof_order(task_name, observed, len(selections), False, canary=True)
        self.report_case(task_name, selections[0], 0, "canary", len(selections), observed)


if __name__ == "__main__":
    unittest.main()
