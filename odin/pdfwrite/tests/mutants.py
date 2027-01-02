"""Negative controls of verify:pdf-write.

Usage: python -B mutants.py WORK_DIR

WORK_DIR holds `replay` (clean build) and the ITF traces written by
`quint test`. This script builds one test binary without a seed and one for
each test mutant, and selects tests from them at run time. A control counts
only when its build succeeds and the failure is the intended one: replay
mutants 1 and 2 are rejected by one named witness, with one Raven report at the
intended step and fields, and accept every other one with one success record, test mutants 3, 4 and 5 fail one named test while a
second named test still passes. The clean suite of the task cannot stand in for
the unseeded binary: it is built with other mode flags.

Before any build, the same controls run against a runner that only records
commands, to check what is built and selected and which results are refused.

A test mutant earns credit only when its one selected test fails in the row
that names it, on one of the assertions in ASSERTIONS, with no trap and no
memory report. A rejection names the status and the log of the run; it never
repeats output, which can hold bytes of a document. The log holds the combined
bytes as the process wrote them; only a decoded copy is judged. A timeout never
passes, whatever the output holds.
"""
import contextlib
import hashlib
import io
import json
import re
import subprocess
import sys
import tempfile
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

HERE = Path(__file__).resolve().parent
PACKAGE = HERE.parent
sys.path.insert(0, str(HERE.parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402
sys.path.append(str(HERE.parents[2] / "tests"))
from workflow_process import (  # noqa: E402
    ANY, ScriptedChild, failures_of, memory_fault, run_logged, source_line)
sys.path.append(str(HERE.parents[2] / "tests" / "web_editor"))
from judgments import (  # noqa: E402
    diverged, failed_row, one_summary, replayed, scripted_report)

TIMEOUT = 1800
WORKERS = 2
WITNESSES = [
    "one_file_run", "three_parts_run", "part_failure_run", "short_batch_run", "collision_run",
    "residue_run", "late_report_run", "unconfirmed_run", "too_many_run",
]
# mutant -> (witness it must reject, row and action of the first divergence, the
# (field, expected, actual) that publish.qnt derives there)
REPLAY = {
    1: ("short_batch_run", 3, "Seal", (("phase", "Failed", "Sealed"), ("err", "Short_Batch", "None"))),
    2: ("collision_run", 4, "Commit", (("phase", "Failed", "Committed"), ("err", "Collision", "None"))),
}
DRIVER = "pdfwrite-publish"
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
CLEAN = ("test_aes128_string_opens_with_new_number", "test_list_grammar", "test_merge_order",
         "test_removed_page_is_not_reachable", "test_xref_offsets_name_their_objects")


def execute(command, popen=subprocess.Popen):
    """Runs one command with both streams in one log of its own beside its
    binary. Gives (exit status, the output decoded from a copy of those bytes); a
    wrong key prints bytes that are no text. A command that timed out or gave no
    status raises with its status and log, after it is reaped."""
    command = [str(c) for c in command]
    log = log_path(command)
    done = run_logged(log.name, command, log, expect=ANY, timeout=TIMEOUT, popen=popen, quiet=True)
    if done.interrupt is not None:
        raise done.interrupt
    if done.timed_out or done.returncode is None:
        raise RuntimeError(f"{done.status}; see {log}")
    return done.returncode, done.text


def log_path(command):
    built = next((part.removeprefix("-out:") for part in command if part.startswith("-out:")), None)
    if built:
        return Path(f"{built}.build.log")
    tag = hashlib.sha256("\0".join(command[1:]).encode()).hexdigest()[:12]
    return Path(f"{command[0]}.{tag}.log")


def build(run, what, command):
    code, _ = run(command)
    if code != 0:
        raise RuntimeError(f"{what} does not build (exit {code}); see {log_path([str(c) for c in command])}")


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
        ok = ok and code == 1 and failed_row(out, full[0]) and broke(seed, names[0], out)
    else:
        ok = ok and code == 0
    if not ok:
        raise RuntimeError(f"{binary.name}: {names} must {'fail' if fails else 'pass'} (exit {code}); "
                           f"see {log_path(command)}")


def accepts(run, command):
    """Runs one replay of one trace. It passes only with exit 0 and the one
    success record of the driver."""
    code, out = run(command)
    return code, code == 0 and replayed(out, DRIVER, 1)


def clean_control(run, work):
    selected(run, build_tests(run, work, 0), CLEAN)
    return f"{len(CLEAN)} tests pass without a seed"


def replay_control(run, work, traces, number):
    target, step, action, fields = REPLAY[number]
    binary = work / f"replay-mutant-{number}"
    build(run, f"mutant {number}", [
        "odin", "build", PACKAGE / "replay", *check_modes.plain(), "-vet", "-vet-packages:main,pdfwrite",
        f"-define:PDF_WRITE_MUTANT={number}", f"-out:{binary}"])
    for name, path in traces.items():
        command = [str(binary), str(path)]
        if name == target:
            code, out = run(command)
            if code != 1 or not diverged(out, command[0], command[1], step, action, "STATE_MISMATCH", fields):
                raise RuntimeError(f"mutant {number} must diverge at step {step} {action} of {name} "
                                   f"(exit {code}); see {log_path(command)}")
        else:
            code, passed = accepts(run, command)
            if not passed:
                raise RuntimeError(f"mutant {number} must still pass {name} (exit {code}); see {log_path(command)}")
    return f"mutant {number} rejected on {target} at {action}"


def test_control(run, work, number):
    must_fail, must_pass = TESTS[number]
    binary = build_tests(run, work, number)
    selected(run, binary, [must_fail], number)
    selected(run, binary, [must_pass])
    return f"mutant {number} rejected by {must_fail}"


def controls(run, work, traces):
    """Every control, at most two at a time. Returns messages and failures."""
    require(tuple(sorted({name for pair in TESTS.values() for name in pair})) == CLEAN,
            "the seeded tests differ from the clean selection")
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
    companion. `pick` chooses the mapped assertion that a seed prints. A fault
    of REPORT_FAULTS changes the report of a targeted replay, one of
    SUCCESS_FAULTS every success record of a replay."""

    def __init__(self, traces, seeded_tests, fault=None, where=None, pick=0):
        self.seeded_tests = seeded_tests
        self.traces, self.fault, self.where, self.pick, self.commands = traces, fault, where, pick, []

    def __call__(self, command):
        command = [str(c) for c in command]
        self.commands.append(command)
        if command[0] == "odin":
            return 0, ""
        name = Path(command[0]).name
        if name.startswith("replay"):
            return self.replay(command, name)
        number = int(name.rsplit("-", 1)[1])
        tests = [part.removeprefix("pdfwrite.") for part in command[1].removeprefix("-tests:").split(",")]
        fails = number in self.seeded_tests and tests == [self.seeded_tests[number][0]]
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

    def replay(self, command, name):
        if name.startswith("replay-mutant-"):
            target, step, action, fields = REPLAY[int(name.rsplit("-", 1)[1])]
            if command[1] == str(self.traces[target]):
                runner, path, kind, code = command[0], command[1], "STATE_MISMATCH", 1
                if self.fault == "r-path":
                    path += ".old"
                if self.fault == "r-step":
                    step -= 1
                if self.fault == "r-field":
                    fields = fields[:1]
                if self.fault == "r-kind":
                    kind = "ACTION_REJECTED"
                if self.fault == "r-exit":
                    code = -9
                out = scripted_report(runner, path, step, action, kind, fields)
                if self.fault == "r-quoted":
                    out = "[INFO ] --- saw " + out
                return code, out
        code, out = 0, f"Replayed 1 traces ({DRIVER}) leaks=0 bad_frees=0\n"
        if self.fault == "s-empty":
            out = ""
        if self.fault == "s-driver":
            out = out.replace(DRIVER, "anydoc")
        if self.fault == "s-count":
            out = out.replace(" 1 traces", " 2 traces")
        if self.fault == "s-second":
            out += out
        if self.fault == "s-exit":
            code = 1
        return code, out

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


REPORT_FAULTS = ("r-path", "r-step", "r-field", "r-kind", "r-exit", "r-quoted")
SUCCESS_FAULTS = ("s-empty", "s-driver", "s-count", "s-second", "s-exit")


def require(cond, what):
    if not cond:
        sys.exit(f"mutant control of the controls: {what}")


def clean_replay(run, work, traces):
    """The unseeded replay accepts every witness."""
    for name, path in traces.items():
        command = [str(work / "replay"), str(path)]
        code, passed = accepts(run, command)
        if not passed:
            raise RuntimeError(f"the clean replay must accept {name} (exit {code}); see {log_path(command)}")


def check_execute(work):
    """One launch keeps its bytes and its status apart: a normal, a failed and a
    timed-out child that writes no UTF-8, CRLF and a cut line. Nothing runs."""
    said, late = b"Finished 1 test in 1ms. The test was successful.\r\n\xff\xfe par", b"tial"
    text = "Finished 1 test in 1ms. The test was successful.\r\n\ufffd\ufffd partial"
    evidence = Path(tempfile.mkdtemp(prefix="evidence.", dir=work))
    logs = []
    for name, waits, status in (("normal", (0,), "exit 0"), ("nonzero", (3,), "exit 3"),
                                ("timeout", (None, 0), f"exit 0, timeout after {TIMEOUT} s")):
        command = [str(evidence / name), "-tests:pdfwrite.x"]
        child = ScriptedChild(said, waits, late)
        log = log_path(command)
        logs.append(log)
        with contextlib.redirect_stdout(io.StringIO()):
            try:
                result, error = execute(command, popen=child), None
            except RuntimeError as caught:
                result, error = None, str(caught)
        if name == "timeout":
            require(result is None and child.kills == 1 and error == f"{status}; see {log}",
                    f"a timeout after a valid line was judged: {result} {error}")
        else:
            require(result == (waits[0], text) and child.kills == 0, f"a {name} launch gave {result} {error}")
        head = ("$ " + " ".join(command) + "\n").encode()
        require(log.read_bytes() == head + said + late + f"\n[{status}]\n".encode(), f"the {name} log differs")
    require(len(set(logs)) == 3, "launches share a log")


def check_errors(work):
    """A refused build or replay names its status and log and repeats no output."""
    def noisy(command):
        return 2, "DOCUMENT-BYTES"

    traces = {name: work / f"{name}.itf.json" for name in WITNESSES}
    for what, job, log in (
            ("a build", lambda: build(noisy, "mutant", ["odin", "build", *check_modes.plain(), f"-out:{work}/x"]),
             f"{work}/x.build.log"),
            ("a seeded replay", lambda: replay_control(
                lambda command: (0, "") if command[0] == "odin" else noisy(command), work, traces, 1),
             str(work / "replay-mutant-1.")),
            ("a clean replay", lambda: clean_replay(noisy, work, traces), str(work / "replay."))):
        try:
            job()
        except RuntimeError as error:
            said = str(error)
            require("exit 2" in said and log in said and "DOCUMENT-BYTES" not in said, f"{what} reported {said}")
        else:
            require(False, f"{what} with exit 2 was accepted")


def chosen_names(command):
    """The test names of a launch that has exactly one nonempty selector beside
    its binary, else None."""
    if len(command) != 2 or not command[1].startswith("-tests:"):
        return None
    names = command[1].removeprefix("-tests:").split(",")
    return names if all(names) else None


def clean_selection(commands):
    """Whether the unseeded binary ran once, and then exactly every test that any
    seeded binary runs, each once. CLEAN is not consulted."""
    chosen = [chosen_names(c) for c in commands if Path(c[0]).name == "test-0"]
    wanted = sorted({f"pdfwrite.{name}" for pair in TESTS.values() for name in pair})
    return len(chosen) == 1 and chosen[0] is not None and sorted(chosen[0]) == wanted


def seeded_selection(commands, number):
    """Whether the binary of this seed ran twice, each time with one selector
    and no other argument, for one test of its pair."""
    chosen = sorted(c[1:] for c in commands if Path(c[0]).name == f"test-{number}")
    return chosen == sorted([f"-tests:pdfwrite.{name}"] for name in TESTS[number])


def check_clean_selection(commands):
    """The judgment on the recorded command of the unseeded binary, changed."""
    command = next(c for c in commands if Path(c[0]).name == "test-0")
    binary, selector = command
    names = selector.removeprefix("-tests:").split(",")

    def chosen(changed):
        return [binary, "-tests:" + ",".join(changed)]

    for what, changed, accepted in (
            ("in another order", chosen(names[::-1]), True),
            ("with another test", chosen(["pdfwrite.test_reference_closure", *names[1:]]), False),
            ("with a duplicate", chosen([*names, names[0]]), False),
            ("with a duplicate for a name", chosen([names[0], *names[:-1]]), False),
            ("with another package", chosen(["pdfcli." + names[0].removeprefix("pdfwrite."), *names[1:]]), False),
            ("with a name missing", chosen(names[1:]), False),
            ("without its flag", [binary, ",".join(names)], False),
            ("without an argument", [binary], False),
            ("with an empty name", chosen([*names, ""]), False),
            ("with a second selector", [*command, "-tests:pdfwrite.test_reference_closure"], False)):
        require(clean_selection([changed]) == accepted, f"a clean selection {what} was judged wrong")


def check_seeded_selection(commands):
    """The judgment on the two recorded commands of one seed, changed."""
    number = min(TESTS)
    pair = [c for c in commands if Path(c[0]).name == f"test-{number}"]
    require(seeded_selection(pair[::-1], number), "the reordered pair of a seed was refused")
    binary, selector = pair[0]
    for what, changed in (
            ("without its flag", [binary, selector.removeprefix("-tests:")]),
            ("without an argument", [binary]),
            ("with an empty name", [binary, selector + ","]),
            ("with a second selector", [binary, selector, "-tests:pdfwrite.test_reference_closure"])):
        require(not seeded_selection([changed, pair[1]], number), f"a seeded run {what} was accepted")


def expected_builds(work):
    """The six builds, spelled a second time: source, kind, seed, mode, flags and
    output of each."""
    builds = [["odin", "build", str(PACKAGE), "-build-mode:test", *check_modes.plain(), "-vet",
               f"-define:PDF_WRITE_MUTANT={seed}", "-define:ODIN_TEST_THREADS=1",
               "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", f"-out:{work}/test-{seed}"]
              for seed in (0, 3, 4, 5)]
    builds += [["odin", "build", str(PACKAGE / "replay"), *check_modes.plain(), "-vet", "-vet-packages:main,pdfwrite",
                f"-define:PDF_WRITE_MUTANT={seed}", f"-out:{work}/replay-mutant-{seed}"]
               for seed in (1, 2)]
    return builds


def built_and_launched(commands, work, traces):
    """Whether exactly the expected builds ran, in any order, exactly their
    outputs were launched, and each replay mutant replayed each witness once."""
    builds = [c for c in commands if c[0] == "odin"]
    runs = [c for c in commands if c[0] != "odin"]
    if sorted(builds) != sorted(expected_builds(work)):
        return False
    outputs = {part.removeprefix("-out:") for c in builds for part in c if part.startswith("-out:")}
    if {c[0] for c in runs} != outputs:
        return False
    each = sorted([str(path)] for path in traces.values())
    return all(sorted(c[1:] for c in runs if c[0] == f"{work}/replay-mutant-{seed}") == each for seed in REPLAY)


def check_builds(commands, work, traces):
    """The judgment on the recorded commands, changed one way at a time."""
    require(built_and_launched(commands, work, traces), f"the builds or launches differ: {commands}")
    builds = [c for c in commands if c[0] == "odin"]
    runs = [c for c in commands if c[0] != "odin"]
    require(built_and_launched(builds[::-1] + runs, work, traces), "builds in another order were refused")

    def output(seed):
        return next(c for c in builds if c[-1] == f"-out:{work}/test-{seed}")

    def replaced(old, new):
        return [new if c is old else c for c in commands]

    third, fourth = output(3), output(4)
    swapped = {id(third): [*third[:-1], fourth[-1]], id(fourth): [*fourth[:-1], third[-1]]}
    replay = next(c for c in builds if c[2] == str(PACKAGE / "replay"))
    unseeded = ["odin", "build", str(PACKAGE), "-build-mode:test", *check_modes.plain(), f"-out:{work}/test-9"]
    for what, changed in (
            ("swapped outputs", [swapped.get(id(c), c) for c in commands]),
            ("another replay package", replaced(replay, [*replay[:2], str(PACKAGE), *replay[3:]])),
            ("no memory flag", replaced(third, [p for p in third if "BAD_MEMORY" not in p])),
            ("an added build without a seed", [*commands, unseeded])):
        require(not built_and_launched(changed, work, traces), f"builds with {what} were accepted")


@fault_controls.rehearsal
def check_controls(work):
    check_execute(work)
    check_errors(work)
    traces = {name: work / f"{name}.itf.json" for name in WITNESSES}
    good = Recorder(traces, TESTS)
    messages, failures = controls(good, work, traces)
    require(not failures and len(messages) == 6, f"correct binaries were refused: {failures}")
    check_builds(good.commands, work, traces)
    runs = [c for c in good.commands if Path(c[0]).name.startswith("test-")]
    require(clean_selection(runs), f"every seeded test once without a seed: {runs}")
    check_clean_selection(runs)
    for number in TESTS:
        require(seeded_selection(runs, number), f"mutant {number} selected {runs}")
    check_seeded_selection(runs)
    clean_replay(good, work, traces)
    # Another report, or a success that is not one whole record, earns nothing.
    for fault in REPORT_FAULTS + SUCCESS_FAULTS:
        messages, refused = controls(Recorder(traces, TESTS, fault), work, traces)
        require(len(refused) == len(REPLAY) and len(messages) == 6 - len(REPLAY),
                f"a {fault} replay was accepted: {refused}")
    for fault in SUCCESS_FAULTS:
        try:
            clean_replay(Recorder(traces, TESTS, fault), work, traces)
        except RuntimeError:
            continue
        require(False, f"a clean replay with {fault} was accepted")
    # Each mapped assertion alone, and all of them together, earn the credit.
    for fault, pick in (("all", 0), (None, 1)):
        messages, refused = controls(Recorder(traces, TESTS, fault, pick=pick), work, traces)
        require(not refused and len(messages) == 6, f"mapped assertions were refused: {refused}")
    for fault in ("zero", "wrong", "incomplete", "timeout", "summary", "setup", "cascade", "memory", "trap"):
        _, refused = controls(Recorder(traces, TESTS, fault), work, traces)
        require(len(refused) >= len(TESTS), f"a {fault} result was accepted: {refused}")
    # The expected name in a diagnostic, beside the right and the wrong row.
    messages, refused = controls(Recorder(traces, TESTS, "named"), work, traces)
    require(not refused and len(messages) == 6, f"a named diagnostic was refused: {refused}")
    messages, refused = controls(Recorder(traces, TESTS, "named-wrong"), work, traces)
    require([r.split(":")[0] for r in refused] == [f"test-{n}" for n in TESTS] and len(messages) == 3,
            f"a wrong failure row was accepted for the name in a diagnostic: {refused}")
    # A second count before or after the summary and the opposite verdict, on
    # one path at a time.
    for where, runs in (("clean", 1), ("fails", len(TESTS)), ("passes", len(TESTS))):
        for fault in ("second", "trailing", "opposite"):
            _, refused = controls(Recorder(traces, TESTS, fault, where), work, traces)
            require(len(refused) == runs, f"a {fault} on the {where} run was accepted: {refused}")


def main(argv):
    if len(argv) != 2:
        sys.exit("usage: mutants.py WORK_DIR")
    work = Path(argv[1]).resolve()
    faults = fault_controls.wanted("verify:pdf-write", [
        (f"PDF_WRITE_MUTANT={number}", "odin/pdfwrite/limits.odin", "#config(PDF_WRITE_MUTANT,")
        for number in TESTS
    ])
    check_controls(work)
    traces = {}
    for name in WITNESSES:
        path = work / f"{name}.itf.json"
        if not path.is_file() or path.stat().st_size == 0:
            sys.exit(f"missing witness trace {name}")
        if len(json.loads(path.read_text()).get("states", [])) < 2:
            sys.exit(f"witness {name} has no steps")
        traces[name] = path
    try:
        clean_replay(execute, work, traces)
    except (RuntimeError, OSError) as error:
        sys.exit(str(error))
    if not faults:
        return
    messages, failures = controls(execute, work, traces)
    for message in messages:
        print(message, flush=True)
    if failures:
        sys.exit("\n".join(failures))


if __name__ == "__main__":
    main(sys.argv)
