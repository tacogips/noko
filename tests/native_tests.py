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


def exact(names, code, output):
    """The runner exits zero for a name it does not know, and a count does not
    say which tests ran, so the runner's own line of each name is required."""
    names = selection(names)
    ran = re.findall(r"^Finished (\d+) tests? in ", output, re.M)
    ended = re.findall(r"\bTest #\d+ (\S+) changed state to (Successful|Failed)\.", output)
    wanted = sorted((name, "Successful") for name in names)
    if code != 0 or ran != [str(len(names))] or sorted(ended) != wanted or "No test found for the name" in output:
        raise Rejected(f"did not run exactly {names} and pass ({code}, finished {ran}, ended {ended}):\n{output[-6000:]}")


class Binaries:
    """run(label, argv) returns the complete output and raises on a nonzero exit."""

    def __init__(self, work, run):
        self.work, self.run, self.built = work, run, {}

    def select(self, label, package, flags, names):
        names = selection(names)
        key = (package, tuple(flags))
        if key not in self.built:
            path = self.work / f"test-{len(self.built)}"
            self.run(label + "-build", ["odin", "build", package, "-build-mode:test", *flags, STATE_LOG, f"-out:{path}"])
            self.built[key] = path
        output = self.run(label, [str(self.built[key]), "-tests:" + ",".join(names)])
        exact(names, 0, output)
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
        exact(names, result.returncode, output)
    except Rejected as error:
        print(str(error).splitlines()[0], file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
