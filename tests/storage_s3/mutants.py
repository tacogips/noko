"""Mutation controls for `noko storage s3`: each seeded defect builds and makes
exactly its named case fail; a clean run comes before and after.

usage: mutants.py <dir>
"""
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import subprocess
import sys

import check
import job_record
import mutation_reasons

sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import fault_controls  # noqa: E402

# Each seeded defect with the case it fails and the label of that case's check.
MUTANTS = {
    "prefix_open": {"scope": "outside_prefix_sent"},
    "loss_hidden": {"lost_answer": "lost_write_reported_definite"},
    "cursor_unbound": {"cursor_binding": "foreign_cursor_accepted"},
    "range_unchecked": {"ranges": "wrong_range_accepted"},
}
# Every case that runs the driver alone; the shipped noko takes no define.
CASES = [f.__name__ for f in check.CASES if f.__name__ != "shipped"]


def build(record, directory, name):
    out = directory / f"driver-{name or 'clean'}"
    define = [f"-define:S3_MUTANT={name}"] if name else []
    argv = ["odin", "build", str(check.ROOT / "tests/storage_s3/driver"), "-vet", "-o:none", f"-out:{out}", *define]
    with record.job(f"build-{name or 'clean'}", "edited" if name else "clean"):
        with record.command(argv) as entry:
            done = subprocess.run(argv, cwd=check.ROOT, timeout=check.PROCESS_LIMIT)
            entry["exit"] = done.returncode
        check.require(done.returncode == 0, f"{name or 'clean'} did not build")
    return out


def main():
    mutation_reasons.self_test()
    if not fault_controls.wanted("verify:s3-live", fault_controls.defines(
        "S3_MUTANT", MUTANTS, "odin/connectors/s3")):
        return
    directory = Path(sys.argv[1]).resolve()
    directory.mkdir(parents=True, mode=0o700)
    with job_record.recording("s3-mutants", directory / "jobs.json") as record:
        controls(record, directory)


def controls(record, directory):
    names = ["", *MUTANTS]
    with ThreadPoolExecutor(job_record.LIMIT) as pool:
        drivers = dict(zip(names, pool.map(lambda n: build(record, directory, n), names)))

    def run(name, label):
        print(f"== {label}", flush=True)
        return check.run_cases(drivers[name], drivers[name], directory / label, CASES,
                               record, "edited" if name else "clean")

    failed = run("", "clean-before")
    check.require(not failed, f"clean run failed: {failed}")
    for name, expected in MUTANTS.items():
        failed = run(name, name)
        check.require(mutation_reasons.detected(expected, failed), check.mismatch(name, expected, failed))
        print(f"mutant {name} failed {expected} only", flush=True)
    failed = run("", "clean-after")
    check.require(not failed, f"clean run failed: {failed}")


if __name__ == "__main__":
    main()
