"""Owned scratch, child processes, store snapshots and action records."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
WAIT = 60


def owned_run():
    """A private directory under the Raven run, or under the checkout build root."""
    parent = os.environ.get("RAVEN_RUN_DIR")
    if not parent:
        sys.path.insert(0, str(ROOT / "scripts"))
        from odin_paths import build_dir
        parent = build_dir(ROOT)
    return Path(tempfile.mkdtemp(prefix="run.", dir=parent)).resolve(strict=True)


def child_env(scratch):
    home = scratch / "home"
    home.mkdir(mode=0o700, exist_ok=True)
    return {"PATH": "/usr/bin:/bin", "HOME": str(home),
            "TMPDIR": str(scratch), "TMP": str(scratch), "TEMP": str(scratch)}


def canonical(value):
    return json.dumps(value, sort_keys=True)


def snapshot(root):
    """Relative path, mode, inode, nanosecond mtime and bytes of a whole tree."""
    seen = []
    for path in [root, *sorted(root.rglob("*"))]:
        info = path.lstat()
        if path.is_symlink():
            data = os.readlink(path)
        elif path.is_file():
            data = path.read_bytes()
        else:
            data = None
        seen.append((str(path.relative_to(root)), info.st_mode, info.st_ino, info.st_mtime_ns, data))
    return seen


class Journey:
    """One case on fresh fixtures. Every action compares expected and observed."""

    def __init__(self, case, scratch, binary, driver, log):
        self.case = case
        self.work = scratch / case
        self.work.mkdir(mode=0o700)
        self.env = child_env(self.work)
        self.binary = binary
        self.driver = driver
        self.log = log
        self.secrets = []
        self.actions = []

    def redact(self, text):
        for secret in self.secrets:
            text = text.replace(secret, "<redacted>")
        return text

    def note(self, text):
        self.log.append(self.redact(text) + "\n")

    def private_dir(self, name):
        path = self.work / name
        path.mkdir(mode=0o700)
        return path

    def fixture(self, name, data):
        path = self.work / name
        path.write_bytes(data)
        return path

    def cli(self, args, stdin=b"", pass_fds=(), env=None):
        result = subprocess.run([str(self.binary), *map(str, args)], cwd=self.work, env=env or self.env,
                                input=stdin, capture_output=True, timeout=WAIT, pass_fds=pass_fds)
        actual = (result.returncode, result.stdout.decode("utf-8"), result.stderr.decode("utf-8"))
        self.note(f"cli {args[:2]}: {actual!r}")
        return actual

    def act(self, name, expected, observed):
        self.actions.append((name, expected, observed))
        if canonical(expected) != canonical(observed):
            self.note(f"action {name}: expected {expected!r}, got {observed!r}")
            raise AssertionError(self.redact(f"{name}: expected {expected!r}, got {observed!r}"))
        self.note(f"action {name}: ok")

    def exact(self, name, args, code, out="", err="", stdin=b""):
        actual = self.cli(args, stdin)
        self.act(name, dict(code=code, stdout=out, stderr=err),
                 dict(code=actual[0], stdout=actual[1], stderr=actual[2]))
        return actual

    def read(self, name, store, args, code, out="", err=""):
        """An exact CLI read that must leave the store identical."""
        before = snapshot(store)
        actual = self.cli(args)
        self.act(name, dict(code=code, stdout=out, stderr=err, storeUnchanged=True),
                 dict(code=actual[0], stdout=actual[1], stderr=actual[2],
                      storeUnchanged=snapshot(store) == before))
        return actual
