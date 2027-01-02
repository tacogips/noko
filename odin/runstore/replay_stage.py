"""Stage a private copy of runstore whose release probe works outside a test build.

Usage: python -B odin/runstore/replay_stage.py FOLDER
Creates FOLDER under .raven and prints the replay package inside it. The lateFail
rows of the model need a failed release, which the checkout's own build cannot
inject. check.py and the test:runstore task build the printed package."""
from pathlib import Path
import shutil
import sys

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
import fault_controls  # noqa: E402

PACKAGE = ROOT / "odin/runstore"
SWITCH = ("RELEASE_FAULTS :: ODIN_TEST", "RELEASE_FAULTS :: true")
ARM = ("s.late = {fail_at = releases}", "s.late = {}")


def copy_tree(folder):
    """A new source tree at `folder` with its own runstore and links to every
    other package. Returns the copied package."""
    folder.mkdir()
    odin = folder / "odin"
    odin.mkdir()
    (folder / "vendor").symlink_to(ROOT / "vendor", target_is_directory=True)
    # runstore -> runstate -> flowcore -> flowgraph -> flowplan. Odin
    # resolves #load relative to the staged path, including linked packages.
    fixture = Path("examples/workflows/fanout.json")
    (folder / fixture).parent.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(ROOT / fixture, folder / fixture)
    for child in (ROOT / "odin").iterdir():
        if child.is_dir() and child != PACKAGE:
            (odin / child.name).symlink_to(child, target_is_directory=True)
    package = odin / "runstore"
    shutil.copytree(PACKAGE, package)
    return package


def replace_once(path, before, after):
    text = path.read_text()
    if text.count(before) != 1:
        raise ValueError(f"{path.name}: expected one {before!r}")
    path.write_text(text.replace(before, after))


def stage(folder):
    """The replay package of an instrumented copy."""
    package = copy_tree(folder)
    fault_controls.adapt(package / "release_probe.odin", *SWITCH)
    return package / "replay"


def unarmed(folder):
    """Keep the probe but suppress the failed release."""
    replay = stage(folder)
    replace_once(replay / "main.odin", *ARM)
    return replay


if __name__ == "__main__":
    print(stage(Path(sys.argv[1]).resolve()))
