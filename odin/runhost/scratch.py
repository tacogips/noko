"""Private fixture placement for the Raven-owned test run."""
import os
from contextlib import contextmanager
from pathlib import Path
import re
import stat
import tempfile

ROOT = Path(__file__).resolve().parents[2]


def active_run():
    hint = os.environ.get("RAVEN_RUN_DIR")
    if not hint:
        return None
    path = Path(hint)
    parent = (ROOT / ".raven").resolve(strict=True)
    if not path.is_absolute() or path.parent.resolve(strict=True) != parent or not re.fullmatch(r"run\.[0-9a-f]{16}", path.name):
        raise ValueError("invalid Raven run directory")
    path = parent / path.name
    info = path.lstat()
    if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.geteuid() or stat.S_IMODE(info.st_mode) != 0o700:
        raise ValueError("invalid Raven run directory ownership or mode")
    return path


def fixture_cwd():
    root = active_run()
    if root is None:
        return None
    path = Path(tempfile.mkdtemp(prefix="fixture-", dir=root))
    (path / ".raven").mkdir()
    return path


@contextmanager
def fixture_directory(evidence):
    """Retain Raven fixtures for the run; clean standalone fixtures normally."""
    root = active_run()
    if root is not None:
        yield tempfile.mkdtemp(prefix="fixture-", dir=root)
    else:
        with tempfile.TemporaryDirectory(dir=evidence) as path:
            yield path
