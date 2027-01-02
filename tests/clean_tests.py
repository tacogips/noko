"""Clean test binaries of the mutation controls.

A package of one source tree is compiled once per mode and flags, whichever
control asks first, and each control selects its test at run time. Given the
binaries that the mise task already built, nothing is compiled. A mutated tree
is never read from here: mutants compile their own binary.
"""
from pathlib import Path

import check_modes
import verdicts

# The state changes name each executed test, which verdicts.single_test reads.
FLAGS = ("-define:ODIN_TEST_THREADS=1", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
         "-define:ODIN_TEST_LOG_STATE_CHANGES=true")


class CleanTests:
    """run(argv, cwd) returns (exit status, output). suite is the folder of the
    task's kept binaries, each <test package>-tests."""

    def __init__(self, tree, work, run, suite=None):
        self.tree, self.work, self.run = Path(tree), Path(work), run
        self.suite = None if suite is None else Path(suite)
        self.binaries = {}  # (tree, package, mode flags, flags) -> path
        self.compiles = []  # argv of every compiler call
        self.selected = []  # (package, binary, test name)

    def binary(self, package, name):
        mode = tuple(check_modes.plain())
        key = (str(self.tree), package, mode, FLAGS)
        if key not in self.binaries:
            file = name.split(".")[0] + "-tests"
            if self.suite is not None:
                path = self.suite / file
                if not path.is_file():
                    raise verdicts.Rejected(f"the task kept no test binary {path}")
            else:
                self.work.mkdir(parents=True, exist_ok=True)
                path = self.work / file
                argv = ["odin", "build", f"odin/{package}", "-build-mode:test", *mode, *FLAGS, f"-out:{path}"]
                self.compiles.append(argv)
                verdicts.succeeded(f"clean {package} build", *self.run(argv, self.tree))
            self.binaries[key] = path
        return self.binaries[key]

    def single(self, package, name):
        """Runs exactly the test name, which must pass."""
        binary = self.binary(package, name)
        code, output = self.run([str(binary), f"-tests:{name}"], self.tree)
        verdicts.single_test(name, code, output)
        self.selected.append((package, str(binary), name))

    def expect(self, wanted):
        """wanted maps each package to the names of its single test verdicts,
        stated apart from the controls that asked for them. Each package used
        one binary, compiled at most once."""
        names, binaries = {}, {}
        for package, binary, name in self.selected:
            names.setdefault(package, []).append(name)
            binaries.setdefault(package, set()).add(binary)
        got = {package: sorted(found) for package, found in names.items()}
        expected = {package: sorted(listed) for package, listed in wanted.items()}
        built = [argv[2] for argv in self.compiles]
        if got != expected or any(len(used) != 1 for used in binaries.values()) or len(built) != len(set(built)):
            raise verdicts.Rejected(f"clean controls: verdicts {got}, wanted {expected}, builds {built}")
        for package, binary, name in self.selected:
            print(f"clean {package} {name} from {binary}", flush=True)
        print(f"clean controls: {len(self.compiles)} compiler calls, {len(self.selected)} verdicts", flush=True)
