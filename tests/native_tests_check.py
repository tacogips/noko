"""Traces tests/native_tests.py with a runner that stands for the compiler and
the binary: two selections of one binary compile once and each runs its exact
names; empty, unknown, missing and wrong names with the same count are refused.

usage: native_tests_check.py [--accept-everything]

The verdicts are explicit, so -O and PYTHONOPTIMIZE keep them. The option is the
control of that: it removes the refusal of the runner and must exit nonzero.

admin_store_control records the admin and store runs of
tests/graphql_admin_configuration/gate.py, which calls it."""
from pathlib import Path
import sys
import tempfile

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


# Written out here, not taken from the gate or from a recorded command.
ADMIN_RUN = ["localconfig.admin_publish_is_conditional_and_preserving",
             "localconfig.admin_publish_refuses_bad_records_pins_and_capacity",
             "localconfig.admin_publish_refuses_while_locked",
             "localconfig.admin_publish_faults_are_transparent"]
STORE_RUN = [*ADMIN_RUN, "localconfig.catalog_decisions_hold_both_fences"]


def admin_store_control(pair, mode, package, scratch):
    """pair(binaries, mode, package, scratch, report) is the gate's own store
    pair. It must build the package once and unfiltered, run the four admin
    names and then the whole binary, each in a fresh directory of its own, and
    report the run whose transcript is wrong. Nothing is compiled or run."""
    admin, store = log(ADMIN_RUN), log(STORE_RUN)

    def record(admin_output, store_output):
        calls, failures = [], []
        outputs = ["", admin_output, store_output]

        def run(label, argv, cwd=None):
            require(len(calls) < len(outputs), f"a fourth call: {label} {argv}")
            calls.append((label, [str(part) for part in argv], cwd))
            return outputs[len(calls) - 1]

        work = Path(tempfile.mkdtemp(prefix="recorded.", dir=scratch))
        passed = pair(native_tests.Binaries(work, run), mode, package, work, failures.append)
        require([label for label, _, _ in calls] ==
                [f"unit-admin-{mode}-build", f"unit-admin-{mode}", f"unit-store-{mode}"], calls)
        return work, calls, passed, failures

    work, calls, passed, failures = record(admin, store)
    require(not failures, failures)
    require(passed == {"admin": admin, "store": store}, passed)
    (_, build, built_in), (_, selected, admin_cwd), (_, whole, store_cwd) = calls
    expected = ["odin", "build", str(package), "-build-mode:test", "-vet", f"-o:{mode}",
                "-define:LOCALCONFIG_FAULTS=true", "-define:ODIN_TEST_THREADS=1",
                "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", "-define:ODIN_TEST_LOG_STATE_CHANGES=true"]
    require(build[:4] == expected[:4] and sorted(build[4:-1]) == sorted(expected[4:])
            and build[-1].startswith("-out:"), build)
    require(built_in is None, f"the build ran in a fixture: {built_in}")
    binary = build[-1].removeprefix("-out:")
    require(selected == [binary, "-tests:" + ",".join(ADMIN_RUN)], selected)
    require(whole == [binary], whole)
    for label, cwd in (("admin", admin_cwd), ("store", store_cwd)):
        require(cwd is not None and Path(cwd).resolve().parent == work.resolve()
                and Path(cwd).name.startswith(f"{label}-{mode}.") and (Path(cwd) / ".raven").is_dir(),
                f"{label} ran in {cwd}")
    require(Path(admin_cwd).resolve() != Path(store_cwd).resolve(), f"both ran in {admin_cwd}")

    substituted = log([*ADMIN_RUN[:-1], "localconfig.other"])
    one_state_short = store.replace(store.splitlines()[-2] + "\n", "")
    miscounted = store.replace("Finished 5", "Finished 6")
    for what, admin_output, store_output, refused_run, verdict, good in (
            ("substituted admin name", substituted, store, "admin", "did not run exactly", "store"),
            ("missing suite state", admin, one_state_short, "store", "did not run its tests", "admin"),
            ("contradictory suite count", admin, miscounted, "store", "did not run its tests", "admin")):
        _, _, passed, failures = record(admin_output, store_output)
        require(len(failures) == 1 and failures[0].startswith(f"unit-{refused_run}-{mode}: {verdict}"),
                f"{what}: {failures}")
        require(list(passed) == [good], f"{what}: passed {list(passed)}")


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
    two = ["p.a", "p.b"]
    missing = log(two).replace(log(two).splitlines()[1] + "\n", "")
    repeated = log(two) + log(two).splitlines()[1] + "\n"
    require(refused(lambda: native_tests.exact(two, 0, missing)), "missing terminal state")
    require(refused(lambda: native_tests.exact(two, 0, repeated)), "repeated terminal state")
    native_tests.controls(two)
    # The verdict on a whole binary.
    native_tests.complete(0, log(two))
    for label, code, output in (("nonzero exit", 1, log(two)), ("missing state", 0, missing),
                                ("repeated state", 0, repeated), ("failed test", 0, log(two, "Failed")),
                                ("contradictory count", 0, log(two).replace("Finished 2", "Finished 3")),
                                ("two summaries", 0, log(two) + log(two)), ("no test", 0, "Finished 0 tests in 1ms.\n"),
                                ("no summary", 0, log(two).split("Finished")[0])):
        require(refused(lambda: native_tests.complete(code, output)), f"whole binary: {label}")

    # A failed build records nothing and the next selection builds again.
    def failing(label, argv, **options):
        calls.append(argv)
        raise native_tests.Rejected("build failed")

    stale = native_tests.Binaries(Path("work"), failing)
    calls.clear()
    require(refused(lambda: stale.select("broken", "odin/p", flags, ["p.a"])), "failed build")
    require(refused(lambda: stale.select("broken-again", "odin/p", flags, ["p.a"])), "failed build twice")
    require(len(calls) == 2 and all("-build-mode:test" in argv for argv in calls), f"a failed build ran {calls}")
    print("native test selection ok")


if __name__ == "__main__":
    main(sys.argv[1:])
