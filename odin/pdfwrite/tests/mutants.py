"""Negative controls of verify:pdf-write.

Usage: python -B mutants.py WORK_DIR

WORK_DIR holds `replay` (clean build) and the ITF traces written by
`quint test`. This script builds the seeded binaries itself. A control counts
only when its build succeeds and the failure is the intended one: replay
mutants 1 and 2 are rejected by one named witness at the intended step and
accept every other one, test mutants 3, 4 and 5 fail one named test while a
second named test still passes.
"""
import json
import os
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

HERE = Path(__file__).resolve().parent
PACKAGE = HERE.parent
sys.path.insert(0, str(HERE.parents[2] / "scripts"))
import check_modes  # noqa: E402

TIMEOUT = 1800
WITNESSES = [
    "one_file_run", "three_parts_run", "part_failure_run", "short_batch_run", "collision_run",
    "residue_run", "late_report_run", "unconfirmed_run", "too_many_run",
]
# mutant -> (witness it must reject, action at the first divergence)
REPLAY = {1: ("short_batch_run", "Seal"), 2: ("collision_run", "Commit")}
# mutant -> (test it must fail, test that must still pass)
TESTS = {
    3: ("test_removed_page_is_not_reachable", "test_merge_order"),
    4: ("test_xref_offsets_name_their_objects", "test_list_grammar"),
    5: ("test_aes128_string_opens_with_new_number", "test_merge_order"),
}

if len(sys.argv) != 2:
    sys.exit("usage: mutants.py WORK_DIR")
work = Path(sys.argv[1]).resolve()


def run(command):
    result = subprocess.run([str(c) for c in command], text=True, capture_output=True, timeout=TIMEOUT)
    return result.returncode, result.stdout + result.stderr


def build(what, command):
    code, out = run(command)
    if code != 0:
        raise RuntimeError(f"{what} does not build (exit {code})\n{out}")


traces = {}
for name in WITNESSES:
    path = work / f"{name}.itf.json"
    if not path.is_file() or path.stat().st_size == 0:
        sys.exit(f"missing witness trace {name}")
    if len(json.loads(path.read_text()).get("states", [])) < 2:
        sys.exit(f"witness {name} has no steps")
    traces[name] = path
for name, path in traces.items():
    code, out = run([work / "replay", path])
    if code != 0:
        sys.exit(f"the clean replay must accept {name} (exit {code})\n{out}")


def replay_control(number):
    target, action = REPLAY[number]
    binary = work / f"replay-mutant-{number}"
    build(f"mutant {number}", ["odin", "build", PACKAGE / "replay", *check_modes.plain(), "-vet",
                               "-vet-packages:main,pdfwrite", f"-define:PDF_WRITE_MUTANT={number}",
                               f"-out:{binary}"])
    for name, path in traces.items():
        code, out = run([binary, path])
        if name == target:
            if code != 1 or f"action {action} kind STATE_MISMATCH" not in out:
                raise RuntimeError(f"mutant {number} must diverge at {action} of {name} (exit {code})\n{out}")
        elif code != 0:
            raise RuntimeError(f"mutant {number} must still pass {name} (exit {code})\n{out}")
    return f"mutant {number} rejected on {target} at {action}"


def named_test(control, number, name):
    # Keyed by control: two controls build the same clean test concurrently.
    binary = work / f"test-{control}-{number}-{name}"
    build(f"mutant {number} {name}", [
        "odin", "build", PACKAGE, "-build-mode:test", *check_modes.plain(), "-vet",
        f"-define:PDF_WRITE_MUTANT={number}", f"-define:ODIN_TEST_NAMES=pdfwrite.{name}",
        "-define:ODIN_TEST_THREADS=1", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", f"-out:{binary}"])
    return run([binary])


def test_control(number):
    must_fail, must_pass = TESTS[number]
    # Without the seed both tests pass, so a failure below comes from the seed.
    for name in (must_fail, must_pass):
        code, out = named_test(number, 0, name)
        if code != 0:
            raise RuntimeError(f"clean {name} must pass (exit {code})\n{out}")
    code, out = named_test(number, number, must_fail)
    if code == 0 or must_fail not in out:
        raise RuntimeError(f"mutant {number} must fail {must_fail} (exit {code})\n{out}")
    code, out = named_test(number, number, must_pass)
    if code != 0:
        raise RuntimeError(f"mutant {number} must still pass {must_pass} (exit {code})\n{out}")
    return f"mutant {number} rejected by {must_fail}"


with ThreadPoolExecutor(max_workers=3) as pool:
    jobs = [pool.submit(replay_control, n) for n in REPLAY] + [pool.submit(test_control, n) for n in TESTS]
    failures = []
    for job in jobs:
        try:
            print(job.result(), flush=True)
        except (RuntimeError, OSError, subprocess.TimeoutExpired) as err:
            failures.append(str(err))
if failures:
    sys.exit("\n".join(failures))
