"""Mutation controls for GitHub packages: each seeded defect builds and makes
exactly its named case fail; a clean run comes before and after.

usage: mutants.py <noko> <dir>
"""
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import subprocess
import sys

import check

sys.path.append(str(check.ROOT / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

MUTANTS = {
    "any_revision": ("PKGSTORE_MUTANT=any_revision", ["revision_pinned"]),
    "link_as_file": ("PKGARCHIVE_MUTANT=link_as_file", ["links"]),
    "heads_only": ("GITHUB_MUTANT=heads_only", ["tag"]),
}
# Every case that runs the driver; the shipped noko takes no define.
CASES = [f.__name__ for f in check.CASES if f.__name__ != "shipped"]


def build(directory, name):
    out = directory / f"driver-{name or 'clean'}"
    define = [f"-define:{MUTANTS[name][0]}"] if name else []
    subprocess.run(["odin", "build", str(check.HERE / "driver"), "-vet", check_modes.tool(), f"-out:{out}", *define],
                   cwd=check.ROOT, check=True, timeout=check.PROCESS_LIMIT)
    return out


def main():
    noko, directory = Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve()
    if not fault_controls.wanted("verify:package-github", [
        row for define, _ in MUTANTS.values()
        for switch, name in (define.split("="),)
        for row in fault_controls.defines(switch, (name,), "odin")
        ]):
        return
    directory.mkdir(parents=True, mode=0o700)
    names = ["", *MUTANTS]
    with ThreadPoolExecutor(2) as pool:
        drivers = dict(zip(names, pool.map(lambda n: build(directory, n), names)))

    def run(name, label):
        print(f"== {label}", flush=True)
        return check.run_cases(drivers[name], noko, directory / label, CASES)

    failed = run("", "clean-before")
    check.require(not failed, f"clean run failed: {failed}")
    for name, (_, cases) in MUTANTS.items():
        failed = run(name, name)
        check.require(sorted(failed) == cases, f"mutant {name} failed {sorted(failed)}, expected only {cases}: {failed}")
        print(f"mutant {name} failed {', '.join(cases)} only", flush=True)
    failed = run("", "clean-after")
    check.require(not failed, f"clean run failed: {failed}")


if __name__ == "__main__":
    main()
