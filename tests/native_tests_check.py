"""Traces tests/native_tests.py with a runner that stands for the compiler and
the binary: two selections of one binary compile once and each runs its exact
names; empty, unknown, missing and wrong names with the same count are refused.

usage: native_tests_check.py [--accept-everything]

The verdicts are explicit, so -O and PYTHONOPTIMIZE keep them. The option is the
control of that: it removes the refusal of the runner and must exit nonzero."""
from pathlib import Path
import sys

import native_tests


def require(ok, detail):
    if not ok:
        raise SystemExit(f"native test selection failed: {detail}")


def log(names, verdict="Successful"):
    lines = [f"[INFO ] --- Test #{at} {name} changed state to {verdict}." for at, name in enumerate(names)]
    return "\n".join([*lines, f"Finished {len(names)} test{'s' if len(names) > 1 else ''} in 1ms.", ""])


def refused(act):
    try:
        act()
    except native_tests.Rejected:
        return True
    return False


def main(argv):
    if argv == ["--accept-everything"]:
        native_tests.exact = lambda names, code, output: None
    else:
        require(not argv, f"unknown arguments {argv}")
    calls = []
    answer = {}

    def run(label, argv):
        calls.append(argv)
        if "-build-mode:test" in argv:
            return ""
        asked = argv[1].removeprefix("-tests:").split(",")
        return answer.get(label, log(asked))

    binaries = native_tests.Binaries(Path("work"), run)
    flags = ["-o:none"]
    binaries.select("first", "odin/p", flags, ["p.a", "p.b"])
    binaries.select("second", "odin/p", flags, ["p.c"])
    builds = [argv for argv in calls if "-build-mode:test" in argv]
    ran = [argv[1] for argv in calls if "-build-mode:test" not in argv]
    require(len(builds) == 1, builds)
    require(ran == ["-tests:p.a,p.b", "-tests:p.c"], ran)
    binaries.select("other-flags", "odin/p", ["-o:none", "-debug"], ["p.a"])
    require(len([argv for argv in calls if "-build-mode:test" in argv]) == 2, "changed flags reuse a binary")

    require(refused(lambda: binaries.select("empty", "odin/p", flags, [])), "empty selection")
    answer["unknown"] = 'No test found for the name: "p.x"\nFinished 1 test in 1ms.\n'
    require(refused(lambda: binaries.select("unknown", "odin/p", flags, ["p.x"])), "unknown name")
    answer["wrong"] = log(["p.z"])
    require(refused(lambda: binaries.select("wrong", "odin/p", flags, ["p.a"])), "wrong name, same count")
    answer["failed"] = log(["p.a"], "Failed")
    require(refused(lambda: binaries.select("failed", "odin/p", flags, ["p.a"])), "failed test")
    require(refused(lambda: native_tests.exact(["p.a"], 1, log(["p.a"]))), "nonzero exit")
    print("native test selection ok")


if __name__ == "__main__":
    main(sys.argv[1:])
