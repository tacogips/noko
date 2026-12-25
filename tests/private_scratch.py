"""Private fixture directories for harnesses of commands that refuse shared ancestors.

Several commands refuse a private root below a directory that other users can
write. A checkout can live on a volume whose root is group writable, and then
the Raven run directory cannot hold such fixtures. The rule is right, so the
fixtures move and nothing is weakened: they go to the same checkout-hashed build
root layout below the Darwin per-user temporary directory. Binaries, logs and
traces stay in the Raven run directory.
"""
import atexit
import os
from pathlib import Path
import shutil
import stat
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]


def unsafe_ancestor(path):
    """The first ancestor of path that has a foreign owner or that others can write."""
    for part in Path(path).parents:
        info = part.lstat()
        if info.st_uid not in (0, os.geteuid()) or stat.S_IMODE(info.st_mode) & 0o022:
            return part
    return None


def private_scratch(preferred):
    """A new 0700 directory below preferred when that is private, else below the
    per-user temporary directory. Only the new directory is removed at exit."""
    base = Path(os.path.realpath(preferred))
    if unsafe_ancestor(base / "x") is not None:
        user_tmp = subprocess.run(["getconf", "DARWIN_USER_TEMP_DIR"], check=True, stdout=subprocess.PIPE,
                                  stdin=subprocess.DEVNULL, timeout=30).stdout.decode().strip()
        env = dict(os.environ, ODIN_BUILD_ROOT=os.path.join(os.path.realpath(user_tmp), "odin"))
        found = subprocess.run([sys.executable, "-B", str(ROOT / "scripts" / "odin_paths.py")], check=True, env=env,
                               cwd=ROOT, stdout=subprocess.PIPE, stdin=subprocess.DEVNULL, timeout=60)
        base = Path(found.stdout.decode().strip())
    offending = unsafe_ancestor(base / "x")
    if offending is not None:
        sys.exit(f"no private place for fixtures: {offending} is writable by others or has a foreign owner")
    path = Path(tempfile.mkdtemp(prefix="run.", dir=base)).resolve()
    path.chmod(0o700)
    atexit.register(shutil.rmtree, path, True)
    return path
