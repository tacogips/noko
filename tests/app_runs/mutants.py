"""Mutation controls for the Timeline screen: each seeded defect makes exactly
its named tests fail; a clean run comes before and after.

usage: mutants.py <dir>
"""
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import importlib.util
import json
import re
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[2]
sys.path.append(str(ROOT / "scripts"))
import check_modes  # noqa: E402


def load(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


shell = load("app_shell_check", ROOT / "tests/app_shell/check.py")
check = load("app_runs_check", ROOT / "tests/app_runs/check.py")

DECIDE = "appscreens/timeline/decide"
TRACE = "appscreens/timeline/trace"
SCREEN = "appscreens/timeline"

# define, value, package, the tests that must fail
MUTANTS = [
    ("RUNDECIDE_MUTANT", "second_request", DECIDE, ["follow_latest"]),
    ("RUNDECIDE_MUTANT", "post_unopened", DECIDE, ["follow_opening"]),
    ("RUNDECIDE_MUTANT", "bar_overflow", DECIDE, ["bar_limits", "bar_scan", "bar_values"]),
    ("RUNTRACE_MUTANT", "keep_old_open", TRACE, ["repeated_command", "replaced_bound"]),
    ("TIMELINE_SCREEN_MUTANT", "reread", SCREEN, ["failed_view_reads", "live_clock", "reads_on_change"]),
    ("TIMELINE_SCREEN_MUTANT", "trust_output", SCREEN, ["output_checked", "output_limits", "texts"]),
    ("TIMELINE_SCREEN_MUTANT", "prefix_scan", SCREEN, ["work_follows_view"]),
]
# value of RUNDECIDE_MUTANT, the witness whose replay must also fail, the step and
# the field that differs first, and whether the trace is cut after that step.
REPLAYS = [
    ("second_request", "latest_wins_run", 4, "due", False),
    ("post_unopened", "opening_run", 1, "due", False),
    ("wrong_key", "latest_wins_run", 3, "key", False),  # the first due step
    ("wrong_pending", "latest_wins_run", 4, "pending", True),  # ends at the post
]


def failed_tests(directory, label, package, define):
    """The names of the failed tests; every test must have been built and run."""
    work = directory / label
    work.mkdir(mode=0o700)
    command = ["odin", "test", str(ROOT / "odin" / package), "-vet", check_modes.tool(),
               "-define:ODIN_TEST_THREADS=1", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
               f"-out:{work / 'tests'}", *([define] if define else [])]
    r = subprocess.run(command, cwd=work, capture_output=True, text=True, errors="replace",
                       timeout=shell.PROCESS_LIMIT)
    output = re.sub(r"\x1b\[[0-9;]*m", "", r.stdout + r.stderr)
    shell.require("Finished " in output, f"{label}: the tests did not run:\n{output[-4000:]}")
    failed = sorted(set(re.findall(r"^ - \w+\.(\w+)", output, re.MULTILINE)))
    shell.require((r.returncode == 0) == (not failed), f"{label}: exit {r.returncode}:\n{output[-4000:]}")
    return failed


def clean(directory, when):
    packages = sorted({m[2] for m in MUTANTS})

    def one(package):
        label = f"{when}-{package.replace('/', '-')}"
        shell.equal(failed_tests(directory, label, package, None), [], f"clean {when} {package}")

    with ThreadPoolExecutor(3) as pool:
        list(pool.map(one, packages))
    print(f"clean {when}: {len(packages)} packages pass", flush=True)


def mutant(directory, entry):
    define, value, package, expected = entry
    failed = failed_tests(directory, value, package, f"-define:{define}={value}")
    shell.equal(failed, sorted(expected), f"mutant {value}")
    print(f"mutant {value} failed {', '.join(expected)} only", flush=True)


def replay_fails(directory, value, witness, step, field, cut):
    """The same defect must also be caught by the replay of the witness."""
    folder = directory / f"replay-{value}"
    folder.mkdir(mode=0o700)
    shell.quint(folder, "test", str(ROOT / check.FOLLOW), "--match", f"{witness}$", "--backend", "rust",
                "--seed=12345", "--out-itf", str(folder / "{test}.itf.json"))
    trace = folder / f"{witness}.itf.json"
    if cut:
        whole = json.loads(trace.read_text())
        whole["states"] = whole["states"][:step + 1]
        shell.equal(whole["states"][-1]["lastAction"], "post", f"{witness}: the last step")
        trace.write_text(json.dumps(whole))
    for label, define in (("clean", []), ("mutant", [f"-define:RUNDECIDE_MUTANT={value}"])):
        replay = folder / label
        subprocess.run(["odin", "build", str(ROOT / "odin" / DECIDE / "replay"), "-vet", check_modes.tool(),
                        f"-out:{replay}", *define], cwd=ROOT, check=True, timeout=shell.PROCESS_LIMIT)
        r = subprocess.run([str(replay), str(trace)], capture_output=True, timeout=shell.PROCESS_LIMIT)
        if label == "clean":
            shell.require(r.returncode == 0, f"clean replay of {witness}: exit {r.returncode} {r.stderr!r}")
        else:
            shell.require_mismatch(r.returncode, r.stderr, witness, step, field)
    print(f"mutant {value} fails the replay of {witness}", flush=True)


def main():
    directory = Path(sys.argv[1]).resolve()
    directory.mkdir(parents=True, mode=0o700)
    clean(directory, "before")
    with ThreadPoolExecutor(3) as pool:
        list(pool.map(lambda entry: mutant(directory, entry), MUTANTS))
    with ThreadPoolExecutor(2) as pool:
        list(pool.map(lambda entry: replay_fails(directory, *entry), REPLAYS))
    clean(directory, "after")


if __name__ == "__main__":
    main()
