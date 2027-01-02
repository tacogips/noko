#!/usr/bin/env python3
"""Checks of the mutation controls themselves, without a compiler.

The unit adapter is fed transcripts of runs that must not count, and the stage
of the command controls must import check_modes from itself."""
import contextlib
import hashlib
import importlib.util
from inspect import unwrap
import io
import json
import os
from pathlib import Path
import re
import signal
import subprocess
import sys
import tempfile
import threading
import time
from types import SimpleNamespace

ROOT = Path(__file__).resolve().parents[2]
sys.path.append(str(ROOT / "scripts"))
import mutation_unit  # noqa: E402
import odin_paths  # noqa: E402

FAILURES = []


def expect(ok, what):
    if not ok:
        FAILURES.append(what)


def state(name, how, number=0):
    return "[INFO ] --- [runner.odin] Test #%d %s changed state to %s.\n" % (number, name, how)


def finished(count, failed=0):
    """The verdict line of core:testing for `failed` of `count` tests."""
    if not failed:
        verdict = "The test was successful." if count == 1 else "All tests were successful."
    elif failed == count:
        verdict = "The test failed." if count == 1 else "All tests failed."
    else:
        verdict = "%d test%s failed." % (failed, "" if failed == 1 else "s")
    return "Finished %d test%s in 1ms. %s\n" % (count, "" if count == 1 else "s", verdict)


def listed(name):
    """One row of the failure list of core:testing."""
    return " - %s  \texpected 1 to be 2\n" % name


def transcripts():
    green = state("p.a", "Successful") + finished(1)
    red = state("p.a", "Failed") + finished(1, 1) + listed("p.a")
    rows = [
        ("the green run", 0, green, 0),
        ("the named failure", 1, red, 1),
        ("no test", 0, "No tests to run.\n", 2),
        ("an exit without a report", 0, "", 2),
        ("a missing name", 0, 'No test found for the name: "p.a"\n' + green, 2),
        ("another test", 0, state("p.b", "Successful") + finished(1), 2),
        ("an extra test", 0, state("p.a", "Successful") + state("p.b", "Successful", 1) + finished(2), 2),
        ("a wrong count", 0, state("p.a", "Successful") + finished(2), 2),
        ("a leak", 0, "Memory failure in `p.a` with 1 leak and 0 bad frees.\n" + green, 2),
        ("a leak in the mutant", 1, "Memory failure in `p.a` with 1 leak and 0 bad frees.\n" + red, 2),
        ("a failure behind exit 0", 0, red, 2),
        ("a crash that names the test", -11, "p.a: segmentation fault\n", 2),
        ("a failing exit of a green run", 1, "p.a failed elsewhere\n" + green, 2),
    ]
    for what, code, text, want in rows:
        got, out = mutation_unit.judge(code, text, "p", ["a"], "a")
        expect(got == want, "%s is %d, not %d" % (what, got, want))
        expect((got == 2) == out.startswith("BUILD FAILED"), what + ": the refusal marker")
    # A second selected test failing is not the named failure.
    both = state("p.a", "Successful") + state("p.b", "Failed", 1) + finished(2, 1) + listed("p.b")
    expect(mutation_unit.judge(1, "p.a\n" + both, "p", ["a", "b"], "a")[0] == 2, "an unrelated failure counted")


def builds(scratch):
    """One build per source state; a failed or slow build or run counts as none."""
    seen = []

    def stage(name, text):
        copy = scratch / name
        (copy / "odin" / "p").mkdir(parents=True)
        (copy / "odin" / "p" / "p.odin").write_text(text)
        (scratch / "vendor").mkdir(exist_ok=True)
        (copy / "vendor").symlink_to(scratch / "vendor")
        return copy

    def fake(build_code=0, slow=""):
        def run(argv, **keywords):
            building = argv[0] == "odin"
            seen.append("build" if building else argv[1])
            if slow == ("build" if building else "run"):
                raise subprocess.TimeoutExpired(argv, 1)
            if building:
                return SimpleNamespace(returncode=build_code, stdout="", stderr="p.a does not compile")
            return SimpleNamespace(returncode=0, stdout=state("p.a", "Successful") + finished(1), stderr="")
        return run

    check = mutation_unit.unit("p", "p", ["a"], run=fake())
    clean, again, edited = stage("m1", "clean"), stage("m2", "clean"), stage("m3", "edited")
    expect([check(clean)[0], check(again)[0], check(edited)[0]] == [0, 0, 0], "the green runs")
    expect(seen.count("build") == 2, "%d builds for two source states" % seen.count("build"))
    expect(seen.count("-tests:p.a") == 3, "the tests are selected at run time: %r" % seen)
    for what, run in (("a build error", fake(build_code=1)), ("a build timeout", fake(slow="build")),
                      ("a run timeout", fake(slow="run"))):
        code, out = mutation_unit.unit("p", "p", ["a"], run=run)(stage(what.replace(" ", "_"), what))
        expect(code == 2 and out.startswith("BUILD FAILED"), "%s is %d" % (what, code))


def unit_reports(scratch):
    """Both callers of the unit adapter judge the raw exit and the whole report:
    only the exact green run and the exact named failure are credited."""
    command = load("unit_report_controls", "tests/command_steps/mutations.py")
    otlp = load("unit_report_otlp_controls", "tests/otlp_traces/mutations.py")
    green = state("p.a", "Successful") + "\n" + finished(1) + "\n"
    red = state("p.a", "Failed") + "\n" + finished(1, 1) + listed("p.a") + "\n"
    rows = [
        ("the green report", 0, green, 0),
        ("the named failure", 1, red, 1),
        ("a count fragment", 0, state("p.a", "Successful") + "Finished 1 test in 1ms.\n", 2),
        ("a quoted count", 0, state("p.a", "Successful") + 'want "Finished 1 test in 1ms. The test was successful."\n', 2),
        ("a mixed verdict", 1, red.replace("The test failed.", "The test was successful."), 2),
        ("two verdicts", 0, green + finished(1), 2),
        ("a repeated red report", 1, red + red, 2),
        ("a clipped verdict", 0, green[:green.index("successful")], 2),
        ("a clipped failure list", 1, red[:red.index(" - ")], 2),
        ("a foreign failure", 1, red.replace(" - p.a", " - p.b"), 2),
        ("work left undone", 0, green.replace("1ms.", "1ms. 1 test was left undone."), 2),
        ("a memory report", 0, "Memory failure in `p.a` with 1 leak and 0 bad frees.\n" + green, 2),
        ("exit 2 of a failure", 2, red, 2),
        ("exit 1 of a green report", 1, green, 2),
    ]
    # One stray line refuses an otherwise complete green or named red report.
    for kind, code, report in (("green", 0, green), ("red", 1, red)):
        for what, line in (("a leak detail", "        +++ leak 8B @ 0x1 [a.odin:1:p()]"),
                           ("a bad free detail", "        +++ bad free        @ 0x1 [a.odin:1:p()]")):
            rows.append(("%s before a %s report" % (what, kind), code, line + "\n" + report, 2))
        for what, line in (("a clipped completion", "Finished 1 test"),
                           ("a quoted completion", 'want "Finished 1 test in 1ms. The test was successful."'),
                           ("a row without a tab", " - p.b"),
                           ("a row without a name", " - ")):
            rows.append(("%s beside a %s report" % (what, kind), code, report + line + "\n", 2))
    copy = scratch / "stage"
    (copy / "odin" / "p").mkdir(parents=True)
    (copy / "odin" / "p" / "p.odin").write_text("reports")
    (scratch / "vendor").mkdir()
    (copy / "vendor").symlink_to(scratch / "vendor")
    for caller, make in (("command", lambda run: command.unit_in("p", "p", "a", run=run)),
                         ("otlp", lambda run: otlp.unit("p", "p", "a", run=run))):
        for what, code, text, want in rows:
            def fake(argv, code=code, report=text, **keywords):
                if argv[0] == "odin":
                    return SimpleNamespace(returncode=0, stdout="", stderr="")
                return SimpleNamespace(returncode=code, stdout="", stderr=report)

            check = make(fake)
            got, out = check(copy)
            expect(got == want and check.unit_verdict, "%s, %s: %d, not %d" % (caller, what, got, want))
            expect(got != 2 or (out.startswith("BUILD FAILED") and text in out),
                   "%s, %s: the refusal keeps the whole report" % (caller, what))


def staged_import(scratch):
    spec = importlib.util.spec_from_file_location("command_controls", ROOT / "tests" / "command_steps" / "mutations.py")
    command = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(command)
    copy = command.command_stage(scratch, "staged").resolve()
    program = ("import runpy, sys; staged = runpy.run_path(sys.argv[1], run_name='staged'); "
               "print(sys.modules['check_modes'].__file__); print(staged['journal_decoder']().__file__)")
    environment = {key: value for key, value in os.environ.items() if not key.startswith("PYTHON")}

    def load():
        return subprocess.run([sys.executable, "-B", "-E", "-s", "-c", program,
                               str(copy / "tests" / "command_steps" / "check.py")],
                              cwd=copy, env=environment, capture_output=True, text=True, timeout=1800)

    done = load()
    decoder = copy / "tests" / "answer_cross" / "journal.py"
    want = [str(copy / "scripts" / "check_modes.py"), str(decoder)]
    expect(done.returncode == 0 and done.stdout.split("\n")[:-1] == want,
           "check_modes and the decoder of the stage: %r %r" % (done.stdout, done.stderr[-500:]))
    decoder.rename(decoder.with_suffix(".absent"))
    done = load()
    expect(done.returncode != 0 and "journal.py" in done.stderr, "a stage without the decoder still reads journals")
    decoder.with_suffix(".absent").rename(decoder)
    (copy / "scripts" / "check_modes.py").rename(copy / "scripts" / "check_modes.absent")
    done = load()
    expect(done.returncode != 0 and "check_modes" in done.stderr, "a stage without check_modes still imports it")


def replay_phases(scratch, command):
    """Each phase of the command replay control replays the traces it wrote
    itself. An edited model run that writes none borrows nothing from the
    unedited one."""
    def stage(work, name):
        copy = work / name
        copy.mkdir(parents=True)
        (copy / "f").write_text("old\n")
        return copy

    real = command.sh
    driver = command.replay.driver
    for what, counts, caught in (("two generations", (2, 3), True), ("an empty second generation", (2, 0), False)):
        directories, replays, remaining = [], [], list(counts)

        def fake(argv, cwd, env=None):
            if argv[:2] == ["odin", "build"]:
                return 0, ""
            if argv[0] == "quint":
                directory = Path(next(a for a in argv if a.startswith("--out-itf=")).split("=", 1)[1]).parent
                directories.append(directory)
                for number in range(remaining.pop(0)):
                    (directory / ("t_%d.itf.json" % number)).write_text("{}")
                return 0, ""
            replays.append(argv[1:])
            if len(replays) == 1:
                return 0, "Replayed %d traces (%s) leaks=0 bad_frees=0\n" % (len(argv) - 1, driver)
            return 1, raven_difference(directories[-1], "cause")

        command.sh = fake
        work = scratch / str(counts[1])
        output = io.StringIO()
        try:
            with contextlib.redirect_stdout(output):
                got = command.run_controls(work, [(what, "f", "old", "new", command.replay, "cause")], stage)
        finally:
            command.sh = real
        expect((not got) == caught, "replay, %s: %r" % (what, got))
        expect(len(directories) == 2 and directories[0] != directories[1],
               "replay, %s: the phases share traces %r" % (what, directories))
        expect([len(files) for files in replays] == [n for n in counts if n] and
               all(Path(name).parent == directory for directory, files in zip(directories, replays) for name in files),
               "replay, %s: replayed %r" % (what, replays))
        edited = (work / "logs" / "m1-edited.log").read_text()
        given = ["replay trace: %s/t_%d.itf.json" % (directories[0], n) for n in range(counts[0])]
        unedited = (work / "logs" / "m1-unedited.log").read_text().splitlines()
        expect([line for line in unedited if line.startswith("replay trace: ")] == given,
               "replay, %s: the submitted paths of the unedited phase" % what)
        expect(edited.startswith("replay exit 1\n" if counts[1] else "synthetic status 1\n"),
               "replay, %s: the edited log %r" % (what, edited[:80]))


def raven_difference(directory, field, kind="STATE_MISMATCH"):
    """The report of one failed trace in the form of print_failure in
    vendor/raven/quint-odin/driver.odin."""
    return ("%s/t_0.itf.json step 3 action stop kind %s\n"
            "  trace: source=model.qnt seed=12345\n"
            "  action: Action{op = \"stop\"}\n"
            "  detail: implementation state differs from the model\n"
            "  field %s: expected 5 actual 0\n"
            "  replay: /staged/replay-bin %s/t_0.itf.json\n") % (directory, kind, field, directory)


def replay_transcripts(runner, check, field, scratch):
    """The replay adapter of a suite over stated phases: what counts as a green
    baseline and what as the control's own difference in `field`."""
    scratch.mkdir(parents=True)

    def clean(directory, count=2, driver=check.driver):
        return "Replayed %d traces (%s) leaks=0 bad_frees=0\n" % (count, driver)

    def differs(directory):
        return raven_difference(directory, field)

    def dirty(directory):
        return clean(directory).replace("leaks=0", "leaks=1")

    cut = "Replayed 2 traces (%s" % check.driver
    leak = "memory error: 1 leaked allocations, 0 bad frees\n  leak 8 bytes at driver.odin\n"
    other = "rev" if field != "rev" else "phase"

    def malformed(directory):
        return ("%s/t_0.itf.json step 0 action ? kind DECODE\n"
                "  detail: state: field %s is missing\n") % (directory, field)

    # what, traces written, exit of the runner, its output, accepted, rejected
    rows = [
        ("a clean replay", 2, 0, clean, True, False),
        ("a silent green", 2, 0, lambda d: "", False, False),
        ("fewer traces than given", 2, 0, lambda d: clean(d, 1), False, False),
        ("another driver", 2, 0, lambda d: clean(d, driver="other"), False, False),
        ("a green with a leak", 2, 0, lambda d: clean(d) + leak, False, False),
        ("another driver after the summary", 2, 0, lambda d: clean(d) + clean(d, driver="other"), False, False),
        ("another driver before the summary", 2, 0, lambda d: clean(d, driver="other") + clean(d), False, False),
        ("dirty counters after the summary", 2, 0, lambda d: clean(d) + dirty(d), False, False),
        ("dirty counters before the summary", 2, 0, lambda d: dirty(d) + clean(d), False, False),
        ("a cut summary after the summary", 2, 0, lambda d: clean(d) + cut, False, False),
        ("a cut summary before the summary", 2, 0, lambda d: cut + "\n" + clean(d), False, False),
        ("the difference", 2, 1, differs, False, True),
        ("a leak after the difference", 2, 3, lambda d: differs(d) + leak, False, False),
        ("a memory report behind exit 1", 2, 1, lambda d: differs(d) + leak, False, False),
        ("another field", 2, 1, lambda d: raven_difference(d, other), False, False),
        ("a decode error", 2, 1, malformed, False, False),
        ("a trace of another phase", 2, 1, lambda d: raven_difference("/elsewhere", field), False, False),
        ("an unsubmitted sibling", 2, 1, lambda d: differs(d).replace("t_0.itf", "other.itf"), False, False),
        ("a field of another failure", 2, 1,
         lambda d: raven_difference(d, other) + differs(d).replace("t_0.itf", "t_1.itf"), False, False),
        ("the field after the footer", 2, 1,
         lambda d: raven_difference(d, other) + "  field %s: expected 5 actual 0\n" % field, False, False),
        ("the field just before the footer", 2, 1,
         lambda d: raven_difference(d, other).replace(
             "  replay:", "  field %s: expected 5 actual 0\n  replay:" % field), False, True),
        ("two reports", 2, 1, lambda d: differs(d) * 2, False, False),
        ("a split report", 2, 1,
         lambda d: differs(d).replace("  field %s:" % field, "note\n  field %s:" % field), False, False),
        ("a cut report", 2, 1, lambda d: differs(d).split("  replay:")[0], False, False),
        ("a success after the difference", 2, 1, lambda d: differs(d) + clean(d), False, False),
        ("a success beside a failure", 2, 0, lambda d: differs(d) + clean(d), False, False),
        ("a forged input line", 2, 1,
         lambda d: "replay trace: %s/other.itf.json\n" % d + differs(d).replace("t_0.itf", "other.itf"),
         False, False),
        ("a usage error", 2, 2, lambda d: "usage: replay-bin TRACE... field %s\n" % field, False, False),
        ("a signal", 2, -6, differs, False, False),
        ("no trace written", 0, 1, differs, False, False),
    ]
    real = runner.sh
    for what, traces, code, text, green, red in rows:
        def fake(argv, cwd, env=None, traces=traces, code=code, text=text):
            if argv[:2] == ["odin", "build"]:
                return 0, ""
            if argv[0] == "quint":
                at = next(i for i, a in enumerate(argv) if a.startswith("--out-itf"))
                pattern = argv[at].split("=", 1)[1] if "=" in argv[at] else argv[at + 1]
                for number in range(traces):
                    (Path(pattern).parent / ("t_%d.itf.json" % number)).write_text("{}")
                return 0, ""
            return code, text(Path(argv[1]).parent)

        runner.sh = fake
        try:
            got = check(scratch)
        finally:
            runner.sh = real
        judged = (runner.accepted(check, *got), runner.rejected(check, *got, field))
        expect(judged == (green, red), "%s replay, %s: %r" % (check.driver, what, judged))
    spaced_replay(runner, check, field, scratch / "a spaced checkout")


def spaced_replay(runner, check, field, scratch):
    """A submitted path with a space, of the file name a named quint run writes,
    still binds its failure."""
    scratch.mkdir(parents=True)
    real = runner.sh
    for name, caught in (("stop_run.itf.json", True), ("stop run.itf.json", False)):
        def fake(argv, cwd, env=None, name=name, caught=caught):
            if argv[:2] == ["odin", "build"]:
                return 0, ""
            if argv[0] == "quint":
                at = next(i for i, a in enumerate(argv) if a.startswith("--out-itf"))
                pattern = argv[at].split("=", 1)[1] if "=" in argv[at] else argv[at + 1]
                (Path(pattern).parent / "stop_run.itf.json").write_text("{}")
                return 0, ""
            directory = Path(argv[1]).parent
            return 1, raven_difference(directory, field).replace("t_0.itf.json", name)

        runner.sh = fake
        try:
            code, out = check(scratch)
        finally:
            runner.sh = real
        expect(runner.rejected(check, code, out, field) is caught and
               ("replay trace: " in out and "a spaced checkout" in out),
               "%s replay, spaced %r: %r" % (check.driver, name, out[:300]))


def ordered_edits(scratch, command):
    """Ordered edits of several files: every one matches once in the text the
    earlier ones leave, or no check runs."""
    def stage(work, name):
        copy = work / name
        copy.mkdir(parents=True)
        (copy / "a").write_text("one\nkeep\n")
        (copy / "b").write_text("two\ntwo\n")
        return copy

    seen = []

    def check(copy):
        seen.append(((copy / "a").read_text(), (copy / "b").read_text()))
        return (0, "") if len(seen) == 1 else (1, "refused")

    check.unit_verdict = True
    for index, (what, second, found) in enumerate((("a missing target", ("b", "three", "3"), 0),
                                                   ("a duplicate target", ("b", "two", "2"), 2))):
        got = command.run_controls(scratch / str(index), [(what, [("a", "one", "1"), second], check, "refused")],
                                   stage)
        expect(len(got) == 1 and "is found %d times in b" % found in got[0] and not seen,
               "%s: %r, checks %d" % (what, got, len(seen)))
    # The second edit matches only the text that the first one leaves.
    edits = [("a", "one\n", ""), ("a", "keep\n", "keep\none\n"), ("b", "two\ntwo\n", "2\n")]
    with contextlib.redirect_stdout(io.StringIO()):
        got = command.run_controls(scratch / "ordered", [("ordered", edits, check, "refused")], stage)
    expect(not got and seen == [("one\nkeep\n", "two\ntwo\n"), ("keep\none\n", "2\n")],
           "ordered edits: %r %r" % (got, seen))


def command_verdicts(scratch):
    """The command controls credit only a completed rejection, keep every whole
    phase output and report their problems in order."""
    command = load("command_verdict_controls", "tests/command_steps/mutations.py")

    def stage(work, name):
        copy = work / name
        copy.mkdir(parents=True)
        (copy / "f").write_text("old\n")
        return copy

    reason = "is never repeated"
    summary = "command_steps case crash_plain: 4 checks, 1 failures\n"
    assertion = "FAIL it %s rc=0\n" % reason
    long = "first line\n" + "filler\n" * 2000 + "last line\n"

    green = summary.replace("1 failures", "0 failures")

    def judged(kind, edited, clean=None):
        if clean is None:
            clean = (0, green if kind == "case" else "")

        def check(copy):
            return clean if (copy / "f").read_text() == "old\n" else edited
        if kind == "case":
            check.suite, check.case_name = "command_steps", "crash_plain"
        check.unit_verdict = kind == "unit"
        return check

    # name of the row, the kind of check, the edited result, caught or not
    rows = [
        ("genuine", "case", (1, assertion + summary), True),
        ("signal", "case", (-11, assertion + summary), False),
        ("no summary", "case", (1, assertion), False),
        ("another case", "case", (1, assertion + summary.replace("crash_plain", "sigkill")), False),
        ("no failure counted", "case", (1, assertion + summary.replace("1 failures", "0 failures")), False),
        ("reason outside an assertion", "case", (1, "Traceback: %s\n%s" % (reason, summary)), False),
        ("status two", "case", (2, assertion + summary), False),
        ("build failure", "case", (1, "BUILD FAILED " + assertion + summary), False),
        ("survivor", "case", (0, summary.replace("1 failures", "0 failures")), False),
        ("unit failure", "unit", (1, reason), True),
        ("unit unusable", "unit", (2, reason), False),
    ]
    for index, (what, kind, edited, caught) in enumerate(rows):
        work = scratch / str(index)
        output = io.StringIO()
        with contextlib.redirect_stdout(output):
            got = command.run_controls(work, [(what, "f", "old", "new", judged(kind, edited), reason)], stage)
        expect((not got) == caught, "command verdict %s: %r" % (what, got))
        log = work / "logs" / "m1-edited.log"
        source = "unit verdict" if kind == "unit" else "build exit" if what == "build failure" else "case exit"
        expect(log.read_text() == "%s %d\n%s" % (source, edited[0], edited[1]), "command verdict %s: the log" % what)
        clean = (work / "logs" / "m1-unedited.log").read_text()
        expect(clean == ("unit verdict 0\n" if kind == "unit" else "case exit 0\n" + green),
               "command verdict %s: the clean log %r" % (what, clean))

    replay_phases(scratch / "replay", command)
    ordered_edits(scratch / "ordered", command)

    work = scratch / "baseline"
    got = command.run_controls(work, [("baseline", "f", "old", "new",
                                       judged("case", (0, ""), clean=(1, long)), reason)], stage)
    log = work / "logs" / "m1-unedited.log"
    saved = log.read_text().splitlines()
    expect(len(got) == 1 and "unedited copy fails" in got[0] and str(log) in got[0], "baseline: %r" % got[:1])
    expect(saved[:2] == ["case exit 1", "first line"] and saved[-1] == "last line" and len(saved) == 2003,
           "baseline: %d lines saved" % len(saved))
    expect(not (work / "logs" / "m1-edited.log").exists(), "baseline: the edit still ran")

    # A baseline without its own green summary stops the control before the edit.
    for index, (what, out) in enumerate((("an empty one", ""), ("another case", green.replace("crash_plain", "sigkill")),
                                         ("two summaries", green + green), ("no check", green.replace("4 checks", "0 checks")),
                                         ("a failure", summary))):
        work = scratch / ("green%d" % index)
        check = judged("case", (1, assertion + summary), clean=(0, out))
        got = command.run_controls(work, [(what, "f", "old", "new", check, reason)], stage)
        expect(len(got) == 1 and "unedited copy fails" in got[0], "baseline with %s: %r" % (what, got[:1]))
        expect((work / "logs" / "m1-unedited.log").read_text() == "case exit 0\n" + out, "baseline with %s: the log" % what)
        expect(not (work / "logs" / "m1-edited.log").exists(), "baseline with %s: the edit still ran" % what)

    names = [c[0] for c in command.CONTROLS]
    expect([n.split()[0] for n in names] == ["M%d" % i for i in range(1, 15)], "M1 to M14 once each: %r" % names)
    survivors = [(n, "f", "old", "new", judged("unit", (0, "")), "r") for n in names]
    with contextlib.redirect_stdout(io.StringIO()):
        got = command.run_controls(scratch / "all", survivors, stage)
    expect([p.split(":")[0] for p in got] == names, "every survivor in order: %r" % [p[:20] for p in got])


    for out, source in ((command.NO_TRACES, "synthetic status"), ("TRACES FAILED quint", "quint exit"),
                        ("BUILD FAILED odin", "build exit"), ("cause differs", "replay exit")):
        got = command.source_of(command.replay, out)
        expect(got == source, "the source of %r: %r" % (out, got))

    # A log that cannot be written fails its control before the edit.
    work = scratch / "unwritable"
    (work / "logs" / "m1-unedited.log").mkdir(parents=True)
    with contextlib.redirect_stdout(io.StringIO()):
        got = command.run_controls(work, [("evidence", "f", "old", "new", judged("unit", (1, reason)), reason)], stage)
    expect(len(got) == 1 and "no saved evidence" in got[0], "unwritable: %r" % got)
    expect(not (work / "logs" / "m1-edited.log").exists(), "unwritable: the edit still ran")


def retained_commands(scratch):
    """Every command of a phase is kept with its status, apart from the judged
    output, for two controls that run side by side. A timeout earns nothing,
    also after it printed the reason."""
    command = load("command_evidence_controls", "tests/command_steps/mutations.py")

    def stage(work, name):
        copy = work / name
        copy.mkdir(parents=True)
        (copy / "f").write_text("old\n")
        return copy

    def check(copy):
        for tool in ("build", "generator"):
            code, _ = command.sh([tool, copy.name, (copy / "f").read_text().strip()], copy)
            if code != 0:
                return code, "BUILD FAILED"
        return command.sh(["runner", copy.name, (copy / "f").read_text().strip()], copy)

    check.unit_verdict = True
    meet = threading.Barrier(2, timeout=60)

    def fake(argv, **keywords):
        tool, control, state = argv
        if tool == "build":
            meet.wait()
        text = "%s of %s %s" % (tool, control, state)
        code = 1 if tool == "runner" and state == "new" else 0
        return SimpleNamespace(returncode=code, stdout=text + (" reason\n" if code else "\n"),
                               stderr="stderr " + text + "\n")

    def timing_out(argv, **keywords):
        tool, control, state = argv
        if tool == "runner" and state == hangs:
            raise subprocess.TimeoutExpired(argv, 7, output=b"reason before the end\n", stderr=None)
        return SimpleNamespace(returncode=0, stdout=tool + "\n", stderr="")

    real = command.subprocess
    try:
        command.subprocess = SimpleNamespace(run=fake, TimeoutExpired=subprocess.TimeoutExpired)
        work = scratch / "pair"
        with contextlib.redirect_stdout(io.StringIO()):
            got = command.run_controls(work, [(name, "f", "old", "new", check, "reason")
                                              for name in ("one", "two")], stage)
        expect(not got, "retained commands: %r" % got)
        for index in (1, 2):
            for phase, state_of, status in (("unedited", "old", 0), ("edited", "new", 1)):
                kept = (work / "logs" / ("m%d-%s.commands.log" % (index, phase))).read_text()
                for tool in ("build", "generator", "runner"):
                    text = "%s of m%d %s" % (tool, index, state_of)
                    expect(kept.count("\n" + text) == 1 and "stderr " + text in kept,
                           "retained commands, m%d %s: %s" % (index, phase, tool))
                expect(kept.count("command: ") == 3 and
                       "command: runner m%d %s\nstatus: %d\n" % (index, state_of, status) in kept and
                       "of m%d " % (3 - index) not in kept, "retained commands, m%d %s: %r" % (index, phase, kept))
                judged = (work / "logs" / ("m%d-%s.log" % (index, phase))).read_text()
                expect("build of" not in judged and "generator of" not in judged,
                       "retained commands, m%d %s: auxiliary output is judged" % (index, phase))

        for hangs, edited_ran in (("old", False), ("new", True)):
            command.subprocess = SimpleNamespace(run=timing_out, TimeoutExpired=subprocess.TimeoutExpired)
            work = scratch / ("timeout-" + hangs)
            with contextlib.redirect_stdout(io.StringIO()):
                got = command.run_controls(work, [("hang", "f", "old", "new", check, "reason")], stage)
            phase = "edited" if edited_ran else "unedited"
            expect(len(got) == 1 and "timed out" in got[0], "timeout in %s: %r" % (phase, got))
            expect((work / "logs" / "m1-edited.log").exists() == edited_ran, "timeout in %s: the edit" % phase)
            judged = (work / "logs" / ("m1-%s.log" % phase)).read_text()
            expect(judged == "timed out after 7 seconds, incomplete, no status\nreason before the end\n",
                   "timeout in %s: %r" % (phase, judged))
            kept = (work / "logs" / ("m1-%s.commands.log" % phase)).read_text()
            expect("status: timed out, output incomplete\nreason before the end" in kept,
                   "timeout in %s: the command %r" % (phase, kept))
    finally:
        command.subprocess = real


def completion_reader():
    """The one reader of the counted test runs: one whole coloured record of the
    expected count among diagnostics, and nothing else."""
    names = load("command_names", "tests/command_steps/names.py")
    green = "\x1b[32msuccessful.\x1b[0m"
    one = "Finished 1 test in 2.5ms. The test was " + green
    three = "Finished 3 tests in 1.2s. All tests were " + green
    noise = "[INFO ] --- starting\n%s\nshutting down\n"
    rows = [
        ("one", 1, noise % one, True),
        ("three", 3, noise % three, True),
        ("missing", 3, "no tests ran\n", False),
        ("empty", 3, "", False),
        ("twice", 3, noise % (three + "\n" + three), False),
        ("two counts", 3, noise % (three + "\n" + three.replace("3 tests", "2 tests")), False),
        ("another count", 2, noise % three, False),
        ("a longer count", 3, noise % three.replace("3 tests", "13 tests"), False),
        ("quoted", 3, noise % ('expected "%s"' % three), False),
        ("cut after the count", 3, noise % "Finished 3 tests in 1ms.", False),
        ("cut inside", 3, noise % (three + "\nFinished 3 te"), False),
        ("a failure", 3, noise % "Finished 3 tests in 1ms. 1 test failed.", False),
        ("tests left undone", 3, noise % three.replace("s. All", "s. 1 test was left undone. All"), False),
        ("a wrong number of nouns", 1, noise % one.replace("1 test ", "1 tests "), False),
    ]
    for what, count, text, want in rows:
        expect(names.completed(text, count) is want, "completion record, %s: not %r" % (what, want))


# The tasks whose counted test runs were last to move to the shared reader.
COUNTED = ("verify:data-steps", "verify:dynamic-fanout", "verify:otlp-traces", "verify:git-steps",
           "verify:plugin-steps")


def completion_wiring():
    """Each of these tasks judges its counted run by what its own body runs
    after the output: the lines are taken from mise.toml and run on stated
    outputs of a test run that exited 0."""
    text = (ROOT / "mise.toml").read_text()
    record = "Finished 2 tests in 1ms. All tests were \x1b[32msuccessful.\x1b[0m"
    outputs = (("one coloured record", "noise\n%s\n" % record, True),
               ("a contradictory pair", "%s\nFinished 2 tests in 1ms. 1 test failed.\n" % record, False),
               ("a quoted count", 'expected "Finished 2 tests"\n', False))

    def passes(lines, out):
        done = subprocess.run(["sh", "-e", "-c", 'python() { "$CHECK_PYTHON" "$@"; }\n' + lines], cwd=ROOT,
                              env={**os.environ, "out": out, "count": "2", "CHECK_PYTHON": sys.executable},
                              capture_output=True, text=True, timeout=1800)
        return done.returncode == 0

    for task in COUNTED:
        body = text.split('[tasks."%s"]\n' % task, 1)[-1].split("\n[tasks.", 1)[0]
        found = re.findall(r'^    echo "\$out"\n((?:    .*\n)+?)  done\n', body, re.M)
        if len(found) != 1:
            expect(False, "%s: %d counted runs" % (task, len(found)))
            continue
        expect('2>&1) || { echo "$out"; exit 1; }' in body, "%s: the exit of the run is not checked" % task)
        for what, out, want in outputs:
            expect(passes(found[0], out) is want, "%s, %s: not %r" % (task, what, want))
    # The negative control: the substring match these tasks had accepts both bad outputs.
    grep = 'echo "$out" | grep -Eq "Finished $count tests?"'
    expect(all(passes(grep, out) for _, out, _ in outputs), "the restored grep refuses an output")


# Each suite whose controls share the command runner, and the folder its task
# keeps the logs in.
SUITES = (("command_steps", "command-logs"), ("data_steps", "data-logs"), ("dynamic_fanout", "dynamic-logs"),
          ("workflow_calls", "call-logs"), ("plugin_steps", "plugin-logs"), ("otlp_traces", "otlp-logs"),
          ("container_steps", "container-logs"), ("step_combinations", "combination-logs"),
          ("git_steps", "git-logs"), ("state_steps", "state-logs"))


def retained_evidence(scratch):
    """The destinations each feature task passes: the whole output of a failed
    baseline is read back after the tree of the run is gone."""
    for suite, label in SUITES:
        retained(scratch / suite, suite, label)


def retained(scratch, suite, label):
    module = load(suite + "_evidence_controls", "tests/%s/mutations.py" % suite)
    task = 'python -B tests/%s/mutations.py "$scratch/mutations" "$root/%s.${scratch##*/}"\n' % (suite, label)
    expect((ROOT / "mise.toml").read_text().count(task) == 1, suite + ": the task keeps its logs outside its scratch tree")

    def stage(work, name):
        copy = work / name
        copy.mkdir(parents=True)
        (copy / "f").write_text("old\n")
        return copy

    long = "first line\n" + "filler\n" * 2000 + "last line\n"

    def check(copy):
        return 1, long

    check.suite, check.case_name = suite, "crash_plain"
    module.CONTROLS = [("baseline", "f", "old", "new", check, "r")]
    setattr(module, "command_stage" if suite == "command_steps" else "stage", stage)
    saved_root, saved_argv = os.environ.get("ODIN_BUILD_ROOT"), sys.argv
    output, code = io.StringIO(), None
    try:
        os.environ["ODIN_BUILD_ROOT"] = str(scratch / "build-root")
        root = odin_paths.build_dir(ROOT)
        run = root / "run.evidence"
        run.mkdir()
        sys.argv = ["mutations.py", str(run / "mutations"), str(root / (label + ".run.evidence"))]
        with contextlib.redirect_stdout(output):
            try:
                module.main()
            except SystemExit as stopped:
                code = stopped.code
        run.rename(root / "gone")
        sys.argv = ["mutations.py", str(root / "run.inside"), str(root / "run.inside" / "logs")]
        try:
            with contextlib.redirect_stdout(io.StringIO()):
                module.main()
            expect(False, suite + ": logs inside the work directory are accepted")
        except SystemExit as stopped:
            expect("inside the work directory" in str(stopped.code), "%s inside: %r" % (suite, stopped.code))
    finally:
        sys.argv = saved_argv
        if saved_root is None:
            os.environ.pop("ODIN_BUILD_ROOT", None)
        else:
            os.environ["ODIN_BUILD_ROOT"] = saved_root
    lines = output.getvalue().splitlines()
    advertised = [line.split(": ", 1)[1] for line in lines if line.startswith(suite + " mutation logs: ")]
    expect(code == 1 and len(advertised) == 1, "%s evidence: %r %r" % (suite, code, advertised))
    log = Path(advertised[0]) / "m1-unedited.log" if advertised else scratch / "none"
    expect(any(str(log) in line for line in lines), suite + ": the failure names the retained log")
    text = log.read_text() if log.exists() else ""
    expect(text == "case exit 1\n" + long, "%s: the retained log holds %d bytes" % (suite, len(text)))


def suite_adapters(scratch):
    """The real case and quint adapters of every suite over stated transcripts:
    what counts as a green baseline and what as the control's own rejection.
    Builds and checks are answered here; no compiler or quint runs."""
    scratch.mkdir(parents=True)
    total = 0
    for suite, _ in SUITES:
        module = load(suite + "_adapter_controls", "tests/%s/mutations.py" % suite)
        total += len(module.CONTROLS)
        runner = module if suite == "command_steps" else module.cm
        answer = []

        def fake(argv, cwd, env=None, answer=answer):
            if argv[:2] == ["odin", "build"]:
                return 0, ""
            answer[1].append(argv)
            return answer[0]

        if suite == "workflow_calls":
            # This transcript test supplies neither an Odin tree nor a compiler.
            module._trace.instrument = contextlib.nullcontext
        runner.sh = fake
        for control in module.CONTROLS:
            name, check, reason = control[0], control[-2], control[-1]
            case, run = getattr(check, "case_name", None), getattr(check, "run_name", None)
            if case is None and run is None:
                if getattr(check, "driver", None) is not None:
                    # These are verdict transcripts, with placeholder trace files.
                    if getattr(check, "prepare", None) is not None:
                        check.prepare = None
                    replay_transcripts(runner, check, reason, scratch / (suite + "-replay"))
                    runner.sh = fake
                else:
                    expect(getattr(check, "unit_verdict", False),
                           "%s %s: an adapter that nothing judges" % (suite, name))
                continue
            rows = case_transcripts(suite, case, reason) if case is not None else run_transcripts(run)
            # Restoration wraps a staged source edit. These transcripts
            # exercise the adapter itself with no staged source tree.
            adapter = unwrap(check)
            for what, phase, code, out, want in rows:
                answer[:] = [(code, out), []]
                got = adapter(scratch)
                judged = (runner.accepted(check, *got) if phase == "unedited" else
                          runner.rejected(check, *got, reason))
                expect(judged is want, "%s %s, %s %s: %r" % (suite, name, phase, what, judged))
                selected = case if case is not None else "^%s$" % run
                expect(len(answer[1]) == 1 and selected in answer[1][0],
                       "%s %s: the check ran %r" % (suite, name, answer[1]))
    expect(total == 124, "124 controls across the ten suites, not %d" % total)


def case_transcripts(suite, case, reason):
    """(what, phase, exit, output, accepted or rejected) of a case adapter."""
    # A case whose assertions could be mistaken for this one's.
    other = {"gather": "refusals", "collector_faults": "failed_step",
             "killed_receipt": "killed_write"}.get(case, "another")

    def summary(checks, failed, name=case):
        return "%s case %s: %d checks, %d failures\n" % (suite, name, checks, failed)

    assertion = "FAIL %s rc=1\n" % reason
    rows = [
        ("a green case", "unedited", 0, summary(3, 0), True),
        ("an empty output", "unedited", 0, "", False),
        ("no check", "unedited", 0, summary(0, 0), False),
        ("a second summary", "unedited", 0, summary(3, 0) * 2, False),
        ("another case", "unedited", 0, summary(3, 0, other), False),
        ("a failing exit", "unedited", 1, summary(3, 0), False),
        ("a signal", "unedited", -9, summary(3, 0), False),
        ("its own failure", "edited", 1, assertion + summary(3, 1), True),
        ("a signal", "edited", -11, assertion + summary(3, 1), False),
        ("no summary", "edited", 1, assertion, False),
        ("another case", "edited", 1, assertion + summary(3, 1, other), False),
        ("no failure counted", "edited", 1, assertion + summary(3, 0), False),
        ("a traceback that quotes it", "edited", 1, "Traceback (most recent call last):\n  %s\n" % reason, False),
        ("another assertion", "edited", 1, "%s\nFAIL something else\n" % reason + summary(3, 1), False),
        ("another status", "edited", 2, assertion + summary(3, 1), False),
        ("a build failure", "edited", 1, "BUILD FAILED " + assertion + summary(3, 1), False),
    ]
    if (suite, case) == ("state_steps", "grants"):
        # The host refuses the missing grant before it creates a store: these
        # lines are written out here and not built from the configured reason.
        refused = "FAIL no --state is refused rc=1 out= err=noko: workflow run: policy_acquire\n"
        store = "FAIL no --state leaves the run store []\n"
        partial = ("FAIL --state without records is refused rc=1 out= "
                   "err=noko: workflow run: policy_acquire\n")
        rows += [("the missing-grant refusal", "edited", 1, refused + summary(3, 1), True),
                 ("only the store check", "edited", 1, store + summary(3, 1), False),
                 ("the partial grant row", "edited", 1, partial + summary(3, 1), False)]
    if case == "drift_live":
        rows.append(("only the teardown", "edited", 1, "FAIL drift_live leaves no program\n" + summary(3, 1), False))
    if "+" in case:
        swapped = "+".join(reversed(case.split("+")))
        rows += [("the pair swapped", "unedited", 0, summary(3, 0, swapped), False),
                 ("the pair swapped", "edited", 1, assertion + summary(3, 1, swapped), False)]
    if case == "deep":
        rows.append(("only the setup", "edited", 1, "FAIL deep: the grandchild is sleeping\n" + summary(3, 1), False))
    if case == "index_refs_held":
        rows.append(("another index failure", "edited", 1, "FAIL refs_held: no lock stays []\n" + summary(3, 1), False))
    if case == "traced-cancel":
        rows.append(("an additional trace assertion", "edited", 1,
                     assertion + "FAIL the trace is incomplete\n" + summary(3, 2), False))
    return rows


def run_transcripts(run):
    """The same for the adapter of a named quint run, in quint's report form."""
    passed = "    ok %s passed 10000 test(s)\n\n  1 passing (3ms)\n" % run
    failed = "    1) %s failed after 1 test(s)\n\n  1 failed\n" % run
    return [
        ("the run passed", "unedited", 0, passed, True),
        ("no run matched", "unedited", 0, "", False),
        ("another run", "unedited", 0, passed.replace(run, "other_run"), False),
        ("a failing exit", "unedited", 1, passed, False),
        ("the run failed", "edited", 1, failed, True),
        ("in colour", "edited", 1, failed.replace("1)", "\x1b[31m1\x1b[39m)"), True),
        ("a signal", "edited", -9, failed, False),
        ("another run", "edited", 1, failed.replace(run, "other_run"), False),
        ("a parse error", "edited", 1, "error: %s: [QNT000] parsing failed\n" % run, False),
        ("a launch error", "edited", 127, "quint: cannot run %s\n" % run, False),
        ("no test ran", "unedited", 0, passed.replace("passed 10000", "passed 0"), False),
        ("two results", "unedited", 0, passed + passed, False),
        ("both outcomes", "unedited", 0, passed + failed, False),
        ("a failure after no test", "edited", 1, failed.replace("after 1 ", "after 0 "), False),
        ("failed twice", "edited", 1, failed + failed, False),
        ("both outcomes", "edited", 1, failed + passed, False),
    ]


def load(name, relative):
    spec = importlib.util.spec_from_file_location(name, ROOT / relative)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


SLEEPER = [sys.executable, "-B", "-c", "import time; time.sleep(100)"]


def finish(children, child):
    """The last owner of a control's child."""
    expect(children.reap(child, grace=5), "control child %d is not reaped" % child.pid)


def shared_output(owned, children, argv, popen, reader_text, **keywords):
    """A child of `argv` and a second writer on the write end of its output
    pipe, each with its own handle and cleanup in `owned`."""
    read, write = os.pipe()
    reader = owned.enter_context(os.fdopen(read, "r" if reader_text else "rb"))
    end = owned.enter_context(os.fdopen(write, "wb"))
    writer = popen(SLEEPER, stdin=subprocess.DEVNULL, stdout=end, stderr=subprocess.DEVNULL)
    owned.callback(finish, children, writer)
    child = popen(argv, **{**keywords, "stdout": end})
    owned.callback(finish, children, child)
    end.close()
    child.stdout = reader
    return child, writer


def cleanup():
    children = load("command_children", "tests/command_steps/children.py")

    def spawn(owned, program):
        child = subprocess.Popen([sys.executable, "-B", "-c", program], stdin=subprocess.DEVNULL,
                                 stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        owned.callback(finish, children, child)
        return child

    # A surviving writer bounds the drain, not the other way around.
    with contextlib.ExitStack() as owned:
        child, writer = shared_output(owned, children, SLEEPER, subprocess.Popen, False,
                                      stdin=subprocess.DEVNULL, stderr=subprocess.PIPE)
        started = time.monotonic()
        try:
            try:
                raise KeyError("first")
            finally:
                expect(children.reap(child, grace=1), "the held child is not reaped")
        except KeyError as error:
            expect(error.args == ("first",), "the first failure stays")
        else:
            expect(False, "the first failure is lost")
        expect(child.returncode == -signal.SIGKILL, "the held child is killed: %r" % child.returncode)
        expect(time.monotonic() - started < 6, "the drain is bounded")
        expect(child.stdout.closed and child.stderr.closed, "the pipes of the held child stay open")
        expect(writer.poll() is None, "reap stopped a process it did not get")

    # A completed child is not signalled, also when its pipes are unread.
    for drain in (True, False):
        with contextlib.ExitStack() as owned:
            child = spawn(owned, "print('done')")
            if drain:
                child.communicate(timeout=1800)
            else:
                child.wait(timeout=1800)
            kills = []
            child.kill = lambda: kills.append(1)
            expect(children.reap(child), "a completed child counts as reaped")
            expect(child.returncode == 0 and not kills, "no kill after a normal end")
            expect(child.stdout.closed and child.stderr.closed, "the pipes of a completed child stay open")


# Stops itself as a driver does at a cut, then does what follows.
PAUSING = "import os, signal, time; os.kill(os.getpid(), signal.SIGSTOP); "


def git_pause():
    """The pause helper of the git checks reaps on every path and keeps the
    failure that ended it."""
    git = load("git_checks", "tests/git_steps/check.py")
    children = load("command_pause_children", "tests/command_steps/children.py")
    git.cs.reap = lambda child: children.reap(child, grace=1)
    real = git.subprocess.Popen
    failure = KeyError("action")

    def fail():
        raise failure

    for what, rest, act, held in (("action", "time.sleep(100)", fail, False),
                                  ("drain", "time.sleep(100)", lambda: None, True),
                                  ("normal", "pass", lambda: None, False)):
        home = SimpleNamespace(env=lambda extra: dict(os.environ), root=ROOT,
                               argv=lambda verb, args, rest=rest: [sys.executable, "-B", "-c", PAUSING + rest])
        started, writers, kills, timeouts = [], [], [], []
        with contextlib.ExitStack() as owned:

            def keep(argv, **keywords):
                if held:
                    child, writer = shared_output(owned, children, argv, real, True, **keywords)
                    writers.append(writer)
                else:
                    child = real(argv, **keywords)
                    owned.callback(finish, children, child)
                communicate, kill = child.communicate, child.kill

                def bounded(input=None, timeout=None):
                    try:
                        # The held pipe never ends, so a short limit decides.
                        return communicate(input, timeout=1 if held else timeout)
                    except subprocess.TimeoutExpired as error:
                        timeouts.append(error)
                        raise

                def counted():
                    kills.append(1)
                    kill()

                child.communicate, child.kill = bounded, counted
                started.append(child)
                return child

            raised, done = None, None
            began = time.monotonic()
            git.subprocess.Popen = keep
            try:
                done = git.paused_run(home, SimpleNamespace(path=ROOT), None, "cut", False, act)
            except (KeyError, subprocess.TimeoutExpired) as error:
                raised = error
            finally:
                git.subprocess.Popen = real
            expect(time.monotonic() - began < 60, what + ": the pause helper is bounded")
            if len(started) != 1:
                expect(False, what + ": %d drivers" % len(started))
                continue
            child = started[0]
            expect(child.stdout.closed and child.stderr.closed, what + ": the pipes stay open")
            if what == "normal":
                expect(raised is None and done is not None and done.returncode == 0 and not kills,
                       "normal completion: %r %r kills %d" % (raised, child.returncode, len(kills)))
                continue
            expect(child.returncode == -signal.SIGKILL, "%s: the driver is left %r" % (what, child.returncode))
            if what == "action":
                expect(raised is failure, "the failure of the action is lost: %r" % raised)
            else:
                expect(len(timeouts) == 2, "the drain of the cleanup times out too: %d" % len(timeouts))
                expect(bool(timeouts) and raised is timeouts[0], "the first timeout is lost: %r" % raised)
                expect(writers[0].poll() is None, "the second writer was stopped")


# A driver that records programs as the command checks see them. The programs
# end when the driver dies, as the guard would end them.
FAKE_DRIVER = """
import json, subprocess, sys, time
root, markers = sys.argv[1], json.loads(sys.argv[2])
held = [subprocess.Popen([sys.executable, "-c", "import sys; sys.stdin.read()"], stdin=subprocess.PIPE,
                         stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL) for _ in range(2)]
with open(root + "/fake.pids", "w") as out:
    out.write("%d %d" % (held[0].pid, held[1].pid))
for name, text in markers.items():
    with open(root + "/" + name, "w") as out:
        out.write(text.replace("LEADER", str(held[0].pid)).replace("CHILD", str(held[1].pid)))
time.sleep(100)
"""


class Retiring:
    """A liveness probe that forgets no exit: a number once seen ended is never
    probed again, by whoever observes through it."""

    def __init__(self, probe):
        self.probe, self.retired = probe, set()

    def __call__(self, pid):
        if pid in self.retired:
            return False
        if self.probe(pid):
            return True
        self.retired.add(pid)
        return False


def settle(harness, children, what, recorded, release, started, report=None, seconds=10):
    """The outer cleanup of a row that started a fake driver. The drivers are
    reaped and their pipes closed, and the programs are only observed. A
    survivor is reported first and then asked to end through `release`."""
    report = report or expect
    for child in started:
        finish(children, child)
    gone = ended(harness, recorded, seconds)
    report(gone, "%s: a program survives %r" % (what, recorded))
    if not gone:
        release.write_text("")
        ended(harness, recorded, seconds)


def failing_once(real, error):
    calls = []

    def call(*args, **keywords):
        calls.append(1)
        if len(calls) == 1:
            raise error
        return real(*args, **keywords)

    return call


def case_cleanup(scratch):
    """The three real command cases that start a driver themselves, each failing
    in the middle."""
    commands = load("command_case_checks", "tests/command_steps/check.py")
    record = '{"pid": LEADER}\n'
    valid = {"starts.log": record, "pids": "LEADER CHILD LEADER"}
    cases = {
        "stopping": lambda where: commands.case_stopping("fake", where, "sigkill"),
        "running": lambda where: commands.case_crash_running("fake", where, False),
        "secret": lambda where: commands.case_secret("fake", where, True),
    }
    # name, case, markers, the call that fails, how many PIDs must be checked
    rows = [
        ("no marker at all", "stopping", {}, "", 0),
        ("partial marker", "stopping", {"starts.log": record, "pids": "LEADER CHILD"}, "", 1),
        ("malformed marker", "stopping", {"starts.log": '{"pid": 0}\n', "pids": "0 -5 1"}, "", 0),
        ("empty log", "running", {"starts.log": ""}, "", 0),
        ("partial log", "running", {"starts.log": '{"pid": LEADER}'}, "", 0),
        ("malformed log", "secret", {"starts.log": "not json\n"}, "", 0),
        ("negative log", "secret", {"starts.log": '{"pid": -1}\n'}, "", 0),
        ("communicate in stopping", "stopping", valid, "communicate", 2),
        ("wait in running", "running", valid, "wait", 1),
        ("communicate in secret", "secret", valid, "communicate", 1),
    ]
    real_popen, real_gone, real_alive = subprocess.Popen, commands.expect_gone, commands.alive
    children = load("command_case_children", "tests/command_steps/children.py")
    for index, (what, case, markers, call, count) in enumerate(rows):
        where = scratch / str(index)
        where.mkdir(parents=True)
        injected = KeyError(what)
        started, checked = [], []
        # The rows that wait for a marker that never comes pay this once.
        commands.MARKER_SECONDS = 60 if call else 10
        commands.Home.argv = lambda home, verb, args, markers=markers: [
            sys.executable, "-B", "-c", FAKE_DRIVER, str(home.root), json.dumps(markers)]

        def keep(argv, *args, **keywords):
            child = real_popen(argv, *args, **keywords)
            if FAKE_DRIVER in argv:
                if call:
                    setattr(child, call, failing_once(getattr(child, call), injected))
                started.append(child)
            return child

        def gone(pids, what, release=None, seconds=5):
            ok = real_gone(pids, what, release, seconds)
            checked.append((list(pids), ok))
            return ok

        raised = None
        subprocess.Popen, commands.expect_gone = keep, gone
        # One retirement for the case's own observations and the ones below.
        commands.alive = Retiring(real_alive)
        try:
            cases[case](where)
        except (KeyError, RuntimeError) as error:
            raised = error
        finally:
            subprocess.Popen, commands.expect_gone = real_popen, real_gone
            # Observed before the fallback below can hide a defect.
            codes = [child.returncode for child in started]
            recorded = [int(x) for path in where.glob("*/fake.pids") for x in path.read_text().split()]
            # The programs end with the driver's pipes, which finish closes.
            settle(commands, children, what, recorded, where / "release", started)
            commands.alive = real_alive
        if call:
            expect(raised is injected, "%s: the failure is %r" % (what, raised))
        else:
            expect(isinstance(raised, RuntimeError) and str(raised).startswith("no "),
                   "%s: the failure is %r" % (what, raised))
        expect(len(codes) == 1 and None not in codes, "%s: the driver is left %r" % (what, codes))
        if len(recorded) != 2:
            expect(False, what + ": the fake driver did not start its programs")
            continue
        want = [(recorded[:count], True)] if count else []
        expect(checked == want, "%s: group checks %r, not %r" % (what, checked, want))
        expect(not commands.failures, "%s: the harness failed %r" % (what, commands.failures))
        commands.failures.clear()


# The black box checks that cut, observe and cancel a driver.
class Reached(Exception):
    """The crash request of a case was captured; the case goes no further."""


def capturing(seen, gather_version=None):
    """A Home.call that records a crash request and answers every other call as
    a success."""
    def call(home, verb, *args, env=None):
        if env and "RH_CRASH_POINT" in env:
            seen.append((home.argv(verb, args), env["RH_CRASH_POINT"]))
            raise Reached()
        if gather_version and verb == "run":
            # The only stored bytes a caller reads before its own cut.
            journal = home.store / "0000000000000007" / "journal"
            journal.parent.mkdir(exist_ok=True)
            version = 4 if "array-gather" in Path(args[-1]).read_text() else 1
            journal.write_bytes(b"NOKORUN1" + bytes((version, 0)))
        return subprocess.CompletedProcess([], 0, '{"terminal":{"cause":"succeeded"}}', "")
    return call


def crash_grants(scratch):
    """Each crash request asks for exactly the authority its plan needs."""
    data = load("data_grants", "tests/data_steps/check.py")
    dynamic = load("dynamic_grants", "tests/dynamic_fanout/check.py")
    calls = load("call_grants", "tests/workflow_calls/check.py")
    boxes = load("container_grants", "tests/container_steps/check.py")
    commands = load("command_grants", "tests/command_steps/check.py")
    data.build_driver = lambda scratch, commit: "/nonexistent/driver"
    none = {"--commands": 0, "--containers": 0, "--authorize-launch": 0, "--claude": 0}
    agent = {**none, "--authorize-launch": 1, "--claude": 1}
    command = {**none, "--commands": 1, "--authorize-launch": 1}
    container = {**none, "--containers": 1, "--authorize-launch": 1}
    driver = str(scratch / "driver")
    rows = [
        ("data cut", data, lambda w: data.case_crash(driver, w, "after_reserve:2"), "after_reserve:2", none),
        ("data and agent", data, lambda w: data.case_agent_and_data(driver, w), "after_dispatch:2", agent),
        ("data records", data, lambda w: data.records(driver, w), "after_dispatch:2", none),
        ("item cut", dynamic, lambda w: dynamic.case_crash(driver, w, "after_dispatch:3"), "after_dispatch:3", none),
        ("command worker", dynamic, lambda w: dynamic.case_crash_command(driver, w), "after_result_sync:1", command),
        ("new item store", dynamic, lambda w: dynamic.new_store(driver, w, ()), "after_dispatch:10", none),
        ("old item store", dynamic, lambda w: dynamic.old_stores(driver, w, driver), "after_dispatch:2", none),
        ("old call store", calls, lambda w: calls.old_stores(driver, w, driver), "after_dispatch:2", none),
        ("command default", commands, lambda w: commands.crashed(
            commands.Home(driver, w, "c"), "after_dispatch", "plan.json"), "after_dispatch", command),
        ("container default", boxes, lambda w: boxes.cs.crashed(
            boxes.Box(driver, w, "b"), "after_dispatch", "plan.json"), "after_dispatch", container),
    ]
    for index, (what, module, run, point, want) in enumerate(rows):
        where = scratch / str(index)
        where.mkdir(parents=True)
        harness = getattr(module, "cs", module)
        seen, real = [], harness.Home.call
        harness.Home.call = capturing(seen, what == "old item store")
        try:
            run(where)
        except Reached:
            pass
        finally:
            harness.Home.call = real
        harness.failures.clear()
        if len(seen) != 1:
            expect(False, "%s: %d crash requests" % (what, len(seen)))
            continue
        argv, at = seen[0]
        got = {flag: argv.count(flag) for flag in want}
        expect(at == point and got == want, "%s: cut %s with %r" % (what, at, got))


# The definition and policy digests of every fixture header and key.
DEFINITION, POLICY = bytes(range(1, 33)), bytes(range(33, 65))


def key(serial, step, wave=0, item=0, attempt=1, run=7):
    """The 104 wire bytes of a key: identity, ticket and attempt."""
    identity = run.to_bytes(8, "little") + DEFINITION + POLICY
    fields = ((run, 8), (serial, 4), (step, 4), (wave, 4), (item, 4), (attempt, 8))
    return identity + b"".join(v.to_bytes(n, "little") for v, n in fields)


def image(*records, cause=0, version=None, frame_size=1088, identity=None, alter=None,
          budget=32, deadline=60000, stall=0):
    """A sealed journal written from the stored layout of odin/runstore. A
    record is (op, key): op 0 reserves the key, 1 dispatches it and 3 completes
    it successfully, closing the key itself or a third element. `cause` ends the
    last record. `version` is by default 5 when a key is in a wave and 4
    otherwise. `identity` is the header's alone, and `alter(index, body)` changes
    a record before it is chained and sealed. `budget`, `deadline` and `stall`
    are the header's, so every digest and the seal cover them."""
    bound = records[0][1][:72]
    if version is None:
        version = 5 if any(r[1][88:92] != bytes(4) for r in records) else 4
    header = b"NOKORUN1" + version.to_bytes(2, "little") + frame_size.to_bytes(2, "little")
    header += bound if identity is None else identity
    # The budget, then the start, deadline and stall times.
    header += budget.to_bytes(4, "little") + bytes(8) + deadline.to_bytes(8, "little") + stall.to_bytes(8, "little")
    previous = hashlib.sha256(header).digest()
    out = header + previous
    for index, (op, k, *closing) in enumerate(records):
        body = bytearray(1042)
        body[0:72] = bound
        body[72:80] = (index + 1).to_bytes(8, "little")
        revision = (index + 2).to_bytes(8, "little")
        body[80:88] = revision
        body[96] = op
        if op == 0:
            body[203:307] = k
            body[411:415] = (1).to_bytes(4, "little")
        else:
            body[97:201] = k
        if op == 3:
            closed = closing[0] if closing else k
            body[201] = 1
            body[415:447] = closed[72:104]
            body[447:455] = revision
            body[455] = 1
            body[456:460] = (1).to_bytes(4, "little")
            body[460:492] = hashlib.sha256(b"x").digest()
            body[571:575] = (1).to_bytes(4, "little")
        if index == len(records) - 1 and cause:
            body[597:669] = bound
            body[669:677] = revision
            body[677] = cause
        if alter is not None:
            alter(index, body)
        frame = b"NOKOREC1" + bytes((1, 0, 0x12, 0x04, 0, 0)) + bytes(body)
        previous = hashlib.sha256(previous + frame).digest()
        out += frame + previous
    seal = b"NOKOEND1" + (len(records) + 1).to_bytes(8, "little") + previous
    return out + seal + hashlib.sha256(seal).digest()


def at(index, start, data):
    """An alter of image() that writes `data` at `start` of one record body."""
    def alter(number, body):
        if number == index:
            body[start:start + len(data)] = data
    return alter


def refused_images(records):
    """(what, sealed image, the reason it is refused) for histories that are
    whole journals but not the store's. `records` starts with the literal step."""
    other_run = (8).to_bytes(8, "little") + DEFINITION + POLICY
    other_policy = (7).to_bytes(8, "little") + DEFINITION + DEFINITION
    return [
        ("a wrong frame size", image(*records, frame_size=1087), "header frame size"),
        ("a header of another run", image(*records, identity=other_run), "the header names another run"),
        ("a header of another policy", image(*records, identity=other_policy), "a record of another identity"),
        ("a reserve that names a key", image(*records, alter=at(0, 97, FIRST)), "reserve names a key"),
        ("a failed success", image(*records, alter=at(2, 201, b"\x02")), "without a successful completion"),
        ("a closure of another revision", image(*records, alter=at(2, 447, (9).to_bytes(8, "little"))),
         "closure of another revision"),
        ("a success without output", image(*records, alter=at(2, 456, bytes(36))), "without its output"),
        ("a record after the end", image(*records, alter=at(1, 677, b"\x02")), "after the terminal one"),
        ("no budget", image(*records, budget=0), "header budget"),
        ("too large a budget", image(*records, budget=257), "header budget"),
        ("no deadline", image(*records, deadline=0), "header deadline"),
        ("too late a deadline", image(*records, deadline=86_399_001), "header deadline"),
        ("a stall of a command run", image(*records, version=4, stall=1), "header stall"),
        ("a stall of a dynamic run", image(*records, version=5, stall=1), "header stall"),
        ("too long a stall", image(*records, version=1, stall=86_399_001), "header stall"),
    ]


def blob(k, data):
    """The staged result file of one key, named from the wire layout."""
    wire = k + len(data).to_bytes(4, "little") + hashlib.sha256(data).digest()
    return ("r-" + hashlib.sha256(wire).hexdigest(), data)


# The literal step of a serial run, and the second step's ticket.
FIRST, SECOND = key(1, 0), key(2, 1, attempt=2)
LITERAL_DONE = [(0, FIRST), (1, FIRST), (3, FIRST)]


def terminal(decisive=SECOND, used=2, highest=2, sink=b"x"):
    """An alter of image() that completes the success of its last record, the
    sixth: the two tickets used, the decisive key and the sink."""
    def alter(number, body):
        if number == 5:
            body[678:782] = decisive
            body[782:786] = used.to_bytes(4, "little")
            body[786:794] = highest.to_bytes(8, "little")
            if sink:
                body[794:798] = len(sink).to_bytes(4, "little")
                body[798:830] = hashlib.sha256(sink).digest()
    return alter


def canonical_rows():
    """(what, cut point, sealed image, the reason it is refused, or None for an
    image the store opens)."""
    def dispatched(k=SECOND, **more):
        return "after_dispatch:2", image(*LITERAL_DONE, (0, k), (1, k), **more)

    def done(alter=None):
        records = [*LITERAL_DONE, (0, SECOND), (1, SECOND), (3, SECOND)]
        return "after_receipt_commit:2", image(*records, cause=1, alter=alter)

    def changed(*alters):
        def alter(number, body):
            for one in alters:
                one(number, body)
        return alter

    waved = dict(serial=2, step=1, wave=1, attempt=2)
    return [
        ("a budget of one for two tickets", *dispatched(budget=1), "key serial"),
        ("a budget of exactly two", *dispatched(budget=2), None),
        ("serial zero", *dispatched(key(0, 1, attempt=2)), "key serial"),
        ("the last step", *dispatched(key(2, 127, attempt=2)), None),
        ("a step past the last", *dispatched(key(2, 128, attempt=2)), "key step"),
        ("the highest attempt", *dispatched(key(2, 1, attempt=8)), None),
        ("an attempt past it", *dispatched(key(2, 1, attempt=9)), "key attempt"),
        ("a wave below the serial", *dispatched(key(**waved)), None),
        ("a wave equal to the serial", *dispatched(key(2, 1, wave=2, attempt=2)), "key wave and item"),
        ("an item without a wave", *dispatched(key(2, 1, item=1, attempt=2)), "key wave and item"),
        ("the last static item", *dispatched(key(item=7, **waved), version=4), None),
        ("a static item past it", *dispatched(key(item=8, **waved), version=4), "key wave and item"),
        ("the last dynamic item", *dispatched(key(item=253, **waved), version=5), None),
        ("a dynamic item past it", *dispatched(key(item=254, **waved), version=5), "key wave and item"),
        ("a dirty second issue slot", *dispatched(alter=at(0, 307, b"\x01")), "unused issued slot"),
        ("a dirty absent terminal", *dispatched(alter=at(0, 597, b"\x01")), "absent terminal"),
        ("a success", *done(terminal()), None),
        ("a success without a decisive key or sink", *done(), "success without a sink"),
        ("a success without a decisive key", *done(terminal(decisive=bytes(104))), "without a decisive key"),
        ("a success without a sink", *done(terminal(sink=b"")), "success without a sink"),
        ("a decisive key beyond the tickets used", *done(terminal(used=1)), "beyond its counts"),
        ("more tickets used than the budget", *done(terminal(used=33)), "terminal counts"),
        ("the largest output",
         *done(changed(terminal(), at(5, 456, (196_633).to_bytes(4, "little")))), None),
        ("an output past it",
         *done(changed(terminal(), at(5, 456, (196_634).to_bytes(4, "little")))), "output reference"),
        ("a dirty second closed slot",
         *done(changed(terminal(), at(5, 493, b"\x01"))), "unused closed slot"),
        ("a route that is not flagged", *done(changed(terminal(), at(5, 577, b"\x01"))), "unused route slot"),
    ]


def canonical_journals(scratch):
    """The command checks refuse what the store would not open, before a resume
    and before an observed dispatch is signalled, and keep the boundaries."""
    data = load("data_canonical", "tests/data_steps/check.py")
    live = SimpleNamespace(poll=lambda: None)
    for index, (what, point, journal, reason) in enumerate(canonical_rows()):
        where = scratch / str(index)
        where.mkdir(parents=True)
        calls = []
        cut_home(data, journal, [], 42, calls)
        data.cs.failures.clear()
        raised = False
        try:
            data.case_crash(str(scratch / "driver"), where, point)
        except data.cs.Cut:
            raised = True
        failures = list(data.cs.failures)
        data.cs.failures.clear()
        if reason is None:
            expect(not raised and calls == ["run", "resume"], "%s: %r %r %r" % (what, raised, calls, failures[:2]))
        else:
            expect(raised and calls == ["run"] and len(failures) == 1 and reason in failures[0],
                   "%s: %r %r %r" % (what, raised, calls, failures[:2]))
        # The observation that precedes a signal judges by the same rules.
        got = data.cs.outstanding(data.cs.journal_decoder(), journal)
        expect((got is None) == (reason is not None), "%s: outstanding %r" % (what, got))
        if reason is None and point.startswith("after_dispatch"):
            store = where / "observed"
            for part, name, text in (("0000000000000007", "journal", journal),
                                     ("h-0000000000000007", "binding", b"x")):
                (store / part).mkdir(parents=True)
                (store / part / name).write_bytes(text)
            expect(len(got) == 1 and data.cs.observe_dispatched(SimpleNamespace(store=store), live, got, seconds=0),
                   "%s: not observed %r" % (what, got))


def cut_home(module, journal, staged, code, calls):
    """Home.call of a driver that leaves `journal` and `staged` behind and ends
    a crash request with `code`."""
    def call(home, verb, *args, env=None):
        calls.append(verb)
        if not (env and "RH_CRASH_POINT" in env):
            return subprocess.CompletedProcess([], 0, '{"terminal":{"cause":"succeeded"}}', "")
        if journal is not None:
            (home.store / "0000000000000007").mkdir()
            (home.store / "0000000000000007" / "journal").write_bytes(journal)
        (home.store / "h-0000000000000007").mkdir()
        for name, data in staged:
            (home.store / "h-0000000000000007" / name).write_bytes(data)
        return subprocess.CompletedProcess([], code, "", "")
    module.cs.Home.call = call


def worker_cut(dynamic, scratch):
    """The command worker case asks for the stdout form and resumes only behind
    a sync that staged the text of its program."""
    worker = key(2, 1, 1, 0, attempt=2)
    journal = image(*LITERAL_DONE, (0, worker), (1, worker))
    for what, staged, reached in (("the text", b"x", True), ("other bytes", b"x\n", False)):
        where = scratch / str(int(reached))
        where.mkdir(parents=True)
        calls, asked, starts = [], [], []

        def call(home, verb, *args, env=None):
            calls.append(verb)
            if verb == "resume":
                starts.append(len(home.starts()))
                return subprocess.CompletedProcess([], 1, '{"terminal":{"cause":"ambiguous"}}', "")
            nodes = {n["id"]: n for n in json.loads(Path(args[-1]).read_text())["nodes"]}
            command = nodes["w"]["command"]
            asked.append((env.get("RH_CRASH_POINT"), command["output"], command["argv"][-2:]))
            home.log.write_text(json.dumps({"argv": command["argv"][-2:]}) + "\n")
            for part in ("0000000000000007", "h-0000000000000007"):
                (home.store / part).mkdir()
            (home.store / "0000000000000007" / "journal").write_bytes(journal)
            name, data = blob(worker, staged)
            (home.store / "h-0000000000000007" / name).write_bytes(data)
            return subprocess.CompletedProcess([], 42, "", "")

        real = dynamic.cs.Home.call
        dynamic.cs.Home.call = call
        dynamic.cs.failures.clear()
        raised = False
        try:
            dynamic.case_crash_command(str(scratch / "driver"), where)
        except dynamic.cs.Cut:
            raised = True
        finally:
            dynamic.cs.Home.call = real
        failures = list(dynamic.cs.failures)
        dynamic.cs.failures.clear()
        expect(asked == [("after_result_sync:1", "stdout", ["say", "x"])],
               "command worker, %s: asked %r" % (what, asked))
        if reached:
            expect(not raised and calls == ["run", "resume"] and starts == [1] and not failures,
                   "command worker, %s: %r %r %r %r" % (what, raised, calls, starts, failures[:2]))
        else:
            expect(raised and calls == ["run"] and len(failures) == 1 and "the staged result is" in failures[0],
                   "command worker, %s: %r %r %r" % (what, raised, calls, failures[:2]))


def crash_cuts(scratch):
    """Nothing recovers or compares a store whose cut was not the one asked for."""
    data = load("data_cuts", "tests/data_steps/check.py")
    dynamic = load("dynamic_cuts", "tests/dynamic_fanout/check.py")
    driver = str(scratch / "driver")
    dispatched = [*LITERAL_DONE, (0, SECOND), (1, SECOND)]
    whole = image(*dispatched)
    flipped = whole[:400] + bytes((whole[400] ^ 1,)) + whole[401:]
    result = b'{"a":1}'
    good = [blob(SECOND, result)]
    sync, plain = "after_result_sync", "after_dispatch:2"
    rows = [
        ("the intended sync", sync, 42, whole, good, True),
        ("the intended dispatch", plain, 42, whole, [], True),
        ("a wrong exit", sync, 0, whole, good, False),
        ("another exit", sync, 1, whole, good, False),
        ("no journal", sync, 42, None, good, False),
        ("a truncated journal", sync, 42, whole[:-1], good, False),
        ("a damaged journal", sync, 42, flipped, good, False),
        ("an earlier operation", sync, 42, image(*dispatched[:-1]), good, False),
        ("a later operation", sync, 42, image(*dispatched, (3, SECOND)), good, False),
        ("an earlier occurrence", sync, 42, image(*dispatched[:2]), good, False),
        ("a later occurrence", sync, 42,
         image(*dispatched, (3, SECOND), (0, key(3, 2, attempt=3)), (1, key(3, 2, attempt=3))), good, False),
        ("no staged result", sync, 42, whole, [], False),
        ("the result of another key", sync, 42, whole, [blob(FIRST, result)], False),
        ("an unrelated file", sync, 42, whole, [("r-" + "0" * 64, result)], False),
        ("other staged bytes", sync, 42, whole, [blob(SECOND, b'{"a":2}')], False),
        ("a sync where a dispatch was asked", plain, 42, whole, good, False),
    ]
    for index, (what, point, code, journal, staged, reached) in enumerate(rows):
        where = scratch / str(index)
        where.mkdir(parents=True)
        calls = []
        cut_home(data, journal, staged, code, calls)
        data.cs.failures.clear()
        raised = False
        try:
            data.case_crash(driver, where, point)
        except data.cs.Cut:
            raised = True
        if reached:
            expect(not raised and calls == ["run", "resume"], "%s: %r %r" % (what, raised, calls))
        else:
            expect(raised and calls == ["run"] and len(data.cs.failures) == 1,
                   "%s: %r %r %r" % (what, raised, calls, data.cs.failures[:2]))
    # A whole journal the store would not open is refused for its own reason,
    # before any resume.
    for index, (what, journal, reason) in enumerate(refused_images(dispatched)):
        where = scratch / ("refused%d" % index)
        where.mkdir(parents=True)
        calls = []
        cut_home(data, journal, good, 42, calls)
        data.cs.failures.clear()
        raised = False
        try:
            data.case_crash(driver, where, sync)
        except data.cs.Cut:
            raised = True
        failures = list(data.cs.failures)
        expect(raised and calls == ["run"] and len(failures) == 1 and reason in failures[0],
               "%s: %r %r %r" % (what, raised, calls, failures[:2]))
    # A records caller compares stores only behind a cut that was reached.
    nine = [(0, FIRST), (1, FIRST), (3, FIRST)]
    for serial in range(2, 11):
        worker = key(serial, 1, 1, serial - 2, attempt=serial)
        nine += [(0, worker), (1, worker), (3, worker)]
    where = scratch / "records"
    where.mkdir(parents=True)
    calls, snapshots = [], []
    cut_home(dynamic, image(*nine[:-1]), [], 0, calls)
    real = dynamic.cs.Home.snapshot

    def counted(home):
        snapshots.append(home)
        return real(home)

    dynamic.cs.Home.snapshot = counted
    raised = False
    try:
        dynamic.new_store(driver, where, ((driver, "the base binary"),))
    except dynamic.cs.Cut:
        raised = True
    expect(raised and calls == ["run"] and not snapshots, "records: %r %r %d" % (raised, calls, len(snapshots)))
    worker_cut(dynamic, scratch / "worker")


def observation(scratch):
    """Only a live child with exactly the wanted outstanding tickets counts."""
    commands = load("command_observation", "tests/command_steps/check.py")
    sleep = key(2, 1, attempt=2)
    a, b = key(2, 1, 1, 0, attempt=2), key(3, 1, 1, 1, attempt=3)
    one, two = {(7, 2, 1, 0, 0)}, {(7, 2, 1, 1, 0), (7, 3, 1, 1, 1)}
    alone = [*LITERAL_DONE, (0, sleep), (1, sleep)]
    reserved = [*LITERAL_DONE, (0, a), (0, b)]
    first, both = reserved + [(1, a)], reserved + [(1, a), (1, b)]
    live = SimpleNamespace(poll=lambda: None)
    late = iter([None, 0])
    foreign = [(0, key(1, 0, run=8)), (1, key(1, 0, run=8)), (3, key(1, 0, run=8)),
               (0, key(2, 1, attempt=2, run=8)), (1, key(2, 1, attempt=2, run=8))]
    other = key(3, 1, attempt=3)
    rows = [
        ("one dispatch", image(*alone), one, live, True),
        ("two dispatches", image(*both), two, live, True),
        ("a stable reserve", image(*alone[:-1]), one, live, False),
        ("one of two", image(*first), two, live, False),
        ("a wave worker as the standalone", image(*first), one, live, False),
        ("two, one wanted", image(*both), one, live, False),
        ("another run", image(*foreign), {(8, 2, 1, 0, 0)}, live, False),
        ("another wave", image(*reserved[:-2], (0, key(2, 1, 2, 0, attempt=2)), (1, key(2, 1, 2, 0, attempt=2)),
                               (0, b), (1, b)), two, live, False),
        ("another serial", image(*LITERAL_DONE, (0, other), (1, other)), one, live, False),
        ("a dispatch that was not issued", image(*LITERAL_DONE, (1, sleep)), one, live, False),
        ("a dispatch of another attempt", image(*alone[:-1], (1, key(2, 1, attempt=3))), one, live, False),
        ("a closure of another attempt", image(*both, (3, a, key(2, 1, 1, 0, attempt=4))),
         {(7, 3, 1, 1, 1)}, live, False),
        ("a second ticket of one step and item", image(*alone, (0, other), (1, other)), one, live, False),
        ("a second dispatch of one key", image(*alone, (1, sleep)), one, live, False),
        ("a live ticket issued again", image(*alone, (0, key(2, 1, attempt=3))), set(), live, False),
        ("completed", image(*alone, (3, sleep)), one, live, False),
        ("one completed", image(*both, (3, a)), {(7, 3, 1, 1, 1)}, live, True),
        ("terminal", image(*alone, cause=1), one, live, False),
        ("truncated", image(*alone)[:-1], one, live, False),
        ("exited", image(*alone), one, SimpleNamespace(poll=lambda: 0), False),
        ("exited before the second poll", image(*alone), one, SimpleNamespace(poll=lambda: next(late)), False),
    ]
    for index, (what, data, want, child, ok) in enumerate(rows):
        store = scratch / str(index)
        for part, name, text in (("0000000000000007", "journal", data), ("h-0000000000000007", "binding", b"x")):
            (store / part).mkdir(parents=True)
            (store / part / name).write_bytes(text)
        got = commands.observe_dispatched(SimpleNamespace(store=store), child, want, seconds=0)
        expect(got is ok, "observation %s: %r" % (what, got))
    # The bounds themselves are a header the store opens: a plain run alone may
    # have a stall time.
    # A budget of one holds one ticket.
    only = [(0, FIRST), (1, FIRST)]
    for index, (what, data, want) in enumerate((
            ("the smallest budget and deadline", image(*only, budget=1, deadline=1), {(7, 1, 0, 0, 0)}),
            ("the largest budget and deadline", image(*alone, budget=256, deadline=86_399_000), one),
            ("a plain run with the longest stall", image(*alone, version=1, stall=86_399_000), one),
            ("a dynamic run without a stall", image(*alone, version=5), one))):
        store = scratch / ("bound%d" % index)
        for part, name, text in (("0000000000000007", "journal", data), ("h-0000000000000007", "binding", b"x")):
            (store / part).mkdir(parents=True)
            (store / part / name).write_bytes(text)
        got = commands.observe_dispatched(SimpleNamespace(store=store), live, want, seconds=0)
        expect(got is True, "observation at %s: %r" % (what, got))
    # A plain run has a version one header.
    store = scratch / "plain"
    for part, name, text in (("0000000000000007", "journal", image(*alone, version=1)),
                             ("h-0000000000000007", "binding", b"x")):
        (store / part).mkdir(parents=True)
        (store / part / name).write_bytes(text)
    got = commands.observe_dispatched(SimpleNamespace(store=store), live, one, seconds=0)
    expect(got is True, "observation of a plain run: %r" % got)
    # What the store would not open never counts, so nothing is signalled.
    decoder = commands.journal_decoder()
    for index, (what, data, reason) in enumerate(refused_images(alone)):
        store = scratch / ("refused%d" % index)
        for part, name, text in (("0000000000000007", "journal", data), ("h-0000000000000007", "binding", b"x")):
            (store / part).mkdir(parents=True)
            (store / part / name).write_bytes(text)
        got = commands.observe_dispatched(SimpleNamespace(store=store), live, one, seconds=0)
        try:
            commands.replay(decoder, *commands.bound_records(decoder, data))
            why = "accepted"
        except decoder.Bad as error:
            why = str(error)
        expect(got is False and reason in why, "observation of %s: %r %s" % (what, got, why))
    # The journal below the host folder, and a run without its binding.
    for index, parts in enumerate((("h-0000000000000007/journal", "h-0000000000000007/binding"),
                                   ("0000000000000007/journal",))):
        store = scratch / ("decoy%d" % index)
        for part in parts:
            (store / part).parent.mkdir(parents=True, exist_ok=True)
            (store / part).write_bytes(image(*alone))
        got = commands.observe_dispatched(SimpleNamespace(store=store), live, one, seconds=0)
        expect(got is False, "a decoy journal or a missing binding qualifies: %r" % (parts,))


def cancelled_drivers(scratch):
    """The three cancellation cases leave no child and no open pipe, whatever
    fails, and resume only after a real SIGKILL."""
    children = load("command_cancel_children", "tests/command_steps/children.py")
    data = load("data_cancel", "tests/data_steps/check.py")
    dynamic = load("dynamic_cancel", "tests/dynamic_fanout/check.py")
    cases = [("data cancel", data, data.case_cancel), ("data killed", data, data.case_killed),
             ("item cancel", dynamic, dynamic.case_cancel)]
    real = subprocess.Popen
    for index, (name, module, case) in enumerate(cases):
        killed = name == "data killed"
        for mode in ("unobserved", "timeout", "held") + (("exited", "normal") if killed else ()):
            what = "%s, %s" % (name, mode)
            where = scratch / ("%d-%s" % (index, mode))
            where.mkdir(parents=True)
            program = [sys.executable, "-B", "-c", "pass"] if mode == "exited" else SLEEPER
            resumes, started = [], []

            def call(home, verb, *args, env=None):
                resumes.append(verb)
                return subprocess.CompletedProcess([], 0, "{}", "")

            def observe(h, child, want, mode=mode):
                if mode == "exited":
                    child.wait(timeout=1800)
                return mode not in ("unobserved", "held")

            module.cs.Home.argv = lambda home, verb, args, program=program: program
            module.cs.Home.call = call
            module.cs.observe_dispatched = observe
            module.cs.reap = lambda child: children.reap(child, grace=1)
            module.TIMEOUT = 1
            module.cs.failures.clear()
            with contextlib.ExitStack() as owned:

                def keep(argv, *args, **keywords):
                    if argv != program:
                        return real(argv, *args, **keywords)
                    if mode == "held":
                        child, _ = shared_output(owned, children, argv, real, True, **keywords)
                    else:
                        child = real(argv, **keywords)
                        owned.callback(finish, children, child)
                    if mode == "timeout" and killed:
                        child.wait = failing_once(child.wait, subprocess.TimeoutExpired(argv, 1))
                    started.append(child)
                    return child

                raised = None
                subprocess.Popen = keep
                try:
                    case("fake", where)
                except (KeyError, subprocess.TimeoutExpired) as error:
                    raised = error
                finally:
                    subprocess.Popen = real
                if len(started) != 1:
                    expect(False, what + ": %d drivers" % len(started))
                    continue
                child = started[0]
                expect(child.returncode is not None, what + ": the driver survives")
                expect(child.stdout.closed and child.stderr.closed, what + ": the pipes stay open")
            expect((raised is not None) == (mode == "timeout"), "%s: the failure is %r" % (what, raised))
            if mode in ("unobserved", "held"):
                expect(any("dispatched" in f for f in module.cs.failures), what + ": the refusal is not reported")
                expect(not resumes, what + ": the case goes on: %r" % resumes)
            if killed:
                expect(("resume" in resumes) == (mode == "normal"), "%s: resumes %r" % (what, resumes))
            module.cs.failures.clear()


# A driver that writes the markers of a case below its root, also in folders
# that do not exist, and ignores SIGINT. Its programs end with it unless they
# are asked to last, as programs do that lost their guard.
MARKING_DRIVER = """
import json, os, signal, subprocess, sys, time
signal.signal(signal.SIGINT, signal.SIG_IGN)
root, markers, lasting, release = sys.argv[1], json.loads(sys.argv[2]), sys.argv[3] == "1", sys.argv[4]
code = ("import os, sys, time; end = time.monotonic() + 100; [time.sleep(0.05) for _ in iter(lambda: "
        "not any(map(os.path.exists, sys.argv[1:])) and time.monotonic() < end, False)]" if lasting else
        "import sys; sys.stdin.read()")
# A program that lost its guard ends when the case asks it to.
stop = os.path.join(root, "home", ".noko", "plugins", "state", "demo", "stop")
held = [subprocess.Popen([sys.executable, "-c", code, stop, release], stdin=subprocess.DEVNULL if lasting else subprocess.PIPE,
                         stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=lasting)
        for _ in range(2)]
with open(os.path.join(root, "fake.pids"), "w") as out:
    out.write("%d %d" % (held[0].pid, held[1].pid))
for name, text in markers.items():
    path = os.path.join(root, name.replace("LEADER", str(held[0].pid)))
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path + ".part", "w") as out:
        out.write(text.replace("LEADER", str(held[0].pid)).replace("CHILD", str(held[1].pid)))
    os.rename(path + ".part", path)
time.sleep(100)
"""


def ended(commands, pids, seconds=10):
    """Waits for processes to end without signalling any."""
    end = time.monotonic() + seconds
    while any(commands.alive(p) for p in pids):
        if time.monotonic() > end:
            return False
        time.sleep(0.05)
    return True


def remaining_drivers(scratch):
    """The workflow, container and plugin cases that start a driver: a missing
    marker, a timeout and a held pipe each leave a reaped driver, closed pipes
    and no program."""
    children = load("command_driver_children", "tests/command_steps/children.py")
    calls = load("call_drivers", "tests/workflow_calls/check.py")
    boxes = load("container_drivers", "tests/container_steps/check.py")
    plugins = load("plugin_drivers", "tests/plugin_steps/check.py")
    state = "home/.noko/plugins/state/"
    # name, module, case, the markers, whether its programs outlive the driver
    rows = [
        ("workflow cancel", calls, lambda w: calls.case_cancel("fake", w), {"pids": "LEADER CHILD LEADER"}, False),
        ("container stop", boxes, lambda w: boxes.case_stopping("fake", w, "cancel"),
         {"bin/boxes/held": "LEADER", "bin/marks/released.LEADER": ""}, False),
        ("plugin drift", plugins, lambda w: plugins.case_drift_live("fake", w),
         {state + "wait/pids": "LEADER\n", state + "wait/started": ""}, False),
        ("plugin stop", plugins, lambda w: plugins.case_stopping("fake", w, "cancel"),
         {state + "demo/pids": "LEADER CHILD\n"}, False),
        ("lost guard", plugins, lambda w: plugins.case_guard_killed("fake", w),
         {state + "demo/pids": "LEADER CHILD\n"}, True),
    ]
    real, real_kill = subprocess.Popen, os.kill
    for index, (name, module, case, markers, lasting) in enumerate(rows):
        harness = module.cs
        for mode in ("missing", "timeout", "held"):
            what = "%s, %s" % (name, mode)
            where = scratch / ("%d-%s" % (index, mode))
            where.mkdir(parents=True)
            written = {} if mode == "missing" else markers
            seconds = 10 if mode == "missing" else 60
            harness.MARKER_SECONDS = boxes.GUEST_SECONDS = plugins.PIDS_SECONDS = seconds
            module.TIMEOUT = 1
            harness.reap = lambda child: children.reap(child, grace=1)
            harness.Home.call = lambda home, verb, *args, env=None: subprocess.CompletedProcess([], 0, "{}", "")
            keep_alive = "1" if lasting and written else "0"
            release = where / "release"
            harness.Home.argv = lambda home, verb, args, written=written, keep_alive=keep_alive, release=release: [
                sys.executable, "-B", "-c", MARKING_DRIVER, str(home.root), json.dumps(written), keep_alive,
                str(release)]
            harness.failures.clear()
            started, raised, signalled = [], None, []

            def kill(pid, number, signalled=signalled):
                if number:
                    signalled.append(pid)
                real_kill(pid, number)

            with contextlib.ExitStack() as owned:

                def keep(argv, *args, **keywords):
                    if MARKING_DRIVER not in argv:
                        return real(argv, *args, **keywords)
                    if mode == "held":
                        child, _ = shared_output(owned, children, argv, real, True, **keywords)
                    else:
                        child = real(argv, **keywords)
                        owned.callback(finish, children, child)
                    started.append(child)
                    return child

                subprocess.Popen, os.kill = keep, kill
                # One retirement for the case's own observations and the ones below.
                real_alive = harness.alive
                harness.alive = Retiring(real_alive)
                try:
                    try:
                        case(where)
                    except (RuntimeError, subprocess.TimeoutExpired) as error:
                        raised = error
                    finally:
                        subprocess.Popen = real
                    # Observed before any fallback can hide a survivor.
                    recorded = [int(x) for path in where.glob("*/fake.pids") for x in path.read_text().split()]
                    expect(len(recorded) == 2, "%s: the fake driver recorded %r" % (what, recorded))
                    expect(len(started) == 1, "%s: %d drivers" % (what, len(started)))
                    for child in started:
                        expect(child.returncode is not None, what + ": the driver survives")
                        expect(child.stdout.closed and child.stderr.closed, what + ": the pipes stay open")
                    settle(harness, children, what, recorded, release, started)
                    # Every program ends without a signal to its number.
                    expect(not set(signalled) & set(recorded), "%s: signalled %r" % (what, signalled))
                finally:
                    subprocess.Popen, os.kill = real, real_kill
                    harness.alive = real_alive
            if mode == "missing":
                expect(isinstance(raised, RuntimeError) and str(raised).startswith("no "),
                       "%s: the failure is %r" % (what, raised))
            else:
                expect(isinstance(raised, subprocess.TimeoutExpired), "%s: the failure is %r" % (what, raised))
            harness.failures.clear()


def plugin_fallback(scratch):
    """The three plugin paths that end a driver themselves. A recorded number is
    never signalled: the driver is reaped, one that ended is probed once, and a
    survivor fails the case and is then asked to end through its file. No program
    runs here; the numbers, the probes and the clock are stand-ins."""
    children = load("command_fallback_children", "tests/command_steps/children.py")
    departed, survivor = 424242, 424243
    real_kill = os.kill
    # name, path, the pids its marker gives (None: no marker), the label of a survivor
    rows = [("crash", "crash", [departed, survivor], "the program dies with its owner"),
            ("stop", "stop", [departed, survivor], "cancel ends the program and its child"),
            ("drift survivor", "drift", [survivor], "drift_live leaves no program"),
            ("drift departed", "drift", [departed], ""),
            ("crash, no marker", "crash", None, ""),
            ("stop, no marker", "stop", None, ""),
            ("drift, no marker", "drift", None, "")]
    for index, (what, path, found, label) in enumerate(rows):
        where = scratch / str(index)
        where.mkdir(parents=True)
        plugins = load("plugin_fallback_%d" % index, "tests/plugin_steps/check.py")
        cs = plugins.cs
        clock, events, at_request, signalled, installs = [0.0], [], [], [], []
        injected = KeyError(what)
        release = "go" if path == "drift" else "stop"

        def alive(pid):
            events.append(("probe", pid))
            if pid == departed:
                # Ended, and at once another process has the number.
                return events.count(("probe", pid)) > 1
            if not any(where.rglob(release)):
                return True
            if not at_request:
                at_request.append(list(cs.failures))
            return False

        def pids_in(marker, count, driver, found=found):
            if found is None:
                raise RuntimeError("no marker")
            return list(found)

        def reaped(child):
            events.append(("reap", 0))
            return True

        def finished(child):
            raise subprocess.TimeoutExpired("driver", 1)

        def install(*args, real=plugins.install, **keywords):
            installs.append(1)
            if len(installs) == 3:
                raise injected
            real(*args, **keywords)

        cs.alive, cs.reap = alive, reaped
        cs.time = SimpleNamespace(monotonic=lambda: clock[0], sleep=lambda seconds: clock.__setitem__(0, clock[0] + seconds))
        cs.wait_file = lambda path, seconds=60: ""
        cs.Home.call = lambda home, verb, *args, env=None: subprocess.CompletedProcess([], 0, "{}", "")
        plugins.pids_in, plugins.finished = pids_in, finished
        plugins.started = lambda h, plan, *flags: SimpleNamespace(pid=1, kill=lambda: events.append(("kill", 0)))
        if path == "drift":
            # An exit before the case itself asks the first program to go on.
            plugins.install = install
        raised = None
        os.kill = lambda pid, number: signalled.append(pid)
        try:
            with contextlib.redirect_stdout(io.StringIO()):
                if path == "crash":
                    h = SimpleNamespace(state=lambda pid, where=where: where / pid)
                    plugins.crashed_running(h, "plan")
                elif path == "stop":
                    plugins.case_stopping("fake", where, "cancel")
                else:
                    plugins.case_drift_live("fake", where)
        except (KeyError, RuntimeError, subprocess.TimeoutExpired) as error:
            raised = error
        finally:
            os.kill = real_kill
        failures = list(cs.failures)
        cs.failures.clear()
        probes = [pid for kind, pid in events if kind == "probe"]
        expect(not signalled, "%s: signalled %r" % (what, signalled))
        expect([e for e in events if e[0] != "kill"][:1] == [("reap", 0)], "%s: not reaped first %r" % (what, events[:3]))
        expect(probes.count(departed) == (1 if found and departed in found else 0),
               "%s: the departed number is probed %d times" % (what, probes.count(departed)))
        want = [label] if label else []
        expect(failures == want, "%s: failures %r" % (what, failures))
        expect(at_request == ([want] if label else []), "%s: at the request %r" % (what, at_request))
        asked = found is None or survivor in found
        expect(any(where.rglob(release)) == asked, "%s: asked to end %r" % (what, not asked))
        expect(clock[0] < 45, "%s: the teardown takes %.0f s" % (what, clock[0]))
        if found is None:
            expect(isinstance(raised, RuntimeError) and str(raised) == "no marker", "%s: %r" % (what, raised))
        elif path == "stop":
            expect(isinstance(raised, subprocess.TimeoutExpired), "%s: %r" % (what, raised))
        elif path == "drift":
            expect(raised is injected, "%s: %r" % (what, raised))
        else:
            expect(raised is None and ("kill", 0) in events, "%s: %r %r" % (what, raised, events[:3]))

    # The crash cut with a second writer on the driver's output pipe.
    plugins = load("plugin_fallback_held", "tests/plugin_steps/check.py")
    cs, real_popen = plugins.cs, subprocess.Popen
    where = scratch / "held"
    where.mkdir(parents=True)
    cs.reap = lambda child: children.reap(child, grace=1)
    cs.alive = lambda pid: False
    with contextlib.ExitStack() as owned:
        child, writer = shared_output(owned, children, SLEEPER, real_popen, True, stdin=subprocess.DEVNULL,
                                      stderr=subprocess.PIPE, text=True)
        plugins.started = lambda h, plan, *flags: child
        plugins.pids_in = lambda marker, count, driver: [departed, survivor]
        began = time.monotonic()
        plugins.crashed_running(SimpleNamespace(state=lambda pid: where / pid), "plan")
        expect(time.monotonic() - began < 30, "held pipe: the teardown is bounded")
        expect(child.returncode == -signal.SIGKILL and child.stdout.closed and child.stderr.closed,
               "held pipe: the driver %r" % child.returncode)
        expect(writer.poll() is None and not cs.failures, "held pipe: %r" % cs.failures)


def departed_pids(scratch):
    """A number seen to have ended gets no later probe, although another process
    has it by then. A survivor gets nothing but probes, fails the check before
    its fixture is asked to end, and ends by that request: a real recorder with
    its stubborn grandchild, whose numbers are taken again as soon as each is
    seen to have ended."""
    commands = load("command_departed", "tests/command_steps/check.py")
    children = load("command_departed_children", "tests/command_steps/children.py")
    scratch.mkdir(parents=True)
    departed = 424242
    log, marker = scratch / "starts.log", scratch / "pids"
    child = subprocess.Popen([sys.executable, "-B", commands.RECORDER, str(log), "stubborn", str(marker)],
                             stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    # Reaped as soon as it ends, or its number would answer as a zombie.
    waiter = threading.Thread(target=child.wait)
    waiter.start()
    real_kill = os.kill
    # One retiring probe serves the wait, the release wait and the last look.
    real_alive = commands.alive
    commands.alive = Retiring(real_alive)
    try:
        commands.wait_file(marker)
        survivors = commands.marked_pids(marker)
        expect(len(survivors) == 2, "the recorder marked %r" % survivors)
        probed, signalled, at_release = [], [], []
        ended_once, reused = [], []

        def kill(pid, number):
            # No signal reaches a number of this row, and none is forwarded.
            if number and (pid == departed or pid in survivors):
                signalled.append(pid)
                return
            if pid == departed:
                probed.append(pid)
                # Ended at the first probe, and the number is taken again at once.
                if len(probed) == 1:
                    raise ProcessLookupError()
                return
            if pid in survivors:
                if pid in ended_once:
                    # Another process has the number now.
                    reused.append(pid)
                    return
                try:
                    real_kill(pid, number)
                except ProcessLookupError:
                    ended_once.append(pid)
                    raise
                return
            real_kill(pid, number)

        def release():
            at_release.append((list(commands.failures), list(ended_once)))
            commands.stopper(log)()

        os.kill = kill
        began = time.monotonic()
        with contextlib.redirect_stdout(io.StringIO()):
            gone = commands.expect_gone([departed, *survivors], "a survivor", release, seconds=2)
        expect(not gone, "a surviving program passes")
        expect(probed == [departed], "the retired number is probed again: %r" % probed)
        expect(at_release == [(["a survivor"], [])], "the failure comes after the release: %r" % at_release)
        expect(commands.left_alive(survivors, 10) == [], "the released fixture stays")
        expect(sorted(ended_once) == sorted(survivors), "the fixture is not seen to end: %r" % ended_once)
        expect(not reused, "a number that was seen to end is probed again: %r" % reused)
        expect(not signalled, "signalled %r" % signalled)
        expect(time.monotonic() - began < 30, "the wait is bounded")
    finally:
        os.kill = real_kill
        commands.alive = real_alive
        commands.failures.clear()
        commands.stopper(log)()
        waiter.join(150)
        finish(children, child)
    expect(not waiter.is_alive() and child.returncode == 0, "the recorder is not reaped: %r" % child.returncode)


def outer_cleanups(scratch):
    """The cleanup that the rows with a fake driver end in, after the case's own
    observation: one number that ended and was taken again, one that survives.
    The numbers and probes are stand-ins; the driver and its pipes are real."""
    commands = load("command_outer", "tests/command_steps/check.py")
    children = load("command_outer_children", "tests/command_steps/children.py")
    scratch.mkdir(parents=True)
    departed, survivor = 424242, 424243
    release = scratch / "release"
    probed, signalled, reports = [], [], []

    def probe(pid):
        probed.append(pid)
        if pid == survivor:
            return not release.exists()
        return probed.count(pid) > 1

    def report(ok, what):
        reports.append((ok, release.exists()))

    real_kill = os.kill
    commands.alive = Retiring(probe)
    with contextlib.ExitStack() as owned:
        child = subprocess.Popen(SLEEPER, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        owned.callback(finish, children, child)
        os.kill = lambda pid, number: (signalled.append(pid) if pid in (departed, survivor) else None,
                                       real_kill(pid, number) if pid == child.pid else None)
        try:
            began = time.monotonic()
            # The case's own observation retires the departed number.
            commands.left_alive([departed, survivor], 0.2)
            settle(commands, children, "outer", [departed, survivor], release, [child], report, seconds=0.2)
        finally:
            os.kill = real_kill
        expect(probed.count(departed) == 1, "the departed number is probed %d times" % probed.count(departed))
        expect(not signalled, "signalled %r" % signalled)
        expect(reports == [(False, False)], "the survivor is reported before its release: %r" % reports)
        expect(release.exists(), "the survivor is not asked to end")
        expect(child.returncode is not None and child.stdout.closed and child.stderr.closed,
               "the driver or its pipes stay: %r" % child.returncode)
        expect(time.monotonic() - began < 30, "the cleanup is bounded")


def killed_guest(scratch):
    """The real killed path of the container checks, with a guest that is gone
    when its survival is asked and whose number another process has after that."""
    boxes = load("container_killed", "tests/container_steps/check.py")
    commands = boxes.cs
    pid = 424242
    for what, survives in (("a guest that ended", False), ("a surviving guest", True)):
        where = scratch / str(int(survives))
        where.mkdir(parents=True)
        probed, resumed, signalled = [], [], []

        def wait_guest(h, seconds=None):
            (h.bin / "boxes" / "noko-cut").write_text(str(pid))
            (h.bin / "calls.jsonl").write_text(json.dumps({"verb": "run", "argv": []}) + "\n")
            return pid

        def alive(asked):
            probed.append(asked)
            # Alive exactly once when it survives; when it does not, gone once
            # and another process's afterwards.
            return (len(probed) == 1) == survives

        def call(home, verb, *args, env=None):
            resumed.append(verb)
            return subprocess.CompletedProcess([], 0, '{"terminal":{"cause":"ambiguous"}}', "")

        boxes.Box.wait_guest = wait_guest
        commands.Home.argv = lambda home, verb, args: SLEEPER
        commands.Home.call = call
        commands.alive = alive
        commands.failures.clear()
        real_kill, real_killpg = os.kill, os.killpg

        def kill(asked, number):
            if asked == pid:
                signalled.append(asked)
            else:
                real_kill(asked, number)

        os.kill, os.killpg = kill, lambda asked, number: signalled.append(asked)
        raised = None
        try:
            boxes.case_killed_once("fake", where)
        except RuntimeError as error:
            raised = error
        finally:
            os.kill, os.killpg = real_kill, real_killpg
        failures = list(commands.failures)
        commands.failures.clear()
        expect(not signalled, "%s: signalled %r" % (what, signalled))
        if survives:
            expect(raised is None and resumed == ["resume"] and not failures and probed == [pid, pid],
                   "%s: %r %r %r %r" % (what, raised, resumed, failures[:2], probed))
        else:
            calls = [p.read_text() for p in where.glob("*/bin/calls.jsonl")]
            expect(raised is not None and failures == ["a container outlives its owner"],
                   "%s: %r %r" % (what, raised, failures[:2]))
            expect(probed == [pid] and not resumed and not any('"rm"' in text for text in calls),
                   "%s: probed %r, resumed %r, calls %r" % (what, probed, resumed, calls))


def plugin_pid_evidence(scratch):
    """The plugin cases use a complete line of exactly the wanted pids, all below
    their driver, and signal nothing for any other line."""
    plugins = load("plugin_pid_lines", "tests/plugin_steps/check.py")
    children = load("command_pid_children", "tests/command_steps/children.py")
    scratch.mkdir(parents=True)
    marker = scratch / "pids"
    for text, count, want in (("41 42\n", 2, [41, 42]), ("41\n", 1, [41]),
                              ("", 2, None), ("41 4", 2, None), ("41 junk", 2, None)):
        marker.write_text(text)
        got = plugins.written_pids(marker, count)
        expect(got == want, "pid line %r of %d: %r" % (text, count, got))
    expect(plugins.written_pids(scratch / "absent", 2) is None, "an absent marker is pending")
    for what, text, count in (
            ("junk after the pids", "41 42 junk\n", 2), ("a junk field", "41 junk\n", 2),
            ("a second line", "41 42\n43\n", 2), ("a missing pid", "41\n", 2), ("an extra pid", "41 42 43\n", 2),
            ("two pids for one", "41 42\n", 1), ("an empty line", "\n", 1), ("a double space", "41  42\n", 2),
            ("a duplicate", "41 41\n", 2), ("zero", "0 42\n", 2), ("one", "1 42\n", 2),
            ("a negative pid", "-41 42\n", 2), ("a signed pid", "+41 42\n", 2),
            ("too large a pid", "2147483648 42\n", 2), ("another digit", "\u0664\u0661 42\n", 2)):
        marker.write_text(text, encoding="utf-8")
        try:
            got = plugins.written_pids(marker, count)
        except RuntimeError:
            continue
        expect(False, "%s is used: %r" % (what, got))
    # One read per poll, until the line is complete.
    reads = []
    lines = iter(("", "41 4", "41 42\n"))

    def read_text():
        reads.append(next(lines))
        return reads[-1]

    real_below = plugins.below
    plugins.below = lambda root, pids: True
    try:
        got = plugins.pids_in(SimpleNamespace(read_text=read_text), 2, 40)
    finally:
        plugins.below = real_below
    expect(got == [41, 42] and len(reads) == 3, "an incomplete then complete line: %r after %d" % (got, len(reads)))

    harness, real_popen, real_kill = plugins.cs, subprocess.Popen, os.kill
    harness.reap = lambda child: children.reap(child, grace=1)
    with contextlib.ExitStack() as owned:
        other = real_popen(SLEEPER, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        owned.callback(finish, children, other)
        cases = [("plugin stop", lambda w: plugins.case_stopping("fake", w, "cancel")),
                 ("lost guard", lambda w: plugins.case_guard_killed("fake", w))]
        texts = [("junk", "LEADER junk\n"), ("one of two", "LEADER\n"),
                 ("an unrelated program", "LEADER %d\n" % other.pid)]
        for index, ((name, case), (kind, text)) in enumerate((c, t) for c in cases for t in texts):
            what = "%s, %s" % (name, kind)
            where = scratch / str(index)
            where.mkdir()
            written = {"home/.noko/plugins/state/demo/pids": text}
            harness.Home.argv = lambda home, verb, args, written=written: [
                sys.executable, "-B", "-c", MARKING_DRIVER, str(home.root), json.dumps(written), "0", str(home.root / "release")]
            harness.failures.clear()
            started, signalled, raised = [], [], None

            def keep(argv, *args, **keywords):
                child = real_popen(argv, *args, **keywords)
                if MARKING_DRIVER in argv:
                    owned.callback(finish, children, child)
                    started.append(child)
                return child

            def kill(pid, number):
                if number:
                    signalled.append(pid)
                real_kill(pid, number)

            subprocess.Popen, os.kill = keep, kill
            try:
                case(where)
            except RuntimeError as error:
                raised = error
            finally:
                subprocess.Popen, os.kill = real_popen, real_kill
            expect(raised is not None and str(raised).startswith(("not ", "a pid ")),
                   "%s: the failure is %r" % (what, raised))
            expect(len(started) == 1 and started[0].returncode is not None, what + ": the driver survives")
            expect(set(signalled) <= {c.pid for c in started}, "%s: signalled %r" % (what, signalled))
            expect(other.poll() is None, what + ": the unrelated program was stopped")
            harness.failures.clear()


# The options the engine fixture takes, written here and not read from it.
ENGINE_RUN = ["--rm", "--pull=never", "--read-only", "--privileged=false", "--cap-drop=ALL",
              "--security-opt=no-new-privileges", "--no-healthcheck", "--restart=no", "--log-driver=none",
              "--interactive", "--network=none", "--tmpfs=/tmp:rw,nosuid,nodev,mode=1777", "--label=noko.run=7",
              "--cpus=1", "--memory=64m", "--memory-swap=64m", "--pids-limit=16", "--env-file=/dev/fd/3"]
APPEND = str(ROOT / "tests" / "command_steps" / "failing_append.py")


def engine_call(h, args, append=None, log=None):
    """One client of the engine fixture, with descriptor 3 as the product gives
    it. `append` is the mode of its ledger's append."""
    config, empty = h.root / "config", h.root / "no-variables"
    config.mkdir(mode=0o700, exist_ok=True)
    empty.write_text("")
    wrapper = [] if append is None else [sys.executable, "-IB", APPEND, append, "calls.jsonl", str(log)]
    argv = ["/bin/sh", "-c", 'exec 3<"$0"; exec "$@"', str(empty), *wrapper, str(h.engine),
            "--host=unix:///private/fake.sock", "--config=%s" % config, *args]
    return subprocess.run(argv, env={}, stdin=subprocess.DEVNULL, capture_output=True, timeout=120)


def engine_run(name, action):
    return ["run", *ENGINE_RUN, "--name=" + name, "--entrypoint=" + action, "--", "sha256:" + "a" * 64]


def marked(h, kind, seconds=60):
    """The pids of the guests that wrote a `kind` mark, once there is one."""
    end = time.monotonic() + seconds
    while True:
        found = [int(p.suffix[1:]) for p in (h.bin / "marks").glob(kind + ".*")]
        if found or time.monotonic() > end:
            return found
        time.sleep(0.02)


CUT_SECONDS = 30


def cut_guest(h):
    """The pid the case's box names, or None: no box, or nothing published."""
    try:
        text = (h.bin / "boxes" / "noko-cut").read_text()
    except FileNotFoundError:
        return None
    return int(text) if text.isascii() and text.isdigit() and int(text) > 0 else None


def engine_cut(commands, h, behavior, blocked, observe=marked, judged=None, call=engine_call):
    """One cut of a client. Returns (setup, cleanup, named, retired): what the
    case found wrong, what its teardown found wrong, the guest its box named and
    the guests seen to end. Nothing is signalled here. A guest seen to end is
    never probed again, as its pid may belong to another process."""
    setup, cleanup, guests, retired = [], [], set(), set()
    named = None

    def require(condition, what):
        if not condition:
            setup.append(what)

    def exited(pid):
        if pid not in retired and ended(commands, [pid], CUT_SECONDS):
            retired.add(pid)
        return pid in retired

    try:
        h.behave(run=behavior)
        if blocked:
            # The box cannot be replaced by a folder's name.
            (h.bin / "noko-cut.pending").mkdir()
        done = call(h, engine_run("noko-cut", "stubborn"))
        # Saved before a removal can erase the box.
        named = cut_guest(h)
        if named is not None:
            guests.add(named)
        started = observe(h, "started")
        guests.update(started)
        if len(started) != 1 or named not in (None, started[0]):
            raise RuntimeError("%d guests %r, box %r: %r" % (len(started), started, named, done.stderr[-300:]))
        guest_pid = started[0]
        box = h.bin / "boxes" / "noko-cut"
        if behavior == "cut_release":
            # The removal client signals whatever group has the box's pid, so
            # each of these ends the case before there is one.
            if done.returncode != -signal.SIGKILL:
                raise RuntimeError("the client ends %r" % done.returncode)
            if named != guest_pid:
                raise RuntimeError("the box does not name the guest")
            if observe(h, "released") != [guest_pid]:
                raise RuntimeError("the guest is not released")
            time.sleep(0.5)
            # Read from the folder: Box.guests would probe the pid and forget
            # that it was gone.
            listed = [p.name for p in (h.bin / "boxes").iterdir()]
            if listed != [box.name] or cut_guest(h) != guest_pid:
                raise RuntimeError("the guest is not the one listed: %r" % listed)
            if not commands.alive(guest_pid):
                retired.add(guest_pid)
                raise RuntimeError("the listed guest ends with its client")
            removed = call(h, ["rm", "--force", "--volumes", "--", "noko-cut"])
            require(removed.returncode == 0 and exited(guest_pid) and not box.exists(), "the removal does not end it")
            removals = [c["argv"][-2:] for c in h.calls() if c["verb"] == "rm"]
            require(removals == [["--", "noko-cut"]], "removals %r" % removals)
        else:
            require(exited(guest_pid), "the guest waits for a client")
            require(not list((h.bin / "marks").glob("released.*")) and done.returncode != 0,
                    "something ran, or the client succeeded: %r" % done.returncode)
            if blocked:
                require(not box.exists(), "the box stays")
            else:
                require(done.returncode == -signal.SIGKILL and box.read_text() == "0", "the box is named")
        if judged is not None:
            judged()
    except Exception as error:
        setup.append(repr(error))
    finally:
        # Every early exit ends here. The stop file ends a stubborn guest, even
        # one that has not started its action yet.
        try:
            (h.bin / "stop").write_text("")
            last = cut_guest(h)
            if last is not None:
                named = last if named is None else named
                guests.add(last)
            for pid in sorted(guests - retired):
                if not exited(pid):
                    cleanup.append("guest %d survives the stop" % pid)
        except Exception as error:
            cleanup.append(repr(error))
    return setup, cleanup, named, retired


def engine_cuts(scratch):
    """A guest runs only once its box names it. A client that ends before that
    ends it; a client that ends later leaves it listed until a removal."""
    boxes = load("container_cuts", "tests/container_steps/check.py")
    commands = boxes.cs
    scratch.mkdir(parents=True)
    rows = (("a cut before publication", "cut_publish", False),
            ("a failed publication", "normal", True),
            ("a cut after release", "cut_release", False))
    for what, behavior, blocked in rows:
        setup, cleanup, _, _ = engine_cut(commands, boxes.Box("fake", scratch, "cut"), behavior, blocked)
        expect(not setup, "%s: %r" % (what, setup))
        expect(not cleanup, "%s, teardown: %r" % (what, cleanup))

    # A case whose setup fails still ends the guest its box names.
    for what, failure in (("no started mark", None), ("a failing mark reader", "injected mark failure")):
        h = boxes.Box("fake", scratch, "cut")
        seen = []

        def observe(box, kind, failure=failure):
            seen.append(cut_guest(box))
            if failure is not None:
                raise RuntimeError(failure)
            return []

        setup, cleanup, named, retired = engine_cut(commands, h, "cut_release", False, observe=observe)
        expect(len(seen) == 1 and seen[0] is not None and seen[0] == named, "%s: no guest was published" % what)
        wanted = "0 guests" if failure is None else failure
        expect(len(setup) == 1 and wanted in setup[0], "%s: the failure is %r" % (what, setup))
        expect(not cleanup and named in retired, "%s, teardown: %r" % (what, cleanup))

    # No removal is asked for a guest that is seen to be gone, or without its
    # release. No guest runs here: both clients and every probe are stand-ins.
    pid = 424242
    for what, marks, wanted in (
            ("a guest gone before its removal", [pid], "the listed guest ends with its client"),
            ("a guest without its release", [], "the guest is not released")):
        probed, requests = [], []

        def probe(asked, probed=probed):
            probed.append(asked)
            return False

        def client(box, args, requests=requests):
            requests.append(args[0])
            if args[0] == "run":
                (box.bin / "boxes").mkdir(exist_ok=True)
                (box.bin / "boxes" / "noko-cut").write_text(str(pid))
            return SimpleNamespace(returncode=-signal.SIGKILL, stderr=b"")

        def observe(box, kind, marks=marks):
            return [pid] if kind == "started" else marks

        setup, cleanup, named, retired = engine_cut(SimpleNamespace(alive=probe), boxes.Box("fake", scratch, "cut"),
                                                    "cut_release", False, observe=observe, call=client)
        expect(setup == [repr(RuntimeError(wanted))], "%s: the failure is %r" % (what, setup))
        expect(not cleanup and named == pid and retired == {pid}, "%s, teardown: %r %r" % (what, cleanup, retired))
        # One probe either way: before the removal, or in the teardown.
        expect(probed == [pid] and requests == ["run"], "%s: probed %r, asked %r" % (what, probed, requests))

    # The pid of an ended guest may be another process's: one probe says so, and
    # no probe and no signal follows, also after a failing assertion.
    for what, behavior, blocked in (rows[0], rows[2]):
        gone, probed, signalled = set(), [], []
        real_alive, real_kill, real_killpg = commands.alive, os.kill, os.killpg

        def alive(pid):
            if pid in gone:
                probed.append(pid)
                return True
            if real_alive(pid):
                return True
            gone.add(pid)
            return False

        def kill(pid, number):
            if number:
                signalled.append(pid)
            real_kill(pid, number)

        def killpg(pid, number):
            signalled.append(pid)
            real_killpg(pid, number)

        def judged():
            raise RuntimeError("a later assertion")

        h = boxes.Box("fake", scratch, "cut")
        commands.alive, os.kill, os.killpg = alive, kill, killpg
        try:
            setup, cleanup, _, retired = engine_cut(commands, h, behavior, blocked, judged=judged)
        finally:
            commands.alive, os.kill, os.killpg = real_alive, real_kill, real_killpg
        expect(setup == [repr(RuntimeError("a later assertion"))], "%s, reused pid: %r" % (what, setup))
        expect(not cleanup and len(gone) == 1 and retired == gone, "%s, reused pid: %r %r" % (what, cleanup, gone))
        expect(not probed and not signalled, "%s: probed %r, signalled %r" % (what, probed, signalled))


def fixture_ledgers(scratch):
    """A fixture appends one whole line and closes once. A failed or short
    append is not finished later and nothing follows it."""
    boxes = load("container_ledgers", "tests/container_steps/check.py")
    combinations = load("combination_ledgers", "tests/step_combinations/check.py")
    scratch.mkdir(parents=True)
    for mode in ("zero", "short", "raise"):
        h = boxes.Box("fake", scratch, mode)
        log = h.root / "appends"
        done = engine_call(h, engine_run("noko-append", "say"), mode, log)
        expect(done.returncode != 0 and done.stdout == b"" and log.read_text() == "write\nclose\n",
               "engine %s: %r %r" % (mode, done.returncode, done.stderr[-300:]))
        expect(not list((h.bin / "boxes").iterdir()) and not list((h.bin / "marks").iterdir()),
               "engine %s: a guest follows a failed append" % mode)
    h = boxes.Box("fake", scratch, "whole")
    log = h.root / "appends"
    done = engine_call(h, ["info", "--format", boxes.INFO_FORMAT], "none", log)
    data = (h.bin / "calls.jsonl").read_bytes()
    row = json.loads(data)
    expect(done.returncode == 0 and log.read_text() == "write\nclose\n" and row["verb"] == "info" and
           data == (json.dumps(row) + "\n").encode(), "engine: one whole line %r" % data)

    prompt = b"synthetic prompt"
    for mode in ("zero", "short", "raise", "none"):
        where = scratch / ("agent-" + mode)
        where.mkdir()
        ledger, log, script = where / "agent.log", where / "appends", where / "claude.py"
        script.write_text(combinations.FAKE_AGENT.replace("__LEDGER__", str(ledger)))
        done = subprocess.run([sys.executable, "-IB", APPEND, mode, "agent.log", str(log), str(script),
                               "--model", "fixture-model"], input=prompt, capture_output=True, timeout=120)
        expect(log.read_text() == "write\nclose\n", "agent %s: %r" % (mode, log.read_text()))
        if mode == "none":
            expect(done.returncode == 0 and done.stdout and ledger.read_bytes() == b'{"bytes": %d}\n' % len(prompt),
                   "agent: one whole line and a reply %r" % done.stderr[-300:])
        else:
            expect(done.returncode != 0 and done.stdout == b"", "agent %s: it replies %r" % (mode, done.stdout))

    # A record that cannot be encoded opens no ledger at all.
    where = scratch / "agent-encode"
    where.mkdir()
    ledger, log, script = where / "agent.log", where / "appends", where / "claude.py"
    script.write_text(combinations.FAKE_AGENT.replace("__LEDGER__", str(ledger)))
    done = subprocess.run([sys.executable, "-IB", APPEND, "encode", "agent.log", str(log), str(script),
                           "--model", "fixture-model"], input=prompt, capture_output=True, timeout=120)
    expect(log.exists() and log.read_text() == "encode\n" and b"injected encoding failure" in done.stderr,
           "agent encode: %r" % done.stderr[-300:])
    expect(done.returncode != 0 and done.stdout == b"" and not ledger.exists(), "agent encode: it goes on")


def launch_records(scratch):
    """The launch-profile fake records its launch in one whole append and one
    close before it reaches its gate; after a failure of either it does neither."""
    source = (ROOT / "tests" / "launch_profiles" / "fake_provider.py").read_text()
    prompt = b'{"message": {"content": [{"text": "synthetic prompt"}]}}\n'
    for mode in ("zero", "short", "raise", "close", "encode", "none"):
        where = scratch / mode
        record = where / "record"
        record.mkdir(parents=True)
        script, log = where / "claude", where / "appends"
        script.write_text(source.replace("__RECORD__", str(record)))
        # A launch that gets past its record marks the gate and passes it.
        for name in ("hold-claude", "release-claude"):
            (record / name).write_text("")
        done = subprocess.run([sys.executable, "-IB", APPEND, mode, "launches.log", str(log), str(script),
                               "--model", "fixture-model"], input=prompt, env={}, cwd=where,
                              capture_output=True, timeout=120)
        calls = log.read_text() if log.exists() else ""
        gate, ledger = record / "launch-claude", record / "launches.log"
        if mode == "none":
            data = ledger.read_bytes() if ledger.exists() else b""
            expect(done.returncode == 0 and done.stdout and gate.exists() and calls == "write\nclose\n" and
                   data.endswith(b"\n") and data.count(b"\n") == 1 and json.loads(data)["role"] == "claude",
                   "launch record: a whole line reaches the gate %r %r" % (done.returncode, done.stderr[-300:]))
            continue
        expect(calls == ("encode\n" if mode == "encode" else "write\nclose\n"),
               "launch record %s: %r" % (mode, calls))
        expect(done.returncode != 0 and done.stdout == b"" and not gate.exists(),
               "launch record %s: it goes on %r %r" % (mode, done.returncode, done.stdout[:100]))
        expect(mode != "encode" or not ledger.exists(), "launch record: an unencodable one opens the ledger")


class Meter:
    """Counts the items that run at once. The first one waits for a second."""

    def __init__(self):
        self.lock, self.pair = threading.Lock(), threading.Event()
        self.seen, self.active, self.peak = [], 0, 0

    def run(self, item):
        with self.lock:
            self.seen.append(item)
            self.active += 1
            self.peak = max(self.peak, self.active)
            if self.active >= 2:
                self.pair.set()
        try:
            self.pair.wait(30)
            time.sleep(0.02)
        finally:
            with self.lock:
                self.active -= 1

    def judge(self, what, count):
        expect(self.peak == 2, "%s: %d at once" % (what, self.peak))
        expect(len(self.seen) == count and len(set(self.seen)) == count,
               "%s: %d runs of %d items" % (what, len(self.seen), count))
        expect(self.active == 0, what + ": jobs survive")


def printed(run):
    """What run() printed."""
    output = io.StringIO()
    with contextlib.redirect_stdout(output):
        run()
    return output.getvalue()


def ordered(harness, what, run, total):
    """The failures of `harness` after run(): printed once each, in the order
    they are listed, with exactly `total` checks counted."""
    harness.failures.clear()
    before = harness.checks
    out = printed(run)
    got = list(harness.failures)
    expect(harness.checks - before == total, "%s: %d checks, not %d" % (what, harness.checks - before, total))
    expect(out == "".join("FAIL %s\n" % f for f in got), what + ": printed another order")
    harness.failures.clear()
    return got


def pooled_cases(scratch, name, relative, count, first, second, third, extra=()):
    """process() of one check, with every case replaced. `first`, `second` and
    `third` are its first three cases."""
    module = load(name, relative)
    meter, later = Meter(), threading.Event()

    def replace(failing):
        cases = [a for a in vars(module) if a.startswith("case_")]
        for attribute in [*cases, *extra]:
            expect(callable(getattr(module, attribute, None)), relative + ": missing " + attribute)
            def fake(binary, where, *args, attribute=attribute):
                if not failing:
                    meter.run((attribute, args))
                elif attribute == first:
                    # `third` starts on the other worker once `second` is done.
                    expect(later.wait(60), relative + ": the third case never started")
                    module.expect(False, "first one")
                    module.expect(True, "held")
                    module.expect(False, "first two")
                    raise KeyError(attribute)
                elif attribute == second:
                    module.expect(False, "second one")
                    module.expect(True, "held")
                elif attribute == third:
                    later.set()
            fake.__name__ = attribute
            setattr(module, attribute, fake)

    replace(False)
    module.process("driver", scratch)
    meter.judge(relative, count)
    expect(not module.cs.failures, "%s: %r" % (relative, module.cs.failures[:2]))
    replace(True)
    got = ordered(module.cs, relative, lambda: module.process("driver", scratch), 6)
    expect(len(got) == 4 and got[:2] == ["first one", "first two"] and got[2].startswith(first + "() raised ")
           and got[3] == "second one", "%s: failures in input order: %r" % (relative, [f[:40] for f in got]))


def pooled_pure(scratch):
    data = load("data_pure_jobs", "tests/data_steps/check.py")
    meter, real, later = Meter(), subprocess.run, threading.Event()

    def fake(argv, **keywords):
        meter.run(argv[2])
        return subprocess.CompletedProcess(argv, 0, "x", "")

    def reversed_order(argv, **keywords):
        name = Path(argv[2]).name
        if name == "split0.json":
            expect(later.wait(60), "data_steps pure: the third split never started")
        if name == "split2.json":
            later.set()
        return subprocess.CompletedProcess(argv, 0, "x", "")

    def failing(argv, **keywords):
        name = Path(argv[2]).name
        if name == "split0.json":
            time.sleep(0.2)
        if name in ("split0.json", "split1.json"):
            raise KeyError(name)
        return subprocess.CompletedProcess(argv, 0, "", "")

    try:
        # 206 splits and 143 operations, each one failed check.
        subprocess.run = fake
        ordered(data.cs, "data_steps pure", lambda: data.pure("consumer", scratch), 349)
        meter.judge("data_steps pure", 349)
        subprocess.run = reversed_order
        got = ordered(data.cs, "data_steps pure reversed", lambda: data.pure("consumer", scratch), 349)
        starts = ["split [1, 1, 1] 3 5:", "split [1, 1, 1] 3 4:", "split [4] 1 5:"]
        expect(len(got) == 349 and all(f.startswith(w) for f, w in zip(got, starts)),
               "data_steps pure: failures in input order: %r" % [f[:40] for f in got[:3]])
        subprocess.run = failing
        try:
            printed(lambda: data.pure("consumer", scratch))
        except KeyError as error:
            expect(error.args == ("split0.json",), "data_steps pure: item order: %r" % (error.args,))
        else:
            expect(False, "data_steps pure: a failing job is lost")
    finally:
        subprocess.run = real


def pooled_controls(scratch, part):
    """main() of one mutation suite, with its stage and checks replaced. The
    controls have the suite's own tuple shape."""
    module = load(part + "_jobs", "tests/%s/mutations.py" % part)
    module.cm.claim_work = Path

    def stage(work, name):
        copy = work / name
        copy.mkdir(parents=True)
        (copy / "f").write_text("old\nother\n")
        return copy

    def control(i, check):
        # The plugin suite lists several edits in one control.
        if part == "plugin_steps":
            return ("M%d" % i, "f", [("old", "new"), ("other", "more")], check, "reason")
        return ("M%d" % i, "f", "old", "new", check, "reason")

    module.stage = stage
    for mode in ("caught", "survivor", "raising"):
        work = scratch / mode
        meter = Meter()

        def check(copy, mode=mode, meter=meter):
            text = (copy / "f").read_text()
            # Every edit of the control, or none.
            edited = "new" in text and ("more" in text or part != "plugin_steps")
            if not edited:
                meter.run(copy.name)
            if mode == "raising" and copy.name in ("m1", "m2"):
                if copy.name == "m1":
                    time.sleep(0.2)
                raise KeyError(copy.name)
            survives = mode == "survivor" and copy.name in ("m2", "m3")
            if edited and survives and copy.name == "m2":
                time.sleep(0.2)
            return (1, "reason") if edited and not survives else (0, "")

        module.CONTROLS = [control(i, check) for i in range(1, 5)]
        argv, raised, code = sys.argv, None, None
        sys.argv = ["mutations.py", str(work)]
        output = io.StringIO()
        try:
            with contextlib.redirect_stdout(output):
                module.main()
        except SystemExit as error:
            code = error.code
        except KeyError as error:
            raised = error
        finally:
            sys.argv = argv
        what = "%s mutations, %s" % (part, mode)
        meter.judge(what, 4)
        if mode == "raising":
            expect(raised is not None and raised.args == ("m1",), "%s: %r" % (what, raised))
        else:
            expect(code == (1 if mode == "survivor" else 0), "%s: exit %r" % (what, code))
            failed = [line.split(":")[0] for line in output.getvalue().splitlines() if line.startswith("FAIL ")]
            expect(failed == (["FAIL M2", "FAIL M3"] if mode == "survivor" else []),
                   "%s: the returned problems %r" % (what, failed))


def pooled_sites(scratch):
    pooled_pure(scratch / "pure")
    for name, part, count, first, second, third in (
            ("data_jobs", "data_steps", 14, "case_values", "case_branch", "case_gather"),
            ("dynamic_jobs", "dynamic_fanout", 37, "case_values", "case_forms", "case_empty"),
            ("call_jobs", "workflow_calls", 27, "case_values", "case_object", "case_wave"),
            ("container_jobs", "container_steps", 30, "case_values", "case_arguments", "case_fanout"),
            ("plugin_jobs", "plugin_steps", 17, "case_value", "case_limits", "case_failures")):
        extra = ("dependency_wave_reopen",) if part == "dynamic_fanout" else ()
        pooled_cases(scratch, name, "tests/%s/check.py" % part, count, first, second, third, extra)
        pooled_controls(scratch / part, part)
    pooled_combinations(scratch / "combinations")


def pooled_combinations(scratch):
    """The pair and tree jobs of all step kinds in one plan, and its fifteen
    controls, under the same job budget."""
    module = load("combination_jobs", "tests/step_combinations/check.py")
    mutations = load("combination_mutation_jobs", "tests/step_combinations/mutations.py")
    pairs = list(module.CASES)
    trees = list(module.TREE_CASES)
    push = [p for p in pairs if "push" in p]
    expect(len(pairs) == 45 and len(set(pairs)) == 45 and len(trees) == 10 and len(push) == 9,
           "45 pairs, 9 of them with a push, and 10 call trees")
    for what, run, want in (
            ("process", lambda: module.process("driver", scratch),
             [(p, True) for p in pairs] + [(name, None) for name in trees]),
            ("noko", lambda: module.noko_pairs("noko", scratch), [(p, False) for p in pairs if p not in push])):
        meter, later, failing = Meter(), threading.Event(), [False]

        def pair_case(binary, where, pair, cuts):
            if not failing[0]:
                meter.run((pair, cuts))
            elif pair == want[0][0]:
                # The third job starts on the other worker once the second is done.
                expect(later.wait(60), "combinations: the third job never started")
                module.expect(False, "first one")
                module.expect(True, "held")
                module.expect(False, "first two")
                raise KeyError(pair)
            elif pair == want[1][0]:
                module.expect(False, "second one")
                module.expect(True, "held")
            elif pair == want[2][0]:
                later.set()

        module.pair_case = pair_case
        for name in trees:
            module.TREE_CASES[name] = lambda binary, where, name=name: failing[0] or meter.run((name, None))
        module.cs.failures.clear()
        run()
        meter.judge("combinations " + what, len(want))
        expect(sorted(map(repr, meter.seen)) == sorted(map(repr, want)), "combinations %s: every job once" % what)
        expect(len(want) == (55 if what == "process" else 36), "combinations %s: %d jobs" % (what, len(want)))
        expect(not module.cs.failures, "combinations %s: %r" % (what, module.cs.failures[:2]))
        failing[0] = True
        # process() checks the number of pairs before its jobs.
        got = ordered(module.cs, "combinations " + what, run, 7 if what == "process" else 6)
        label = "+".join(want[0][0])
        expect(len(got) == 4 and got[:2] == ["first one", "first two"] and got[2].startswith(label + " raised ")
               and got[3] == "second one", "combinations %s: failures in input order: %r" % (what, [f[:40] for f in got]))

    names = [c[0] for c in mutations.CONTROLS]
    expect([n.split()[0] for n in names] == ["U%d" % i for i in range(1, 16)], "U1 to U15 once each: %r" % names)
    mutations.cm.claim_work = Path

    def stage(work, name):
        copy = work / name
        copy.mkdir(parents=True)
        (copy / "f").write_text("old\n")
        return copy

    mutations.stage = stage
    for mode, survivors in (("caught", ()), ("survivor", ("U2", "U3"))):
        meter = Meter()

        def check_of(name, meter=meter, survivors=survivors):
            def check(copy):
                edited = (copy / "f").read_text() == "new\n"
                if not edited:
                    meter.run(name)
                # The earlier control ends after the later one.
                if edited and name.split()[0] == "U2":
                    time.sleep(0.2)
                return (1, "reason") if edited and name.split()[0] not in survivors else (0, "")
            return check

        mutations.CONTROLS = [(name, "f", "old", "new", check_of(name), "reason") for name in names]
        argv, code, output = sys.argv, None, io.StringIO()
        sys.argv = ["mutations.py", str(scratch / mode)]
        try:
            with contextlib.redirect_stdout(output):
                mutations.main()
        except SystemExit as error:
            code = error.code
        finally:
            sys.argv = argv
        what = "combination mutations, " + mode
        meter.judge(what, 15)
        failed = [line.split()[1] for line in output.getvalue().splitlines() if line.startswith("FAIL ")]
        expect(code == (1 if survivors else 0) and failed == list(survivors), "%s: exit %r, %r" % (what, code, failed))


# The checks that run their cases through the shared job budget.
POOLED = ["tests/command_steps/check.py", "tests/command_steps/mutations.py", "tests/otlp_traces/mutations.py", "tests/git_steps/check.py", "tests/git_steps/mutations.py", "tests/git_steps/rules.py",
          "tests/state_steps/check.py", "tests/state_steps/mutations.py", "tests/otlp_traces/check.py",
          "tests/data_steps/check.py", "tests/data_steps/mutations.py",
          "tests/dynamic_fanout/check.py", "tests/dynamic_fanout/mutations.py",
          "tests/workflow_calls/check.py", "tests/workflow_calls/mutations.py",
          "tests/container_steps/check.py", "tests/container_steps/mutations.py",
          "tests/plugin_steps/check.py", "tests/plugin_steps/mutations.py",
          "tests/step_combinations/check.py", "tests/step_combinations/mutations.py"]


def jobs():
    children = load("command_jobs", "tests/command_steps/children.py")
    lock, pair = threading.Lock(), threading.Barrier(2, timeout=60)
    ran, active, peak = [], [0], [0]

    def one(item):
        with lock:
            ran.append(item)
            active[0] += 1
            peak[0] = max(peak[0], active[0])
        try:
            # Two jobs meet here, and stay long enough for a third to show.
            pair.wait()
            time.sleep(0.2)
            if item in (1, 3):
                raise KeyError(item)
        finally:
            with lock:
                active[0] -= 1

    try:
        children.run_jobs(one, range(6))
    except KeyError as error:
        expect(error.args == (1,), "the first failure in item order: %r" % (error.args,))
    else:
        expect(False, "a failing job is lost")
    expect(peak[0] == 2, "%d jobs at once" % peak[0])
    expect(sorted(ran) == list(range(6)), "every job once: %r" % sorted(ran))
    expect(active[0] == 0, "%d jobs still run after the raise" % active[0])

    # The later failure completes first: job 2 can start only on the worker
    # that job 1 left, while job 0 holds the other.
    later = threading.Event()

    def ordered(item):
        if item == 0:
            expect(later.wait(60), "the later job never completed")
            raise KeyError(0)
        if item == 1:
            raise KeyError(1)
        later.set()

    try:
        children.run_jobs(ordered, range(3))
    except KeyError as error:
        expect(error.args == (0,), "item order, not completion order: %r" % (error.args,))
    else:
        expect(False, "a failing job is lost")
    expect(children.run_jobs(lambda i: i * 2, range(5)) == [0, 2, 4, 6, 8], "results in item order")
    for relative in POOLED:
        source = (ROOT / relative).read_text()
        # A suite's mutations.py may leave its jobs to the shared runner.
        expect(("run_jobs(" in source or "collected_jobs(" in source or "cm.run_suite(" in source) and
               "Executor" not in source,
               relative + " starts its own pool")


def main():
    scratch = Path(tempfile.mkdtemp()).resolve()
    transcripts()
    builds(scratch / "builds")
    unit_reports(scratch / "reports")
    staged_import(scratch / "stages")
    command_verdicts(scratch / "verdicts")
    retained_commands(scratch / "commands")
    completion_reader()
    completion_wiring()
    retained_evidence(scratch / "evidence")
    suite_adapters(scratch / "adapters")
    cleanup()
    case_cleanup(scratch / "cases")
    git_pause()
    jobs()
    crash_grants(scratch / "grants")
    crash_cuts(scratch / "cuts")
    canonical_journals(scratch / "canonical")
    observation(scratch / "observed")
    cancelled_drivers(scratch / "cancelled")
    remaining_drivers(scratch / "drivers")
    plugin_pid_evidence(scratch / "pids")
    departed_pids(scratch / "departed")
    outer_cleanups(scratch / "outer")
    plugin_fallback(scratch / "fallback")
    killed_guest(scratch / "killed")
    engine_cuts(scratch / "engine")
    fixture_ledgers(scratch / "ledgers")
    launch_records(scratch / "launches")
    (scratch / "jobs" / "pure").mkdir(parents=True)
    pooled_sites(scratch / "jobs")
    for failure in FAILURES:
        print("FAIL " + failure)
    print("mutation controls: %d failures" % len(FAILURES))
    return 1 if FAILURES else 0


if __name__ == "__main__":
    sys.exit(main())
