"""Mutation controls for `noko sandbox run`: each seeded defect builds and makes
exactly its named case fail; a clean run comes before and after. The two
defects of the stop order are seen by the replay of one model trace.

usage: mutants.py <dir>
"""
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import subprocess
import sys

import check

sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import fault_controls  # noqa: E402

MUTANTS = {
    "exec_writable": "exec_from_writable",
    "network_open": "network",
    "reserved_open": "reserved_refused",
    "env_unfiltered": "environment_names",
    "leader_only": "background_child",
    "folder_kept": "folder_removed",
    "sink_hup": "closed_reader",
    "chld_ignored": "inherited_signals",
    "hup_taken": "inherited_signals",
}
REPLAY_MUTANTS = {
    "reap_early": "late_fork_run",
    "confirm_early": "exiting_member_run",
}


def build(directory, source, name):
    out = directory / f"{Path(source).name}-{name or 'clean'}"
    define = [f"-define:SANDBOX_MUTANT={name}"] if name else []
    subprocess.run(["odin", "build", str(check.ROOT / source), "-vet", "-o:none", f"-out:{out}", *define],
                   cwd=check.ROOT, check=True, timeout=check.PROCESS_LIMIT)
    return out


def replay_mutants(directory):
    check.quint(directory, "test", str(check.MODEL), "--match", "^(late_fork_run|exiting_member_run)$",
                "--backend", "rust", "--seed=12345", "--out-itf", str(directory / "{test}.itf.json"))
    names = ["", *REPLAY_MUTANTS]
    with ThreadPoolExecutor(check.WORKERS) as pool:
        replays = dict(zip(names, pool.map(lambda n: build(directory, "odin/sandbox/replay", n), names)))
    for name, trace in REPLAY_MUTANTS.items():
        path = str(directory / f"{trace}.itf.json")
        subprocess.run([str(replays[""]), path], check=True, timeout=check.PROCESS_LIMIT)
        seen = subprocess.run([str(replays[name]), path], capture_output=True, timeout=check.PROCESS_LIMIT)
        check.require(seen.returncode == 1 and b"step gave" in seen.stderr,
                      f"mutant {name} was not seen by {trace}: {seen.returncode} {seen.stderr!r}")
        print(f"mutant {name} diverges in {trace}", flush=True)


def main():
    if not fault_controls.wanted("verify:sandbox-run", fault_controls.defines(
        "SANDBOX_MUTANT", [*MUTANTS, *REPLAY_MUTANTS], "odin/sandbox")):
        return
    directory = Path(sys.argv[1]).resolve()
    directory.mkdir(parents=True, mode=0o700)
    replay_mutants(directory)
    names = ["", *MUTANTS]
    with ThreadPoolExecutor(check.WORKERS) as pool:
        drivers = dict(zip(names, pool.map(lambda n: build(directory, "tests/sandbox_run/driver", n), names)))

    def run(name, label):
        print(f"== {label}", flush=True)
        return check.run_cases(drivers[name], [], directory / label)

    failed = run("", "clean-before")
    check.require(not failed, f"clean run failed: {failed}")
    for name, case in MUTANTS.items():
        failed = run(name, name)
        check.require(sorted(failed) == [case],
                      f"mutant {name} failed {sorted(failed)}, expected only {case}: {failed}")
        print(f"mutant {name} failed {case} only", flush=True)
    failed = run("", "clean-after")
    check.require(not failed, f"clean run failed: {failed}")


if __name__ == "__main__":
    main()
