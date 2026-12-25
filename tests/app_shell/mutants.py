"""Mutation controls for the Noko app shell: each seeded defect makes exactly
its named tests fail; a clean run comes before and after.

usage: mutants.py <dir>
"""
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import re
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[2]
sys.path.append(str(ROOT / "scripts"))
import check_modes  # noqa: E402

import check  # noqa: E402

# define, value, package, the tests that must fail
MUTANTS = [
    ("APPDECIDE_MUTANT", "floor_end", "appshell/decide", ["rows_match_scan", "rows_values"]),
    ("APPDECIDE_MUTANT", "confirm_undrawn", "appshell/decide", ["confirm_table", "confirm_undrawn"]),
    ("APPMODEL_MUTANT", "queue_room", "appmodel", ["room"]),
    ("RUNS_SCREEN_MUTANT", "poll_idle", "appscreens/runs", ["change_during_read_is_seen", "idle_read_on_change"]),
    ("RUNS_SCREEN_MUTANT", "prefix_scan", "appscreens/runs", ["work_follows_view"]),
    ("APPSHELL_MUTANT", "label_unclipped", "appshell", ["label_clip"]),
]


def failed_tests(directory, label, package, define):
    """The names of the failed tests; every test must have been built and run."""
    work = directory / label
    work.mkdir(mode=0o700)
    command = ["odin", "test", str(ROOT / "odin" / package), "-vet", check_modes.tool(),
               "-define:ODIN_TEST_THREADS=1", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
               f"-out:{work / 'tests'}", *([define] if define else [])]
    r = subprocess.run(command, cwd=work, capture_output=True, text=True, errors="replace",
                       timeout=check.PROCESS_LIMIT)
    output = re.sub(r"\x1b\[[0-9;]*m", "", r.stdout + r.stderr)
    check.require("Finished " in output, f"{label}: the tests did not run:\n{output[-4000:]}")
    failed = sorted(set(re.findall(r"^ - \w+\.(\w+)", output, re.MULTILINE)))
    check.require((r.returncode == 0) == (not failed), f"{label}: exit {r.returncode}:\n{output[-4000:]}")
    return failed


def clean(directory, when):
    packages = sorted({m[2] for m in MUTANTS})

    def one(package):
        label = f"{when}-{package.replace('/', '-')}"
        failed = failed_tests(directory, label, package, None)
        check.require(not failed, f"clean run of {package} failed: {failed}")

    with ThreadPoolExecutor(2) as pool:
        list(pool.map(one, packages))


def mutant(directory, entry):
    define, value, package, expected = entry
    failed = failed_tests(directory, value, package, f"-define:{define}={value}")
    check.equal(failed, sorted(expected), f"mutant {value}")
    print(f"mutant {value} failed {', '.join(expected)} only", flush=True)


def undrawn_replay(directory):
    """The same defect must also be caught by the replay of the double click."""
    traces = directory / "double-click"
    traces.mkdir(mode=0o700)
    source = ROOT / check.MODELS["confirm"][0]
    check.quint(traces, "test", str(source), "--match", "double_click_run$", "--backend", "rust", "--seed=12345",
                "--out-itf", str(traces / "{test}.itf.json"))
    replay_control(traces, "odin/appshell/decide/replay", "APPDECIDE_MUTANT=confirm_undrawn",
                   "double_click_run", 2, "phase")


def skewed_replay(directory):
    """A published revision that is wrong while its payload is right."""
    traces = directory / "skewed"
    traces.mkdir(mode=0o700)
    source = ROOT / check.MODELS["feed"][0]
    check.quint(traces, "test", str(source), "--match", "replace_pending_run$", "--backend", "rust", "--seed=12345",
                "--out-itf", str(traces / "{test}.itf.json"))
    replay_control(traces, "odin/appmodel/replay", "APPMODEL_MUTANT=revision_skew",
                   "replace_pending_run", 2, "pendingRevision")


def replay_control(traces, program, define, witness, step, field):
    """The clean replay accepts the witness; the seeded one differs where expected."""
    trace = traces / f"{witness}.itf.json"
    for label, defines in (("clean", []), ("mutant", [f"-define:{define}"])):
        replay = traces / f"replay-{label}"
        subprocess.run(["odin", "build", str(ROOT / program), "-vet", check_modes.tool(), f"-out:{replay}", *defines],
                       cwd=ROOT, check=True, timeout=check.PROCESS_LIMIT)
        r = subprocess.run([str(replay), str(trace)], capture_output=True, timeout=check.PROCESS_LIMIT)
        if label == "clean":
            check.require(r.returncode == 0, f"clean replay of {witness}: exit {r.returncode} {r.stderr!r}")
        else:
            check.require_mismatch(r.returncode, r.stderr, witness, step, field)
    print(f"mutant {define} fails the replay of {witness}", flush=True)


def main():
    directory = Path(sys.argv[1]).resolve()
    directory.mkdir(parents=True, mode=0o700)
    clean(directory, "before")
    with ThreadPoolExecutor(2) as pool:
        list(pool.map(lambda entry: mutant(directory, entry), MUTANTS))
    undrawn_replay(directory)
    skewed_replay(directory)
    clean(directory, "after")


if __name__ == "__main__":
    main()
