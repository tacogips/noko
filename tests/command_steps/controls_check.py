#!/usr/bin/env python3
"""Checks of the mutation controls themselves, without a compiler.

The unit adapter is fed transcripts of runs that must not count, and the stage
of the command controls must import check_modes from itself."""
import contextlib
import importlib.util
import json
import os
from pathlib import Path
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

FAILURES = []


def expect(ok, what):
    if not ok:
        FAILURES.append(what)


def state(name, how, number=0):
    return "[INFO ] --- [runner.odin] Test #%d %s changed state to %s.\n" % (number, name, how)


def finished(count):
    return "Finished %d test%s in 1ms.\n" % (count, "" if count == 1 else "s")


def transcripts():
    green = state("p.a", "Successful") + finished(1)
    red = state("p.a", "Failed") + finished(1)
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
    both = state("p.a", "Successful") + state("p.b", "Failed", 1) + finished(2)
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


def staged_import(scratch):
    spec = importlib.util.spec_from_file_location("command_controls", ROOT / "tests" / "command_steps" / "mutations.py")
    command = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(command)
    copy = command.command_stage(scratch, "staged").resolve()
    program = ("import runpy, sys; runpy.run_path(sys.argv[1], run_name='staged'); "
               "print(sys.modules['check_modes'].__file__)")
    environment = {key: value for key, value in os.environ.items() if not key.startswith("PYTHON")}

    def load():
        return subprocess.run([sys.executable, "-B", "-E", "-s", "-c", program,
                               str(copy / "tests" / "command_steps" / "check.py")],
                              cwd=copy, env=environment, capture_output=True, text=True, timeout=1800)

    done = load()
    want = str(copy / "scripts" / "check_modes.py")
    expect(done.returncode == 0 and done.stdout.strip() == want,
           "check_modes of the stage: %r %r" % (done.stdout, done.stderr[-500:]))
    (copy / "scripts" / "check_modes.py").rename(copy / "scripts" / "check_modes.absent")
    done = load()
    expect(done.returncode != 0 and "check_modes" in done.stderr, "a stage without check_modes still imports it")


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
    real_popen, real_gone = subprocess.Popen, commands.group_gone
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

        def gone(pids, seconds=5):
            ok = real_gone(pids, seconds)
            checked.append((list(pids), ok))
            return ok

        raised = None
        subprocess.Popen, commands.group_gone = keep, gone
        try:
            cases[case](where)
        except (KeyError, RuntimeError) as error:
            raised = error
        finally:
            subprocess.Popen, commands.group_gone = real_popen, real_gone
            # Observed before the fallback below can hide a defect.
            codes = [child.returncode for child in started]
            for child in started:
                finish(commands, child)
        if call:
            expect(raised is injected, "%s: the failure is %r" % (what, raised))
        else:
            expect(isinstance(raised, RuntimeError) and str(raised).startswith("no "),
                   "%s: the failure is %r" % (what, raised))
        expect(len(codes) == 1 and None not in codes, "%s: the driver is left %r" % (what, codes))
        recorded = [int(x) for path in where.glob("*/fake.pids") for x in path.read_text().split()]
        if len(recorded) != 2:
            expect(False, what + ": the fake driver did not start its programs")
            continue
        want = [(recorded[:count], True)] if count else []
        expect(checked == want, "%s: group checks %r, not %r" % (what, checked, want))
        expect(real_gone(recorded), what + ": a program survives")
        expect(not commands.failures, "%s: the harness failed %r" % (what, commands.failures))
        commands.failures.clear()


# The checks that run their cases through the shared job budget.
POOLED = ["tests/command_steps/check.py", "tests/git_steps/check.py", "tests/git_steps/rules.py",
          "tests/state_steps/check.py", "tests/otlp_traces/check.py"]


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
    for relative in POOLED:
        source = (ROOT / relative).read_text()
        expect("run_jobs(" in source and "Executor" not in source, relative + " starts its own pool")


def main():
    scratch = Path(tempfile.mkdtemp()).resolve()
    transcripts()
    builds(scratch / "builds")
    staged_import(scratch / "stages")
    cleanup()
    case_cleanup(scratch / "cases")
    git_pause()
    jobs()
    for failure in FAILURES:
        print("FAIL " + failure)
    print("mutation controls: %d failures" % len(FAILURES))
    return 1 if FAILURES else 0


if __name__ == "__main__":
    sys.exit(main())
