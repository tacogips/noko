"""Controls of tests/verdicts.py, tests/owned.py and the harness selectors.

usage: verdicts_test.py

Every child is a private synthetic Python process. No noko binary, network or
user data is used.
"""
from functools import partial
import json
import os
from pathlib import Path
import runpy
import signal
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from unittest import mock

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
sys.path.append(str(HERE.parent / "scripts"))
sys.path.append(str(HERE / "graphql_work_control"))
sys.path.append(str(HERE / "specialist_serve"))
import clean_tests  # noqa: E402
import owned  # noqa: E402
import race_verdict  # noqa: E402
import seam_guard  # noqa: E402
import services_agent  # noqa: E402
from test_completion import problem  # noqa: E402
import transcripts  # noqa: E402
import verdicts  # noqa: E402
from verdicts import Rejected  # noqa: E402
from web_editor.judgments import Verdicts as ScriptedVerdicts, one_summary  # noqa: E402
import workflow_process as workflow  # noqa: E402

TRACE = "/scratch/traces/skip_run.itf.json"
MISMATCH = (TRACE + " step 3 action pass kind STATE_MISMATCH\n  detail: state differs\n"
            "  field skipped: expected 1 actual 0\n")
# Exits 0 only if both controls are refused. Its verdicts are not asserts.
CONTROL = """
import sys, tempfile
from pathlib import Path
sys.path.insert(0, sys.argv[1])
import verdicts
path = Path(tempfile.mkdtemp()) / "source"
path.write_text("a b")
refused = 0
for act in (lambda: verdicts.replace_once(path, "missing", "x", "M"),
            lambda: verdicts.killed("M no-op", 0, "Finished 1 test"),
            ):
    try:
        act()
    except verdicts.Rejected:
        refused += 1
sys.exit(0 if refused == 2 else 9)
"""


def reply(body, status=b"200 OK", length=None):
    body = body if isinstance(body, bytes) else body.encode()
    return (b"HTTP/1.1 " + status + b"\r\nContent-Type: application/json\r\nContent-Length: "
            + str(len(body) if length is None else length).encode() + b"\r\nConnection: close\r\n\r\n" + body)


def confirmed(**changes):
    """The body of a confirmation; changes replaces or adds string fields."""
    fields = {"storeVersion": "6", "revision": "4", "generation": "1", "attempt": "1", "phase": "active",
              "entry": "aa", **changes}
    return json.dumps({"data": {"workHandover": fields}}, separators=(",", ":"))


WANTS = [race_verdict.expected(6, 4, 1, 1, "active", entry) for entry in ("aa", "bb")]
FIRST, SECOND = reply(confirmed()), reply(confirmed(entry="bb"))
STALE_BODY = ('{"data":null,"errors":[{"message":"Resolver failed",'
              '"path":["workHandover"],"extensions":{"code":"RESOLVER"}}]}')
STALE = reply(STALE_BODY)


def python(*args, optimize=False, **kwargs):
    env = dict(os.environ)
    env.pop("PYTHONOPTIMIZE", None)
    if optimize:
        env["PYTHONOPTIMIZE"] = "1"
    return subprocess.run([sys.executable, "-B", *map(str, args)], env=env, capture_output=True, timeout=120,
                          stdin=subprocess.DEVNULL, **kwargs)


class Verdicts(unittest.TestCase):
    def test_controls_fail_with_and_without_optimization(self):
        for optimize in (False, True):
            done = python("-c", CONTROL, HERE, optimize=optimize)
            self.assertEqual(done.returncode, 0, (optimize, done.stderr))

    def test_harnesses_refuse_optimized_startup_before_side_effects(self):
        scripts = ("instance_agents/mutations.py", "research_mesh/mutations.py", "specialist_serve/mutations.py",
                   "specialist_lifecycle/check.py", "specialist_serve/check.py")
        with tempfile.TemporaryDirectory() as scratch:
            for script in scripts:
                done = python(HERE / script, Path(scratch) / "a", Path(scratch) / "b", optimize=True,
                              cwd=scratch)
                self.assertEqual(done.returncode, 1, (script, done.stderr))
                self.assertIn(b"assertions are required", done.stderr, script)
                self.assertEqual(os.listdir(scratch), [], script)

    def test_killed(self):
        verdicts.killed("m", 1, "FAIL A3", "FAIL A3")
        for code, output in ((0, "FAIL A3"), (-11, "FAIL A3"), (1, "compile error")):
            with self.assertRaises(Rejected):
                verdicts.killed("m", code, output, "FAIL A3")

    def test_single_test_verdict(self):
        def ended(name, state="Successful"):
            return f"[INFO ] --- [2026-01-01 00:00:00] Test #0 {name} changed state to {state}.\n"

        finished = "Finished 1 test in 1.2ms. The test was successful.\n"
        passed = ended("p.a") + finished
        verdicts.single_test("p.a", 0, passed)
        refused = (
            (1, passed),
            (-11, passed),
            (0, "No tests to run.\n"),
            (0, 'No test found for the name: "p.x"\nNo tests to run.\n'),
            (0, 'No test found for the name: "p.y"\n' + passed),
            # Another known test, a longer name, another package, no name and a
            # failed state are not the selected test.
            (0, ended("p.b") + finished),
            (0, ended("p.a_more") + finished),
            (0, ended("q.p.a") + finished),
            (0, finished),
            (0, ended("p.a", "Failed") + finished),
            (0, ended("p.a") + ended("p.a") + finished),
            (0, ended("p.a") + ended("p.b") + finished),
            (0, ended("p.a") + "Finished 0 tests in 1ms.\n"),
            (0, ended("p.a") + "Finished 2 tests in 1ms.\n"),
            (0, ended("p.a") + "Finished 11 tests in 1ms.\n"),
            (1, "Error: compile failed\n"),
        )
        for code, output in refused:
            with self.assertRaises(Rejected, msg=(code, output)):
                verdicts.single_test("p.a", code, output)

    def test_clean_tests_compile_once_and_select_at_run_time(self):
        calls = []
        substitute = None

        def run(argv, cwd):
            calls.append(argv)
            if argv[0] == "odin":
                return 0, ""
            name = substitute or argv[1].removeprefix("-tests:")
            return 0, f"Test #0 {name} changed state to Successful.\nFinished 1 test in 1ms.\n"

        with tempfile.TemporaryDirectory() as scratch:
            clean = clean_tests.CleanTests(scratch, Path(scratch) / "work", run)
            for name in ("p.a", "p.b", "p.c"):
                clean.single("p", name)
            clean.single("q", "q.d")
            wanted = {"p": ["p.a", "p.b", "p.c"], "q": ["q.d"]}
            clean.expect(wanted)
            built = [argv for argv in calls if argv[0] == "odin"]
            self.assertEqual([argv[2] for argv in built], ["odin/p", "odin/q"])
            for argv in built:
                self.assertIn("-define:ODIN_TEST_LOG_STATE_CHANGES=true", argv)
            self.assertEqual([argv[1] for argv in calls if argv[0] != "odin"],
                             ["-tests:p.a", "-tests:p.b", "-tests:p.c", "-tests:q.d"])
            # A missing, extra, repeated or substituted name is refused.
            for other in ({"p": ["p.a", "p.b"], "q": ["q.d"]},
                          {"p": ["p.a", "p.b", "p.c", "p.e"], "q": ["q.d"]},
                          {"p": ["p.a", "p.b", "p.b"], "q": ["q.d"]},
                          {"p": ["p.a", "p.b", "p.e"], "q": ["q.d"]},
                          {"p": ["p.a", "p.b", "p.c"]}):
                with self.assertRaises(Rejected, msg=other):
                    clean.expect(other)
            substitute = "p.b"
            with self.assertRaises(Rejected):
                clean.single("p", "p.a")
            substitute = None

            # The task's binaries are used as they are, and a missing one is refused.
            suite = Path(scratch) / "suite"
            suite.mkdir()
            (suite / "p-tests").write_text("")
            calls.clear()
            kept = clean_tests.CleanTests(scratch, Path(scratch) / "other", run, suite)
            kept.single("p", "p.a")
            kept.single("p", "p.b")
            kept.expect({"p": ["p.a", "p.b"]})
            self.assertEqual([argv[0] for argv in calls], [str(suite / "p-tests")] * 2)
            self.assertEqual(kept.compiles, [])
            with self.assertRaises(Rejected):
                kept.single("q", "q.d")

    def test_replay_verdict(self):
        verdicts.replay_rejected(1, MISMATCH, TRACE, "skipped")
        wrong = (
            (-11, MISMATCH, TRACE, "skipped"),
            (3, MISMATCH, TRACE, "skipped"),
            (1, TRACE + " step 0 action - kind DECODE\n  detail: bad\n", TRACE, "skipped"),
            (1, MISMATCH, "/scratch/traces/queue_run.itf.json", "skipped"),
            (1, MISMATCH, TRACE, "queued"),
        )
        for code, output, trace, field in wrong:
            with self.assertRaises(Rejected):
                verdicts.replay_rejected(code, output, trace, field)

    def test_selection(self):
        known = ["A1", "A2"]
        self.assertEqual(verdicts.selection("", known, "x"), known)
        self.assertEqual(verdicts.selection("A2", known, "x"), ["A2"])
        for names in ("A9", "A1,A9", ","):
            with self.assertRaises(Rejected):
                verdicts.selection(names, known, "x")
        cases = [("crash-a", "bin"), ("fault-injection", "fault")]
        self.assertEqual(verdicts.substring_selection(["crash"], cases, "--only"), [("crash-a", "bin")])
        for filters in (["nothing"], ["crash", "nothing"]):
            with self.assertRaises(Rejected):
                verdicts.substring_selection(filters, cases, "--only")

    def test_selectors_stop_the_harnesses_before_setup(self):
        with tempfile.TemporaryDirectory() as scratch:
            run = Path(scratch) / "run"
            cases = (
                ("instance_agents/check.py", "NOKO_INSTANCE_CASES", [run, "/usr/bin/true"], ("Z9", "A1,Z9")),
                ("research_mesh/check.py", "NOKO_RESEARCH_MESH_CASES", [run, run, "/usr/bin/true"],
                 ("Z9", "R1,Z9")),
            )
            for script, variable, args, values in cases:
                for value in values:
                    env = dict(os.environ, **{variable: value})
                    done = subprocess.run([sys.executable, "-B", str(HERE / script), *map(str, args)], env=env,
                                          capture_output=True, timeout=120, stdin=subprocess.DEVNULL)
                    self.assertEqual(done.returncode, 1, (script, value, done.stderr))
                    self.assertIn(b"selects no known case", done.stderr)
                    self.assertFalse(run.exists(), script)
            process = HERE / "hook_intake/process/check.py"
            for only in (["--only", "no-such-case"], ["--only", "fault-injection"]):
                done = python(process, "--debug", "/usr/bin/true", *only, cwd=scratch)
                self.assertEqual(done.returncode, 2, (only, done.stdout, done.stderr))


def passing(count):
    if count == 1:
        return "Finished 1 test in 650µs. The test was successful.\n"
    return f"Finished {count} tests in 1s3ms. All tests were successful.\n"


def unit_evidence(count):
    """The complete output, producer status and expected diagnostic."""
    clean = passing(count)
    return (
        (clean, 0, None),
        (clean.replace("successful.", "\x1b[32msuccessful.\x1b[0m").replace("\n", "\r\n"), 0, None),
        (clean.rstrip("\n"), 0, None),
        ("note: " + clean, 0, "not a successful runner report"),
        ('"' + clean.rstrip() + '"\n', 0, "not a successful runner report"),
        (clean.split(" in ", 1)[0], 0, "not a successful runner report"),
        (clean + "1 test failed.\n", 0, "contradicts itself"),
        (clean + "1 test was left undone.\n", 0, "contradicts itself"),
        (clean + " - pkg.one \twrong\n", 0, "contradicts itself"),
        (clean + passing(count + 1), 0, "found 2"),
        (clean + clean, 0, "found 2"),
        (clean + "Finished 2 tests in 1ms. All tests failed.\n", 0, "found 2"),
        (clean + "Finished ０１ tests", 0, "found 2"),
        ("\v" + clean, 0, "not a successful runner report"),
        (clean + "+++ bad free @ 0x0\n", 0, "memory fault"),
        (clean + "+++ leak 8B\n", 0, "memory fault"),
        (clean + "Memory failure in `pkg.one`.\n", 0, "memory fault"),
        (clean, 1, "exit status 1"),
        (clean, -9, "exit status -9"),
        (clean, 124, "exit status 124"),
        (clean, None, "exit status None"),
        ("", 0, "found 0"),
    )


class UnitEvidence(unittest.TestCase):
    def setUp(self):
        # The scripted argv inventory exercises the checked mode even during a release run.
        env = self.enterContext(mock.patch.dict(os.environ))
        env.pop("ODIN_CHECK_RELEASE", None)

    def test_common_clean_verdicts(self):
        for count in (1, 7):
            for text, status, reason in unit_evidence(count):
                with self.subTest(count=count, status=status, output=text):
                    found = problem(text, count, status)
                    if reason is None:
                        self.assertIsNone(found)
                    else:
                        self.assertIn(reason, found)
                    self.assertEqual(transcripts.unit_verdict(status, text, count), reason is None)
        transcripts.unit_controls(lambda ok, message: self.assertTrue(ok, message))

    def test_documents_and_terminal_require_a_whole_run_for_each_suite(self):
        documents = runpy.run_path(str(HERE / "documents_host/check.py"))
        terminal = runpy.run_path(str(HERE / "terminal_control/check.py"))
        for gate, inventory in (
                ("documents", {"workflow-convert-none": 12, "workflow-copy-none": 1}),
                ("terminal", {"consumer-debug": 8, "adapter-debug": 18})):
            for changed, count in inventory.items():
                cases = unit_evidence(count)
                exact = {}
                if gate == "terminal":
                    clean = passing(count)
                    quoted = '"' + clean.rstrip() + '"'
                    fragment = clean.split(" in ", 1)[0]
                    exact = {
                        quoted + "\n": f"not a successful runner report: {quoted!r}",
                        fragment: f"not a successful runner report: {fragment!r}",
                        clean + "1 test failed.\n": "the report contradicts itself",
                        clean + clean: "expected one runner report, found 2",
                    }
                    if changed == "adapter-debug":
                        stale = passing(17)
                        old_quote = '"' + stale.rstrip() + '"'
                        exact[stale] = "finished 17 tests, expected 18"
                        exact[old_quote + "\n"] = f"not a successful runner report: {old_quote!r}"
                        cases += ((stale, 0, exact[stale]), (old_quote + "\n", 0, exact[old_quote + "\n"]))
                for text, status, reason in cases:
                    with self.subTest(gate=gate, selection=changed, status=status, output=text), \
                            tempfile.TemporaryDirectory(dir=HERE.parent / ".raven") as scratch:
                        work = Path(scratch)
                        launched = []

                        def child(argv, stdout, **kwargs):
                            label = Path(stdout.name).stem
                            launched.append(label)
                            if label == changed:
                                stdout.write(text.encode() if gate == "documents" else text)
                                if status == 124:
                                    raise subprocess.TimeoutExpired(argv, 1)
                                return subprocess.CompletedProcess(argv, status)
                            clean = passing(inventory[label])
                            stdout.write(clean.encode() if gate == "documents" else clean)
                            return subprocess.CompletedProcess(argv, 0)

                        def run():
                            if gate == "documents":
                                documents["run_units"](work / "documents-none", "none", work, {})
                            else:
                                terminal["run_units"](partial(terminal["run_logged"], work), work)

                        with mock.patch.object(subprocess, "run", side_effect=child):
                            if status == 124:
                                with self.assertRaises(subprocess.TimeoutExpired):
                                    run()
                            elif reason is None:
                                run()
                            else:
                                with self.assertRaises(SystemExit) as failure:
                                    run()
                                log = work / f"{changed}.log"
                                if gate == "terminal" and status != 0:
                                    self.assertEqual(str(failure.exception),
                                                     f"terminal control: {changed} exit {status}, log {log}\n{text}")
                                elif status == 0 and text in exact:
                                    self.assertEqual(str(failure.exception),
                                                     f"terminal control: {changed}: {exact[text]}, log {log}")
                                elif status == 0:
                                    for part in (changed, reason, str(work)):
                                        self.assertIn(part, str(failure.exception))
                        if gate == "terminal":
                            labels = list(inventory)
                            if reason is not None:
                                labels = labels[:labels.index(changed) + 1]
                            self.assertEqual(launched, labels)
                            self.assertCountEqual(work.glob("*.log"), [work / f"{label}.log" for label in labels])
                        else:
                            labels = [changed]
                        for label in labels:
                            expected = text if label == changed else passing(inventory[label])
                            self.assertEqual((work / f"{label}.log").read_bytes(), expected.encode())

    def test_reconciliation_launches_the_exact_units(self):
        reconcile = runpy.run_path(str(HERE / "task_reconcile/check.py"))
        units = {
            "odin/taskreconcile": (
                "taskreconcile.fence_exceeds_both_and_version_advances_once",
                "taskreconcile.every_missing_guard_refuses",
                "taskreconcile.instants_compare_offsets_and_format",
                "taskreconcile.output_and_config_text"),
            "odin/taskreconcile/local": (
                "reconcilestore.renewal_between_scan_and_apply_refuses_without_writing",
                "reconcilestore.the_resolved_database_is_exact_owned_memory"),
            "odin/cmd/noko": ("main.task_reconcile_arguments_are_a_set",),
        }
        vet = ("taskreconcile", "reconcilestore,taskreconcile", "main")
        with tempfile.TemporaryDirectory() as scratch:
            work = Path(scratch)
            expected = []
            for (source, names), scope in zip(units.items(), vet, strict=True):
                label = "unit-" + source.replace("/", "-") + "-none"
                binary = work / label
                expected.extend([
                    ["odin", "build", source, "-build-mode:test", "-vet", f"-vet-packages:{scope}", "-o:none",
                     "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", "-define:ODIN_TEST_THREADS=1", f"-out:{binary}"],
                    [str(binary), "-tests:" + ",".join(names)],
                ])

            def check_launches(calls):
                try:
                    observed = workflow.test_launches(calls)
                except ValueError as error:
                    self.fail(f"selection launches: {error}")
                self.assertEqual(observed, {(source, "-o:none"): [names] for source, names in units.items()},
                                 "selection inventory")
                self.assertEqual(calls, expected, "selection arguments")

            selections = {argv[0]: len(units[build[2]]) for build, argv in
                          zip(expected[::2], expected[1::2], strict=True)}
            calls = []
            changed = None
            said, code = "", 0

            def child(argv, stdout, **kwargs):
                calls.append(argv)
                output, status = (said, code) if argv[0] == changed else (passing(selections[argv[0]]), 0)
                stdout.write(output.encode())
                return subprocess.CompletedProcess(argv, status)

            def run_child(argv, **options):
                if argv[0] == "odin":
                    calls.append(argv)
                    return subprocess.CompletedProcess(argv, code if changed == "odin" else 0)
                return child(argv, **options)

            runner = partial(reconcile["run_logged"], work, {})
            with mock.patch.object(subprocess, "run", side_effect=run_child):
                reconcile["run_units"](runner, work)
                check_launches(calls)
                for index, replacement in (
                        (0, ["wrong-odin", *expected[0][1:]]),
                        (0, expected[0] + ["-vet"]),
                        (0, [*expected[0][:5], "-vet-packages:main", *expected[0][6:]]),
                        (1, expected[1][:1]),
                        (1, expected[1] + [expected[1][1]]),
                        (1, expected[1] + ["-extra"]),
                        (1, [expected[1][0], expected[3][1]]),
                        (1, [expected[3][0], expected[1][1]])):
                    altered = calls.copy()
                    altered[index] = replacement
                    with self.subTest(argv=replacement), self.assertRaisesRegex(AssertionError, "selection"):
                        check_launches(altered)
                # The producer still emits a passing count when the selector is omitted.
                missing = [expected[1][0]]
                calls.clear()
                runner(Path(missing[0]).name, missing, unit_count=4)
                with self.assertRaisesRegex(AssertionError, "selection"):
                    check_launches([expected[0], *calls, *expected[2:]])

                for changed, count in selections.items():
                    for said, code, reason in unit_evidence(count):
                        if reason is None or code != 0:
                            continue
                        calls.clear()
                        with self.subTest(argv=changed, output=said), self.assertRaises(SystemExit) as failure:
                            reconcile["run_units"](runner, work)
                        self.assertIn(reason, str(failure.exception))
                        self.assertEqual(calls[-1], next(argv for argv in expected[1::2] if argv[0] == changed))
                calls.clear()
                changed, code = "odin", 1
                with self.assertRaisesRegex(SystemExit, "build exited 1"):
                    reconcile["run_units"](runner, work)
                self.assertEqual(calls, expected[:1])

    def test_workflow_selection_rejects_invalid_evidence_even_without_its_boolean(self):
        draft = runpy.run_path(str(HERE / "workflow_draft/check.py"))
        selected = ("pkg.only",)
        failed = "Finished 1 test in 650µs. The test failed.\n - pkg.only \tguard\n"
        cases = [(passing(1), 0, (0,), selected, True), (passing(1), 0, (0,), None, True),
                 (failed, 1, (1,), selected, True),
                 (passing(1).replace("\n", "\r\n"), 0, (0,), selected, True),
                 (failed.replace("\n", "\r\n"), 1, (1,), selected, True)]
        cases += [(text, 0, (0,), selected, False) for text, status, reason in unit_evidence(1)
                  if status == 0 and reason is not None]
        cases += [(text, 1, (1,), names, False) for text, names in (
            (failed, ()), (failed, ("only",)), (failed.split("\n")[0], selected),
            (failed.replace("pkg.only", "pkg.other"), selected),
            (failed + " - pkg.only \tguard\n", selected),
            (failed + "All tests were successful.\n", selected),
            (failed + "+++ leak 8B\n", selected),
        )]
        for text, status, expect, names, valid in cases:
            with self.subTest(text=text, expect=expect, names=names), tempfile.TemporaryDirectory() as scratch:
                recorder = workflow.Recorder(lambda argv: (status, text.encode()))
                gate = draft["Gate"](scratch, scratch, popen=recorder)
                out, ok = workflow.test_run(gate.run, "direct", "fixture", names, 1, expect)
                self.assertEqual(ok, valid)
                self.assertEqual(one_summary(out, 1, failed=expect == (1,)), valid)
                if valid:
                    expected = text.replace("\r\n", "\n")
                    self.assertEqual(out, expected)
                    self.assertEqual(gate.selected("draft", "fixture", names, 1, expect), expected)
                    if "\r\n" in text:
                        self.assertIn(text.encode(), (Path(scratch) / "02-draft.log").read_bytes())
                else:
                    self.assertIn("invalid test evidence", out)
                    with self.assertRaises(draft["Failed"]):
                        gate.selected("draft", "fixture", names, 1, expect)

        for status in (1, -9, None):
            with tempfile.TemporaryDirectory() as scratch:
                popen = (workflow.ScriptedChild(passing(1).encode(), [None, 0], b"") if status is None else
                         workflow.Recorder(lambda argv: (status, passing(1).encode())))
                gate = draft["Gate"](scratch, scratch, popen=popen)
                with self.assertRaises(draft["Failed"]):
                    gate.selected("status", "fixture", selected, 1)

        with tempfile.TemporaryDirectory() as scratch:
            recorder = workflow.Recorder(lambda argv: (0, failed.encode()))
            gate = draft["Gate"](scratch, scratch, popen=recorder)
            with self.assertRaisesRegex(draft["Failed"], "exit 0"):
                gate.selected("wrong-failure-status", "fixture", selected, 1, (1,))
            out, ok = workflow.test_run(gate.run, "unsupported", "fixture", selected, 1, (0, 1))
            self.assertFalse(ok)
            self.assertIn("unsupported exit expectation", out)
            self.assertEqual(recorder.commands, [["fixture", "-tests:pkg.only"]])

        for expect in ((0,), (1,)):
            with tempfile.TemporaryDirectory() as scratch:
                failing = {"fixture": "guard\n"} if expect == (1,) else {}
                scripted = ScriptedVerdicts(workflow.ScriptedTests(
                    lambda ok, label: self.assertTrue(ok, label), {}, failing=failing))

                def answer(argv):
                    return expect[0], scripted("fixture", argv, expect).encode()

                recorder = workflow.Recorder(answer)
                gate = draft["Gate"](scratch, scratch, popen=recorder)
                text = gate.selected("scripted", "fixture", selected, 1, expect)
                self.assertTrue(one_summary(text, 1, failed=expect == (1,)))
                self.assertEqual(recorder.commands, [["fixture", "-tests:pkg.only"]])


class Race(unittest.TestCase):
    def test_one_success_and_one_documented_refusal(self):
        self.assertEqual(race_verdict.judge([FIRST, STALE], WANTS), (0, None))
        self.assertEqual(race_verdict.judge([STALE, SECOND], WANTS), (1, None))

    def refused(self, loser):
        winner, why = race_verdict.judge([FIRST, loser], WANTS)
        self.assertIsNone(winner, loser)
        self.assertIsNotNone(why, loser)

    def test_the_refusal_without_a_path_is_the_losing_write(self):
        # The shape that the command itself writes.
        bare = reply(STALE_BODY.replace('"path":["workHandover"],', ""))
        self.assertEqual(race_verdict.judge([FIRST, bare], WANTS), (0, None))
        self.assertEqual(race_verdict.judge([bare, SECOND], WANTS), (1, None))

    def test_only_a_200_resolver_refusal_loses(self):
        forbidden = STALE_BODY.replace('"path":["workHandover"],', "").replace("RESOLVER", "FORBIDDEN")
        losers = [reply(STALE_BODY, status=status)
                  for status in (b"000 Bad", b"100 Continue", b"600 Odd", b"500 Internal Server Error")]
        losers.append(reply(forbidden.replace("Resolver failed", "Forbidden")))
        losers.append(reply(STALE_BODY.replace('"data":null,', "")))
        for loser in losers:
            for replies in ([FIRST, loser], [loser, SECOND]):
                winner, why = race_verdict.judge(replies, WANTS)
                self.assertIsNone(winner, replies)
                self.assertIn("nor a refusal", why, replies)

    def test_a_transfer_coding_beside_the_length_is_refused(self):
        for coding in (b"Transfer-Encoding: chunked", b"tRaNsFeR-EnCoDiNg: identity"):
            winner, loser = (r.replace(b"\r\n\r\n", b"\r\n" + coding + b"\r\n\r\n", 1) for r in (FIRST, STALE))
            for replies, wants in (([winner, STALE], WANTS), ([STALE, winner], WANTS[::-1]),
                                   ([FIRST, loser], WANTS), ([loser, FIRST], WANTS[::-1])):
                with self.subTest(coding=coding, replies=replies):
                    index, why = race_verdict.judge(replies, wants)
                    self.assertIsNone(index)
                    self.assertIn("Transfer-Encoding", why)
            self.assertEqual(race_verdict.judge([FIRST, STALE], WANTS), (0, None))

    def test_a_missing_or_unreadable_reply_is_not_the_losing_write(self):
        for loser in (None, b"", b"not http", reply("<garbage>"), STALE[:-1], reply(b"\xff"),
                      reply(confirmed(), length=1), STALE.replace(b"Content-Length", b"X-Length")):
            self.refused(loser)

    def test_two_wins_or_two_refusals_are_not_a_race(self):
        self.assertIsNone(race_verdict.judge([STALE, STALE], WANTS)[0])
        self.assertIsNone(race_verdict.judge([FIRST, SECOND], WANTS)[0])
        self.assertIsNone(race_verdict.judge([FIRST], WANTS)[0])

    def test_a_partial_confirmation_is_no_confirmation(self):
        # The reply that the old verdict accepted, here completely framed.
        numeric = reply('{"data":{"workHandover":{"storeVersion":6}}}')
        swapped = json.loads(confirmed())["data"]["workHandover"]
        swapped = {name: swapped[name] for name in ("revision", "storeVersion", "generation", "attempt", "phase",
                                                    "entry")}
        short = json.loads(confirmed())["data"]["workHandover"]
        del short["entry"]
        wrong = [numeric, reply(json.dumps({"data": {"workHandover": swapped}})),
                 reply(json.dumps({"data": {"workHandover": short}})),
                 reply(confirmed(storeVersion="7")), reply(confirmed(phase="pending")),
                 reply(confirmed(extra="x")), reply(confirmed(entry="bb")),
                 reply(confirmed().replace('"storeVersion":"6"', '"storeVersion":6')),
                 reply(confirmed().replace('"entry":"aa"', '"entry":"aa","entry":"aa"')),
                 reply(confirmed(), status=b"500 Internal Server Error")]
        for response in wrong:
            self.assertIsNotNone(race_verdict.confirmation(response, WANTS[0]), response)
            self.assertIsNone(race_verdict.judge([response, STALE], WANTS)[0], response)
        self.assertIsNone(race_verdict.confirmation(FIRST, WANTS[0]))


class Fallback:
    """Emergency cleanup of the synthetic children of one setup. It shares no code
    with the owners under test, so that a broken owner stays visible: the tests
    assert exits and closed pipes before this runs. A child is registered as soon
    as it exists."""

    def __init__(self):
        self.children, self.streams, self.homes = [], [], []

    def register(self, process):
        self.children.append(process)
        # The real streams, also if a test puts a substitute in their place.
        self.streams.append([s for s in (process.stdin, process.stdout, process.stderr) if s is not None])
        return process

    def __enter__(self):
        return self

    def __exit__(self, _kind, failure, _trace):
        errors = []

        def attempt(action):
            try:
                action()
            except Exception as error:
                errors.append(f"fallback cleanup: {error!r}")

        # Scripted fixtures, which are no children of this process, end on this.
        for home in self.homes:
            attempt((home / "closed").touch)
        for process, streams in zip(self.children, self.streams):
            if process.returncode is None:
                attempt(process.kill)
                attempt(lambda: process.wait(timeout=60))
                for stream in streams:
                    # The child is gone, so reading what it left does not block.
                    if not stream.closed and stream.readable():
                        attempt(stream.read)
            for stream in streams:
                attempt(stream.close)
        if failure is not None:
            for error in errors:
                failure.add_note(error)
        elif errors:
            raise owned.RaceFailed("; ".join(errors))


def child(keep, code, *args, **kwargs):
    return keep.register(subprocess.Popen([sys.executable, "-B", "-c", code, *map(str, args)],
                                          stdout=subprocess.PIPE, stderr=subprocess.PIPE, **kwargs))


SLEEP = "import time; time.sleep(300)"


class ConcurrentDrainTests(unittest.TestCase):
    WRITER = """import sys, time
from pathlib import Path
for stream, byte, size in zip((sys.stdout, sys.stderr), 'oe', sys.argv[1:3]):
    stream.write(byte * int(size))
    stream.flush()
if len(sys.argv) == 4:
    Path(sys.argv[3]).touch()
    time.sleep(30)
"""

    def verify_collected(self, children, ended):
        for process, result in zip(children, ended):
            self.assertIsNotNone(process.returncode)
            self.assertEqual(process.returncode, result.code)
            self.assertTrue(all(stream.closed for stream in (process.stdout, process.stderr)))
            with self.assertRaises(ChildProcessError):
                os.waitpid(process.pid, os.WNOHANG)
        for first, repeated in zip(ended, owned.settle_all(children)):
            self.assertIs(first, repeated)

    def test_concurrent_capture_is_exact_or_withheld_for_each_child(self):
        limit = owned.CONCURRENT_PIPE_LIMIT
        self.assertEqual(limit, 1048576)
        for out, err in ((limit + 1, 17), (17, limit + 65536 * 3), (limit + 1, limit + 65536 * 3)):
            with self.subTest(out=out, err=err), Fallback() as keep:
                children = [child(keep, self.WRITER, *sizes)
                            for sizes in ((out, err), (limit, limit), (17, 17))]
                ended = owned.settle_all(children, limit=10)
                errors = [f"{name} exceeded {limit} bytes"
                          for name, size in (("stdout", out), ("stderr", err)) if size > limit]
                self.assertCountEqual(ended[0].errors, errors)
                self.assertEqual(ended[0]._replace(errors=[]), owned.Ended(b"", b"", 0, False, []))
                self.assertEqual(ended[1], owned.Ended(b"o" * limit, b"e" * limit, 0, False, []))
                self.assertEqual(ended[2], owned.Ended(b"o" * 17, b"e" * 17, 0, False, []))
                self.verify_collected(children, ended)

    def test_concurrent_overflow_survives_timeout_and_peer_completion(self):
        limit = owned.CONCURRENT_PIPE_LIMIT
        with tempfile.TemporaryDirectory() as scratch, Fallback() as keep:
            marker = Path(scratch) / "written"
            held = child(keep, self.WRITER, limit + 1, 0, marker)
            peer = child(keep, self.WRITER, 17, 17)
            ended = owned.settle_all([peer, held], limit=2)
            self.assertTrue(marker.exists(), "writer did not finish the excess write")
            self.assertEqual(ended[0], owned.Ended(b"o" * 17, b"e" * 17, 0, False, []))
            self.assertEqual(ended[1], owned.Ended(b"", b"", -signal.SIGKILL, True,
                                                 [f"stdout exceeded {limit} bytes"]))
            self.verify_collected([peer, held], ended)


# Says its name on stderr, then writes the marker that the test waits for.
SPEAK = ("import pathlib, sys, time; sys.stderr.write(sys.argv[1]); sys.stderr.flush(); "
         "pathlib.Path(sys.argv[2]).write_text('1'); time.sleep(300)")


def speaking(keep, scratch, name, code=SPEAK, limit=60.0, **kwargs):
    marker = Path(scratch) / name
    process = child(keep, code, name + "-diagnostic", marker, **kwargs)
    owned.wait_marker(marker, process, limit=limit)
    return process


class Host:
    def __init__(self, process, fails):
        self.proc, self.fails = process, fails

    def finish(self):
        if self.fails:
            raise OSError("synthetic finish failure")
        return owned.settle(self.proc, 1.0)


class Unclosable:
    closed = False

    def close(self):
        raise OSError("synthetic close failure")


class Ownership(unittest.TestCase):
    def assert_gone(self, process):
        self.assertIsNotNone(process.returncode)
        for stream in (process.stdout, process.stderr):
            self.assertTrue(stream is None or stream.closed)

    def test_a_setup_that_fails_leaves_no_child(self):
        with tempfile.TemporaryDirectory() as scratch:
            # The second launch fails; the first child is already owned.
            with self.assertRaises(FileNotFoundError):
                with Fallback() as keep:
                    speaking(keep, scratch, "first")
                    speaking(keep, scratch, "second", executable=str(Path(scratch) / "absent"))
            self.assertEqual(len(keep.children), 1)
            self.assert_gone(keep.children[0])
            # The marker never appears, so speaking does not return the child.
            with self.assertRaisesRegex(owned.RaceFailed, "no marker"):
                with Fallback() as keep:
                    speaking(keep, scratch, "third")
                    speaking(keep, scratch, "mute", code=SLEEP, limit=0.2)
            self.assertEqual(len(keep.children), 2)
            for process in keep.children:
                self.assert_gone(process)

    def test_a_failing_finish_does_not_skip_the_sibling(self):
        with tempfile.TemporaryDirectory() as scratch, Fallback() as keep:
            first, second = speaking(keep, scratch, "first"), speaking(keep, scratch, "second")
            outcomes = owned.finish_hosts([Host(first, True), Host(second, False)])
            (value, error, left), (sibling, none, nothing) = outcomes
            self.assertIsNone(value)
            self.assertIn("synthetic finish failure", error)
            self.assertIn(b"first-diagnostic", left.err)
            self.assertEqual((none, nothing), (None, None))
            self.assertIn(b"second-diagnostic", sibling.err)
            self.assertTrue(sibling.timed_out)
            self.assert_gone(first)
            self.assert_gone(second)

    def test_a_failing_cleanup_step_is_reported_and_the_child_is_reaped(self):
        with Fallback() as keep:
            process = child(keep, SLEEP, stdin=subprocess.PIPE)
            real = process.stdin
            process.stdin = Unclosable()
            try:
                [left] = owned.reap([process], grace=1.0)
            finally:
                real.close()
            self.assertTrue(any("synthetic close failure" in error for error in left.errors), left.errors)
            self.assert_gone(process)

    def test_second_spawn_failure_reaps_the_first(self):
        with tempfile.TemporaryDirectory() as scratch, Fallback() as keep:
            started = []

            def first():
                started.append(speaking(keep, scratch, "first"))
                return started[0]

            def second():
                raise OSError("synthetic spawn failure")

            with self.assertRaisesRegex(OSError, "synthetic spawn failure") as caught:
                owned.race_processes([first, second])
            self.assert_gone(started[0])
            notes = " ".join(caught.exception.__notes__)
            self.assertIn("first-diagnostic", notes)
            self.assertIn(f"exit {started[0].returncode}", notes)

    def test_a_writer_timeout_reaps_both(self):
        with tempfile.TemporaryDirectory() as scratch, Fallback() as keep:
            started = []

            def stuck():
                started.append(speaking(keep, scratch, "stuck"))
                return started[-1]

            def done():
                started.append(child(keep, "print('done-output')"))
                started[-1].wait(timeout=60)
                return started[-1]

            with self.assertRaisesRegex(owned.RaceFailed, "writer 0 timed out") as caught:
                owned.race_processes([stuck, done], limit=2.0)
            for process in started:
                self.assert_gone(process)
            notes = " ".join(caught.exception.__notes__)
            self.assertIn("stuck-diagnostic", notes)
            self.assertIn("done-output", notes)

    def test_second_thread_start_failure_releases_the_first(self):
        made = []

        class Refusing(threading.Thread):
            def start(self):
                if made:
                    raise RuntimeError("synthetic start failure")
                made.append(self)
                super().start()

        ran = []
        with self.assertRaisesRegex(RuntimeError, "synthetic start failure"):
            owned.race_threads([lambda: ran.append(0), lambda: ran.append(1)], thread_factory=Refusing)
        self.assertFalse(made[0].is_alive())
        self.assertEqual(ran, [])

    def test_a_raising_call_fails_the_race(self):
        def broken():
            raise ConnectionError("synthetic post failure")

        with self.assertRaisesRegex(owned.RaceFailed, "synthetic post failure"):
            owned.race_threads([lambda: b"ok", broken])
        self.assertEqual(owned.race_threads([lambda: 1, lambda: 2]), [1, 2])

    def test_a_stuck_call_is_unblocked_although_one_unblock_fails(self):
        release = threading.Event()
        alive = []

        def stuck():
            alive.append(threading.current_thread())
            release.wait(300)

        def bad():
            raise OSError("synthetic unblock failure")

        with self.assertRaisesRegex(owned.RaceFailed, "did not finish.*0 still run.*synthetic unblock failure"):
            owned.race_threads([stuck, lambda: 1], limit=1.0, unblock=[bad, release.set])
        self.assertFalse(alive[0].is_alive())

    def test_fixtures_end_and_markers_are_bounded(self):
        with tempfile.TemporaryDirectory() as scratch, Fallback() as keep:
            home = Path(scratch)
            marker = home / "launch-k"
            code = owned.FIXTURE_PRELUDE + "open(os.path.join(_home, 'launch-k'), 'w').write('1')\ntime.sleep(300)\n"
            process = child(keep, code, env=dict(os.environ, HOME=scratch))
            self.assertEqual(owned.wait_marker(marker, process, limit=60.0), "1")
            with self.assertRaisesRegex(owned.RaceFailed, "no marker"):
                owned.wait_marker(home / "launch-withheld", process, limit=0.2)
            owned.end_fixtures(home)
            self.assertEqual(process.wait(timeout=60), 143)
            self.assertFalse((home / "shutdown").exists())
            self.assertFalse((home / "closed").exists())


# A launched command in the place of noko: it starts one scripted fixture, the
# text of argv[1], and waits for it.
COMMAND = """
import subprocess, sys
subprocess.run([sys.executable, "-B", "-c", sys.argv[1]], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
               stderr=subprocess.DEVNULL)
"""


def fixture(marker):
    """A scripted fixture that reports itself and then waits to be ended. The
    file late would show that it outlived that."""
    report = f"open(os.path.join(_home, {marker!r}), 'w').write(str(os.getpid()))\n" if marker else ""
    return owned.FIXTURE_PRELUDE + report + "time.sleep(300)\nopen(os.path.join(_home, 'late'), 'w')\n"


class Injected(Exception):
    pass


def writes(keep, out, then="time.sleep(300)"):
    """A child that writes out to stdout and then runs then."""
    return child(keep, f"import sys, time; sys.stdout.write({out!r}); sys.stdout.flush(); {then}",
                 stdin=subprocess.DEVNULL)


class Readiness(unittest.TestCase):
    """The capped line reader and the ownership of a child that starts."""

    def assert_reaped(self, process):
        self.assertIsNotNone(process.returncode)
        self.assertTrue(process.stdout.closed and process.stderr.closed)

    def refused(self, out, why, read, then="time.sleep(300)", seconds=60.0):
        with Fallback() as keep:
            process = writes(keep, out, then)
            with self.assertRaisesRegex(owned.NotReady, why) as caught:
                owned.started(process, lambda p: owned.read_line(p.stdout, seconds, limit=4096))
            self.assertEqual(caught.exception.read, read)
            self.assert_reaped(process)

    def test_a_stall_an_oversized_line_and_an_early_end_are_bounded(self):
        # The stall has one byte and no end of line.
        self.refused("x", "no line", b"x", seconds=20.0)
        self.refused("a" * 5000, "longer than 4096", b"a" * 4096)
        self.refused("ab", "end of output", b"ab", then="sys.exit(0)")

    def test_a_line_that_cannot_be_judged_leaves_no_child(self):
        def port(process):
            return json.loads(owned.read_line(process.stdout, 60.0))["port"]

        for out, error in (("not json\n", ValueError), ('{"ready":true}\n', KeyError)):
            with self.subTest(out=out), Fallback() as keep:
                process = writes(keep, out)
                with self.assertRaises(error):
                    owned.started(process, port)
                self.assert_reaped(process)

    def test_the_output_behind_the_line_is_not_taken(self):
        with Fallback() as keep:
            process = writes(keep, "ready\nrest one\nrest two\n", "sys.exit(0)")
            self.assertEqual(owned.started(process, lambda p: owned.read_line(p.stdout, 60.0)), b"ready\n")
            self.assertEqual(owned.settle(process).out, b"rest one\nrest two\n")

    def host(self, keep, out, then="time.sleep(300)"):
        """A synthetic one-shot host: it takes its secret, writes out and runs then."""
        return child(keep, f"import sys, time; sys.stdin.read(); sys.stdout.write({out!r}); sys.stdout.flush(); {then}",
                     stdin=subprocess.PIPE)

    def test_a_host_that_cannot_be_used_is_reaped_before_the_caller_goes_on(self):
        url = "http://127.0.0.1:{}/graphql\n"
        for out, then, why in (
                ("h", "time.sleep(300)", "no line"),
                ("a" * 5000, "time.sleep(300)", "longer than 4096"),
                ("http://127.0.0.1:8", "sys.exit(0)", "end of output"),
                ("listening\n", "time.sleep(300)", "not a loopback URL"),
                (url.format(0), "time.sleep(300)", "not a loopback URL"),
                (url.format(70000), "time.sleep(300)", "not a loopback URL")):
            for refusable in (False, True):
                with self.subTest(out=out[:20], refusable=refusable), Fallback() as keep:
                    process = self.host(keep, out, then)
                    got = owned.announce(process, b"secret\n", refusable, seconds=20.0)
                    self.assertIsNone(got.port)
                    self.assertIn(why, got.failure)
                    self.assertEqual(got.line, out[:4096])
                    self.assertIsNotNone(got.left.code)
                    self.assert_reaped(process)

    def test_only_a_refusable_host_may_end_without_an_announcement(self):
        for refusable in (True, False):
            with self.subTest(refusable=refusable), Fallback() as keep:
                process = self.host(keep, "", "sys.stderr.write('refused'); sys.exit(1)")
                got = owned.announce(process, b"secret\n", refusable, seconds=60.0)
                self.assertIsNone(got.port)
                if refusable:
                    self.assertIsNone(got.failure)
                    left = owned.settle(process)
                    self.assertEqual((left.code, left.out, left.err), (1, b"", b"refused"))
                else:
                    self.assertIn("end of output", got.failure)
                    self.assertEqual(got.left.err, b"refused")
                    self.assert_reaped(process)

    def test_a_host_can_refuse_before_reading_the_secret(self):
        for out, failure in (
                ("", None),
                ("partial", "end of output"),
                ("http://127.0.0.1:1/graphql\n", "stdin closed before the secret was sent")):
            with self.subTest(out=out), Fallback() as keep:
                process = child(keep, "import sys; sys.stdout.write(sys.argv[1]); "
                                "sys.stderr.write('refused'); sys.exit(1)", out,
                                stdin=subprocess.PIPE)
                self.assertEqual(process.wait(timeout=10), 1)
                got = owned.announce(process, b"secret\n", refusable=True)
                self.assertIsNone(got.port)
                self.assertEqual(got.line, out)
                if failure is None:
                    self.assertIsNone(got.failure)
                    left = owned.settle(process)
                else:
                    self.assertIn(failure, got.failure)
                    left = got.left
                self.assertEqual((left.code, left.out, left.err), (1, b"", b"refused"))
                self.assert_reaped(process)

    def test_an_announced_host_keeps_what_follows_and_a_failed_exchange_reaps_it(self):
        with Fallback() as keep:
            process = self.host(keep, "http://127.0.0.1:65535/graphql\ntail\n", "sys.exit(0)")
            got = owned.announce(process, b"secret\n", seconds=60.0)
            self.assertEqual((got.line, got.port, got.failure), ("http://127.0.0.1:65535/graphql\n", 65535, None))
            self.assertEqual(owned.settle(process).out, b"tail\n")
        with Fallback() as keep:
            process = self.host(keep, "http://127.0.0.1:1/graphql\n")
            self.assertEqual(owned.announce(process, b"secret\n", seconds=60.0).port, 1)
            with self.assertRaises(Injected) as caught:
                with owned.exchanging(process):
                    raise Injected()
            self.assertIsNotNone(caught.exception.left.code)
            self.assert_reaped(process)

    def test_a_ready_line_in_a_log_follows_notices_or_fails_in_time(self):
        ready = b'{"ready":true}'
        schedules = b'{"ready"'
        with tempfile.TemporaryDirectory() as scratch, Fallback() as keep:
            log = Path(scratch) / "log"
            process = child(keep, SLEEP)
            tail = b"d" * 9000 + b"\n"
            log.write_bytes(b"notice\n" * 2000 + ready + b"\n" + tail)
            before = log.read_bytes()
            seen = Reads(log)
            self.assertEqual(owned.wait_line(seen, process, schedules, 60.0), ready)
            self.assertEqual(log.read_bytes(), before)
            # Bounded reads, one after another, and none behind the ready line.
            self.assertLessEqual(max(seen.sizes), 4096)
            self.assertLessEqual(sum(seen.got), len(before) - len(tail) + 4096)
            # Without a prefix the first line is the answer.
            self.assertEqual(owned.wait_line(log, process, seconds=60.0), b"notice")
            exact = b'{"ready"' + b"x" * (4096 - 9)
            log.write_bytes(exact + b"\n")
            self.assertEqual(owned.wait_line(log, process, schedules, 60.0), exact)
            for over in (exact + b"x\n", b"a" * 4096, b"a" * 5000 + b"\n" + ready + b"\n"):
                log.write_bytes(over)
                with self.assertRaisesRegex(owned.NotReady, "longer than"):
                    owned.wait_line(log, process, schedules, 60.0)
            log.write_bytes(b'{"rea')
            with self.assertRaisesRegex(owned.NotReady, "no ready line"):
                owned.wait_line(log, process, schedules, 0.2)

            def finish():
                time.sleep(0.3)
                with log.open("ab") as out:
                    out.write(b'dy":true}\n')

            writer = threading.Thread(target=finish)
            log.write_bytes(b'{"rea')
            writer.start()
            try:
                self.assertEqual(owned.wait_line(log, process, schedules, 60.0), ready)
            finally:
                writer.join(60)
            log.write_bytes(b"notice\n")
            process.kill()
            process.wait(timeout=60)
            with self.assertRaisesRegex(owned.NotReady, "exited"):
                owned.wait_line(log, process, schedules, 60.0)


    def test_a_server_that_has_ended_is_not_ready_however_complete_its_line(self):
        ready = b'{"ready":true,"port":12345,"probe_token":"fixture"}'

        # What the schedules harness does with a new server.
        def prepare(log):
            def judge(process):
                info = json.loads(owned.wait_line(log, process, b'{"ready"', 60.0, live=True))
                return info["ready"], info["port"], info["probe_token"]

            return judge

        with tempfile.TemporaryDirectory() as scratch:
            log = Path(scratch) / "log"
            log.write_bytes(b"notice\n" + ready + b"\ntail\n")
            with Fallback() as keep:
                process = writes(keep, '{"stopped":true}\n', "sys.exit(0)")
                process.wait(timeout=60)
                with self.assertRaisesRegex(owned.NotReady, "exited 0") as caught:
                    owned.started(process, prepare(log))
                self.assertEqual(caught.exception.left.code, 0)
                self.assert_reaped(process)
            with Fallback() as keep:
                process = child(keep, SLEEP)
                self.assertEqual(owned.started(process, prepare(log)), (True, 12345, "fixture"))
                self.assertIsNone(process.returncode)
                self.assertEqual(log.read_bytes(), b"notice\n" + ready + b"\ntail\n")


class Reads:
    """A log that only allows bounded reads in order, and records them."""

    def __init__(self, path):
        self.path, self.sizes, self.got = path, [], []

    def open(self, mode, buffering):
        owner, stream = self, self.path.open(mode, buffering=buffering)

        class Handle:
            def __enter__(self):
                return self

            def __exit__(self, *_):
                stream.close()

            def read(self, size):
                assert 0 < size, size
                owner.sizes.append(size)
                chunk = stream.read(size)
                owner.got.append(len(chunk))
                return chunk

        return Handle()


class Crash(unittest.TestCase):
    """owned.crash, the deliberate end of a server."""

    def test_it_sends_kill_and_nothing_before_it(self):
        with Fallback() as keep:
            process = child(keep, SLEEP)
            with mock.patch.object(process, "send_signal", wraps=process.send_signal) as sent:
                self.assertEqual(owned.crash(process).code, -signal.SIGKILL)
                self.assertEqual(sent.call_args_list, [mock.call(signal.SIGKILL)])
            self.assertTrue(process.stdout.closed and process.stderr.closed)

    def test_an_early_exit_and_a_late_drain_are_failures(self):
        with Fallback() as keep:
            process = child(keep, "pass")
            process.wait(timeout=60)
            with self.assertRaisesRegex(owned.RaceFailed, "ended before the crash"):
                owned.crash(process)
        with Fallback() as keep:
            process = child(keep, SLEEP)
            late = [subprocess.TimeoutExpired("drain", 1.0), (b"", b"")]
            with mock.patch.object(process, "communicate", side_effect=late):
                with self.assertRaisesRegex(owned.RaceFailed, "not a clean crash"):
                    owned.crash(process)


class Services_Agent(unittest.TestCase):
    """The offline agent of the events and schedules gates."""

    def box(self, scratch):
        folder = Path(scratch) / "box.one"
        record = folder / "record"
        record.mkdir(parents=True)
        return folder, record

    def start(self, keep, folder, record, *argv):
        claude = services_agent.install(folder, record)
        keep.homes.append(record)
        asked = folder / "prompt"
        asked.write_text('{"message":{"content":[{"text":"synthetic"}]}}\n')
        with asked.open("rb") as stdin:
            return keep.register(subprocess.Popen([str(claude), *argv], stdin=stdin, stdout=subprocess.PIPE,
                                                  stderr=subprocess.PIPE))

    def test_it_reports_the_model_it_was_given_and_no_other(self):
        self.assertIn("\nuser=fixture-model\n", services_agent.settings())
        for model in ("fixture-model", "another-fixture"):
            with self.subTest(model=model), tempfile.TemporaryDirectory() as scratch, Fallback() as keep:
                folder, record = self.box(scratch)
                left = owned.settle(self.start(keep, folder, record, "--model", model))
                self.assertEqual(left.code, 0, left)
                frames = [json.loads(line) for line in left.out.splitlines()]
                self.assertEqual(frames[0]["model"], model)
                self.assertEqual(list(frames[-1]["modelUsage"]), [model])
        with tempfile.TemporaryDirectory() as scratch, Fallback() as keep:
            folder, record = self.box(scratch)
            left = owned.settle(self.start(keep, folder, record))
            self.assertEqual((left.code, left.out), (96, b""))

    def test_a_held_fixture_ends_by_its_folder_and_no_pid_is_signalled(self):
        with tempfile.TemporaryDirectory() as scratch, Fallback() as keep:
            folder, record = self.box(scratch)
            (record / "mode").write_text("hold")
            # A PID of an earlier start that may belong to anything by now.
            (record / "ledger").write_text(json.dumps({"prompt": "old", "argv": [], "pid": os.getpid()}) + "\n")
            ledger = record / "ledger"
            first = ledger.read_text()
            held = self.start(keep, folder, record, "--model", "fixture-model")
            deadline = time.monotonic() + 60
            while ledger.read_text() == first and time.monotonic() < deadline:
                time.sleep(0.02)
            self.assertIsNone(held.poll())
            with mock.patch.object(os, "kill") as kill:
                services_agent.close_below(Path(scratch))
                self.assertEqual(kill.call_args_list, [])
            self.assertEqual(held.wait(timeout=60), 143)
            owned.wait_unlocked(record, limit=5.0)
            # A start after the end does nothing: no second launch is recorded.
            after = ledger.read_text()
            late = owned.settle(self.start(keep, folder, record, "--model", "fixture-model"))
            self.assertEqual((late.code, ledger.read_text()), (143, after))

    def test_a_woken_fixture_replies_and_a_transient_end_allows_the_next(self):
        with tempfile.TemporaryDirectory() as scratch, Fallback() as keep:
            folder, record = self.box(scratch)
            (record / "mode").write_text("hold")
            held = self.start(keep, folder, record, "--model", "fixture-model")
            owned.wait_marker(record / "ledger", held, limit=60.0)
            services_agent.wake(record, held.pid)
            left = owned.settle(held)
            self.assertEqual(left.code, 0, left)
            self.assertEqual(json.loads(left.out.splitlines()[-1])["result"], "answer")
            services_agent.end(record)
            (record / "mode").unlink()
            self.assertEqual(owned.settle(self.start(keep, folder, record, "--model", "fixture-model")).code, 0)


class Private_Fixture(unittest.TestCase):
    """scripts/private_fixture.py with a stub in the place of a test binary."""

    STUB = ("import os, pathlib, sys, time; print(os.environ['TMPDIR']); "
            "assert os.environ['TMPDIR'] == os.environ['TMP'] == os.environ['TEMP'] == os.getcwd(); "
            "print(sys.argv[1], flush=True); time.sleep(float(sys.argv[3])); sys.exit(int(sys.argv[2]))")

    def test_an_exit_a_timeout_and_a_count_mismatch_are_told_apart(self):
        user = subprocess.run(["getconf", "DARWIN_USER_TEMP_DIR"], check=True, capture_output=True,
                              timeout=30).stdout.decode().strip()
        script = HERE.parent / "scripts" / "private_fixture.py"
        # said, exit of the stub, pause, expected count, wrapper exit, child status, timed out, reason
        cases = (("Finished 7 tests", "0", "0", 7, 0, "0", "false", "command exit 0, 7 tests"),
                 ("Finished 7 tests", "7", "0", 7, 7, "7", "false", "command exit 7"),
                 ("Finished 2 tests", "0", "0", 7, 3, "0", "false", "the output does not report 7 finished tests"),
                 ("Finished 2 tests", "0", "300", 2, 124, "-9", "true", "ran longer than 20 seconds"))
        # Below the user temporary directory, whose ancestors pass the check.
        with tempfile.TemporaryDirectory(dir=os.path.realpath(user)) as scratch:
            base = Path(scratch).resolve()
            for number, (said, code, pause, tests, want, child_status, timed_out, reason) in enumerate(cases):
                with self.subTest(number=number):
                    log = base / f"{number}.log"
                    done = python(script, "--log", log, "--tests", tests, "--chdir", "--root", base / "root",
                                  "--timeout", "20", "--", sys.executable, "-B", "-c", self.STUB, said, code, pause)
                    text = log.read_text()
                    self.assertEqual(done.returncode, want, (done.stdout, done.stderr))
                    self.assertEqual(text.splitlines()[-1],
                                     f"private_fixture: child={child_status} timeout={timed_out} exit={want} "
                                     f"reason={reason}")
                    fixture = Path(text.splitlines()[0].removeprefix("fixture "))
                    self.assertTrue(fixture.is_relative_to(base / "root"), fixture)
                    self.assertIn(f"\n{fixture}\n{said}\n", text)
            log = base / "absent.log"
            done = python(script, "--log", log, "--tests", "1", "--root", base / "root", "--", base / "absent")
            self.assertEqual(done.returncode, 127, done.stdout)
            self.assertIn("child=none timeout=false exit=127 reason=command not started", log.read_text())
            open_root = base / "open"
            open_root.mkdir()
            open_root.chmod(0o777)
            done = python(script, "--log", base / "open.log", "--tests", "1", "--root", open_root / "root", "--",
                          sys.executable, "-B", "-c", "print('Finished 1 test')")
            self.assertEqual(done.returncode, 2, done.stdout)
            self.assertIn(b"others can write", done.stderr)


class Launched(unittest.TestCase):
    """The ownership that the lifecycle harness's Agent delegates to."""

    def assert_ended(self, home, process):
        self.assertIsNotNone(process.returncode)
        self.assertTrue(process.stdout.closed and process.stderr.closed)
        self.assertTrue((home / "closed").exists())
        self.assertFalse((home / "late").exists())
        owned.wait_unlocked(home, limit=5.0)

    def launch(self, keep, owner, home, marker):
        keep.homes.append(home)
        return keep.register(owner.start([sys.executable, "-B", "-c", COMMAND, fixture(marker)],
                                         env=dict(os.environ, HOME=str(home))))

    def test_a_failure_after_each_marker_ends_command_and_fixture(self):
        for key in "ctoqu":
            with self.subTest(key=key), tempfile.TemporaryDirectory() as scratch, Fallback() as keep:
                home = Path(scratch)
                with self.assertRaises(Injected):
                    with owned.Launches(home, grace=1.0) as owner:
                        process = self.launch(keep, owner, home, f"launch-{key}")
                        owner.launched(key, process, limit=60.0)
                        if key == "o":
                            # The deliberate orphan: the fixture outlives its command.
                            process.kill()
                        raise Injected()
                self.assert_ended(home, process)

    def test_a_withheld_marker_fails_and_cleans_up(self):
        with tempfile.TemporaryDirectory() as scratch, Fallback() as keep:
            home = Path(scratch)
            with self.assertRaisesRegex(owned.RaceFailed, "no marker"):
                with owned.Launches(home, grace=1.0) as owner:
                    process = self.launch(keep, owner, home, None)
                    owner.launched("c", process, limit=1.0)
            self.assert_ended(home, process)

    def test_a_fixture_that_registers_after_the_end_does_nothing(self):
        with tempfile.TemporaryDirectory() as scratch, Fallback() as keep:
            home = Path(scratch)
            keep.homes.append(home)
            pause = ("import os, time\n"
                     "open(os.path.join(os.environ['HOME'], 'paused'), 'w').write('1')\n"
                     "while not os.path.exists(os.path.join(os.environ['HOME'], 'go')):\n"
                     "    time.sleep(0.02)\n")
            late = child(keep, pause + fixture("launch-late"), env=dict(os.environ, HOME=scratch))
            try:
                owned.wait_marker(home / "paused", late, limit=60.0)
                with owned.Launches(home, grace=1.0):
                    pass
                (home / "go").write_text("")
                self.assertEqual(late.wait(timeout=60), 143)
                self.assertFalse((home / "launch-late").exists())
                self.assertFalse((home / "late").exists())
            finally:
                owned.reap([late], grace=0.0)


DECLARED = "Spec_Context :: struct {\n\tspecialist_test_hooks: ^Spec_Faults, // = nil\n}\n"
READS = ('x :: proc() {\n\tif ctx.specialist_test_hooks != nil && ctx.specialist_test_hooks.plans == p {}\n'
         '\tread = ctx.specialist_test_hooks.cancel_read\n\t// ctx.specialist_test_hooks = &f\n'
         '\t/* a /* nested */ specialist_test_hooks = x */\n\ts := "specialist_test_hooks = x"\n'
         '\tq := Queue{hooks = ctx.specialist_test_hooks, count = 1}\n}\n')


class Seam_Guard(unittest.TestCase):
    """The guard of the seams of the specialist commands."""

    def test_the_command_sources_pass(self):
        # They include the unrelated assignments to the faults of the manager.
        self.assertEqual(seam_guard.writes(HERE.parent / "odin/cmd/noko"), [])

    def test_only_production_writes_are_found(self):
        injected = (
            "\tctx.specialist_test_hooks = &hooks\n",
            "\tserve.ctx.specialist_test_hooks.plans = a\n",
            "\tctx := Spec_Context{command = c, specialist_test_hooks\n\t\t= &hooks}\n",
            "\tctx.specialist_test_hooks^ = {}\n",
            "\tctx.specialist_test_hooks, n = &hooks, 1\n",
            "\tfill(&ctx.specialist_test_hooks)\n",
        )
        with tempfile.TemporaryDirectory() as scratch:
            sources = Path(scratch)
            (sources / "context.odin").write_text(DECLARED + READS)
            (sources / "seam_test.odin").write_text("\tf.ctx.specialist_test_hooks = &f.faults\n")
            self.assertEqual(seam_guard.writes(sources), [])
            for line in injected:
                (sources / "new.odin").write_text(line)
                self.assertEqual(seam_guard.writes(sources), ["new.odin:1"], line)

    def test_a_missing_or_unreadable_input_fails(self):
        with tempfile.TemporaryDirectory() as scratch:
            sources = Path(scratch)
            for directory in (sources, sources / "absent"):
                with self.assertRaises(seam_guard.Unusable):
                    seam_guard.writes(directory)
            (sources / "context.odin").write_text(DECLARED)
            # A directory with the name of a source cannot be read.
            (sources / "broken.odin").mkdir()
            with self.assertRaises(OSError):
                seam_guard.writes(sources)


if __name__ == "__main__":
    unittest.main()
