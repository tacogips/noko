"""Compile targeted decision and transition mutants and require each to be caught.

Usage: python mutants.py NEW_STAGING_DIR ITF_DIR

Decision mutants edit a staged copy of odin/runhost/reservation.odin. The
checkout is never written. A mutant that fails to compile is a failure.
"""
from pathlib import Path
import shutil
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[2]
sys.path.append(str(ROOT / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402
ORIGINAL = "return authority == .Verified && host_name == .Absent && run_name == .Absent"
DECISION = {
    "ignore_host": ("singletonHostTest",
                    "return authority == .Verified && host_name != .Unknown && run_name == .Absent"),
    "ignore_run": ("singletonRunTest",
                   "return authority == .Verified && host_name == .Absent && run_name != .Unknown"),
    "admit_unknown": ("uncertaintyTest",
                      "return authority == .Verified && host_name != .Occupied && run_name != .Occupied"),
    "admit_bad_authority": ("brokenOwnerTest",
                            "return (authority == .Verified || authority == .Unverified) && "
                            "host_name == .Absent && run_name == .Absent"),
}
TRANSITION = {"free_on_prune": "pruneTest", "block_neighbour": "neighbourTest"}


def stage(folder):
    folder.mkdir()
    for child in ROOT.iterdir():
        if child.name not in ("odin", "tests", ".raven", ".git"):
            (folder / child.name).symlink_to(child, target_is_directory=child.is_dir())
    (folder / "odin").mkdir()
    for child in (ROOT / "odin").iterdir():
        if child.name != "runhost":
            (folder / "odin" / child.name).symlink_to(child, target_is_directory=child.is_dir())
    shutil.copytree(ROOT / "odin/runhost", folder / "odin/runhost")
    shutil.copytree(ROOT / "tests/run_identity/replay", folder / "tests/run_identity/replay")


def build(folder, output, *defines):
    subprocess.run(["odin", "build", str(folder / "tests/run_identity/replay"), "-vet",
                    f"-out:{output}", *check_modes.plain(), *defines], check=True, timeout=600)


def replay(binary, trace):
    return subprocess.run([str(binary), str(trace)], capture_output=True, text=True, timeout=60)


def main():
    folder, traces = Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve()
    if not fault_controls.wanted("verify:run-identity", [
        *((name, "odin/runhost/reservation.odin", ORIGINAL) for name in DECISION),
        *fault_controls.defines("RI_MUTANT", TRANSITION, "tests/run_identity/replay"),
        ]):
        return
    stage(folder)
    source = folder / "odin/runhost/reservation.odin"
    pristine = source.read_text()
    if pristine.count(ORIGINAL) != 1:
        raise SystemExit("ambiguous decision mutation site")
    clean = folder / "clean"
    build(folder, clean)
    cases = [*DECISION.items(), *((name, (witness, None)) for name, witness in TRANSITION.items())]
    for name, (witness, body) in cases:
        trace = traces / f"{witness}.itf.json"
        control = replay(clean, trace)
        if control.returncode != 0:
            raise SystemExit(f"{name}: unclean baseline {control.stdout}{control.stderr}")
        binary = folder / name
        if body is None:
            build(folder, binary, f"-define:RI_MUTANT={name}")
        else:
            source.write_text(pristine.replace(ORIGINAL, body))
            try:
                build(folder, binary)
            finally:
                source.write_text(pristine)
        result = replay(binary, trace)
        if result.returncode != 1 or f"mismatch {trace} step " not in result.stdout:
            raise SystemExit(f"{name}: survived {result.returncode} {result.stdout}{result.stderr}")
        print(f"killed {name}: {result.stdout.strip().rsplit('/', 1)[-1]}", flush=True)
    if source.read_bytes() != (ROOT / "odin/runhost/reservation.odin").read_bytes():
        raise SystemExit("staged source was not restored")


if __name__ == "__main__":
    main()
