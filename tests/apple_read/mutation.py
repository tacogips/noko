"""The mutation run of tests/apple_read and tests/apple_write.

Each seeded defect builds its own driver once and makes exactly its named case
fail, at the assertion that observes that defect (check.observed); a clean run
comes before and after. A clean driver that the task has just built can be
handed in, else it is built here.
"""
from concurrent.futures import ThreadPoolExecutor
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import traceback

sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import fault_controls  # noqa: E402

# Builds at once.
WORKERS = 2


def require(ok, what):
    if not ok:
        raise AssertionError(what)


def shows(failure, fault):
    """Whether the exception that failed the case is the observation of the fault.
    Another assertion, an OSError or a timeout in the same case is no evidence."""
    lines = failure.rstrip().split("\n")
    return lines[-1].startswith(f"AssertionError: [{fault}] ")


def build_driver(directory, name, source, root, limit):
    out = directory / f"driver-{name or 'clean'}"
    define = [f"-define:APPLE_MUTANT={name}"] if name else []
    subprocess.run(["odin", "build", str(source), "-vet", "-o:none", f"-out:{out}", *define],
                   cwd=root, check=True, timeout=limit)
    return out


def validate_arguments(argv):
    require(len(argv) in (1, 2), "usage: mutants.py <dir> [<clean driver>]")
    directory = Path(argv[0]).resolve()
    supplied = None
    if len(argv) == 2:
        supplied = Path(argv[1]).resolve()
        require(supplied.is_file() and os.access(supplied, os.X_OK), f"no driver at {supplied}")
    return directory, supplied


def controls(argv, mutants, build, run_cases):
    """argv is `<dir> [<clean driver>]`; build(directory, name) makes one driver,
    name "" being the clean one, and run_cases(driver, directory) returns the
    failed cases by name."""
    directory, supplied = validate_arguments(argv)
    directory.mkdir(parents=True, mode=0o700)
    names = list(mutants) if supplied else ["", *mutants]
    with ThreadPoolExecutor(WORKERS) as pool:
        drivers = dict(zip(names, pool.map(lambda n: build(directory, n), names)))
    if supplied:
        drivers[""] = supplied

    def run(name, label):
        print(f"== {label}", flush=True)
        return run_cases(drivers[name], directory / label)

    failed = run("", "clean-before")
    require(not failed, f"clean run failed: {failed}")
    for name, case in mutants.items():
        failed = run(name, name)
        require(sorted(failed) == [case], f"mutant {name} failed {sorted(failed)}, expected only {case}: {failed}")
        require(shows(failed[case], name), f"mutant {name}: {case} failed for another reason: {failed[case]}")
        print(f"mutant {name} failed {case} only", flush=True)
    failed = run("", "clean-after")
    require(not failed, f"clean run failed: {failed}")


@fault_controls.rehearsal
def self_test():
    """Records the builds and the case runs of controls, with no compiler and no
    driver. The directory is left for the operator to clean up."""
    scratch = Path(tempfile.mkdtemp(prefix="apple-mutation-self-"))
    mutants = {"one": "a", "two": "b"}
    ready = scratch / "ready"
    ready.write_text("")
    ready.chmod(0o700)

    def raised(error):
        try:
            raise error
        except BaseException:
            return traceback.format_exc()

    def attempt(label, extra, wrong=None, instead=None):
        built, ran = [], []

        def build(directory, name):
            built.append(name)
            return directory / f"driver-{name or 'clean'}"

        def run_cases(driver, directory):
            ran.append((driver.name, directory.name))
            name = directory.name
            seeded = raised(AssertionError(f"[{name}] seeded"))
            failed = {mutants[name]: seeded if instead is None else raised(instead)} if name in mutants else {}
            if wrong == name:
                failed["c"] = "hidden"
            return failed

        try:
            controls([str(scratch / label), *extra], mutants, build, run_cases)
            refused = False
        except AssertionError:
            refused = True
        return built, ran, refused

    built, ran, refused = attempt("supplied", [str(ready)])
    require((sorted(built), refused) == (["one", "two"], False), f"builds with a clean driver: {built}")
    require(ran == [("ready", "clean-before"), ("driver-one", "one"), ("driver-two", "two"), ("ready", "clean-after")],
            f"case runs: {ran}")
    built, ran, refused = attempt("alone", [])
    require((sorted(built), refused) == (["", "one", "two"], False), f"builds standing alone: {built}")
    require([label for _, label in ran] == ["clean-before", "one", "two", "clean-after"], f"case runs: {ran}")
    built, ran, refused = attempt("missing", [str(scratch / "absent")])
    require(refused and not built and not ran, "a missing clean driver was accepted")
    for label, instead in (("os-error", OSError("no space")),
                           ("timeout", subprocess.TimeoutExpired("driver", 1800)),
                           ("assertion", AssertionError("data: got 1, want 2")),
                           ("another-fault", AssertionError("[two] seeded"))):
        _, _, refused = attempt("instead-" + label, [str(ready)], instead=instead)
        require(refused, f"an {label} failure in the expected case was accepted")
    for hidden in ("clean-before", "two", "clean-after"):
        _, _, refused = attempt("hidden-" + hidden, [str(ready)], wrong=hidden)
        require(refused, f"a failure in {hidden} was hidden")
