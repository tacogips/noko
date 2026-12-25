"""Mutation controls for installed nodes and HTTPS download: each seeded defect
builds and makes exactly its named case fail; a clean run comes before and
after.

usage: mutants.py <signer> <noko> <dir>
"""
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import subprocess
import sys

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


def main():
    signer, noko = sys.argv[1], sys.argv[2]
    directory = Path(sys.argv[3]).resolve()
    directory.mkdir(parents=True, mode=0o700)
    plans = [(binary, "clean", None) for binary in SOURCES]
    plans += [(binary, name, define) for name, (define, binary, _) in MUTANTS.items()]
    with ThreadPoolExecutor(3) as pool:
        built = list(pool.map(lambda plan: build(directory, *plan), plans))
    binaries = {(binary, name): path for (binary, name, _), path in zip(plans, built)}

    def run(binary, name, label):
        print(f"== {label}", flush=True)
        chosen = {kind: binaries[kind, "clean"] for kind in SOURCES}
        chosen[binary] = binaries[binary, name]
        world = check.Run(chosen["consumer"], chosen["driver"], signer, noko, directory / label,
                          servers=binary == "driver")
        return check.run_cases(world, CASES[binary])

    def clean(label):
        for binary in SOURCES:
            failed = run(binary, "clean", f"{label}-{binary}")
            check.require(not failed, f"clean run failed: {failed}")

    clean("clean-before")
    for name, (_, binary, case) in MUTANTS.items():
        failed = run(binary, name, name)
        check.require(list(failed) == [case], f"mutant {name} failed {sorted(failed)}, expected only {case}: {failed}")
        print(f"mutant {name} failed {case} only", flush=True)
    clean("clean-after")


if __name__ == "__main__":
    main()
