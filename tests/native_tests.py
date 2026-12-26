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
