"""Mutation controls for the Noko app shell: each seeded defect makes exactly
its named tests fail; a clean run comes before and after.

usage: mutants.py <dir> <binaries of the mode the mutants are built in>
"""
from pathlib import Path
import subprocess
import sys

sys.path.append(str(Path(__file__).resolve().parent))
import check  # noqa: E402
import harness  # noqa: E402
from harness import ROOT  # noqa: E402
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

# define, value, package, the tests that must fail
MUTANTS = [
    ("APPDECIDE_MUTANT", "floor_end", "appshell/decide", ["rows_match_scan", "rows_values"]),
    ("APPDECIDE_MUTANT", "confirm_undrawn", "appshell/decide", ["confirm_table", "confirm_undrawn"]),
    ("APPMODEL_MUTANT", "queue_room", "appmodel", ["room"]),
    ("RUNS_SCREEN_MUTANT", "poll_idle", "appscreens/runs", ["change_during_read_is_seen", "idle_read_on_change"]),
    ("RUNS_SCREEN_MUTANT", "prefix_scan", "appscreens/runs", ["work_follows_view"]),
    ("APPSHELL_MUTANT", "label_unclipped", "appshell", ["label_clip"]),
]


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


def replay_control(traces, program, define, witness, step, field, ignored=None):
    """The clean replay accepts the witness; the seeded one differs where expected."""
    trace = traces / f"{witness}.itf.json"
    for label, defines in (("clean", []), ("mutant", [f"-define:{define}"])):
        replay = traces / f"replay-{label}"
        subprocess.run(["odin", "build", str(ROOT / program), "-vet", check_modes.tool(), f"-out:{replay}", *defines],
                       cwd=ROOT, check=True, timeout=check.PROCESS_LIMIT)
        r = subprocess.run([str(replay), str(trace)], capture_output=True, timeout=check.PROCESS_LIMIT)
        if label == "clean":
            check.require_replayed(r, [trace], ignored)
        else:
            check.require_mismatch(r.returncode, r.stdout, r.stderr, str(trace), step, field)
    print(f"mutant {define} fails the replay of {witness}", flush=True)


def main():
    directory, binaries = Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve()
    if not fault_controls.wanted("verify:app-shell", [
            row for switch, value in dict.fromkeys([*((switch, value) for switch, value, _, _ in MUTANTS), ("APPMODEL_MUTANT", "revision_skew")])
            for row in fault_controls.defines(switch, (value,), "odin")
        ]):
        return
    directory.mkdir(parents=True, mode=0o700)
    packages = [m[2] for m in MUTANTS]
    harness.clean(binaries, directory, "before", packages)
    harness.each(lambda entry: harness.mutant(directory, *entry), MUTANTS)
    undrawn_replay(directory)
    skewed_replay(directory)
    harness.clean(binaries, directory, "after", packages)


if __name__ == "__main__":
    main()
