"""One clean native test binary for each package and flag set; the tests of one
verdict are selected when it runs, with -tests:.

usage: native_tests.py BINARY COUNT package.test[,package.test...]

The command form runs a binary a shell task compiled. Every binary is built with
-build-mode:test and ODIN_TEST_LOG_STATE_CHANGES=true."""
import re
import subprocess
import sys

STATE_LOG = "-define:ODIN_TEST_LOG_STATE_CHANGES=true"
LIMIT = 1800


class Rejected(Exception):
    pass


def selection(names):
    """A nonempty list of distinct package.test names."""
    names = list(names)
    if not names or len(set(names)) != len(names) or not all(re.fullmatch(r"\w+\.\w+", name) for name in names):
        raise Rejected(f"not a selection of distinct package.test names: {names}")
    return names


def results(output):
    """The summaries and the terminal state lines of one run."""
    ran = re.findall(r"^Finished (\d+) tests? in ", output, re.M)
    ended = re.findall(r"\bTest #\d+ (\S+) changed state to (Successful|Failed)\.", output)
    return ran, ended


def complete(code, output):
    """An unfiltered binary: a zero exit, one summary and one success for each
    distinct test that it counted."""
    ran, ended = results(output)
    names = {name for name, _ in ended}
    if (code != 0 or len(ran) != 1 or int(ran[0]) < 1 or len(ended) != int(ran[0]) or len(names) != len(ended)
            or any(state != "Successful" for _, state in ended)):
        raise Rejected(f"did not run its tests and pass ({code}, finished {ran}, ended {ended}):\n{output[-6000:]}")


def controls(names):
    """The verdict on this selection must refuse a substituted name at an equal
    count, a missing or a repeated terminal state and a nonzero exit."""
    names = selection(names)
    states = [f"Test #{at} {name} changed state to Successful." for at, name in enumerate(names)]
    summary = f"Finished {len(names)} test{'s' if len(names) > 1 else ''} in 1ms."
    cases = {"substituted name": (0, [*states[:-1], states[-1].replace(names[-1], "other.test")]),
             "missing state": (0, states[:-1]),
             "repeated state": (0, [*states, states[-1]]),
             "nonzero exit": (1, states)}
    _verdict(names, 0, "\n".join([*states, summary]))
    for label, (code, lines) in cases.items():
        try:
            _verdict(names, code, "\n".join([*lines, summary]))
        except Rejected:
            continue
        raise Rejected(f"the verdict on {names} accepted a {label}")


def exact(names, code, output):
    """The runner exits zero for a name it does not know, and a count does not
    say which tests ran, so the runner's own line of each name is required."""
    names = selection(names)
    ran, ended = results(output)
    wanted = sorted((name, "Successful") for name in names)
    if code != 0 or ran != [str(len(names))] or sorted(ended) != wanted or "No test found for the name" in output:
        raise Rejected(f"did not run exactly {names} and pass ({code}, finished {ran}, ended {ended}):\n{output[-6000:]}")


_ANSI = re.compile(r"\x1b\[[0-9;]*m")


def _summaries(output):
    """The runner's summary lines. Text that only quotes one does not start a line."""
    return [line.rstrip() for line in re.findall(r"^Finished .*$", _ANSI.sub("", output), re.M)]


# The runner prints a duration as a run of numbers and units, such as 1.5ms,
# 12.25µs or 1m30.5s. Nothing else may stand between the count and the verdict.
_ELAPSED = r"(?:\d+h)?(?:\d+m)?\d+(?:\.\d+)?(?:ns|µs|ms|s)"


def clean(names, code, output):
    """exact, and the one summary also says that every test was successful."""
    names = selection(names)
    exact(names, code, output)
    count = f"{len(names)} test{'s' if len(names) > 1 else ''}"
    verdict = "The test was" if len(names) == 1 else "All tests were"
    summaries = _summaries(output)
    if len(summaries) != 1 or not re.fullmatch(rf"Finished {count} in {_ELAPSED}\. {verdict} successful\.", summaries[0]):
        raise Rejected(f"no clean report of {names} (summaries {summaries}):\n{output[-6000:]}")


def failed_only(name, code, output):
    """The one report of a run whose only test failed: the runner's failure
    exit, its failed terminal state and the summary of one failed test."""
    name = selection([name])[0]
    ran, ended = results(output)
    summaries = _summaries(output)
    if (code != 1 or ran != ["1"] or ended != [(name, "Failed")] or len(summaries) != 1
            or not re.fullmatch(rf"Finished 1 test in {_ELAPSED}\. The test failed\.", summaries[0])
            or "No test found for the name" in output):
        raise Rejected(f"{name} did not fail alone ({code}, finished {ran}, ended {ended}):\n{output[-6000:]}")


def _report(states, summary):
    lines = [f"Test #{at} {name} changed state to {state}." for at, (name, state) in enumerate(states)]
    return "\n".join([*lines, summary, ""])


def _refuses(verdict, subject, cases):
    for label, (code, output) in cases.items():
        try:
            verdict(subject, code, output)
        except Rejected:
            continue
        raise Rejected(f"the verdict on {subject} accepted a {label}")


def clean_controls(names):
    """clean must pass the genuine form of this selection and nothing near it."""
    names = selection(names)
    count = len(names)
    plural = "s" if count > 1 else ""
    states = [(name, "Successful") for name in names]
    good = f"Finished {count} test{plural} in 1ms. {'All tests were' if plural else 'The test was'} successful."
    genuine = _report(states, good)
    for elapsed in ("1ms", "12.25µs", "1.234567ms", "1.5s", "1m30.5s"):
        clean(names, 0, genuine.replace("in 1ms.", f"in {elapsed}."))
    other = [*states[:-1], ("other.test", "Successful")]
    _refuses(clean, names, {
        "quoted count": (0, _report(states, f'expected "Finished {count} test{plural}"')),
        "diagnostic only": (0, f"Finished {count} test{plural}\n"),
        "duplicate report": (0, genuine + genuine),
        "truncated report": (0, _report(states, "")),
        "missing state": (0, _report(states[:-1], good)),
        "failed test": (0, _report([*states[:-1], (names[-1], "Failed")], good)),
        "contradicting summary": (0, _report(states, f"Finished {count} test{plural} in 1ms. 1 test failed.")),
        "contradiction before the verdict": (0, _report(states, good.replace("in 1ms. ", "in 1ms. 1 test failed. "))),
        "wrong count": (0, _report(states, good.replace(f"Finished {count} ", f"Finished {count + 1} "))),
        "substituted name": (0, _report(other, good)),
        "nonzero exit": (1, genuine)})


def failed_controls(name):
    """failed_only must pass the genuine failure of this test and nothing else."""
    name = selection([name])[0]
    failed = "Finished 1 test in 1ms. The test failed."
    genuine = _report([(name, "Failed")], failed)
    for elapsed in ("1ms", "12.25µs", "1.234567ms"):
        failed_only(name, 1, genuine.replace("in 1ms.", f"in {elapsed}."))
    two = "Finished 2 tests in 1ms. 1 test failed."
    _refuses(failed_only, name, {
        "missing name diagnostic": (1, f'No test found for the name: "{name}"\n'),
        "different failed case": (1, _report([("other.test", "Failed")], failed)),
        "mixed report": (1, _report([(name, "Failed"), ("other.test", "Successful")], two)),
        "build failure": (1, f"Error: {name} does not compile\n"),
        "surviving mutant": (0, _report([(name, "Successful")], "Finished 1 test in 1ms. The test was successful.")),
        "contradiction before the verdict": (1, _report(
            [(name, "Failed")], "Finished 1 test in 1ms. The test was successful. The test failed.")),
        "failure with another exit": (139, genuine)})


# The real verdict, kept apart so that the control of the control, which replaces
# exact, does not replace what controls() judges.
_verdict = exact


class Binaries:
    """run(label, argv, **options) returns the complete output and raises on a nonzero exit."""

    def __init__(self, work, run):
        self.work, self.run, self.built = work, run, {}

    def build(self, label, package, flags):
        """The binary of a package and its flags. A failed build records nothing,
        so no earlier file is ever run in its place."""
        key = (str(package), tuple(flags))
        if key not in self.built:
            path = self.work / f"test-{len(self.built)}"
            self.run(label + "-build", ["odin", "build", package, "-build-mode:test", *flags, STATE_LOG, f"-out:{path}"])
            self.built[key] = path
        return self.built[key]

    def select(self, label, package, flags, names, **options):
        """Runs exactly the named tests. options reach run, not the build."""
        names = selection(names)
        controls(names)
        path = self.build(label, package, flags)
        output = self.run(label, [str(path), "-tests:" + ",".join(names)], **options)
        exact(names, 0, output)
        return output

    def suite(self, label, package, flags, **options):
        """Runs every test of the binary."""
        path = self.build(label, package, flags)
        output = self.run(label, [str(path)], **options)
        complete(0, output)
        return output


def main(argv):
    if len(argv) != 3:
        print(__doc__, file=sys.stderr)
        return 2
    binary, count, names = argv[0], int(argv[1]), argv[2].split(",")
    result = subprocess.run([binary, "-tests:" + ",".join(names)], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                            stderr=subprocess.STDOUT, timeout=LIMIT)
    output = result.stdout.decode(errors="replace")
    print(output, end="", flush=True)
    try:
        if len(names) != count:
            raise Rejected(f"{len(names)} names listed, {count} expected")
        controls(names)
        exact(names, result.returncode, output)
    except Rejected as error:
        print(str(error).splitlines()[0], file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
