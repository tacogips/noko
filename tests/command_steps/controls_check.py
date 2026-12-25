#!/usr/bin/env python3
"""Checks of the mutation controls themselves, without a compiler.

The unit adapter is fed transcripts of runs that must not count, and the stage
of the command controls must import check_modes from itself."""
import importlib.util
import os
from pathlib import Path
import subprocess
import sys
import tempfile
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


def main():
    scratch = Path(tempfile.mkdtemp()).resolve()
    transcripts()
    builds(scratch / "builds")
    staged_import(scratch / "stages")
    for failure in FAILURES:
        print("FAIL " + failure)
    print("mutation controls: %d failures" % len(FAILURES))
    return 1 if FAILURES else 0


if __name__ == "__main__":
    sys.exit(main())
