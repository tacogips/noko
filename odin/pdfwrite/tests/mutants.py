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

A test mutant earns credit only when its one selected test fails in the row
that names it, on one of the assertions in ASSERTIONS, with no trap and no
memory report. A rejection names the log of the run; it never repeats output,
which can hold bytes of a document.
"""
import hashlib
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
sys.path.append(str(HERE.parents[2] / "tests"))
from workflow_process import failures_of, memory_fault, source_line  # noqa: E402
sys.path.append(str(HERE.parents[2] / "tests" / "web_editor"))
from judgments import ANSI, one_summary  # noqa: E402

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
# mutant -> the test file and the assertions of the failed test, each as
# (statement, message). At least one of them must fail.
ASSERTIONS = {
    # The removed page is written again through the kept page's private entry.
    3: ("subset_test.odin", (
        ("testing.expect(t, !has(data, needle), needle)", "REMOVED-CONTENT"),
        ('testing.expect(t, strings.contains(object_text(data, 3), "/PieceInfo << /Ref null >>"))',
         re.escape('expected strings.contains(object_text(data, 3), "/PieceInfo << /Ref null >>") to be true')))),
    # Every offset is one past its object, so no lookup finds one.
    4: ("emit_test.odin", (
        ('testing.expectf(t, object_text(out.buf[:], num) != "", "object %d", num)', "object [1-9][0-9]*"),)),
    # The wrong object key leaves no plain text and no padding.
    5: ("crypt_test.odin", (
        ('testing.expect_value(t, string(plain[:13]), "SECRET-STRING")',
         re.escape("expected string(plain[:13]) to be SECRET-STRING, got") + ".*"),
        ('testing.expect_value(t, string(plain[13:]), "\\x03\\x03\\x03")',
         re.escape("expected string(plain[13:]) to be \x03\x03\x03, got") + ".*"))),
}
# Each test that a seeded binary runs passes without a seed, checked once.
CLEAN = sorted({name for pair in TESTS.values() for name in pair})


def execute(command):
    """Runs one command and keeps its whole output in a log beside its binary.
    A wrong key prints bytes that are no text."""
    command = [str(c) for c in command]
    result = subprocess.run(command, text=True, errors="replace", capture_output=True, timeout=TIMEOUT)
    out = result.stdout + result.stderr
    log_path(command).write_text(out)
    return result.returncode, out


def log_path(command):
    built = next((part.removeprefix("-out:") for part in command if part.startswith("-out:")), None)
    if built:
        return Path(f"{built}.build.log")
    tag = hashlib.sha256("\0".join(command[1:]).encode()).hexdigest()[:12]
    return Path(f"{command[0]}.{tag}.log")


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


def setup_lines(file, test):
    """The lines that open the session and accept the write. A failure there
    empties the output, so what fails after it proves nothing about the seed."""
    text = '{one_page("content")}' if test == "test_xref_offsets_name_their_objects" else "{input}"
    return [source_line(PACKAGE / file, test, statement) for statement in
            (f"testing.expect(t, session_open(&s, {text}) == nil)", "testing.expect(t, f == nil)")]


def broke(seed, test, out):
    """One of the mapped assertions of this seed failed in its test, after a
    session and a write that succeeded."""
    file, expected = ASSERTIONS[seed]
    records = failures_of(out)
    if any(at == file and number in setup_lines(file, test) for at, number, _ in records):
        return False
    for statement, message in expected:
        line = source_line(PACKAGE / file, test, statement)
        if any(at == file and number == line and re.fullmatch(message, found, re.S)
               for at, number, found in records):
            return True
    return False


def selected(run, binary, names, seed=None):
    """Runs exactly the named tests, which all pass. With a seed, `names` is the
    one test that the seed must break."""
    full = [f"pdfwrite.{name}" for name in names]
    command = [str(binary), "-tests:" + ",".join(full)]
    code, out = run(command)
    fails = seed is not None
    ok = one_summary(out, len(names), failed=fails) and not memory_fault(out) and "trapped" not in out
    if fails:
        rows = re.findall(r"(?m)^ - (\S+)", ANSI.sub("", out))
        ok = ok and code == 1 and rows == full and broke(seed, names[0], out)
    else:
        ok = ok and code == 0
    if not ok:
        raise RuntimeError(f"{binary.name}: {names} must {'fail' if fails else 'pass'} (exit {code}); "
                           f"see {log_path(command)}")


def clean_control(run, work):
    selected(run, build_tests(run, work, 0), CLEAN)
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
    selected(run, binary, [must_fail], number)
    selected(run, binary, [must_pass])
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
    correct binaries would, except for the one fault it is given. `where` limits
    a fault of the summary to the clean run, the failing run or the passing
    companion. `pick` chooses the mapped assertion that a seed prints."""

    def __init__(self, traces, fault=None, where=None, pick=0):
        self.traces, self.fault, self.where, self.pick, self.commands = traces, fault, where, pick, []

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
        here = self.where == ("fails" if fails else "clean" if number == 0 else "passes")
        out = f"Finished {ran} test{'' if ran == 1 else 's'} in 1ms. "
        if here and self.fault == "second":
            out = "Finished 9 tests in 1ms. All tests were successful.\n" + out
        passed = ("The test was" if len(tests) == 1 else "All tests were") + " successful.\n"
        failed = "The test failed.\n" if len(tests) == 1 else "All tests failed.\n"
        if here and self.fault == "opposite":
            passed, failed = failed, passed
        if not fails:
            code, text = 0, out + passed
        else:
            row = "pdfwrite.test_other" if self.fault in ("wrong", "named-wrong") else f"pdfwrite.{tests[0]}"
            # A diagnostic that names the expected test is no failure row.
            named = self.fault in ("named", "named-wrong")
            note = f"[INFO ] --- selected pdfwrite.{tests[0]}\n" if named else ""
            code, text = 1, f"{note}{self.records(number, tests[0])}{out}{failed} - {row}    \t\n"
        if here and self.fault == "trailing":
            # A second count cut short, after everything that a clean run prints.
            text += "Finished 9 tests"
        return code, text

    def records(self, seed, test):
        """The error records of one failed test."""
        if self.fault == "summary":
            return ""
        file, expected = ASSERTIONS[seed]
        chosen = expected if self.fault == "all" else (expected[self.pick % len(expected)],)
        out = ""
        for statement, _ in chosen:
            line = setup_lines(file, test)[self.pick % 2] if self.fault == "setup" else source_line(
                PACKAGE / file, test, statement)
            out += f"[ERROR] --- [2000-01-01 00:00:00] [{file}:{line}:{test}()] {SAMPLES[statement]}\n"
        if self.fault == "cascade":
            # A refused write beside the assertion that it breaks.
            out = f"[ERROR] --- [2000-01-01 00:00:00] [{file}:{setup_lines(file, test)[1]}:{test}()] setup\n" + out
        if self.fault == "memory":
            out += (f"[ERROR] --- [runner.odin:1:x()] Memory failure in `pdfwrite.{test}` "
                    "with 1 leak and 0 bad frees.\n")
        if self.fault == "trap":
            out += f"Test #0 pdfwrite.{test} trapped, which ends the test run.\n"
        return out


# What a mutant prints for each mapped assertion, spelled a second time.
SAMPLES = {
    "testing.expect(t, !has(data, needle), needle)": "REMOVED-CONTENT",
    'testing.expect(t, strings.contains(object_text(data, 3), "/PieceInfo << /Ref null >>"))':
        'expected strings.contains(object_text(data, 3), "/PieceInfo << /Ref null >>") to be true',
    'testing.expectf(t, object_text(out.buf[:], num) != "", "object %d", num)': "object 1",
    'testing.expect_value(t, string(plain[:13]), "SECRET-STRING")':
        "expected string(plain[:13]) to be SECRET-STRING, got \ufffd\x01q",
    'testing.expect_value(t, string(plain[13:]), "\\x03\\x03\\x03")':
        "expected string(plain[13:]) to be \x03\x03\x03, got \ufffd",
}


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
    # Each mapped assertion alone, and all of them together, earn the credit.
    for fault, pick in (("all", 0), (None, 1)):
        messages, refused = controls(Recorder(traces, fault, pick=pick), work, traces)
        require(not refused and len(messages) == 6, f"mapped assertions were refused: {refused}")
    for fault in ("zero", "wrong", "incomplete", "timeout", "summary", "setup", "cascade", "memory", "trap"):
        _, refused = controls(Recorder(traces, fault), work, traces)
        require(len(refused) >= len(TESTS), f"a {fault} result was accepted: {refused}")
    # The expected name in a diagnostic, beside the right and the wrong row.
    messages, refused = controls(Recorder(traces, "named"), work, traces)
    require(not refused and len(messages) == 6, f"a named diagnostic was refused: {refused}")
    messages, refused = controls(Recorder(traces, "named-wrong"), work, traces)
    require([r.split(":")[0] for r in refused] == [f"test-{n}" for n in TESTS] and len(messages) == 3,
            f"a wrong failure row was accepted for the name in a diagnostic: {refused}")
    # A second count before or after the summary and the opposite verdict, on
    # one path at a time.
    for where, runs in (("clean", 1), ("fails", len(TESTS)), ("passes", len(TESTS))):
        for fault in ("second", "trailing", "opposite"):
            _, refused = controls(Recorder(traces, fault, where), work, traces)
            require(len(refused) == runs, f"a {fault} on the {where} run was accepted: {refused}")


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
