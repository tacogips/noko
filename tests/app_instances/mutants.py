"""Mutation controls for the Instances and Settings screens: each seeded defect
makes exactly its named tests fail; a clean run comes before and after.

usage: mutants.py <dir>
"""
from concurrent.futures import ThreadPoolExecutor
import importlib.util
from pathlib import Path
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[2]
sys.path += [str(ROOT / "tests/app_shell"), str(ROOT / "scripts")]

import check  # noqa: E402
import check_modes  # noqa: E402

# failed_tests of the shell's mutation controls, whose file has this name too.
_spec = importlib.util.spec_from_file_location("app_shell_mutants", ROOT / "tests/app_shell/mutants.py")
shell = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(shell)

# define, value, package, the tests that must fail
MUTANTS = [
    ("FENCE_MUTANT", "stale_key", "appscreens/fence", ["key_is_fenced"]),
    ("FENCE_MUTANT", "stale_key", "appscreens/instances", ["show_is_fenced", "remove_is_fenced"]),
    ("FENCE_MUTANT", "ask_repeats", "appscreens/fence", ["ask_path", "ask_table"]),
    ("INSTANCES_SCREEN_MUTANT", "read_always", "appscreens/instances", ["image_read_on_change"]),
    ("INSTANCES_SCREEN_MUTANT", "remove_unread", "appscreens/instances", ["remove_needs_runs"]),
    ("SETTINGS_SCREEN_MUTANT", "busy_clears", "appscreens/settings", ["busy_keeps_profiles"]),
]


def clean(directory, when):
    packages = sorted({m[2] for m in MUTANTS})

    def one(package):
        label = f"{when}-{package.replace('/', '-')}"
        failed = shell.failed_tests(directory, label, package, None)
        check.require(not failed, f"clean run of {package} failed: {failed}")

    with ThreadPoolExecutor(2) as pool:
        list(pool.map(one, packages))


def mutant(directory, entry):
    define, value, package, expected = entry
    label = f"{value}-{package.replace('/', '-')}"
    failed = shell.failed_tests(directory, label, package, f"-define:{define}={value}")
    check.equal(failed, sorted(expected), f"mutant {value} in {package}")
    print(f"mutant {value} failed {', '.join(expected)} only", flush=True)


def repeated_replay(directory):
    """The repeated request must also be caught by the replay of its trace."""
    traces = directory / "answered-waits"
    traces.mkdir(mode=0o700)
    source = ROOT / "odin/appscreens/fence/ask.qnt"
    check.quint(traces, "test", str(source), "--match", "answered_waits_run$", "--backend", "rust",
                "--seed=12345", "--out-itf", str(traces / "{test}.itf.json"))
    trace = traces / "answered_waits_run.itf.json"
    for label, define, ok in (("clean", [], True), ("mutant", ["-define:FENCE_MUTANT=ask_repeats"], False)):
        replay = traces / f"replay-{label}"
        subprocess.run(["odin", "build", str(ROOT / "odin/appscreens/fence/replay"), "-vet", check_modes.tool(),
                        f"-out:{replay}", *define], cwd=ROOT, check=True, timeout=check.PROCESS_LIMIT)
        r = subprocess.run([str(replay), str(trace)], capture_output=True, timeout=check.PROCESS_LIMIT)
        check.require((r.returncode == 0) == ok,
                      f"{label} replay of answered_waits_run: exit {r.returncode} {r.stderr!r}")
    print("mutant ask_repeats fails the replay of answered_waits_run", flush=True)


def main():
    directory = Path(sys.argv[1]).resolve()
    directory.mkdir(parents=True, mode=0o700)
    clean(directory, "before")
    with ThreadPoolExecutor(2) as pool:
        list(pool.map(lambda entry: mutant(directory, entry), MUTANTS))
    repeated_replay(directory)
    clean(directory, "after")


if __name__ == "__main__":
    main()
