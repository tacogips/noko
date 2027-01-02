"""Source mutation controls of verify:matrix.

Copies the three packages into a scratch tree, shows that the clean tree passes,
then applies one replacement at a time. Each mutant must compile and fail the
named test. A rejection is the runner's one summary with exactly that qualified
test failed; a crash, a trap, a timeout or another test is not one. The verdict
rules are controlled on saved output first.

Usage: mutations.py <new scratch directory>
"""
import atexit
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import re
import shutil
import stat
import subprocess
import sys
import tempfile

OPTIMIZED = "refusing optimized Python: it strips the assertions of this gate"
if sys.flags.optimize:  # before any setup or import of a fixture
    sys.exit(OPTIMIZED)

ROOT = Path(__file__).resolve().parents[2]
sys.path.append(str(ROOT / "scripts"))
sys.path.append(str(ROOT / "tests"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402
import job_record  # noqa: E402

LIMIT = 1800
WORKERS = 2
PACKAGES = ("specialist", "specialisthost", "specialistcli")
HOST = "specialisthost"
# label, package and file of the change, the text, its replacement, the test of
# odin/specialisthost that must fail.
MUTANTS = (
    ("position_not_compared", "specialist", "matrix.odin",
     "return has_now == had_then && (!has_now || equal)", "return true || equal || has_now || had_then",
     "page_and_position_commit_together"),
    ("old_store_replays", HOST, "lifecycle_darwin.odin",
     "cursors_present(store.db)", "extensions_present(store.db)", "older_store_keeps_its_position"),
    ("no_fence", "specialist", "matrix.odin",
     "return delivering && generation_matches", "return delivering || (generation_matches && false)",
     "old_generation_cannot_settle"),
    ("endless_resend", "specialist", "matrix.odin",
     "return !has_first || age_s < RESEND_WINDOW_S", "return true || has_first || age_s < RESEND_WINDOW_S",
     "unknown_sends_expire"),
    ("forget_unknown", "specialist", "matrix.odin",
     "if !was_unknown {return .Retry, false}", "if !was_unknown || was_unknown {return .Retry, false}",
     "unknown_sends_expire"),
    ("latch_lost", HOST, "matrix_darwin.odin",
     "DO UPDATE SET latched=1", "DO UPDATE SET latched=0", "unknown_sends_expire"),
    ("visible_to_all", HOST, "matrix_darwin.odin",
     "principal := deterministic_id({scope.account, event.actor, scope.room, event.thread})",
     "principal := deterministic_id({scope.account, scope.room, event.thread})", "control_is_scoped"),
)


# The runner's summary (core:testing), one line, then one row per failed test.
ANSI = re.compile(r"\x1b\[[0-9;?]*[A-Za-z]")
FINISHED = re.compile(r"^Finished (\d+) tests? in [^\n]*$", re.M)
FAILED_ROW = re.compile(r"^ - (\S+)[ \t]+(.*)$", re.M)
# Reasons and reports of an end that is no assertion of the test.
BROKEN = ("trapped, which ends the test run", "Caught signal to stop test", "No test found for the name")
BROKEN_REASON = ("Signal caught", "Test timed out", "Memory failure", "returned without the assertion")


def require(ok, what):
    if not ok:
        raise AssertionError(what)


def summary(out):
    """(number finished, the summary line, the failed rows), or None unless the
    output holds exactly one summary and no broken end."""
    text = ANSI.sub("", out)
    lines = list(FINISHED.finditer(text))
    if len(lines) != 1 or any(mark in text for mark in BROKEN):
        return None
    line = lines[0]
    return int(line[1]), line[0].rstrip(), FAILED_ROW.findall(text[line.end():])


def clean_run(code, out, count):
    """All count tests ran and passed."""
    found = summary(out)
    verdict = "The test was successful." if count == 1 else "All tests were successful."
    return code == 0 and found is not None and found[0] == count and found[1].endswith(" " + verdict) and not found[2]


def named_failure(code, out, test):
    """The one selected test ran and failed of an assertion."""
    found = summary(out)
    if code != 1 or found is None or found[0] != 1 or not found[1].endswith(" The test failed."):
        return False
    rows = found[2]
    return (len(rows) == 1 and rows[0][0] == f"{HOST}.{test}"
            and not any(mark in rows[0][1] for mark in BROKEN_REASON))


def edited(label, source, original, changed):
    """The mutant source: one match, and a change."""
    require(source.count(original) == 1, (label, source.count(original)))
    result = source.replace(original, changed)
    require(result != source, (label, "the edit changes nothing"))
    return result


def declared_tests(package):
    return sum(len(re.findall(r"^@\(test\)", p.read_text(), re.M)) for p in package.glob("*_test.odin"))


def private(path):
    """The rule of open_store: no ancestor that others can write."""
    for directory in path.parents:
        info = os.stat(directory)
        if info.st_uid not in (0, os.geteuid()) or stat.S_IMODE(info.st_mode) & 0o022:
            return False
    return True


def scratch_tmp(record, tree):
    """TMPDIR for the store tests: below the tree, else below the per-user
    temporary directory."""
    base = tree
    if not private(base / "x"):
        argv = ["getconf", "DARWIN_USER_TEMP_DIR"]
        with record.command(argv) as entry:
            done = subprocess.run(argv, check=True, stdout=subprocess.PIPE, stdin=subprocess.DEVNULL, timeout=LIMIT)
            entry["exit"] = done.returncode
        out = done.stdout.decode().strip()
        base = Path(os.path.realpath(out))
    if not private(base / "x"):
        sys.exit(f"no private scratch for store tests: {base}")
    path = Path(tempfile.mkdtemp(prefix="mutation-tmp.", dir=base))
    atexit.register(shutil.rmtree, path, True)
    return path


def copy_tree(directory):
    """One scratch tree, so that mutants can be compiled side by side."""
    (directory / "odin").mkdir(parents=True)
    for package in PACKAGES:
        shutil.copytree(ROOT / "odin" / package, directory / "odin" / package)
    (directory / "vendor").symlink_to(ROOT / "vendor")


def command(record, tree, tmp, log, cmd, tests=()):
    env = dict(os.environ, TMPDIR=str(tmp), TMP=str(tmp), TEMP=str(tmp))
    with record.command(cmd, tests) as entry:
        result = subprocess.run(cmd, env=env, stdin=subprocess.DEVNULL, capture_output=True, timeout=LIMIT)
        entry["exit"] = result.returncode
    out = (result.stdout + result.stderr).decode("utf-8", "replace")
    (tree / f"{log}.log").write_text(f"$ {' '.join(cmd)}\n{out}\n[exit {result.returncode}]\n")
    return result.returncode, out


def build_tests(record, tree, tmp, label, run=command):
    """One test binary of the tree. A build that fails is never a detection."""
    out = tree / label
    code, text = run(record, tree, tmp, f"{label}.build", [
        "odin", "build", str(tree / "odin" / HOST), "-build-mode:test", *check_modes.plain(),
        "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", "-define:ODIN_TEST_THREADS=1", f"-out:{out}"])
    require(code == 0, (label, "did not build", text[-6000:]))
    return out


def run_tests(record, tree, tmp, label, binary, names=()):
    cmd = [str(binary)]
    if names:
        cmd.append("-tests:" + ",".join(f"{HOST}.{name}" for name in names))
    return command(record, tree, tmp, label, cmd, names)


def optimized_control(record, launch=subprocess.run):
    """An optimized interpreter is refused before anything runs."""
    for flags, extra in ((["-O"], {}), ([], {"PYTHONOPTIMIZE": "1"})):
        argv = [sys.executable, "-B", *flags, str(Path(__file__).resolve())]
        with record.command(argv) as entry:
            done = launch(argv, env=dict(os.environ, **extra), stdin=subprocess.DEVNULL, capture_output=True,
                          timeout=LIMIT)
            entry["exit"] = done.returncode
            require(done.returncode != 0 and OPTIMIZED.encode() in done.stderr, ("optimized run", flags, extra))


def probe_controls(directory):
    """Both probes are recorded with their exit, also the one that is refused,
    and nothing is launched after it. Doubles only."""
    refusal = (1, OPTIMIZED.encode() + b"\n")
    wrong = (3, b"usage")
    for label, answers, exits in (("both", [refusal, refusal], [1, 1]), ("first", [wrong, refusal], [3]),
                                  ("second", [refusal, wrong], [1, 3])):
        pending = list(answers)

        def launch(argv, **_):
            code, err = pending.pop(0)
            return subprocess.CompletedProcess(argv, code, b"", err)

        path = directory / f"probe-{label}.json"
        failed = False
        try:
            with job_record.recording("matrix-probe-control", path) as record:
                optimized_control(record, launch)
        except AssertionError:
            failed = True
        saved = json.loads(path.read_text())
        require(failed == (label != "both") and len(pending) == 2 - len(exits), ("probe control", label))
        require([entry.get("exit") for entry in saved["commands"]] == exits and saved["active"] == 0
                and saved["peak"] == 1, ("probe record", label, saved))


@fault_controls.rehearsal
def verdict_controls(directory):
    """The verdict rules on saved runner output and a recording build."""
    test = "unknown_sends_expire"
    name = f"{HOST}.{test}"
    passed = "Finished 1 test in 12.5ms. The test was successful.\n"
    failed = (f"Finished 1 test in 1.2s. The test failed.\n - {name}   \t[ERROR] --- expected a to be 1, got 2\n\n")
    require(clean_run(0, passed, 1), "a clean single run")
    require(clean_run(0, "Finished 15 tests in 1.2s. All tests were successful.\n", 15), "a clean suite")
    for mutant in MUTANTS:
        require(named_failure(1, failed.replace(test, mutant[5]), mutant[5]), ("genuine failure", mutant[0]))
    refused = {
        "passing mutant": (0, passed),
        "another exit": (139, failed),
        "no summary": (1, "Test #0 specialisthost.x trapped, which ends the test run.\n"),
        "cut before the summary": (1, f" - {name}\tpartial\n"),
        "wrong case": (1, failed.replace(test, "control_is_scoped")),
        "unqualified": (1, failed.replace(name, test)),
        "two summaries": (1, failed + failed),
        "no row": (1, "Finished 1 test in 1.2s. The test failed.\n"),
        "signal": (1, failed.replace("[ERROR] --- expected", "Signal caught: expected")),
        "timeout": (1, failed.replace("[ERROR] --- expected", "Test timed out after expected")),
        "bad memory only": (1, failed.replace("expected a to be 1, got 2", "Memory failure in `x`")),
        "caught signal": (1, "Caught signal to stop test #0\n" + failed),
        "no such test": (1, f'No test found for the name: "{name}"\n' + failed),
    }
    for label, (code, out) in refused.items():
        require(not named_failure(code, out, test), f"verdict control: {label} counted as a rejection")
    for label, args in {"failed": (1, failed, 1), "short": (0, passed, 15), "exit": (1, passed, 1),
                        "left undone": (0, "Finished 1 test in 1s. 14 tests were left undone.\n", 1)}.items():
        require(not clean_run(*args), f"verdict control: a clean run counted with {label}")

    def refuses(what, call):
        try:
            call()
        except AssertionError:
            return
        raise AssertionError(f"edit control: {what} was accepted")

    refuses("no match", lambda: edited("c", "a b", "x", "y"))
    refuses("two matches", lambda: edited("c", "a a", "a", "y"))
    refuses("an unchanged edit", lambda: edited("c", "a b", "a", "a"))
    require(edited("c", "a b", "a", "y") == "y b", "edit control: the one edit")
    refuses("an unbuildable edit",
            lambda: build_tests(None, directory, directory, "c", run=lambda *args: (1, "error")))
    require(build_tests(None, directory, directory, "c", run=lambda *args: (0, "")) == directory / "c",
            "build control: a good build")
    probe_controls(directory)


def main():
    if len(sys.argv) != 2:
        sys.exit("usage: mutations.py <new scratch directory>")
    root = Path(sys.argv[1]).resolve()
    root.mkdir(parents=True)
    with job_record.recording("matrix-mutations", root / "jobs.json") as record:
        optimized_control(record)
        verdict_controls(root)
        if fault_controls.wanted("verify:matrix", [
                (name, ROOT / "odin" / package / leaf, old)
                for name, package, leaf, old, _, _ in MUTANTS]):
            controls(record, root)


def controls(record, root):
    clean = root / "clean"
    copy_tree(clean)
    tmp = scratch_tmp(record, clean)
    binary = build_tests(record, clean, tmp, "clean")
    code, out = run_tests(record, clean, tmp, "clean", binary)
    require(clean_run(code, out, declared_tests(clean / "odin" / HOST)), (code, out[-6000:]))
    # Every named control test exists and passes unedited.
    named = sorted({mutant[5] for mutant in MUTANTS})
    code, out = run_tests(record, clean, tmp, "clean-named", binary, named)
    require(len(named) == 5 and clean_run(code, out, len(named)), (named, code, out[-6000:]))
    print("ok   clean", flush=True)

    def one(mutant):
        label, package, leaf, original, changed, test = mutant
        with record.job(label, "edited", [test]):
            tree = root / label
            copy_tree(tree)
            path = tree / "odin" / package / leaf
            source = path.read_text()
            path.write_text(edited(label, source, original, changed))
            tmp = scratch_tmp(record, tree)
            binary = build_tests(record, tree, tmp, f"{label}-tests")
            code, out = run_tests(record, tree, tmp, label, binary, [test])
        require(named_failure(code, out, test), (label, code, out[-6000:]))
        print(f"ok   mutant {label} rejected by {test}", flush=True)

    with ThreadPoolExecutor(max_workers=WORKERS) as pool:
        list(pool.map(one, MUTANTS))

if __name__ == "__main__":
    main()
