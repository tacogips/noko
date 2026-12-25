"""Negative controls of verify:pdf-write.

Usage: python -B mutants.py WORK_DIR

WORK_DIR holds `replay` (clean build) and the ITF traces written by
`quint test`. This script builds one test binary without a seed and one for
each test mutant, and selects tests from them at run time. A control counts
only when its build succeeds and the failure is the intended one: replay
mutants 1 and 2 are rejected by one named witness at the intended step and
accept every other one, test mutants 3, 4 and 5 fail one named test while a
second named test still passes. The clean suite of the task cannot stand in for
the unseeded binary: it is built with other mode flags.

Before any build, the same controls run against a runner that only records
commands, to check what is built and selected and which results are refused.
"""
import json
import re
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

HERE = Path(__file__).resolve().parent
PACKAGE = HERE.parent
sys.path.insert(0, str(HERE.parents[2] / "scripts"))
import check_modes  # noqa: E402

TIMEOUT = 1800
WORKERS = 2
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
# Each test that a seeded binary runs passes without a seed, checked once.
CLEAN = sorted({name for pair in TESTS.values() for name in pair})


def execute(command):
    result = subprocess.run([str(c) for c in command], text=True, capture_output=True, timeout=TIMEOUT)
    return result.returncode, result.stdout + result.stderr


def build(run, what, command):
    code, out = run(command)
    if code != 0:
        raise RuntimeError(f"{what} does not build (exit {code})\n{out}")


def build_tests(run, work, number):
    binary = work / f"test-{number}"
    build(run, f"test binary {number}", [
        "odin", "build", PACKAGE, "-build-mode:test", *check_modes.plain(), "-vet",
        f"-define:PDF_WRITE_MUTANT={number}", "-define:ODIN_TEST_THREADS=1",
        "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", f"-out:{binary}"])
    return binary


def selected(run, binary, names, fails):
    """Runs exactly the named tests, which all pass or, with fails, all fail."""
    code, out = run([binary, "-tests:" + ",".join(f"pdfwrite.{name}" for name in names)])
    ran = re.search(r"Finished (\d+) tests? in ", out)
    if not ran or int(ran.group(1)) != len(names):
        raise RuntimeError(f"{binary.name} did not finish {len(names)} tests (exit {code})\n{out}")
    if fails:
        ok = code == 1 and "failed." in out and all(f"pdfwrite.{name}" in out for name in names)
    else:
        ok = code == 0 and "successful." in out
    if not ok:
        raise RuntimeError(f"{binary.name}: {names} must {'fail' if fails else 'pass'} (exit {code})\n{out}")


def clean_control(run, work):
    selected(run, build_tests(run, work, 0), CLEAN, False)
    return f"{len(CLEAN)} tests pass without a seed"


def replay_control(run, work, traces, number):
    target, action = REPLAY[number]
    binary = work / f"replay-mutant-{number}"
    build(run, f"mutant {number}", [
        "odin", "build", PACKAGE / "replay", *check_modes.plain(), "-vet", "-vet-packages:main,pdfwrite",
        f"-define:PDF_WRITE_MUTANT={number}", f"-out:{binary}"])
    for name, path in traces.items():
        code, out = run([binary, path])
        if name == target:
            if code != 1 or f"action {action} kind STATE_MISMATCH" not in out:
                raise RuntimeError(f"mutant {number} must diverge at {action} of {name} (exit {code})\n{out}")
        elif code != 0:
            raise RuntimeError(f"mutant {number} must still pass {name} (exit {code})\n{out}")
    return f"mutant {number} rejected on {target} at {action}"


def test_control(run, work, number):
    must_fail, must_pass = TESTS[number]
    binary = build_tests(run, work, number)
    selected(run, binary, [must_fail], True)
    selected(run, binary, [must_pass], False)
    return f"mutant {number} rejected by {must_fail}"


def controls(run, work, traces):
    """Every control, at most two at a time. Returns messages and failures."""
    messages, failures = [], []
    with ThreadPoolExecutor(max_workers=WORKERS) as pool:
        jobs = [pool.submit(clean_control, run, work)]
        jobs += [pool.submit(replay_control, run, work, traces, n) for n in REPLAY]
        jobs += [pool.submit(test_control, run, work, n) for n in TESTS]
        for job in jobs:
            try:
                messages.append(job.result())
            except (RuntimeError, OSError, subprocess.TimeoutExpired) as err:
                failures.append(str(err))
    return messages, failures


class Recorder:
    """A runner that compiles nothing. It records each command and answers as
    correct binaries would, except for the one fault it is given."""

    def __init__(self, traces, fault=None):
        self.traces, self.fault, self.commands = traces, fault, []

    def __call__(self, command):
        command = [str(c) for c in command]
        self.commands.append(command)
        if command[0] == "odin":
            return 0, ""
        name = Path(command[0]).name
        if name.startswith("replay-mutant-"):
            target, action = REPLAY[int(name.rsplit("-", 1)[1])]
            if command[1] == str(self.traces[target]):
                return 1, f"action {action} kind STATE_MISMATCH\n"
            return 0, ""
        number = int(name.rsplit("-", 1)[1])
        tests = [part.removeprefix("pdfwrite.") for part in command[1].removeprefix("-tests:").split(",")]
        fails = number in TESTS and tests == [TESTS[number][0]]
        if self.fault == "timeout" and fails:
            raise subprocess.TimeoutExpired(command, TIMEOUT)
        if self.fault == "incomplete" and fails:
            return 1, f"pdfwrite.{tests[0]} trapped\n"
        ran = 0 if self.fault == "zero" else len(tests)
        out = f"Finished {ran} test{'' if ran == 1 else 's'} in 1ms. "
        if fails:
            other = "pdfwrite.test_other" if self.fault == "wrong" else f"pdfwrite.{tests[0]}"
            return 1, f"{out}The test failed.\n - {other}\n"
        return 0, out + "All tests were successful.\n"


def require(cond, what):
    if not cond:
        sys.exit(f"mutant control of the controls: {what}")


def check_controls(work):
    traces = {name: work / f"{name}.itf.json" for name in WITNESSES}
    good = Recorder(traces)
    messages, failures = controls(good, work, traces)
    require(not failures and len(messages) == 6, f"correct binaries were refused: {failures}")
    builds = [c for c in good.commands if c[0] == "odin"]
    seeds = sorted((c[2] == str(PACKAGE), d.split("=")[1]) for c in builds for d in c
                   if d.startswith("-define:PDF_WRITE_MUTANT="))
    require(seeds == [(False, "1"), (False, "2"), (True, "0"), (True, "3"), (True, "4"), (True, "5")],
            f"one build for each configuration: {seeds}")
    runs = [c for c in good.commands if Path(c[0]).name.startswith("test-")]
    clean = [c[1].removeprefix("-tests:").split(",") for c in runs if Path(c[0]).name == "test-0"]
    require(len(clean) == 1 and len(set(clean[0])) == len(clean[0]) == 5, f"five clean names once: {clean}")
    for number, (must_fail, must_pass) in TESTS.items():
        chosen = sorted(c[1] for c in runs if Path(c[0]).name == f"test-{number}")
        require(chosen == sorted([f"-tests:pdfwrite.{must_fail}", f"-tests:pdfwrite.{must_pass}"]),
                f"mutant {number} selected {chosen}")
    for fault in ("zero", "wrong", "incomplete", "timeout"):
        _, refused = controls(Recorder(traces, fault), work, traces)
        require(len(refused) >= len(TESTS), f"a {fault} result was accepted: {refused}")


def main(argv):
    if len(argv) != 2:
        sys.exit("usage: mutants.py WORK_DIR")
    work = Path(argv[1]).resolve()
    check_controls(work)
    traces = {}
    for name in WITNESSES:
        path = work / f"{name}.itf.json"
        if not path.is_file() or path.stat().st_size == 0:
            sys.exit(f"missing witness trace {name}")
        if len(json.loads(path.read_text()).get("states", [])) < 2:
            sys.exit(f"witness {name} has no steps")
        traces[name] = path
    for name, path in traces.items():
        code, out = execute([work / "replay", path])
        if code != 0:
            sys.exit(f"the clean replay must accept {name} (exit {code})\n{out}")
    messages, failures = controls(execute, work, traces)
    for message in messages:
        print(message, flush=True)
    if failures:
        sys.exit("\n".join(failures))


if __name__ == "__main__":
    main(sys.argv)
