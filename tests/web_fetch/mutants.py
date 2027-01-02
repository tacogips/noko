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
    "collect_forget_pending": (("a", "b", "c"), ("a", "b", "b", "c")),
    "collect_one_more_link": ("too_large", "ok"),
    "collect_redirect_escape": (("bad_redirect", ("/news/",)), ("ok", ("/news/", "/news/index.html"))),
    "collect_frontier_first": (("ok", 1, 1), ("corrupt", None, None)),
}


STRATEGY_CONTROLS = {
    "rest_ignore_grant": (("permission_denied", ()), ("ok", (("POST", b"wire"),))),
    "strategy_ignore_field": (("correction",), ("original",)),
    "model_ignore_grant": (("permission_denied", 0, 0), ("ok", 1, 1)),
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
    directory = Path(sys.argv[1]).resolve()
    directory.mkdir(parents=True, mode=0o700)
    names = ["", *MUTANTS]
    with ThreadPoolExecutor(2) as pool:
        drivers = dict(zip(names, pool.map(lambda n: build(directory, n), names)))

    def run(name, label):
        print(f"== {label}", flush=True)
        return check.run_cases(drivers[name], drivers[name], directory / label, CASES)

    failed = run("", "clean-before")
    check.require(not failed, f"clean run failed: {failed}")
    for name, (_, cases) in MUTANTS.items():
        failed = run(name, name)
        check.require(sorted(failed) == cases, f"mutant {name} failed {sorted(failed)}, expected only {cases}: {failed}")
        print(f"mutant {name} failed {', '.join(cases)} only", flush=True)
    failed = run("", "clean-after")
    check.require(not failed, f"clean run failed: {failed}")
    script_kept(directory)
    controls = [(CONTROLS, control_observation), (STRATEGY_CONTROLS, strategy_observation)]
    for cases, observation in controls:
        run_controls(directory, drivers[""], cases, observation)


def run_controls(directory, clean_driver, cases, observation):
    for name, (clean, faulty) in cases.items():
        mutant = build(directory, name)

        def observe(binary, label):
            run = check.Run(binary, binary, directory / f"{name}-{label}")
            return observation(check.Case(run, name), name)

        check.equal(observe(clean_driver, "clean-before"), clean, name + " clean before")
        check.equal(observe(mutant, "faulty"), faulty, name + " exact divergence")
        check.equal(observe(clean_driver, "clean-after"), clean, name + " clean after")
        print(f"mutant {name}: observed {faulty!r}", flush=True)


if __name__ == "__main__":
    main()
