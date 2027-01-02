"""Mutation controls for the Instances and Settings screens: each seeded defect
makes exactly its named tests fail; a clean run comes before and after.

usage: mutants.py <dir> <binaries of the mode the mutants are built in>
"""
import importlib.util
from pathlib import Path
import sys
import subprocess

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
sys.path.append(str(ROOT / "tests/app_shell"))

import check_modes  # noqa: E402
import fault_controls  # noqa: E402
import check  # noqa: E402
import harness  # noqa: E402

# The replay control of the shell's mutation controls, whose file has this name too.
_spec = importlib.util.spec_from_file_location("app_shell_mutants", ROOT / "tests/app_shell/mutants.py")
shell = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(shell)

# define, value, package, the tests that must fail
MUTANTS = [
    ("FENCE_MUTANT", "stale_key", "appscreens/fence", ["key_is_fenced"]),
    ("FENCE_MUTANT", "stale_key", "appscreens/instances", ["show_is_fenced", "remove_is_fenced"]),
    ("FENCE_MUTANT", "ask_repeats", "appscreens/fence", ["ask_path", "ask_table"]),
    ("INSTANCES_SCREEN_MUTANT", "read_always", "appscreens/instances",
     ["image_read_on_change", "read_across_images_is_refused"]),
    ("INSTANCES_SCREEN_MUTANT", "remove_unread", "appscreens/instances", ["remove_needs_runs"]),
    ("SETTINGS_SCREEN_MUTANT", "busy_clears", "appscreens/settings", ["busy_keeps_profiles", "one_write_at_a_time"]),
    ("SETTINGS_SCREEN_MUTANT", "unbound_worker", "appscreens/settings", ["workers_send_names_the_shown_host"]),
    # The production store of native_profiles refuses an unseen selection too.
    ("SETTINGS_SCREEN_MUTANT", "unseen_color", "appscreens/settings", ["color_names_the_shown_profile", "native_profiles"]),
]


def repeated_replay(directory):
    """The repeated request must also be caught by the replay of its trace."""
    traces = directory / "answered-waits"
    traces.mkdir(mode=0o700)
    source = ROOT / "odin/appscreens/fence/ask.qnt"
    check.quint(traces, "test", str(source), "--match", "answered_waits_run$", "--backend", "rust",
                "--seed=12345", "--out-itf", str(traces / "{test}.itf.json"))
    shell.replay_control(traces, "odin/appscreens/fence/replay", "FENCE_MUTANT=ask_repeats",
                         "answered_waits_run", 5, "post", ignored="none")


def dropped_create(directory, binaries):
    """Kill the product mutation by the precise worker outcome."""
    # The shell harness loads this module by filename to inspect MUTANTS.
    # Load the consumer only when executing the control, by its exact path.
    spec = importlib.util.spec_from_file_location("app_instances_gate", Path(__file__).with_name("gate.py"))
    gate = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(gate)
    clean = binaries / "driver"
    before = check.private(directory / "creation-before")
    gate.profile_bootstrap_part(before, clean)
    mutant = directory / "drop-create-driver"
    subprocess.run(["odin", "build", "tests/app_instances/driver", "-vet", check_modes.tool(),
                    "-define:SETTINGS_SCREEN_MUTANT=drop_create", f"-out:{mutant}"], cwd=ROOT, check=True)
    box = check.Box(directory, "creation-mutant")
    done = box.run(mutant, "profile_bootstrap_reopen", str(box.base), code=1)
    check.equal((done.stdout, done.stderr), (b"", b"driver: Settings create outcome was unsupported\n"),
                "the dropped Create outcome")
    check.equal(list(box.home.iterdir()), [], "HOME of dropped Create")
    after = check.private(directory / "creation-after")
    gate.profile_bootstrap_part(after, clean)
    print("mutant drop_create returned unsupported between two clean journeys", flush=True)


def main():
    directory, binaries = Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve()
    if not fault_controls.wanted("verify:app-instances", [
            row for switch, value in dict.fromkeys([*((switch, value) for switch, value, _, _ in MUTANTS), ("SETTINGS_SCREEN_MUTANT", "drop_create")])
            for row in fault_controls.defines(switch, (value,), "odin")
        ]):
        return
    directory.mkdir(parents=True, mode=0o700)
    packages = [m[2] for m in MUTANTS]
    harness.clean(binaries, directory, "before", packages)
    harness.each(lambda entry: harness.mutant(directory, *entry), MUTANTS)
    repeated_replay(directory)
    dropped_create(directory, binaries)
    harness.clean(binaries, directory, "after", packages)


if __name__ == "__main__":
    main()
