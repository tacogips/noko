"""Seeded defects of the Anydoc and Office gates, run with at most two jobs.

Each mutant is built once as a test binary, with fatal bad memory, and the build
must succeed. The mapped test is then selected at run time. A control counts only
when exactly that one test finished, its one failure row names it and the one
expectation mapped to the mutant failed: an error record whose own source field
names the test source line and whose whole message carries the compared values.
A compiler error, a timeout, a trap, a memory report, another test, another
expectation or a second count is refused. `check_controls` proves this against a
runner that only records commands.
"""
import re
import subprocess
import sys
import threading
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from typing import NamedTuple
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
sys.path.append(str(Path(__file__).resolve().parents[1]))
from workflow_process import RECORD  # noqa: E402
sys.path.append(str(Path(__file__).resolve().parents[1] / "web_editor"))
from judgments import failed_row, one_summary  # noqa: E402

WORKERS = 2
LIMIT = 1800
_ANSI = re.compile(r"\x1b\[[0-9;]*m")
_NOT_AN_EXPECTATION = re.compile(
    r"Memory failure|Signal caught|Test timed out|returned without|(?m:^Test #[0-9]+ \S+ trapped,)")
# An error record up to its message. The source field is the first one that names
# an Odin file, so a location quoted in the message of another record is no source.
_SOURCE = re.compile(r"\[ERROR\] --- (?:\[(?![^\]\n]*\.odin:)[^\]\n]*\] )*"
                     r"\[([A-Za-z0-9_]+\.odin):([0-9]+)(?::([^\]\n]*))?\] ")


class Expect(NamedTuple):
    """The one failure that proves a mutant was caught."""
    test: str           # the test selected at run time
    after: str | None   # a source line of that test that precedes `line`, when `line` repeats
    line: str           # the expectation, as written without indentation
    message: str        # pattern of its whole error message
    sample: str         # one message it matches, for `check_controls`


class Place(NamedTuple):
    test: str           # qualified name
    file: str
    line: int
    message: str
    sample: str


def test_count(package):
    """The tests that the test files of `package` declare."""
    return sum(len(re.findall(r"^@\(test\)", path.read_text(), re.M))
               for path in Path(package).glob("*_test.odin"))


def resolve(package, prefix, expect):
    """Finds the expectation in the current test sources; a moved or edited one is an error."""
    for source in sorted(Path(package).glob("*_test.odin")):
        lines = source.read_text().splitlines()
        header = re.compile(rf"^{re.escape(expect.test)} :: proc\b")
        start = next((i for i, text in enumerate(lines) if header.match(text)), None)
        if start is None:
            continue
        end = next((i for i in range(start + 1, len(lines)) if lines[i] == "}"), len(lines))
        wanted = expect.after
        for i in range(start + 1, end):
            if wanted is not None:
                if lines[i].strip() == wanted:
                    wanted = None
            elif lines[i].strip() == expect.line:
                return Place(f"{prefix}.{expect.test}", source.name, i + 1, expect.message, expect.sample)
        raise ValueError(f"seeded runner: {expect.test} has no expectation {expect.line!r}")
    raise ValueError(f"seeded runner: no test {expect.test} under {package}")


def launcher(evidence, cwd, steps=None):
    """Runs one command into its complete log. A None code is a timeout. `steps`
    gets one record for each command; the runs of a mutant are expected to fail."""
    lock = threading.Lock()

    def launch(name, argv):
        log = evidence / (name + ".log")
        with log.open("x") as output:
            try:
                code = subprocess.run([str(a) for a in argv], stdout=output, stderr=subprocess.STDOUT,
                                      timeout=LIMIT, cwd=cwd).returncode
            except subprocess.TimeoutExpired:
                code = None
        if steps is not None:
            with lock:
                steps.append({"name": name, "exit": code, "expected_failure": name.startswith("mutant-"),
                              "log": str(log.relative_to(cwd))})
        print(name, "exit", code, flush=True)
        return code, log.read_text(errors="replace")
    return launch


def expectation_failed(plain, place):
    """Whether one error record of `plain`, which holds no ANSI color, comes from
    the source line of `place` and its whole message matches."""
    procedure = place.test.rsplit(".", 1)[1] + "()"
    records = RECORD.split(plain)
    for record, following in zip(records, [*records[1:], ""]):
        at = _SOURCE.match(record)
        if not (at and (at[1], int(at[2])) == (place.file, place.line) and at[3] in (None, procedure)):
            continue
        said = record[at.end():]
        # The runner ends a record with one newline and writes one blank line
        # before the summary. Any other whitespace belongs to the message.
        if following.startswith("Finished "):
            said = said.removesuffix("\n")
        if re.fullmatch(place.message, said.removesuffix("\n"), re.S):
            return True
    return False


def judge(label, place, code, text):
    """Raises unless `text` is the intended failure of the one test of `place`."""
    plain = _ANSI.sub("", text)
    test = place.test

    def refuse(why):
        raise RuntimeError(f"control {label}: {why} (exit {code})\n{plain[-2000:]}")

    if code is None:
        refuse("timed out")
    if code != 1:
        refuse("the test run did not fail")
    if not one_summary(plain, 1, failed=True):
        refuse("did not finish exactly one failed test")
    if not failed_row(plain, test):
        refuse(f"the failure is not {test}")
    if _NOT_AN_EXPECTATION.search(plain):
        refuse("a memory report, a signal, a trap or a timeout")
    if not expectation_failed(plain, place):
        refuse(f"the expectation at {place.file}:{place.line} did not fail as mapped")


def control(launch, work, package, define, mutant, place):
    """Builds `package` with `define` set to `mutant`, then runs only its test."""
    binary = work / f"mutant-{mutant}"
    code, text = launch(f"build-{mutant}", [
        "odin", "build", package, "-build-mode:test", "-vet", check_modes.tool(), f"-define:{define}={mutant}",
        "-define:ODIN_TEST_THREADS=1", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
        "-define:ODIN_TEST_FANCY=false", f"-out:{binary}"])
    if code != 0:
        raise RuntimeError(f"control {mutant} does not build (exit {code})\n{text[-2000:]}")
    code, text = launch(f"mutant-{mutant}", [binary, f"-tests:{place.test}"])
    judge(mutant, place, code, text)


def controls(launch, work, package, define, prefix, table):
    """One job per entry of `table` (mutant -> Expect), at most WORKERS at once.
    Every job ends before the failures are raised together."""
    places = {mutant: resolve(package, prefix, expect) for mutant, expect in table.items()}
    failures = []
    with ThreadPoolExecutor(max_workers=WORKERS) as pool:
        jobs = [pool.submit(control, launch, work, package, define, mutant, place)
                for mutant, place in places.items()]
        for job in jobs:
            try:
                job.result()
            except (RuntimeError, OSError) as error:
                failures.append(str(error))
    if failures:
        raise RuntimeError("\n".join(failures))


# ---- private false copies of a Lean proof. `run(name, argv, expect=...)` judges
# the exit status and gives the output; no refusal repeats that output. ----

def rejected_proof(run, prover, directory, original, name, copy, text, lines, message):
    """`text`, a changed copy of `original`, is rejected with `message` as an
    error at one of its `lines`, by the ordinary exit of the prover."""
    if text == original:
        raise ValueError(f"{name}: the private copy is unchanged")
    path = directory / copy
    path.write_text(text)
    out = run(name, [*prover, path], expect=(1,))
    found = re.finditer(rf"(?m)^(?:.*/)?{re.escape(copy)}:([0-9]+):[0-9]+: error(?:\([^)\n]*\))?: {message}", out)
    if not any(int(at[1]) in lines for at in found):
        raise ValueError(f"{name}: rejected for another reason")


def false_example(run, prover, directory, original, name, copy, proposition):
    """A private copy that ends in a `decide` of the false `proposition`, which
    the prover refutes at that line."""
    example = f"example : {proposition} := by decide"
    false = original + "\n" + example + "\n"
    rejected_proof(run, prover, directory, original, name, copy, false,
                   {number for number, line in enumerate(false.split("\n"), 1) if line == example},
                   rf"Tactic `decide` proved that the proposition\n  {re.escape(proposition)}\nis false$")


def diagnostic(place, line=None, message=None):
    proc = place.test.rsplit(".", 1)[1]
    said = place.sample if message is None else message
    return f"[ERROR] --- [{place.file}:{line or place.line}:{proc}()] {said}\n"


class Recorder:
    """A launcher that compiles nothing. It answers as the correct mutant of
    `places` would, except for the one fault it is given. `borrow` names another
    mutant whose diagnostic is answered instead, and `said` is another message of
    the mapped expectation."""

    def __init__(self, places, fault=None, borrow=None, said=None):
        self.places, self.fault, self.borrow, self.said = places, fault, borrow, said
        self.commands, self.active, self.peak = [], 0, 0
        self.lock = threading.Lock()

    def __call__(self, name, argv):
        argv = [str(a) for a in argv]
        with self.lock:
            self.commands.append(argv)
            self.active += 1
            self.peak = max(self.peak, self.active)
        try:
            return self.answer(argv)
        finally:
            with self.lock:
                self.active -= 1

    def answer(self, argv):
        if argv[0] == "odin":
            if self.fault == "compile":
                return 1, "a_test.odin(3:1) Error: undeclared name; the test boundary_vectors\n"
            return 0, ""
        mutant = Path(argv[0]).name.removeprefix("mutant-")
        place = self.places[mutant]
        test = argv[1].removeprefix("-tests:")
        where = diagnostic(self.places[self.borrow or mutant], message=self.said)
        if self.fault == "timeout":
            return None, ""
        if self.fault == "unfinished":
            return 1, f"Test #0 {test} trapped, which ends the test run.\n{where}"
        reason = place.sample.splitlines()[0]
        if self.fault == "other":
            test += "_other"
        if self.fault == "memory":
            reason = "Memory failure in `p.subject` with 1 leak and 0 bad frees."
            where += f"[ERROR] --- [runner.odin:354:run_test_task()] {reason}\n"
        if self.fault == "assertion":
            # An assert in production code, not an expectation of the test.
            where = "[ERROR] --- [office.odin:9:convert()] runtime assertion\n"
        if self.fault == "wrong":
            # Another expectation of the same test source.
            where = diagnostic(place, place.line + 1)
        if self.fault == "outside":
            where = "note: " + where.removeprefix("[ERROR] --- ") + diagnostic(place, place.line + 1)
        if self.fault == "nested":
            # The mapped location and message, quoted by an error of another file.
            where = "[ERROR] --- [other.odin:9:setup()] " + where.removeprefix("[ERROR] --- ")
        if self.fault == "trap":
            # The runner's trap report beside a complete mapped failure.
            where = f"Test #0 {test} trapped, which ends the test run.\n{where}"
        if self.fault == "embedded":
            where += "[INFO ] --- saw Finished 9 tests\n"
        count = 2 if self.fault == "two" else 1
        plural = "s" if count > 1 else ""
        verdict = "The test was successful." if self.fault == "verdict" else "The test failed."
        # The blank line is the runner's, between its records and the summary.
        finished = "" if self.fault == "missing" else f"\nFinished {count} test{plural} in 1ms. {verdict}\n"
        out = f"{where}{finished} - {test}\t{reason}\n"
        if self.fault == "second":
            out += "Finished 9 tests in 1ms. All tests were successful.\n"
        if self.fault == "cut":
            out += "Finished 9 tests"
        if self.fault == "dressed":
            # Colors, a timestamp and other diagnostics around one genuine failure.
            out = "[INFO ] --- starting\n" + out.replace(
                "[ERROR] --- ", "\x1b[31m[ERROR]\x1b[0m --- [2000-01-01 00:00:00] ")
        return 0 if self.fault == "exit" else 1, out


def require(ok, detail):
    if not ok:
        raise ValueError("seeded runner: " + detail)


FAULTS = ("compile", "timeout", "unfinished", "other", "memory", "assertion", "wrong", "outside", "two", "missing",
          "nested", "trap", "embedded", "verdict", "second", "cut", "exit")


def check_controls(work, package, define, prefix, table, authentic=None, near=None):
    """Before any build: what is built and selected, and which results are refused.
    Every refusal is tried one mutant at a time. `authentic` maps a mutant to
    further messages that its expectation really prints, and `near` to wrong
    messages that begin like a right one."""
    authentic, near = authentic or {}, near or {}
    places = {mutant: resolve(package, prefix, expect) for mutant, expect in table.items()}
    good = Recorder(places)
    controls(good, work, package, define, prefix, table)
    builds = [c for c in good.commands if c[0] == "odin"]
    runs = [c for c in good.commands if c[0] != "odin"]
    require(len(builds) == len(runs) == len(table), f"not one build and one run for each mutant: {good.commands}")
    require(sorted(d for c in builds for d in c if d.startswith(f"-define:{define}=")) ==
            sorted(f"-define:{define}={mutant}" for mutant in table), "not one build for each mutant")
    require(all("-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true" in c for c in builds), "bad memory is not fatal")
    require(sorted(c[1] for c in runs) == sorted(f"-tests:{place.test}" for place in places.values()),
            "not the mapped tests")
    require(1 <= good.peak <= WORKERS == 2, f"{good.peak} jobs at once")

    def refused(mutant, recorder, what):
        try:
            control(recorder, work, package, define, mutant, places[mutant])
        except RuntimeError:
            return
        require(False, f"{mutant}: {what} was accepted")

    def accepted(mutant, recorder, what):
        try:
            control(recorder, work, package, define, mutant, places[mutant])
        except RuntimeError as error:
            require(False, f"{mutant}: {what} was refused: {error}")

    for mutant, place in places.items():
        for fault in FAULTS:
            refused(mutant, Recorder(places, fault), f"a {fault} result")
        accepted(mutant, Recorder(places, "dressed"), "a colored failure among diagnostics")
        said = place.sample
        for message in (said, *authentic.get(mutant, ())):
            # The same record twice, as when several cases of one test fail.
            repeated = message + "\n" + diagnostic(place, message=message).rstrip("\n")
            accepted(mutant, Recorder(places, said=message), f"the genuine {message!r}")
            accepted(mutant, Recorder(places, said=repeated), f"a repeated {message!r}")
        for message in (said + "Extra", said + "Other", said[:-1], *near.get(mutant, ())):
            refused(mutant, Recorder(places, said=message), f"the message {message!r}")
        # The failure another mutant of the same test causes proves nothing here.
        for other, theirs in places.items():
            if other != mutant and theirs.test == place.test:
                refused(mutant, Recorder(places, borrow=other), f"the failure of {other}")
