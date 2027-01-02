"""Mutant verdicts from one compiled test binary of each source variant.

A mutant is rejected only when its build succeeds and the one selected test is
the one finished case and is recorded as Failed. A name elsewhere in the output
says nothing. controls() is the check of this module. Stdlib and verdicts only.
"""
from pathlib import Path
import re
import sys

sys.path.append(str(Path(__file__).resolve().parents[1] / "scripts"))
import check_modes  # noqa: E402
import clean_tests  # noqa: E402
import native_tests  # noqa: E402
import verdicts  # noqa: E402


def rejected(variant, test, code, output):
    """test is package.name. A signal (a negative code) is a crash, not a
    verdict."""
    ran = re.findall(r"^Finished (\d+) tests? in ", output, re.M)
    ended = re.findall(r"\bTest #\d+ (\S+) changed state to (Successful|Failed)\.", output)
    if code <= 0 or ran != ["1"] or ended != [(test, "Failed")] or "No test found for the name" in output:
        raise verdicts.Rejected(f"{variant}: {test} did not alone fail ({code}, finished {ran}, ended {ended}):\n"
                                f"{output[-6000:]}")


class Mutants:
    """run(argv, cwd) returns (exit status, output). A variant is one state of
    the sources, named by the caller, and is compiled once for each package."""

    def __init__(self, run):
        self.run, self.built = run, {}

    def kill(self, variant, tree, package, test, out):
        """Returns the output of the accepted run, for a caller's diagnostic."""
        key = (variant, package)
        if key not in self.built:
            argv = ["odin", "build", f"odin/{package}", "-build-mode:test", *check_modes.plain(), *clean_tests.FLAGS,
                    f"-out:{out}"]
            verdicts.succeeded(f"{variant} build", *self.run(argv, tree))
            self.built[key] = out
        code, output = self.run([str(self.built[key]), "-tests:" + test], tree)
        rejected(variant, test, code, output)
        return output


def controls():
    """Returns the names of the controls that did not behave."""
    failed = []
    target = "p.target"

    def output(*ended, finished=None):
        lines = [f"Test #{i} {name} changed state to {state}." for i, (name, state) in enumerate(ended)]
        count = len(ended) if finished is None else finished
        return "\n".join(lines + [f"Finished {count} tests in 1ms.", f"the target is {target}"])

    def expect(name, code, text, accepted):
        try:
            rejected("control", target, code, text)
            held = True
        except verdicts.Rejected:
            held = False
        if held != accepted:
            failed.append(name)

    expect("the target alone fails", 1, output((target, "Failed")), True)
    expect("another case fails", 1, output(("p.other", "Failed")), False)
    expect("a missing case", 1, output(finished=0), False)
    expect("an extra case", 1, output((target, "Failed"), ("p.other", "Successful")), False)
    expect("an extra count", 1, output((target, "Failed"), finished=2), False)
    expect("survival", 0, output((target, "Successful")), False)
    expect("a failing run without the failed record", 1, output((target, "Successful")), False)
    expect("a signal", -11, output((target, "Failed")), False)
    expect("no such test", 1, output((target, "Failed")) + "\nNo test found for the name: x", False)

    calls = []

    def fake(build_code):
        def run(argv, _cwd):
            calls.append(argv[1])
            return (build_code, "") if argv[1] == "build" else (1, output((target, "Failed")))
        return run

    mutants = Mutants(fake(0))
    for _ in range(2):
        mutants.kill("one", ".", "p", target, "binary")
    if calls.count("build") != 1 or len(calls) != 3:
        failed.append("a second selection rebuilt its variant")
    calls.clear()
    try:
        Mutants(fake(1)).kill("broken", ".", "p", target, "binary")
        failed.append("a failed build")
    except verdicts.Rejected:
        if calls != ["build"]:
            failed.append("a failed build still ran")
    return failed


def selection_controls():
    """The exact selection of native_tests.Binaries, which the gates reuse.
    Returns the names of the controls that did not behave."""
    failed, calls = [], []

    def output(*ended):
        lines = [f"Test #{i} {name} changed state to Successful." for i, name in enumerate(ended)]
        return "\n".join(lines + [f"Finished {len(ended)} tests in 1ms."])

    def suite(text, build_fails=False):
        def run(_label, argv):
            calls.append(argv[1])
            if argv[1] == "build" and build_fails:
                raise native_tests.Rejected("synthetic build failure")
            return "" if argv[1] == "build" else text
        return native_tests.Binaries(Path("."), run)

    def expect(name, names, text, accepted, build_fails=False):
        try:
            suite(text, build_fails).select("control", "p", [], names)
            held = True
        except native_tests.Rejected:
            held = False
        if held != accepted:
            failed.append(name)

    two = ["p.one", "p.two"]
    expect("the exact selection", two, output(*two), True)
    expect("a substitution with the same count", two, output("p.one", "p.three"), False)
    expect("a duplicate run", two, output("p.one", "p.one"), False)
    expect("a duplicate name", ["p.one", "p.one"], output(*two), False)
    expect("a missing case", two, output("p.one"), False)
    expect("an unknown name", two, output(*two) + "\nNo test found for the name: p.two", False)
    expect("a failed build", two, output(*two), False, build_fails=True)
    calls.clear()
    binaries = suite(output(*two))
    binaries.select("first", "p", ["-o:none"], two)
    binaries.select("second", "p", ["-o:none"], two)
    if calls.count("build") != 1 or len(calls) != 3:
        failed.append("a compatible selection rebuilt")
    return failed
