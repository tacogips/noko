"""Regression tests of the replay report controls of the provider transport gate.

    python -B tests/provider_transport/gate/evidence_test.py

Standard library only. No build, replay or network step runs.
"""

import contextlib
import io
import json
import pathlib
import sys
import tempfile
import unittest
from unittest import mock

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import common  # noqa: E402
import evidence  # noqa: E402
import run  # noqa: E402
from pathlib import Path
sys.path.append(str(Path(__file__).resolve().parents[3] / "scripts"))
import check_modes  # noqa: E402

CONTROLS = (
    "control/replay-report-mutant-mixed-set-accepted",
    "control/replay-report-modes",
    "control/replay-report-baseline-traces",
    "control/replay-report-adapter_control-missing",
    "control/replay-report-baseline-rows",
    "control/replay-report-steps-below",
    "control/replay-report-duplicate-witness",
    "control/replay-report-failing",
)


def passing_report():
    names = list(evidence.REQUIRED_WITNESSES)
    names += [f"filler{i}Test" for i in range(evidence.WITNESSES - len(names))]
    traces = evidence.WITNESSES + len(evidence.SEEDS) * evidence.TRACES

    def entry():
        summary = {"traces": traces, "unexplained": 0, "steps": 4000, "rows": 4000, "failing": []}
        return {
            "baseline": dict(summary),
            "adapter_control": dict(summary),
            "restored": dict(summary),
            "mutants": {name: {"status": "DETECTED"} for name in evidence.REPLAY_CONTROL_NAMES},
        }

    return {"witnesses": names, "modes": {mode: entry() for mode in evidence.MODES}, "survivors": []}


def failed_baseline_report():
    """What replay.py writes when a baseline disagrees: no mutants, no restored."""
    report = passing_report()
    for entry in report["modes"].values():
        del entry["mutants"], entry["adapter_control"], entry["restored"]
        entry["baseline"]["unexplained"] = 2
    return report


class StubGate:
    """Records verdicts. The replay step only points at a prepared report."""

    def __init__(self, logs):
        self.logs = logs
        self.results = {}
        self.notes = {}

    def run(self, name, argv, **_):
        self.results[name] = False
        return False, f"Logs and traces: {self.logs}\n"

    def ok(self, name, note):
        self.results[name] = True
        self.notes[name] = note

    def fail(self, name, why):
        self.results[name] = False
        self.notes[name] = why


def gate_replay(report):
    with tempfile.TemporaryDirectory() as tmp:
        base = pathlib.Path(tmp)
        (base / "report.json").write_text(json.dumps(report))
        gate = StubGate(base)
        run.replay(gate, base, faults=True)
        return gate


class DamagedReports(unittest.TestCase):
    def test_passing_report_yields_every_rejected_copy(self):
        report = passing_report()
        self.assertEqual(evidence.replay_report(report), [])
        damaged = evidence.damaged_reports(report)
        self.assertEqual([text for _, text in damaged],
                         ["mutant mixed-set-accepted", "modes", "baseline traces", "adapter_control missing",
                          "baseline rows", "steps below", "duplicate witness", "failing"])
        for copy, text in damaged:
            self.assertTrue(any(text in p for p in evidence.replay_report(copy)), text)
        self.assertEqual(evidence.replay_report(report), [])

    def test_baseline_only_report(self):
        full = passing_report()
        self.assertTrue(evidence.replay_report(full, faults=False))
        report = dict(full, modes={
            mode: {"baseline": entry["baseline"]} for mode, entry in full["modes"].items()
        })
        self.assertEqual(evidence.replay_report(report, faults=False), [])
        damaged = evidence.damaged_reports(report, faults=False)
        self.assertEqual([text for _, text in damaged],
                         ["modes", "baseline traces", "baseline rows", "steps below",
                          "duplicate witness", "failing"])
        for copy, text in damaged:
            self.assertTrue(any(text in p for p in evidence.replay_report(copy, faults=False)), text)

    def test_failed_baseline_without_mutants_is_a_value_error(self):
        report = failed_baseline_report()
        problems = evidence.replay_report(report)
        self.assertIn("none restored missing", problems)
        self.assertIn(f"{check_modes.last()} mutant mixed-set-accepted is None", problems)
        with self.assertRaisesRegex(ValueError, "none restored missing"):
            evidence.damaged_reports(report)
        self.assertNotIn("mutants", report["modes"]["none"])

    def test_missing_mode_or_baseline_is_a_value_error(self):
        no_mode = failed_baseline_report()
        del no_mode["modes"][check_modes.last()]
        no_baseline = passing_report()
        del no_baseline["modes"][check_modes.last()]["baseline"]
        for report, wanted in ((no_mode, "modes"), (no_baseline, f"{check_modes.last()} baseline missing")):
            self.assertTrue(any(wanted in p for p in evidence.replay_report(report)), wanted)
            with self.assertRaisesRegex(ValueError, wanted):
                evidence.damaged_reports(report)


class Publishes(common.Gate):
    """The real gate around a command that exits zero and publishes what the control says."""

    def __init__(self, logs, mode):
        super().__init__(logs, {})
        self.mode = mode

    def run(self, name, argv, **kw):
        out = next((pathlib.Path(str(a)[5:]) for a in argv if str(a).startswith("-out:")), None)
        if out is not None and self.mode is not None:
            out.write_text("#!/bin/sh\n")
            out.chmod(self.mode)
        return super().run(name, [sys.executable, "-c", "pass"], **kw)


class Planned(common.Gate):
    """The real gate with every command recorded and replaced: a compile leaves an
    executable, the witness run leaves its traces, a test binary prints `said`."""

    def __init__(self, logs, said, omit=()):
        super().__init__(logs, {})
        self.said, self.omit, self.plan = said, omit, []

    def run(self, name, argv, **kw):
        argv = [str(a) for a in argv]
        self.plan.append((name, argv))
        out = next((pathlib.Path(a[5:]) for a in argv if a.startswith("-out:")), None)
        if out is not None:
            out.write_text("#!/bin/sh\n")
            out.chmod(0o700)
        if "--out-itf" in argv:
            directory = pathlib.Path(argv[argv.index("--out-itf") + 1]).parent
            for trace in run.SLOT_RUNS:
                if trace not in self.omit:
                    (directory / f"{trace}.itf.json").write_text("{}")
        said = self.said if name.startswith("native/test-") else "axiom audit ok"
        return super().run(name, [sys.executable, "-c", "import sys; print(sys.argv[1])", said], **kw)


def planned_native(said, omit=()):
    with tempfile.TemporaryDirectory() as tmp:
        base = pathlib.Path(tmp)
        gate = Planned(base, said, omit)
        traces = run.slot_model(gate, base)
        run.native_tests(gate, base, traces)
        return gate, traces


class CommandPlan(unittest.TestCase):
    PASSING = f"[INFO ] {run.WITNESS_MARK}\nFinished 90 tests in 3s. All tests were successful."

    def test_one_compile_and_one_unfiltered_run_with_the_witness_per_mode(self):
        gate, traces = planned_native(self.PASSING)
        self.assertTrue(all(ok for _, ok, _, _ in gate.results), gate.results)
        names = [name for name, _ in gate.plan]
        self.assertLess(names.index("slot/quint-witnesses"), names.index(f"native/build-{common.MODES[0]}"))
        compiles = [argv for _, argv in gate.plan if argv[0] == "odin"]
        self.assertEqual(len(compiles), len(common.MODES))
        wanted = ["build", "odin/providertransport", "-build-mode:test"]
        self.assertEqual([argv[1:4] for argv in compiles], [wanted] * len(common.MODES))
        for argv in compiles:
            for flag in ("-vet", "-define:ODIN_TEST_THREADS=1", run.BAD_MEMORY_FATAL, f"-define:SLOT_TRACE_DIR={traces}"):
                self.assertIn(flag, argv)
        binaries = [a[5:] for argv in compiles for a in argv if a.startswith("-out:")]
        runs = [argv for name, argv in gate.plan if name.startswith("native/test-")]
        self.assertEqual(runs, [[binary] for binary in binaries])  # no selection: every test, once

    def test_missing_witness_evidence_fails(self):
        for said in ("Finished 90 tests in 3s.", self.PASSING + f"\n{run.WITNESS_MARK}", run.WITNESS_MARK):
            gate, _ = planned_native(said)
            failed = [name for name, ok, _, _ in gate.results if not ok]
            self.assertEqual(failed, [f"native/test-{mode}" for mode in common.MODES], said)

    def test_a_missing_trace_fails(self):
        gate, _ = planned_native(self.PASSING, omit=("lost_job_claim_run",))
        self.assertEqual([name for name, ok, _, _ in gate.results if not ok], ["slot/traces"])

    def test_the_gate_and_the_test_name_the_same_runs(self):
        source = (common.PKG / "launch_darwin_test.odin").read_text()
        self.assertIn("[?]string{" + ", ".join(f'"{name}"' for name in run.SLOT_RUNS) + "}", source)
        self.assertIn(f'log.info("{run.WITNESS_MARK}")', source)


class MissingExecutable(unittest.TestCase):
    def test_a_zero_exit_without_an_executable_fails_the_build_step(self):
        for name in ("consumer/public-build-none", "control/trace-build"):
            for mode, ok in ((None, False), (0o600, False), (0o700, True)):
                with tempfile.TemporaryDirectory() as tmp:
                    gate = Publishes(pathlib.Path(tmp), mode)
                    out = pathlib.Path(tmp) / "probe"
                    out.write_text("stale")
                    out.chmod(0o700)
                    self.assertIs(run.build(gate, name, "src", "none", out), ok, (name, mode))
                    self.assertEqual([(r[0], r[1]) for r in gate.results], [(name, ok)])
                    self.assertEqual(gate.finish(), 0 if ok else 1, (name, mode))

    def test_an_absent_result_fails_the_verdict_by_name(self):
        with tempfile.TemporaryDirectory() as tmp:
            gate = common.Gate(pathlib.Path(tmp), {})
            wanted = run.required_results()
            gate.require(*wanted)
            for name in wanted[1:]:
                gate.ok(name, "recorded")
            self.assertEqual(gate.finish(), 1)
            self.assertEqual([r[0] for r in gate.results if not r[1]], [wanted[0]])


def scripted_step(outcomes, made, events=None):
    """A step that writes a sentinel, then answers each wait from the script: an
    exit status or an exception to raise. No process exists. events records each
    wait in order with what else the caller records there."""

    class Step:
        pid = 4242
        returncode = None

        def __init__(self, argv, *, stdout, **_):
            stdout.write(b"SENTINEL before the limit\n")
            stdout.flush()
            self.script = list(outcomes)
            self.timeouts = []
            made.append(self)

        def wait(self, timeout=None):
            self.timeouts.append(timeout)
            if events is not None:
                events.append(("wait", timeout))
            outcome = self.script.pop(0)
            if isinstance(outcome, BaseException):
                raise outcome
            self.returncode = outcome
            return outcome

    return Step


def close_fails(events, refuse_append):
    """open for the runner: the step's output closes for real and then reports a
    failure. With refuse_append the later diagnosis cannot be written."""

    class Closing:
        def __init__(self, file):
            self.file = file

        def __enter__(self):
            return self.file

        def __exit__(self, *_):
            self.file.close()
            events.append("close")
            raise OSError("raw detail")

    def opened(path, mode="r", *args, **kwargs):
        if mode == "wb":
            return Closing(open(path, mode, *args, **kwargs))
        if mode == "a" and refuse_append:
            raise PermissionError("raw detail")
        return open(path, mode, *args, **kwargs)

    return opened


class StepTimeout(unittest.TestCase):
    def test_a_failed_close_of_the_output_leaves_the_step_supervised(self):
        late = common.subprocess.TimeoutExpired("step", 1)
        full, reap = common.STEP_TIMEOUT, common.REAP_TIMEOUT
        kill = ("kill", 4242, common.signal.SIGKILL)
        sentinel = b"SENTINEL before the limit\n"
        timed = f"timed out after {full} s"
        # waits, expect_fail, recorded status, events up to the close, diagnosis
        rows = (
            ([late, -9], None, "timeout(-9)", [("wait", full), kill, ("wait", reap)], timed, -9),
            ([late, -9], ["SENTINEL"], "timeout(-9)", [("wait", full), kill, ("wait", reap)], timed, -9),
            ([0], None, "error(0)", [("wait", full)], "failed after its start", 0),
            ([3], ["SENTINEL"], "error(3)", [("wait", full)], "failed after its start", 3),
        )

        def unreadable(*_, **__):
            raise PermissionError("raw detail")

        for script, expect_fail, status, supervised, what, final in rows:
            for fault in (None, "append", "read"):
                with self.subTest(status=status, expect_fail=expect_fail, fault=fault), \
                        tempfile.TemporaryDirectory() as tmp:
                    made, events, printed = [], [], io.StringIO()
                    gate = common.Gate(
                        pathlib.Path(tmp), {}, spawn=scripted_step(script, made, events),
                        killpg=lambda pid, sig: events.append(("kill", pid, sig)))
                    broken_read = mock.patch.object(pathlib.Path, "read_text", unreadable) \
                        if fault == "read" else contextlib.nullcontext()
                    with mock.patch.object(common, "open", close_fails(events, fault == "append"), create=True), \
                            broken_read, contextlib.redirect_stdout(printed):
                        ok, text = gate.run(
                            "slow/step", ["never-run"], expect_fail=expect_fail,
                            check=lambda _: events.append("check") or "")
                        finished = gate.finish()
                    self.assertFalse(ok)
                    self.assertEqual(finished, 1)
                    self.assertEqual(events, supervised + ["close"])
                    log = pathlib.Path(tmp) / "slow_step.log"
                    self.assertEqual(gate.results, [("slow/step", False, status, log)])
                    diagnosis = f"\ngate: {what}, errors: close OSError, final status {final}\n".encode()
                    wanted = sentinel if fault == "append" else sentinel + diagnosis
                    self.assertEqual(log.read_bytes(), wanted)
                    self.assertEqual(text, "" if fault == "read" else wanted.decode())
                    said = printed.getvalue()
                    self.assertEqual("evidence not appended: PermissionError" in said, fault == "append")
                    self.assertEqual("evidence not read: PermissionError" in said, fault == "read")
                    for private in ("raw detail", "SENTINEL", "never-run"):
                        self.assertNotIn(private, said)

    def test_partial_output_the_diagnosis_and_the_status_survive_a_failed_wait(self):
        late = common.subprocess.TimeoutExpired("step", 1)
        full, reap = common.STEP_TIMEOUT, common.REAP_TIMEOUT
        # name, waits, signal error, recorded status, wait bounds, signals, log evidence
        rows = (
            ("reaped at once", [late, -9], None, "timeout(-9)", [full, reap], 1, ["timed out"]),
            ("reaped on the second attempt", [late, late, -9], None, "timeout(-9)",
             [full, reap, reap], 2, ["timed out"]),
            ("never reaped", [late, late, late], None, "timeout(unreaped)",
             [full, reap, reap], 2, ["timed out"]),
            ("signal refused", [late, -9], PermissionError, "timeout(-9)",
             [full, reap], 1, ["signal PermissionError"]),
            ("wait failed", [OSError(), -9], None, "error(-9)", [full, reap], 1, ["wait OSError"]),
            ("reap failed", [late, OSError(), -9], None, "timeout(-9)",
             [full, reap, reap], 2, ["reap OSError"]),
        )
        for row, script, signal_error, status, bounds, kills, evidence_texts in rows:
            for expect_fail in (None, ["SENTINEL"]):
                with self.subTest(row=row, expect_fail=expect_fail), tempfile.TemporaryDirectory() as tmp:
                    made, signals = [], []

                    def killpg(pid, sig):
                        signals.append((pid, sig))
                        if signal_error is not None:
                            raise signal_error()

                    gate = common.Gate(pathlib.Path(tmp), {}, spawn=scripted_step(script, made), killpg=killpg)
                    ok, text = gate.run("slow/step", ["never-run"], expect_fail=expect_fail)
                    self.assertFalse(ok)
                    self.assertIn("SENTINEL before the limit", text)
                    for said in evidence_texts:
                        self.assertIn(said, text)
                    self.assertIn(f"final status {status[status.index('(') + 1:-1]}", text)
                    name, passed, recorded, log = gate.results[0]
                    self.assertEqual((name, passed, recorded), ("slow/step", False, status))
                    self.assertEqual(log.read_text(), text)
                    self.assertEqual(made[0].timeouts, bounds)
                    self.assertEqual(signals, [(4242, common.signal.SIGKILL)] * kills)
                    self.assertEqual(gate.finish(), 1)

    def test_a_refused_start_is_not_a_timeout(self):
        with tempfile.TemporaryDirectory() as tmp:
            gate = common.Gate(pathlib.Path(tmp), {})
            ok, text = gate.run("absent/step", [pathlib.Path(tmp) / "no-such-program"], expect_fail=["could not run"])
            self.assertFalse(ok)
            self.assertEqual(text, "")
            self.assertEqual(gate.results[0][2], "unstarted")
            self.assertIn("could not run: FileNotFoundError", gate.results[0][3].read_text())


def refused_io(refused_mode=None, refused_read=False):
    """Patches that refuse one kind of evidence operation of the runner."""
    def opened(path, mode="r", *args, **kwargs):
        if mode == refused_mode:
            raise PermissionError("raw detail")
        return open(path, mode, *args, **kwargs)

    def unreadable(*_, **__):
        raise PermissionError("raw detail")

    patches = [mock.patch.object(common, "open", opened, create=True)]
    if refused_read:
        patches.append(mock.patch.object(pathlib.Path, "read_text", unreadable))
    return patches


class EvidenceIo(unittest.TestCase):
    def run_step(self, script, patches, **kwargs):
        with tempfile.TemporaryDirectory() as tmp:
            made, checked, printed = [], [], io.StringIO()
            gate = common.Gate(pathlib.Path(tmp), {}, spawn=scripted_step(script, made), killpg=lambda *_: None)
            with contextlib.ExitStack() as stack, contextlib.redirect_stdout(printed):
                for patch in patches:
                    stack.enter_context(patch)
                ok, text = gate.run("io/step", ["never-run"], check=lambda _: checked.append(1) or "", **kwargs)
                finished = gate.finish()
            log = pathlib.Path(tmp) / "io_step.log"
            self.assertFalse(ok)
            self.assertEqual(finished, 1)
            self.assertEqual(len(gate.results), 1)
            self.assertNotIn("raw detail", printed.getvalue())
            return gate.results[0], text, log.read_bytes() if log.exists() else None, checked, printed.getvalue()

    def test_an_unreadable_log_is_not_judged(self):
        for code, expect_fail in ((0, None), (-9, ["SENTINEL"])):
            result, text, bytes_, checked, said = self.run_step(
                [code], refused_io(refused_read=True), expect_fail=expect_fail)
            self.assertEqual(result[1:3], (False, code))
            self.assertEqual((text, checked), ("", []))
            self.assertEqual(bytes_, b"SENTINEL before the limit\n")
            self.assertIn("evidence not read: PermissionError", said)

    def test_a_mismatch_that_cannot_be_appended_still_fails_once(self):
        result, text, bytes_, _, said = self.run_step([0], refused_io("a"), expect_fail=["absent"])
        self.assertEqual(result[1:3], (False, 0))
        self.assertEqual(bytes_, b"SENTINEL before the limit\n")
        self.assertEqual(text, bytes_.decode())
        self.assertIn("evidence not appended: PermissionError", said)

    def test_an_unstarted_step_whose_note_cannot_be_written_is_recorded(self):
        def unwritable(*_, **__):
            raise PermissionError("raw detail")

        def refused(*_, **__):
            raise FileNotFoundError("raw detail")

        with tempfile.TemporaryDirectory() as tmp:
            printed = io.StringIO()
            gate = common.Gate(pathlib.Path(tmp), {}, spawn=refused)
            with mock.patch.object(pathlib.Path, "write_text", unwritable), contextlib.redirect_stdout(printed):
                ok, text = gate.run("io/step", ["never-run"])
                self.assertFalse(gate.ok("io/note", "kept"))
                self.assertEqual(gate.finish(), 1)
            self.assertEqual((ok, text), (False, ""))
            self.assertEqual([(r[0], r[1], r[2]) for r in gate.results],
                             [("io/step", False, "unstarted"), ("io/note", False, "check")])
            self.assertNotIn("raw detail", printed.getvalue())


def axiom_log(names, body="depends on axioms: [propext,\n Classical.choice, Quot.sound]"):
    return "".join(f"'ProviderTransport.{name}' {body}\n" for name in names)


class AxiomReports(unittest.TestCase):
    def test_the_pinned_theorems_are_those_the_proof_prints(self):
        source = (common.PT / "Session.lean").read_text()
        printed = tuple(line.split()[-1] for line in source.splitlines() if line.startswith("#print axioms "))
        self.assertEqual(printed, evidence.THEOREMS)

    def test_a_complete_log_passes_in_any_order(self):
        self.assertEqual(evidence.lean_problems(axiom_log(reversed(evidence.THEOREMS))), [])
        free = axiom_log(evidence.THEOREMS[:1], "does not depend on any axioms")
        self.assertEqual(evidence.lean_problems(free + axiom_log(evidence.THEOREMS[1:])), [])
        whole = axiom_log(evidence.THEOREMS)
        wrapped = axiom_log(evidence.THEOREMS, "depends on axioms: [propext,\n Classical.choice,\n Quot.sound]")
        # One prefix per report: a report's own lines are not framed again.
        framed = "".join(
            "info: Session.lean:1:0: " + axiom_log([name]).removesuffix("\n") + " \t\r\n"
            for name in evidence.THEOREMS
        )
        for row, text in (("wrapped", wrapped), ("framed", framed), ("no final newline", whole.rstrip("\n"))):
            with self.subTest(row=row):
                self.assertEqual(evidence.lean_problems(text), [])

    def test_every_damaged_log_fails(self):
        names = list(evidence.THEOREMS)
        damaged = [("empty log", "")]
        for at, name in enumerate(names):
            damaged.append((f"without {name}", axiom_log(names[:at] + names[at + 1:])))
        damaged += [
            ("substituted by a duplicate", axiom_log(names[:-1] + names[:1])),
            ("an extra duplicate", axiom_log(names + names[:1])),
            ("an extra theorem", axiom_log(names + ["other"])),
            ("wrong namespace", axiom_log(names[1:]) +
             f"'Other.{names[0]}' does not depend on any axioms\n"),
            ("anonymous", "depends on axioms: [propext]\n" * len(names)),
            ("unclosed list", axiom_log(names[1:]) + axiom_log(names[:1], "depends on axioms: [propext")),
        ]
        for body in ("[]", "[propext, ]", "[, propext]", "[propext, Extra.axiom]", "[sorryAx]"):
            damaged.append((body, axiom_log(names[1:]) + axiom_log(names[:1], f"depends on axioms: {body}")))
        # One report of nine does not end where its line does.
        for row, form in (("a second list end", "depends on axioms: [propext], Extra.axiom]"),
                          ("text after the free form", "does not depend on any axioms, Extra.axiom"),
                          ("an extra bracket", "depends on axioms: [propext]]")):
            damaged.append((row, axiom_log(names[1:]) + axiom_log(names[:1], form)))
        damaged.append(("placeholder", axiom_log(names) + "declaration uses sorry\n"))
        for row, text in damaged:
            with self.subTest(row=row):
                self.assertNotEqual(evidence.lean_problems(text), [])


class GateReplay(unittest.TestCase):
    def test_failed_report_fails_closed_without_controls(self):
        report = failed_baseline_report()
        gate = gate_replay(report)
        self.assertIs(gate.results["replay/report"], False)
        self.assertEqual(gate.notes["replay/report"], "; ".join(evidence.replay_report(report)))
        self.assertIs(gate.results["control/replay-report"], False)
        self.assertEqual([n for n in gate.results if n.startswith("control/replay-report-")], [])

    def test_passing_report_keeps_all_controls(self):
        gate = gate_replay(passing_report())
        self.assertIs(gate.results["replay/report"], True)
        for name in CONTROLS:
            self.assertIs(gate.results[name], True, name)
        self.assertNotIn("control/replay-report", gate.results)


if __name__ == "__main__":
    unittest.main()
