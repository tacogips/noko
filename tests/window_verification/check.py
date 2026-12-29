"""Independent check of the window command plans, with adversarial controls.

usage: python -B tests/window_verification/check.py

The expected commands are written out here from the recipes at 14d2441 and do
not use the planner factories. No Odin, Lean, Quint or noko process runs.
"""
from collections import Counter
from contextlib import nullcontext, redirect_stderr, redirect_stdout
from dataclasses import replace
import io
import json
import os
from pathlib import Path
import runpy
import shutil
import subprocess
import tempfile
import tomllib
import unittest
from unittest import mock

import plan as planner
import run as runner
import sys
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
NAMES = ",".join("flowcore.window_" + n for n in """
room_counts_source_workers_and_join refills_before_the_slowest_sibling_settles
empty_has_zero_workers_and_one_join open_fails_on_shortage_without_state
rejects_duplicate_start_and_stale_receipts failure_drains_and_never_joins
cancel_racing_last_success_is_not_a_join refused_start_has_no_phantom_join
budget_bounds_every_debit join_bytes_stop_at_the_exact_ceiling
schedules_agree_for_254_items_in_any_completion_order""".split())
SAFE = "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1"
RAVEN = "-custom-attribute:raven_checked,raven_wrap"
NOKO = "odin build odin/cmd/noko -vet -vet-packages:main,tui"
BOTH = ("none", "speed")
DEPS = "python -B .agents/skills/odin-package-design/scripts/deps.py"
FORBID = "--forbid odin/flowrun --forbid odin/adapter --forbid odin/flowapi --forbid odin/cmd --forbid vendor/raven"
UNIT = "python -B tests/durable_window/unit_check.py {work}/window-unit"


def pair(script, prefix=""):
    return f"python -B {script} {{work}}/{prefix}debug/noko {{work}}/{prefix}speed/noko"


DURABLE = [
    "odin/runstate/window.odin",
    "odin/runstate/window_test.odin",
    f"{DEPS} odin/runstate --require odin/flowcore {FORBID}",
    f"{DEPS} odin/runstore --require odin/runstate {FORBID}",
    UNIT,
]
for m in ("none", "speed"):
    DURABLE += [
        f"odin test odin/runstate -vet -o:{m} {SAFE} -out:{{work}}/runstate-{m}",
        f"odin test odin/flowplan/local -vet -o:{m} {SAFE} -out:{{work}}/local-{m}",
        f"odin test {{root}}/odin/runstore -vet -o:{m} {SAFE} -out:{{work}}/runstore-{m}",
        f"odin test {{root}}/odin/runhost -vet -o:{m} {SAFE} -define:ODIN_TEST_JSON_REPORT={{work}}/runhost-{m}.json -out:{{work}}/runhost-{m}",
    ]
DURABLE += [
    ".raven/raven lean prove odin/runstate/proofs/Window.lean",
    "python -B tests/durable_window/model_check.py",
    f"{NOKO} -debug -out:{{work}}/debug/noko",
    f"{NOKO} -o:speed -out:{{work}}/speed/noko",
    pair("tests/durable_window/cli_check.py"),
    pair("tests/durable_window/staged_check.py"),
    f"{NOKO} -debug -define:RUNHOST_DRIVER=true -out:{{work}}/driver-debug/noko",
    f"{NOKO} -o:speed -define:RUNHOST_DRIVER=true -out:{{work}}/driver-speed/noko",
    pair("tests/durable_window/fault_check.py", "driver-"),
]
FANOUT = ["odin/flowcore/window.odin", "odin/flowcore/window_test.odin"]
for m in ("none", "speed"):
    FANOUT += [
        f"odin test odin/flowcore -vet -o:{m} {SAFE} -define:ODIN_TEST_NAMES={NAMES} -define:ODIN_TEST_JSON_REPORT={{work}}/window-{m}.json -out:{{work}}/window-{m}",
        f"odin test odin/flowcore -vet -o:{m} {SAFE} -out:{{work}}/flowcore-{m}",
        f"odin test odin/flowrun -vet -o:{m} {RAVEN} {SAFE} -out:{{work}}/flowrun-{m}",
    ]
    FANOUT += [f"odin test odin/{p} -vet -o:{m} {SAFE} -out:{{work}}/{p.split('/')[-1]}-{m}"
               for p in ("flowplan", "flowplan/local", "planhost", "planhost/cli")]
FANOUT += [
    f"{NOKO} -debug -out:{{work}}/debug/noko",
    f"{NOKO} -o:speed -out:{{work}}/speed/noko",
    pair("tests/fanout_window/check.py"),
    "python -B odin/flowrun/window_replay/check.py",
]
QUICK = [
    "odin/flowcore/window.odin", "odin/flowcore/window_test.odin",
    UNIT + " --debug-only",
    f"odin test odin/flowcore -vet -o:none {SAFE} -define:ODIN_TEST_NAMES={NAMES} -define:ODIN_TEST_JSON_REPORT={{work}}/window-none.json -out:{{work}}/window-none",
]
DUPLICATES = Counter([
    f"{NOKO} -debug -out:{{work}}/debug/noko",
    f"{NOKO} -o:speed -out:{{work}}/speed/noko",
    f"odin test odin/flowplan/local -vet -o:none {SAFE} -out:{{work}}/local-none",
    f"odin test odin/flowplan/local -vet -o:speed {SAFE} -out:{{work}}/local-speed",
])
# The counted packages of the quick unit script, fixed here and not read from the
# runner: with the focused names they are the total the task describes.
PACKAGES = (("runstate", "runstate", 16), ("runhost", "runhost", 50),
            ("runstore", "runstore", 11), ("flowplan/local", "local", 10))
UNITS = tuple(f"unit_check ok odin/{package} none {count} tests" for package, _, count in PACKAGES)
QUICK_TOTAL = sum(count for _, _, count in PACKAGES) + len(NAMES.split(","))
AUDIT = "axiom audit ok: x (3 declarations, 2 theorems, only propext/Classical.choice/Quot.sound)\n"


# The default run, written out: -o:none only, and an empty argument for the absent optimized binary.
def empty_pair(script, prefix=""):
    return f"python -B {script} {{work}}/{prefix}debug/noko "


DEFAULT_DURABLE = [
    "odin/runstate/window.odin",
    "odin/runstate/window_test.odin",
    f"{DEPS} odin/runstate --require odin/flowcore {FORBID}",
    f"{DEPS} odin/runstore --require odin/runstate {FORBID}",
    UNIT,
    f"odin test odin/runstate -vet -o:none {SAFE} -out:{{work}}/runstate-none",
    f"odin test odin/flowplan/local -vet -o:none {SAFE} -out:{{work}}/local-none",
    f"odin test {{root}}/odin/runstore -vet -o:none {SAFE} -out:{{work}}/runstore-none",
    f"odin test {{root}}/odin/runhost -vet -o:none {SAFE} -define:ODIN_TEST_JSON_REPORT={{work}}/runhost-none.json -out:{{work}}/runhost-none",
    ".raven/raven lean prove odin/runstate/proofs/Window.lean",
    "python -B tests/durable_window/model_check.py",
    f"{NOKO} -debug -out:{{work}}/debug/noko",
    empty_pair("tests/durable_window/cli_check.py"),
    empty_pair("tests/durable_window/staged_check.py"),
    f"{NOKO} -debug -define:RUNHOST_DRIVER=true -out:{{work}}/driver-debug/noko",
    empty_pair("tests/durable_window/fault_check.py", "driver-"),
]
DEFAULT_FANOUT = [
    "odin/flowcore/window.odin",
    "odin/flowcore/window_test.odin",
    f"odin test odin/flowcore -vet -o:none {SAFE} -define:ODIN_TEST_NAMES={NAMES} -define:ODIN_TEST_JSON_REPORT={{work}}/window-none.json -out:{{work}}/window-none",
    f"odin test odin/flowcore -vet -o:none {SAFE} -out:{{work}}/flowcore-none",
    f"odin test odin/flowrun -vet -o:none {RAVEN} {SAFE} -out:{{work}}/flowrun-none",
    f"odin test odin/flowplan -vet -o:none {SAFE} -out:{{work}}/flowplan-none",
    f"odin test odin/flowplan/local -vet -o:none {SAFE} -out:{{work}}/local-none",
    f"odin test odin/planhost -vet -o:none {SAFE} -out:{{work}}/planhost-none",
    f"odin test odin/planhost/cli -vet -o:none {SAFE} -out:{{work}}/cli-none",
    f"{NOKO} -debug -out:{{work}}/debug/noko",
    empty_pair("tests/fanout_window/check.py"),
    "python -B odin/flowrun/window_replay/check.py",
]


def commands(steps):
    return [" ".join(s.argv) for s in steps if s.kind != "reuse"]


WINDOWS = DURABLE + [c for c in FANOUT if c not in DUPLICATES]
REUSED = ["test:flowplan/local:none", "test:flowplan/local:speed", "build:debug", "build:speed"]
EXPECTED = {"durable": (DURABLE, []), "fanout": (FANOUT, []), "quick": (QUICK, []),
            "windows": (WINDOWS, REUSED)}


def expected_cwd(command):
    prefix = "odin test {root}/odin/"
    return "fixture:" + command[len(prefix):].split()[0] if command.startswith(prefix) else "root"


def matches(selector, steps):
    """Whether a plan runs exactly the expected commands, where, and what it reuses."""
    wanted, reused = EXPECTED[selector]
    real = [s for s in steps if s.kind != "reuse"]
    return (commands(steps) == wanted
            and [s.kind for s in real] == [expected_kind(c) for c in wanted]
            and [s.cwd for s in real] == [expected_cwd(c) for c in wanted]
            and [s.share for s in steps if s.kind == "reuse"] == reused)


def expected_kind(command):
    if command.startswith("odin/"):
        return "require"
    if "ODIN_TEST_NAMES=" in command:
        return "focused"
    if "ODIN_TEST_JSON_REPORT=" in command:
        return "host"
    if " lean prove " in command:
        return "proof"
    if "--debug-only" in command:
        return "unit"
    return "run"


def scratch():
    return tempfile.TemporaryDirectory(dir=os.environ.get("RAVEN_RUN_DIR") or None)


class Recorder:
    """Stands in for every child process. `fail` is the index of a failing call."""

    def __init__(self, fail=None, audit=AUDIT, finished=(11,), units=UNITS, transcript=None):
        self.calls, self.fail, self.audit = [], fail, audit
        self.finished, self.units = finished, units
        self.transcript = transcript  # the focused output verbatim, when set

    def __call__(self, argv, cwd, capture):
        if Path(cwd) != ROOT:
            assert (Path(cwd) / ".raven").is_dir() and not list((Path(cwd) / ".raven").iterdir())
            assert [p.name for p in Path(cwd).iterdir()] == [".raven"]
        self.calls.append((tuple(argv), Path(cwd)))
        if argv[:2] == ["odin", "build"]:
            Path(argv[-1].removeprefix("-out:")).write_bytes(b"x")
        write_report(argv)
        out = ""
        if argv[1:3] == ["lean", "prove"]:
            out = self.audit
        elif "--debug-only" in argv:
            out = "".join(line + "\n" for line in self.units)
        elif capture:
            out = "".join(map(success, self.finished)) if self.transcript is None else self.transcript
        return (1 if len(self.calls) - 1 == self.fail else 0), out


def write_report(argv, transform=lambda rows: rows):
    for arg in argv:
        if arg.startswith("-define:ODIN_TEST_JSON_REPORT="):
            package = Path(argv[2]).name
            names = NAMES.split(",") if package == "flowcore" else runner.HOST
            rows = transform([dict(name=name.split(".")[1], success=True, start_time=1, end_time=2)
                              for name in names])
            Path(arg.split("=", 1)[1]).write_text(json.dumps(
                dict(total=len(rows), success=len(rows), packages={package: rows})))


def success(count):
    """The runner line of a passing run, as core:testing writes it."""
    verdict = "The test was" if count == 1 else "All tests were"
    return f"Finished {count} test{'' if count == 1 else 's'} in 1s. {verdict} successful.\n"


def execute(steps, record, snapshot=lambda root: "same"):
    with scratch() as work, redirect_stdout(io.StringIO()) as log:
        runner.Executor(ROOT, work, record, snapshot).execute(steps)
        return work, log.getvalue()


class Plans(unittest.TestCase):
    def test_default_commands(self):
        for selector, wanted in (("durable", DEFAULT_DURABLE), ("fanout", DEFAULT_FANOUT), ("quick", QUICK)):
            self.assertEqual(commands(planner.plan(selector, ("none",))), wanted, selector)
        steps = planner.plan("windows", ("none",))
        shared = [f"{NOKO} -debug -out:{{work}}/debug/noko",
                  f"odin test odin/flowplan/local -vet -o:none {SAFE} -out:{{work}}/local-none"]
        self.assertEqual(commands(steps), DEFAULT_DURABLE + [c for c in DEFAULT_FANOUT if c not in shared])
        self.assertEqual([s.share for s in steps if s.kind == "reuse"], ["test:flowplan/local:none", "build:debug"])
        record = Recorder()
        execute(steps, record)
        self.assertEqual(len(record.calls), len(commands(steps)) - 4)

    def test_exact_commands(self):
        for selector, wanted in (("durable", DURABLE), ("fanout", FANOUT), ("quick", QUICK)):
            self.assertEqual(commands(planner.plan(selector, BOTH)), wanted, selector)
        remaining = Counter(DURABLE) + Counter(FANOUT) - DUPLICATES
        both = commands(planner.plan("windows", BOTH))
        self.assertEqual(Counter(both), remaining)
        order = DURABLE + [c for c in FANOUT if c not in DUPLICATES]
        self.assertEqual(both, order)
        self.assertEqual(Counter(DURABLE) + Counter(FANOUT) - Counter(both), DUPLICATES)

    def test_mutated_plans_are_rejected(self):
        flags = (("-o:none", "-o:speed"), ("-o:speed", "-o:none"), ("-debug", "-o:speed"),
                 ("-vet", "-vet-unused"),
                 ("-define:RUNHOST_DRIVER=true", "-define:RUNHOST_DRIVER=false"),
                 ("-define:ODIN_TEST_THREADS=1", "-define:ODIN_TEST_THREADS=2"))
        chosen = "window_budget_bounds_every_debit"
        other = "window_stale_receipts_never_authorize_more_work"
        for selector in EXPECTED:
            steps = planner.plan(selector, BOTH)
            self.assertTrue(matches(selector, steps), selector)
            for i, step in enumerate(steps):
                mutants = [[], [step, step]]  # dropped, then run twice
                if step.kind != "reuse":
                    mutants += [[replace(step, argv=step.argv + ("-define:X=1",))],
                                [replace(step, cwd="fixture:x")]]
                    for old, new in flags:
                        if old in step.argv:
                            argv = tuple(new if a == old else a for a in step.argv)
                            mutants.append([replace(step, argv=argv)])
                    if any(chosen in a for a in step.argv):
                        argv = tuple(a.replace(chosen, other) for a in step.argv)
                        mutants.append([replace(step, argv=argv)])
                for mutant in mutants:
                    changed = steps[:i] + mutant + steps[i + 1:]
                    self.assertFalse(matches(selector, changed), (selector, step.phase, mutant))

    def test_split_packages_are_required(self):
        for selector in ("durable", "windows"):
            steps = planner.plan(selector, BOTH)
            index = next(i for i, s in enumerate(steps) if s.phase == "package boundary runstate")
            argv = tuple("odin/flowrun" if a == "odin/flowcore" else a for a in steps[index].argv)
            self.assertNotEqual(argv, steps[index].argv)
            changed = steps[:index] + [replace(steps[index], argv=argv)] + steps[index + 1:]
            self.assertFalse(matches(selector, changed), (selector, "runstate requires flowrun"))
        for selector in ("fanout", "windows"):
            steps = planner.plan(selector, BOTH)
            full = [s for s in steps if s.phase.startswith("unit tests full flowcore ")]
            self.assertEqual(len(full), 2)
            for step in full:
                without = [s for s in steps if s != step]
                self.assertFalse(matches(selector, without), (selector, "no full flowcore run"))

    def test_reuse_cwd_and_output_ownership(self):
        steps = planner.plan("windows", BOTH)
        self.assertEqual(sorted(s.share for s in steps if s.kind == "reuse"), sorted(planner.SHARED))
        self.assertEqual([s.cwd for s in steps if s.cwd != "root"], ["fixture:runstore", "fixture:runhost"] * 2)
        outputs = [s.output for s in steps if s.output and s.kind != "reuse"]
        self.assertEqual(len(outputs), len(set(outputs)))
        self.assertEqual(sum(s.argv[:2] == ("odin", "test") and s.kind in ("run", "host")
                             and "ODIN_TEST_NAMES" not in " ".join(s.argv) for s in steps), 18)

    def test_execution(self):
        for selector, wanted in (("durable", DURABLE), ("fanout", FANOUT), ("quick", QUICK)):
            record = Recorder()
            policy = (nullcontext() if selector == "quick"
                      else mock.patch.object(check_modes, "release", return_value=True))
            with policy:
                work, log = execute(planner.plan(selector, BOTH), record)
            expected = [c.replace("{work}", work).replace("{root}", str(ROOT))
                        for c in wanted if not c.startswith("odin/")]
            self.assertEqual([" ".join(argv) for argv, _ in record.calls], expected)
            fixtures = [cwd for _, cwd in record.calls if cwd != ROOT]
            self.assertEqual(len(fixtures), 4 if selector == "durable" else 0)
            self.assertEqual(len(set(fixtures)), len(fixtures))
            if selector != "quick":
                self.assertIn("ok compile noko debug", log)
        record = Recorder()
        with mock.patch.object(check_modes, "release", return_value=True):
            _, log = execute(planner.plan("windows", BOTH), record)
        self.assertEqual(len(record.calls), len(DURABLE) + len(FANOUT) - 4 - sum(DUPLICATES.values()))
        self.assertEqual(log.count("s ok reuse "), 4)

    @mock.patch.object(check_modes, "release", return_value=True)
    def test_every_failure_stops_at_once(self, _release):
        steps = planner.plan("windows", BOTH)
        total = Recorder()
        execute(steps, total)
        for index in range(len(total.calls)):
            record = Recorder(fail=index)
            with self.assertRaises(runner.Failure):
                execute(steps, record)
            self.assertEqual(len(record.calls), index + 1)
        with self.assertRaises(runner.Failure):
            execute(steps, mock.Mock(side_effect=OSError(2, "missing tool")))

    def test_changed_definitions_do_not_merge(self):
        durable, fanout = planner.durable(BOTH), planner.fanout(BOTH)
        for share in sorted(planner.SHARED):
            index = next(i for i, s in enumerate(fanout) if s.share == share)
            step = fanout[index]
            for changed in (replace(step, argv=step.argv + ("-define:X=1",)),
                            replace(step, cwd="fixture:x"), replace(step, output="other"),
                            replace(step, needs=("debug/noko",))):
                with self.assertRaises(planner.PlanError):
                    planner.combine(durable, fanout[:index] + [changed] + fanout[index + 1:])
            with self.assertRaises(planner.PlanError):
                planner.combine(durable, [replace(step, share="")])
        with self.assertRaises(planner.PlanError):
            planner.combine([replace(durable[-1], share="test:runstate:none")])
        with self.assertRaises(planner.PlanError):
            planner.plan("all", BOTH)

    def test_changed_inputs_and_missing_producer(self):
        state = iter(range(1000))
        with self.assertRaisesRegex(runner.Failure, "changed during the run"):
            execute(planner.plan("windows", BOTH), Recorder(), lambda root: next(state))
        with self.assertRaisesRegex(runner.Failure, "no earlier success"):
            execute([s for s in planner.plan("windows", BOTH) if s.kind == "reuse"], Recorder())

    @mock.patch.object(check_modes, "release", return_value=True)
    def test_binary_pairs(self, _release):
        steps = planner.plan("windows", BOTH)
        suites = [s for s in steps if s.needs]
        self.assertEqual(len(suites), 4)
        for suite in suites:
            for needed in suite.needs:
                without = [s for s in steps if not (s.output == needed and s.kind == "run")]
                record = Recorder()
                with self.assertRaises(runner.Failure):
                    execute(without, record)
                self.assertNotIn(suite.argv[2], [argv[2] for argv, _ in record.calls])
            head, binaries = suite.argv[:3], suite.argv[3:]
            driver = "{work}/driver-"
            swapped = tuple(a.replace(driver, "{work}/") if driver in a
                            else a.replace("{work}/", driver) for a in binaries)
            for wrong in (binaries[::-1], binaries[:1] * 2, binaries[1:] * 2, swapped):
                changed = [replace(s, argv=head + wrong) if s == suite else s for s in steps]
                self.assertFalse(matches("windows", changed), wrong)

    def test_guards_and_audit(self):
        with self.assertRaisesRegex(runner.Failure, "missing"):
            execute([planner.require("odin/absent.odin")], Recorder())
        for audit in ("", AUDIT.replace("2 theorems", "0 theorems")):
            with self.assertRaisesRegex(runner.Failure, "axiom audit"):
                execute(planner.plan("durable", BOTH), Recorder(audit=audit))

    def test_quick_results(self):
        execute(planner.plan("quick", BOTH), Recorder())
        units = UNITS
        extra = "unit_check ok odin/flowplan none 1 tests"
        for record in (Recorder(finished=()), Recorder(finished=(10,)), Recorder(finished=(12,)),
                       Recorder(finished=(11, 11)), Recorder(units=units[:-1]),
                       Recorder(units=units + units[:1]), Recorder(units=units[:-1] + units[:1]),
                       Recorder(units=units + (extra,)),
                       Recorder(fail=0), Recorder(fail=1)):
            with self.assertRaises(runner.Failure):
                execute(planner.plan("quick", BOTH), record)
        # A runner that expects one runhost test more or less refuses the true results.
        for step in (-1, 1):
            stale = tuple(line.replace("50 tests", f"{50 + step} tests") for line in runner.QUICK_UNIT)
            self.assertNotEqual(stale, runner.QUICK_UNIT)
            with mock.patch.object(runner, "QUICK_UNIT", stale), self.assertRaises(runner.Failure):
                execute(planner.plan("quick", BOTH), Recorder())

    def test_quick_focused_transcripts(self):
        whole = success(11)
        color = whole.replace("successful.", "\x1b[32msuccessful.\x1b[0m")
        execute(planner.plan("quick", BOTH), Recorder(transcript=f"diagnostic\n{color}trailing note\n"))
        for transcript in (
            f'note: "{whole.strip()}"\n', "Finished 11 tests in 1s.\n", "Finished 11 tests\n", whole + whole,
            whole + " 1 test failed.\n", "Finished 11 tests in 1s. 1 test failed.\n",
            "Finished 11 tests in 1s. 1 test was left undone. All tests were successful.\n",
            "Finished 11 tests in 1s. The test was successful.\n",
            "Finished 11 test in 1s. All tests were successful.\n",
            "Finished 11 test in 1s. The test was successful.\n",
            success(10), success(12), "",
        ):
            with self.assertRaisesRegex(runner.Failure, "expected 11 tests once", msg=transcript):
                execute(planner.plan("quick", BOTH), Recorder(transcript=transcript))

    def test_executed_test_names(self):
        def substituted(rows):
            return [dict(rows[0], name="another_success"), *rows[1:]]

        for selector, kind in (("quick", "focused"), ("fanout", "focused"), ("windows", "host")):
            step = next(s for s in planner.plan(selector, BOTH) if s.kind == kind)
            for transform, diagnostic in ((substituted, "executed names differ"),
                                          (lambda rows: rows[1:], "executed names differ"),
                                          (lambda rows: [rows[1], *rows[1:]], "duplicate execution")):
                def child(argv, cwd, capture):
                    write_report(argv, transform)
                    return 0, success(11) if capture else ""
                with self.assertRaisesRegex(runner.Failure, diagnostic):
                    execute([step], child)

    def test_expanded_focused_selectors(self):
        focused = next(s for s in planner.plan("quick") if s.kind == "focused")
        selector = "-define:ODIN_TEST_NAMES=" + NAMES
        for bad in (selector.replace("flowcore.", "flowrun.", 1), selector.rsplit(",", 1)[0]):
            changed = replace(focused, argv=tuple(bad if arg == selector else arg for arg in focused.argv))
            record = Recorder()
            with self.assertRaisesRegex(runner.Failure, "invalid focused target or selectors"):
                execute([changed], record)
            self.assertEqual(record.calls, [])

        self.assertEqual(focused.argv.count("-o:none"), 1)
        changed = replace(focused, argv=tuple("-o:speed" if arg == "-o:none" else arg for arg in focused.argv))
        self.assertNotEqual(changed.argv, focused.argv)
        for both in (False, True):
            policy = mock.patch.object(check_modes, "release", return_value=True) if both else nullcontext()
            with self.subTest(both=both), policy:
                record = Recorder()
                with self.assertRaisesRegex(runner.Failure, "invalid focused target or selectors"):
                    execute([changed], record)
                self.assertEqual(record.calls, [])

    def test_host_inventory_rejects_equal_count_substitution(self):
        with scratch() as directory:
            root = Path(directory)
            package = root / "odin/runhost"
            package.mkdir(parents=True)
            for path in (ROOT / "odin/runhost").glob("window*_test.odin"):
                shutil.copyfile(path, package / path.name)
            runner.require_host(root)
            source = package / "window_admit_test.odin"
            before = source.read_text()
            original = "window_flag_is_consumed_once_after_the_run_id ::"
            self.assertEqual(before.count(original), 1)
            source.write_text(before.replace(original, "unrelated_replacement ::"))
            with self.assertRaisesRegex(runner.Failure, r"missing .*window_flag_is_consumed_once.*unexpected .*unrelated_replacement"):
                runner.require_host(root)

    def test_input_digest(self):
        with scratch() as directory:
            tree = Path(directory)
            (tree / "odin").mkdir()
            source = tree / "odin/a.odin"
            source.write_text("package a\n")
            seen = [runner.sources(tree)]
            self.assertEqual(runner.sources(tree), seen[0])
            source.write_text("package b\n")
            seen.append(runner.sources(tree))
            source.rename(tree / "odin/b.odin")
            seen.append(runner.sources(tree))
            (tree / "vendor").mkdir()
            (tree / "vendor/c.odin").write_text("package c\n")
            seen.append(runner.sources(tree))
            self.assertEqual(len(set(seen)), len(seen))

    def test_exit_status(self):
        with scratch() as work, redirect_stdout(io.StringIO()), redirect_stderr(io.StringIO()), \
                mock.patch.object(runner.Path, "cwd", return_value=ROOT):
            with mock.patch.dict(os.environ, {"RAVEN_RUN_DIR": work}):
                self.assertEqual(runner.main([]), 2)
                self.assertEqual(runner.main(["all"]), 1)
                with mock.patch.object(runner.Executor, "execute",
                                       side_effect=runner.Failure("x")):
                    self.assertEqual(runner.main(["windows"]), 1)
            for bad in ("", "relative"):
                with mock.patch.dict(os.environ, {"RAVEN_RUN_DIR": bad}):
                    self.assertEqual(runner.main(["quick"]), 2)

    def test_quick_scan(self):
        source = (ROOT / "odin/flowcore/window_test.odin").read_text()
        first = "window_budget_bounds_every_debit ::"
        other = "window_stale_receipts_never_authorize_more_work ::"
        with scratch() as directory:
            path = Path(directory) / "window_test.odin"
            path.write_text(source)
            runner.require_selected(path)
            for text in (source.replace(first, "window_renamed ::"),
                         source.replace(other, first),
                         source.replace("@(test)\n" + first, first),
                         source + "\n@(test)\nnot_a_test := 1\n"):
                path.write_text(text)
                with self.assertRaises(runner.Failure):
                    runner.require_selected(path)


class UnitCheck(unittest.TestCase):
    """The counted unit script, run on a private fake tree with a fake Odin."""

    def run_check(self, *extra, status=0, delta=0, duplicate=False, scanned=0, real_host=False):
        calls = []

        def odin(cmd, cwd=None, **_):
            cwd = Path(cwd)
            calls.append((cmd, cwd, [p.name for p in cwd.iterdir()],
                          list((cwd / ".raven").iterdir())))
            names = next(a for a in cmd if "ODIN_TEST_NAMES=" in a).partition("=")[2]
            count = len(names.split(",")) + delta
            return subprocess.CompletedProcess(cmd, status, success(count), "")

        with scratch() as directory:
            tree = Path(directory).resolve()
            # The script imports these from the tree it lives in.
            (tree / "scripts").mkdir()
            for helper in ("check_modes.py", "test_completion.py"):
                shutil.copyfile(ROOT / "scripts" / helper, tree / "scripts" / helper)
            script = tree / "tests/durable_window/unit_check.py"
            script.parent.mkdir(parents=True)
            shutil.copyfile(ROOT / "tests/durable_window/unit_check.py", script)
            for package, _, count in PACKAGES:
                (tree / "odin" / package).mkdir(parents=True)
                size = count + (scanned if package == "runhost" else 0)
                numbers = [0 if duplicate and i == 1 else i for i in range(size)]
                (tree / "odin" / package / "window_test.odin").write_text(
                    "".join(f"@(test)\nt{i} :: proc(t: ^testing.T) {{}}\n" for i in numbers))
                if real_host and package == "runhost":
                    (tree / "odin/runhost/window_test.odin").unlink()
                    for path in (ROOT / "odin/runhost").glob("window*_test.odin"):
                        shutil.copyfile(path, tree / "odin/runhost" / path.name)
            argv = [str(script), str(tree / "work"), *extra]
            with mock.patch("subprocess.run", odin), mock.patch("sys.argv", argv), \
                    redirect_stdout(io.StringIO()):
                runpy.run_path(str(script))
        return tree, calls

    def test_modes(self):
        for release, extra, modes in (("1", (), ["-o:none", "-o:speed"]), ("1", ("--debug-only",), ["-o:none"]),
                                      ("", (), ["-o:none"]), ("", ("--debug-only",), ["-o:none"])):
            with mock.patch.dict(os.environ, {"ODIN_CHECK_RELEASE": release}):
                tree, calls = self.run_check(*extra)
            wanted = []
            for package, name, count in PACKAGES:
                names = ",".join(f"{name}.t{i}" for i in range(count))
                wanted += [["odin", "test", str(tree / "odin" / package), "-vet", mode,
                            *SAFE.split(), f"-define:ODIN_TEST_NAMES={names}",
                            f"-out:{tree}/work/{name}-window-{mode[3:]}"] for mode in modes]
            self.assertEqual([cmd for cmd, *_ in calls], wanted)
            self.assertEqual(len({cwd for _, cwd, *_ in calls}), len(calls))
            for _, cwd, entries, raven in calls:
                self.assertEqual((cwd.parent, entries, raven), (tree / "work", [".raven"], []))

    def test_real_host_selection(self):
        _, calls = self.run_check("--debug-only", real_host=True)
        host, = [cmd for cmd, *_ in calls if Path(cmd[2]).name == "runhost"]
        selected, = [a.split("=", 1)[1] for a in host if "ODIN_TEST_NAMES=" in a]
        self.assertEqual(Counter(selected.split(",")), Counter(runner.HOST))

    def test_rejections(self):
        for options in ({"status": 1}, {"delta": -1}, {"delta": 1}, {"duplicate": True},
                        {"scanned": -1}, {"scanned": 1}):
            with self.assertRaises(SystemExit):
                self.run_check("--debug-only", **options)
        with self.assertRaises(SystemExit):
            self.run_check("--speed-only")


class Tasks(unittest.TestCase):
    def test_wiring(self):
        tasks = tomllib.loads((ROOT / "mise.toml").read_text())["tasks"]
        for name, selector in (("verify:durable-window", "durable"), ("verify:fanout-window", "fanout"),
                               ("verify:windows", "windows"), ("test:window-quick", "quick")):
            self.assertEqual(tasks[name]["shell"], ".raven/raven builds run -- sh -e -c", name)
            lines = tasks[name]["run"].strip().splitlines()
            self.assertEqual(lines[-1], f"python -B tests/window_verification/run.py {selector}", name)
            self.assertEqual(lines[:-1], ["python -B tests/window_verification/check.py"]
                             if selector == "windows" else [], name)
        depends = [d for task in tasks.values() for d in task.get("depends", [])]
        described = f"Quick edit check: {QUICK_TOTAL} counted window tests "
        self.assertEqual(QUICK_TOTAL, 96)
        self.assertTrue(tasks["test:window-quick"]["description"].startswith(described))
        stale = tasks["test:window-quick"]["description"].replace(str(QUICK_TOTAL), str(QUICK_TOTAL - 1), 1)
        self.assertFalse(stale.startswith(described))
        self.assertNotIn("test:window-quick", depends)
        self.assertEqual(tasks["test"]["depends"].count("verify:windows"), 1)
        self.assertNotIn("verify:durable-window", depends)
        self.assertNotIn("verify:fanout-window", depends)


if __name__ == "__main__":
    unittest.main()
