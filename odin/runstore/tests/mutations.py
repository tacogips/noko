"""Compile three isolated faults, requiring the named failure and a clean restoration.

Usage: python -B odin/runstore/tests/mutations.py FOLDER REPLACE_TRACE
Prints one `<test>-<phase> ok` line for each of the nine judged phases. Build
output is kept in <test>-<phase>.build.log and run output in <test>-<phase>.log.
A clean binary serves every phase whose sources are byte for byte unchanged."""
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[3]
PACKAGE = ROOT / "odin/runstore"
sys.path.insert(0, str(ROOT / "odin/runhost"))
sys.path.insert(0, str(PACKAGE))
from scratch import active_run, fixture_cwd
from replay_records import ANSI, failed, passed
sys.path.append(str(ROOT / "tests/command_steps"))
from names import completed
sys.path.append(str(ROOT / "scripts"))
import check_modes  # noqa: E402

RECOVERY = "recovery_fence"
CASES = [
    ("types.odin", "expected.revision != actual.revision || expected.digest != actual.digest",
     "expected.digest != actual.digest", "head_comparison_precedence"),
    ("barrier_darwin.odin", " if posix.fsync(posix.FD(directory)) != .OK {return .IO}",
     "", "selected_barrier_requires_live_descriptors"),
    ("rebuild_darwin.odin", "owner.recovery_required = candidate.terminal.cause == .None",
     "owner.recovery_required = false", RECOVERY),
]
PHASES = ("clean", "mutant", "restored")
# What core:testing prints for a memory fault or a selection that found nothing.
# Neither verdict may hold any of them.
DIAGNOSTICS = ("Memory failure in", "+++ ", "No test found for the name", "No tests to run")


def verdict(output, test, state):
    """The plain output, if it has no diagnostic and its only terminal state
    record, over every test, is `state` of `test`; None otherwise."""
    plain = ANSI.sub("", output)
    if any(mark in plain for mark in DIAGNOSTICS):
        return None
    records = re.findall(r"Test #\d+ (\S+) changed state to (Successful|Failed)\.", plain)
    return plain if records == [(test, state)] else None


def listed(plain):
    """The names of the runner's failure list."""
    return re.findall(r"^ - (\S+)\s", plain, re.M)


def test_passed(status, output, test):
    """The one selected test finished and succeeded, with clean memory."""
    plain = verdict(output, test, "Successful")
    return status == 0 and plain is not None and completed(plain, 1) and not listed(plain)


def test_failed(status, output, test):
    """The one selected test finished and failed, and it is the one named."""
    plain = verdict(output, test, "Failed")
    if status != 1 or plain is None:
        return False
    records = [line for line in plain.split("\n") if line.startswith("Finished ")]
    return (len(records) == 1 and
            re.fullmatch(r"Finished 1 test in \S+\. The test failed\.", records[0]) is not None and
            listed(plain) == [test])


def controls():
    name, other = "runstore.head_comparison_precedence", "runstore.other"

    def state(test, how):
        return f"[INFO ] --- [runner.odin] Test #0 {test} changed state to {how}.\n"

    red, green = state(name, "Failed"), state(name, "Successful")
    failure = f"Finished 1 test in 2ms. The test failed.\n - {name}  \texpected\n"
    success = "Finished 1 test in 2ms. The test was successful.\n"
    good, clean = red + failure, green + success
    if not test_failed(1, good, name) or not test_passed(0, clean, name):
        raise ValueError("the mutation reader refuses a good run")
    for status, text in (
            (1, red + failure.replace(f" - {name}", f" - {other}") + f'log "{name}"\n'),
            (1, "Finished 0 tests in 2ms. All tests were successful.\n"),
            (1, good + f" - {other}  \tx\n"), (1, good + success), (1, red + success), (0, good), (2, good),
            (1, red + f"Finished 2 tests in 2ms. 1 test failed.\n - {name}  \tx\n"),
            # The state record: absent, foreign, twice and contradicted.
            (1, failure), (1, state(other, "Failed") + failure + f'log "{name}"\n'),
            (1, red + good), (1, green + good), (1, green + failure), (1, state(other, "Successful") + good)):
        if test_failed(status, text, name):
            raise ValueError("the mutation reader credits %r" % text)
    for status, text in ((1, clean), (0, clean + success), (0, green + failure),
                         (0, clean + f" - {name}  \tx\n"), (0, success),
                         (0, state(other, "Successful") + success + f'log "{name}"\n'),
                         (0, green + clean), (0, red + clean), (0, red + success),
                         (0, state(other, "Successful") + clean)):
        if test_passed(status, text, name):
            raise ValueError("the mutation reader credits a bad success %r" % text)
    for diagnostic in (f"Memory failure in `{name}` with 1 leak and 0 bad frees.\n",
                       f"Memory failure in `{name}` with 0 leaks and 1 bad free.\n",
                       "        +++ leak 8B @ 0x1 [a.odin:1:p()]\n",
                       "        +++ bad free        @ 0x1 [a.odin:1:p()]\n",
                       f'No test found for the name: "{name}"\n', "No tests to run.\n"):
        if test_failed(1, diagnostic + good, name) or test_passed(0, diagnostic + clean, name):
            raise ValueError("the mutation reader credits a run with %r" % diagnostic)


def sources(package):
    return {path.relative_to(package): path.read_bytes() for path in sorted(package.rglob("*.odin"))}


def verify(folder, trace):
    folder.mkdir()
    odin = folder / "odin"
    odin.mkdir()
    (folder / "vendor").symlink_to(ROOT / "vendor", target_is_directory=True)
    # runstore -> runstate -> flowrun -> flowgraph -> flowplan. Odin
    # resolves #load relative to the staged path, including linked packages.
    fixture = Path("examples/workflows/fanout.json")
    (folder / fixture).parent.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(ROOT / fixture, folder / fixture)
    for child in (ROOT / "odin").iterdir():
        if child.is_dir() and child != PACKAGE:
            (odin / child.name).symlink_to(child, target_is_directory=True)
    pkg = odin / "runstore"
    shutil.copytree(PACKAGE, pkg)
    pristine_sources = sources(pkg)
    scratch = active_run()
    binaries = Path(tempfile.mkdtemp(prefix="mutations-", dir=scratch)) if scratch else folder
    clean = {}  # "test" or "replay" -> the binary of the unchanged sources

    def build(target, name):
        exe = binaries / name
        flags = [*check_modes.plain(), "-vet", f"-out:{exe}"]
        if target == "replay":
            command = ["odin", "build", pkg / "replay", *flags]
        else:
            command = ["odin", "build", pkg, "-build-mode:test", "-define:ODIN_TEST_THREADS=1",
                       "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
                       "-define:ODIN_TEST_LOG_STATE_CHANGES=true", "-define:ODIN_TEST_FANCY=false", *flags]
        proc = subprocess.run(command, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=240)
        (folder / f"{name}.build.log").write_text(proc.stdout)
        if proc.returncode:
            raise ValueError(f"build failed {name}: {proc.stdout[-900:]}")
        return exe

    for filename, before, after, test in CASES:
        src = pkg / filename
        pristine = src.read_text()
        if pristine.count(before) != 1:
            raise ValueError(f"ambiguous mutation {test}")
        target = "replay" if test == RECOVERY else "test"
        for phase in PHASES:
            src.write_text(pristine.replace(before, after) if phase == "mutant" else pristine)
            name = f"{test}-{phase}"
            if phase == "mutant":
                exe = build(target, name)
            else:
                if sources(pkg) != pristine_sources:
                    raise ValueError(f"source changed before {name}")
                if target not in clean:
                    clean[target] = build(target, name)
                exe = clean[target]
            command = [str(exe), str(trace) if test == RECOVERY else f"-tests:runstore.{test}"]
            proc = subprocess.run(command, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                  text=True, timeout=240, cwd=fixture_cwd())
            (folder / f"{name}.log").write_text(proc.stdout)
            if test == RECOVERY:
                good = (failed(proc.returncode, proc.stdout, *command, 5, "takeover", "ACTION_REJECTED")
                        if phase == "mutant" else passed(proc.returncode, proc.stdout, 1))
            else:
                judge = test_failed if phase == "mutant" else test_passed
                good = judge(proc.returncode, proc.stdout, f"runstore.{test}")
            if not good:
                raise ValueError(f"wrong result {name}, exit {proc.returncode}: {proc.stdout[-900:]}")
            print(f"{name} ok", flush=True)
    if sources(pkg) != pristine_sources or sources(PACKAGE) != pristine_sources:
        raise ValueError("sources changed")


if __name__ == "__main__":
    controls()
    verify(Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve())
