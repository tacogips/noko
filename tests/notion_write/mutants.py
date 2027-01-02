"""Mutation controls for the writes of `noko notion`: each seeded defect builds
and makes exactly its cases fail; a clean run comes before and after.

usage: mutants.py <dir>
"""
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import subprocess
import sys

import cases
from cases import base, checkpoint, mutation_reasons

sys.path.insert(0, str(cases.ROOT / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

def each(reason, *names):
    return {name: reason for name in names}


# Each seeded defect with the cases it fails and the label of their checks.
MUTANTS = {
    "write_repeated": each("write_sent_again", "limited", "outcomes", "stops", "upload"),
    "grant_unchecked": each("write_without_grant", "permission"),
    "rest_lost": each("deferred_children_lost", "changed_siblings", "nesting", "stops"),
    "list_long": each("list_above_limit", "large", "nesting", "stops"),
    "folder_open": each("outside_file_read", "attachments", "files"),
    "partial_hidden": each("partial_hidden", "changed_siblings", "echo", "paths", "stops", "two_tokens"),
}
# Every case that runs the driver; the shipped noko takes no define.
CASES = [f.__name__ for f in cases.CASES if f.__name__ != "shipped" and f not in cases.CHECKPOINT_CASES]
CHECKPOINT_MUTANTS = {
    "checkpoint_skip_ack": {"notion_chunk_skipped_ack": "checkpoint_ack_missing"},
    "checkpoint_reissue": {"notion_chunk_lost_reply": "checkpoint_repeated_issue"},
}
CHECKPOINT_MATRIX = ["notion_chunk_skipped_ack", "notion_chunk_lost_reply"]


def build(directory, name):
    out = directory / f"driver-{name or 'clean'}"
    define = [f"-define:NOTION_MUTANT={name}"] if name else []
    subprocess.run(["odin", "build", str(cases.ROOT / "tests/notion_read/driver"), "-vet", *check_modes.plain(), f"-out:{out}",
                    *define], cwd=cases.ROOT, check=True, timeout=cases.PROCESS_LIMIT)
    return out


def main():
    mutation_reasons.self_test()
    cases.probe_controls()
    directory = Path(sys.argv[1]).resolve()
    directory.mkdir(parents=True, mode=0o700)
    checkpoint.predicate_controls()
    faults = fault_controls.wanted("verify:notion-write", fault_controls.defines(
        "NOTION_MUTANT", [*MUTANTS, *CHECKPOINT_MUTANTS], "odin/connectors/notion"))
    names = ["", *([*MUTANTS, *CHECKPOINT_MUTANTS] if faults else ())]
    with ThreadPoolExecutor(2) as pool:
        drivers = dict(zip(names, pool.map(lambda n: build(directory, n), names)))

    def run(name, label):
        print(f"== {label}", flush=True)
        return cases.run_cases(drivers[name], drivers[name], directory / label, CASES)

    failed = run("", "clean-before")
    base.require(not failed, f"clean run failed: {failed}")
    for name, expected in MUTANTS.items() if faults else ():
        failed = run(name, name)
        base.require(mutation_reasons.detected(expected, failed),
                     f"mutant {name} failed {mutation_reasons.causes(failed)}, expected {expected}: {failed}")
        print(f"mutant {name} failed {expected} only", flush=True)
    if faults:
        failed = run("", "clean-after")
        base.require(not failed, f"clean run failed: {failed}")

    for name, label, expected in (
            ("", "checkpoint-clean-before", {}),
            *((key, key, want) for key, want in (CHECKPOINT_MUTANTS.items() if faults else ())),
            *([("", "checkpoint-clean-after", {})] if faults else ())):
        failures = cases.run_cases(drivers[name], drivers[name], directory / label, CHECKPOINT_MATRIX)
        base.require(mutation_reasons.detected(expected, failures) if expected else not failures,
                     f"{label} failed {mutation_reasons.causes(failures)}, expected {expected}: {failures}")
        print(f"{label} exact checkpoint observations {expected}", flush=True)


if __name__ == "__main__":
    main()
