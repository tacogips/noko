"""Mutation controls for the Timeline screen: each seeded defect makes exactly
its named tests fail; a clean run comes before and after.

usage: mutants.py <dir> <binaries of the mode the mutants are built in>
"""
from pathlib import Path
import importlib.util
import json
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[2]
sys.path.append(str(ROOT / "tests/app_shell"))
import harness  # noqa: E402
import check_modes  # noqa: E402
import fault_controls  # noqa: E402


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
    ("TIMELINE_SCREEN_MUTANT", "reread", SCREEN, ["failed_view_reads", "live_clock", "reads_on_change",
                                             "refresh_rereads_damage"]),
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
            shell.require_replayed(r, [trace])
        else:
            shell.require_mismatch(r.returncode, r.stdout, r.stderr, str(trace), step, field)
    print(f"mutant {value} fails the replay of {witness}", flush=True)


def main():
    directory, binaries = Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve()
    if not fault_controls.wanted("verify:app-runs", [
            row for switch, value in dict.fromkeys([*((switch, value) for switch, value, _, _ in MUTANTS), *(("RUNDECIDE_MUTANT", row[0]) for row in REPLAYS)])
            for row in fault_controls.defines(switch, (value,), "odin")
        ]):
        return
    directory.mkdir(parents=True, mode=0o700)
    packages = [m[2] for m in MUTANTS]
    harness.clean(binaries, directory, "before", packages)
    harness.each(lambda entry: harness.mutant(directory, *entry), MUTANTS)
    harness.each(lambda entry: replay_fails(directory, *entry), REPLAYS)
    harness.clean(binaries, directory, "after", packages)


if __name__ == "__main__":
    main()
