"""Mutation controls for `noko web`: each seeded defect builds and makes
exactly its named cases or tests fail; a clean run comes before and after.

usage: mutants.py <dir>
"""
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import re
import subprocess
import sys

import check
from collection import control_observation
from strategies import control_observation as strategy_observation

sys.path.insert(0, str(check.ROOT / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

MUTANTS = {
    "address": ("CONNECTOR_MUTANT=address_unchecked", ["address_refused", "redirect_private"]),
    "one_more_hop": ("WEB_MUTANT=one_more_hop", ["redirect_limit"]),
    "inflate_unbounded": ("WEB_MUTANT=inflate_unbounded", ["sizes"]),
    "header_ignored": ("WEB_MUTANT=header_ignored", ["charsets"]),
    "unmarked": ("WEB_MUTANT=unmarked", ["page"]),
}
# Preserve the original whole-driver mutation matrix.
CASES = [f.__name__ for f in check.FETCH_CASES]
CONTROLS = {
    'collect_forget_pending': ('a', 'b', 'b', 'c'),
    'collect_one_more_link': 'ok',
    'collect_redirect_escape': ('ok', ('/news/', '/news/index.html')),
    'collect_frontier_first': ('corrupt', None, None),
}


STRATEGY_CONTROLS = {
    'rest_ignore_grant': ('ok', (('POST', b'wire'),)),
    'strategy_ignore_field': ('original',),
    'model_ignore_grant': ('ok', 1, 1),
}


CLEAN_OBSERVATIONS = {
    'collect_forget_pending': ('a', 'b', 'c'),
    'collect_one_more_link': 'too_large',
    'collect_redirect_escape': ('bad_redirect', ('/news/',)),
    'collect_frontier_first': ('ok', 1, 1),
}

CLEAN_STRATEGY_OBSERVATIONS = {
    'rest_ignore_grant': ('permission_denied', ()),
    'strategy_ignore_field': ('correction',),
    'model_ignore_grant': ('permission_denied', 0, 0),
}


def build(directory, name):
    out = directory / f"driver-{name or 'clean'}"
    define = []
    if name:
        definition = MUTANTS[name][0] if name in MUTANTS else "WEB_MUTANT=" + name
        define = [f"-define:{definition}"]
    subprocess.run(["odin", "build", str(check.HERE / "driver"), "-vet", check_modes.tool(), f"-out:{out}", *define],
                   cwd=check.ROOT, check=True, timeout=check.PROCESS_LIMIT)
    return out


def script_kept(directory):
    """The package tests with script text written: exactly the two tests that hold scripts fail."""
    fixture = directory / "script-kept"
    fixture.mkdir(mode=0o700)
    result = subprocess.run(
        ["odin", "test", str(check.ROOT / "odin/connectors/web"), "-vet", check_modes.tool(), "-define:WEB_MUTANT=script_kept",
         "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", "-define:ODIN_TEST_THREADS=1", f"-out:{fixture / 'tests'}"],
        cwd=fixture, capture_output=True, timeout=check.PROCESS_LIMIT)
    out = (result.stdout + result.stderr).decode(errors="replace")
    check.require("Finished 16 tests" in out, out[-3000:])
    failed = sorted(set(re.findall(r"^ - connector_web\.(\w+)", out, re.M)))
    check.equal(failed, ["html_fixture", "html_hidden"], "mutant script_kept")
    check.require(result.returncode != 0, "mutant script_kept passed")
    print("mutant script_kept failed html_fixture and html_hidden only", flush=True)


def main():
    faults = fault_controls.wanted("verify:web-fetch", [
        *(row for define, _ in MUTANTS.values() for switch, name in (define.split("="),)
          for row in fault_controls.defines(switch, (name,), "odin/connectors")),
        *fault_controls.defines("WEB_MUTANT", ["script_kept", *CONTROLS, *STRATEGY_CONTROLS], "odin/connectors"),
    ])
    directory = Path(sys.argv[1]).resolve()
    directory.mkdir(parents=True, mode=0o700)
    names = ["", *(MUTANTS if faults else ())]
    with ThreadPoolExecutor(2) as pool:
        drivers = dict(zip(names, pool.map(lambda n: build(directory, n), names)))

    def run(name, label):
        print(f"== {label}", flush=True)
        return check.run_cases(drivers[name], drivers[name], directory / label, CASES)

    failed = run("", "clean-before")
    check.require(not failed, f"clean run failed: {failed}")
    for name, (_, cases) in MUTANTS.items() if faults else ():
        failed = run(name, name)
        check.require(sorted(failed) == cases, f"mutant {name} failed {sorted(failed)}, expected only {cases}: {failed}")
        print(f"mutant {name} failed {', '.join(cases)} only", flush=True)
    if faults:
        failed = run("", "clean-after")
        check.require(not failed, f"clean run failed: {failed}")
        script_kept(directory)
    if faults:
        check.require(CLEAN_OBSERVATIONS.keys() == CONTROLS.keys(), "collection control names changed")
        check.require(CLEAN_STRATEGY_OBSERVATIONS.keys() == STRATEGY_CONTROLS.keys(), "strategy control names changed")
    run_observations(directory, drivers[""], CLEAN_OBSERVATIONS, control_observation,
                     CONTROLS if faults else {}, faults)
    run_observations(directory, drivers[""], CLEAN_STRATEGY_OBSERVATIONS, strategy_observation,
                     STRATEGY_CONTROLS if faults else {}, faults)


def run_observations(directory, clean_driver, cases, observation, faulty_cases, faults):
    for name, clean in cases.items():
        def observe(binary, label):
            run = check.Run(binary, binary, directory / f"{name}-{label}")
            return observation(check.Case(run, name), name)

        check.equal(observe(clean_driver, "clean-before"), clean, name + " clean before")
        if faults and name in faulty_cases:
            faulty = faulty_cases[name]
            mutant = build(directory, name)
            check.equal(observe(mutant, "faulty"), faulty, name + " exact divergence")
            check.equal(observe(clean_driver, "clean-after"), clean, name + " clean after")
            print(f"mutant {name}: observed {faulty!r}", flush=True)


if __name__ == "__main__":
    main()
