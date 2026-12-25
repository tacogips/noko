"""Compile three isolated faults, requiring the named failure and a clean restoration."""
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

ROOT = Path.cwd()
PACKAGE = ROOT / "odin/runstore"
sys.path.insert(0, str(ROOT / "odin/runhost"))
from scratch import active_run, fixture_cwd
sys.path.append(str(Path(__file__).resolve().parents[3] / "scripts"))
import check_modes  # noqa: E402
CASES = [
    ("types.odin", "expected.revision != actual.revision || expected.digest != actual.digest",
     "expected.digest != actual.digest", "head_comparison_precedence"),
    ("barrier_darwin.odin", " if posix.fsync(posix.FD(directory)) != .OK {return .IO}",
     "", "selected_barrier_requires_live_descriptors"),
    ("rebuild_darwin.odin", "owner.recovery_required = candidate.terminal.cause == .None",
     "owner.recovery_required = false", "recovery_fence"),
]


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
    scratch = active_run()
    binaries = Path(tempfile.mkdtemp(prefix="mutations-", dir=scratch)) if scratch else folder
    for filename, before, after, test in CASES:
        src = pkg / filename
        pristine = src.read_text()
        if pristine.count(before) != 1:
            raise ValueError(f"ambiguous mutation {test}")
        for phase in ("clean", "mutant", "restored"):
            src.write_text(pristine.replace(before, after) if phase == "mutant" else pristine)
            name = f"{test}-{phase}"
            exe = binaries / name
            if test == "recovery_fence":
                subprocess.run(["odin", "build", pkg / "replay", *check_modes.plain(), "-vet", f"-out:{exe}"],
                               check=True, timeout=180)
                cmd = [exe, trace]
                expected = "step 5 action takeover kind ACTION_REJECTED"
                success = "Replayed 1 trace"
            else:
                cmd = ["odin", "test", pkg, *check_modes.plain(), "-vet", "-define:ODIN_TEST_THREADS=1",
                       f"-define:ODIN_TEST_NAMES=runstore.{test}", f"-out:{exe}"]
                expected = f"runstore.{test}"
                success = "The test was successful"
            proc = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                  text=True, timeout=240, cwd=fixture_cwd())
            (folder / f"{name}.log").write_text(proc.stdout)
            print(name, proc.returncode, flush=True)
            if phase == "mutant":
                if proc.returncode != 1 or expected not in proc.stdout or (
                        test != "recovery_fence" and "Finished 1 test" not in proc.stdout):
                    raise ValueError(f"wrong failure {name}: {proc.stdout[-900:]}")
            elif proc.returncode or success not in proc.stdout:
                raise ValueError(f"unclean baseline {name}: {proc.stdout[-900:]}")
        if src.read_bytes() != (PACKAGE / filename).read_bytes():
            raise ValueError(f"source changed {test}")


if __name__ == "__main__":
    verify(Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve())
