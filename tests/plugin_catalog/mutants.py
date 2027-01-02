"""Mutation controls for installed nodes and HTTPS download: each seeded defect
builds and makes exactly its named case fail; a clean run comes before and
after.

usage: mutants.py <signer> <noko> <dir>
"""
from contextlib import ExitStack
from pathlib import Path
import subprocess
import sys
import threading

sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import fault_controls  # noqa: E402

import check

# name: (define, binary it changes, the one case that must fail)
MUTANTS = {
    "skip_archive_digest": ("PLUGINEXEC_MUTANT=skip_archive_digest", "driver", "tampered_archive"),
    "follow_index": ("PLUGINEXEC_MUTANT=follow_index", "driver", "index_redirect"),
    "address_unchecked": ("CONNECTOR_MUTANT=address_unchecked", "driver", "redirect_private"),
    "skip_record_digest": ("NODECATALOG_MUTANT=skip_record_digest", "consumer", "drifted"),
    "list_disabled": ("NODECATALOG_MUTANT=list_disabled", "consumer", "records"),
}
SOURCES = {"driver": check.HERE / "driver", "consumer": check.ROOT / "tests/nodecatalog/consumer"}
CASES = {"driver": check.DOWNLOAD_CASES, "consumer": check.LIST_CASES}


def build(directory, binary, name, define):
    out = directory / f"{binary}-{name}"
    flags = [f"-define:{define}"] if define else []
    subprocess.run(["odin", "build", str(SOURCES[binary]), "-vet", "-o:none", f"-out:{out}", *flags],
                   cwd=check.ROOT, check=True, timeout=check.PROCESS_LIMIT)
    return out


def submit_builds(executor, directory, plans, *, leaf=build):
    return [((binary, name), executor.submit(leaf, directory, binary, name, define))
            for binary, name, define in plans]


def admission_trial(*, split=False, fail=False):
    """Hold the initial admissions until every independent leaf is queued."""
    active, started, completed = set(), [], []
    peak = 0
    release = threading.Event()
    changed = threading.Condition()

    def leaf(kind, name):
        nonlocal peak
        token = (kind, name)
        with changed:
            started.append(token)
            active.add(token)
            peak = max(peak, len(active))
            changed.notify_all()
        try:
            check.require(release.wait(15), "catalog admission was never released")
            if fail and name == "zero":
                raise ValueError(f"{kind} leaf error")
        finally:
            with changed:
                active.remove(token)
                completed.append(token)

    def zero():
        pass

    def one():
        pass

    def two():
        pass

    with ExitStack() as stack:
        cases = stack.enter_context(check.case_executor())
        builds = stack.enter_context(check.case_executor()) if split else cases
        pending = []
        try:
            check.require((cases is builds) == (not split), "catalog executor identity")
            check.require(cases._max_workers == builds._max_workers == 3, "catalog executor capacity")
            for case in (zero, one, two):
                pending += check.submit_cases(cases, None, [case], leaf=lambda f: leaf("case", f.__name__))
                pending += submit_builds(builds, None, [("driver", case.__name__, None)],
                                         leaf=lambda _, _binary, name, _define: leaf("build", name))
            with changed:
                count = 6 if split else 3
                check.require(changed.wait_for(lambda: len(started) >= count, timeout=15),
                              "catalog admission rendezvous did not fill")
                initial = tuple(started)
                check.require({kind for kind, _ in active} == {"case", "build"}, "catalog mixed overlap")
        finally:
            release.set()
        _, errors = check.drain(pending)
    check.require(len(completed) == len(started) == 6 and not active, "catalog leaves did not drain")
    wanted = ["zero", ("driver", "zero")] if fail else []
    check.require(list(errors) == wanted, f"catalog leaf errors: {errors}")
    if fail:
        check.require("case leaf error" in errors["zero"] and "build leaf error" in errors["driver", "zero"],
                      f"catalog lost error diagnostics: {errors}")
    if peak > 3:
        raise ValueError(f"catalog fourth admission exceeded capacity: {initial[3]}; peak {peak}")
    check.require(peak == 3, f"catalog peak {peak}, expected three")


def admission_controls():
    admission_trial()
    admission_trial(fail=True)
    try:
        admission_trial(split=True)
    except ValueError as error:
        check.require(str(error).startswith("catalog fourth admission exceeded capacity:"), str(error))
        print(f"two independent pools refused: {error}", flush=True)
    else:
        raise AssertionError("independent catalog pools survived")


def run_mutants(executor):
    faults = fault_controls.wanted("verify:plugin-catalog", [
        row for define, _, _ in MUTANTS.values() for switch, name in (define.split("="),)
        for row in fault_controls.defines(switch, (name,), "odin")
    ])
    signer, noko = sys.argv[1], sys.argv[2]
    directory = Path(sys.argv[3]).resolve()
    directory.mkdir(parents=True, mode=0o700)
    plans = [(binary, "clean", None) for binary in SOURCES]
    if faults:
        plans += [(binary, name, define) for name, (define, binary, _) in MUTANTS.items()]
    binaries, build_errors = check.drain(submit_builds(executor, directory, plans))
    check.require(not build_errors, f"catalog mutation builds failed: {build_errors}")

    def run(binary, name, label):
        print(f"== {label}", flush=True)
        chosen = {kind: binaries[kind, "clean"] for kind in SOURCES}
        chosen[binary] = binaries[binary, name]
        world = check.Run(chosen["consumer"], chosen["driver"], signer, noko, directory / label,
                          servers=binary == "driver")
        return check.run_cases(executor, world, CASES[binary])

    def clean(label):
        for binary in SOURCES:
            failed = run(binary, "clean", f"{label}-{binary}")
            check.require(not failed, f"clean run failed: {failed}")

    clean("clean-before")
    for name, (_, binary, case) in MUTANTS.items() if faults else ():
        failed = run(binary, name, name)
        check.require(list(failed) == [case], f"mutant {name} failed {sorted(failed)}, expected only {case}: {failed}")
        print(f"mutant {name} failed {case} only", flush=True)
    if faults:
        clean("clean-after")


if __name__ == "__main__":
    admission_controls()
    with check.case_executor() as executor:
        run_mutants(executor)
