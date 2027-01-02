"""Run refusal controls against the standalone Darwin deskproof cut executable."""

import argparse
from contextlib import contextmanager
import fcntl
import os
from pathlib import Path
import re
import subprocess
import tempfile


B_PIN = "02" * 16 + ":" + "ab" * 32
A_PIN = "01" * 16 + ":" + "cd" * 32
C_PIN = "03" * 16 + ":" + "ef" * 32
PINS = (B_PIN, A_PIN, C_PIN)


@contextmanager
def directory_fd(path):
    fd = os.open(path, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC)
    try:
        yield fd
    finally:
        os.close(fd)


def inventory(root):
    entries = {}
    for path in [root, *root.rglob("*")]:
        info = path.lstat()
        name = path.relative_to(root)
        body = path.read_bytes() if path.is_file() else None
        entries[name] = (info.st_dev, info.st_ino, info.st_mode, info.st_mtime_ns, body)
    return entries


def refuse(helper, scratch, cwd, label, args, fd, status, field):
    before = inventory(scratch.parent)
    result = subprocess.run(
        [helper, *args], pass_fds=(fd,), cwd=cwd, stdin=subprocess.DEVNULL,
        env={"HOME": str(cwd), **dict.fromkeys(("TMPDIR", "TMP", "TEMP"), str(scratch))},
        capture_output=True, timeout=60, check=False,
    )
    lines = result.stderr.splitlines()
    first_field = re.search(rb"(?:^| )field=([^ ]+)", lines[0]) if lines else None
    observed = first_field[1].decode("ascii") if first_field else None
    if (result.returncode, observed, result.stdout) != (status, field, b""):
        raise AssertionError(
            f"{label}: exit={result.returncode}, first field={observed!r}, "
            f"stdout={result.stdout!r}, stderr={result.stderr!r}"
        )
    if inventory(scratch.parent) != before:
        raise AssertionError(f"{label}: refusal changed the private directory inventory")
    print(f"{label}: exit={status} first field={field}", flush=True)


def controls(helper, root):
    scratch = root / "scratch"
    run = scratch / "run.controls"
    workspace = run / "workspace"
    for path in (scratch, run, workspace, run / "install"):
        path.mkdir(mode=0o700)
    (workspace / "sentinel").write_bytes(b"unchanged workspace")
    outside = root / "run.outside"
    outside.mkdir(mode=0o700)

    with directory_fd(run) as fd, directory_fd(outside) as outside_fd:
        args = (str(fd), *PINS)
        refuse(helper, scratch, scratch, "missing pin", args[:-1], fd, 2, "argv")
        refuse(helper, scratch, scratch, "extra argument", (*args, "extra"), fd, 2, "argv")
        for spelling in ("", "-1", "+1", " 1", "1x", "2147483648", "9" * 40):
            refuse(helper, scratch, scratch, f"descriptor {spelling!r}",
                   (spelling, *PINS), fd, 2, "RUN_FD")
        refuse(helper, scratch, scratch, "unopened descriptor at decimal limit",
               ("2147483647", *PINS), fd, 1, "command.runPath")
        refuse(helper, scratch, scratch, "unlocked run", args, fd, 1, "command.runLease")

        fcntl.flock(outside_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        refuse(helper, scratch, scratch, "leased directory outside TMPDIR",
               (str(outside_fd), *PINS), outside_fd, 1, "command.runPath")
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)

        bad_pins = {
            "B_PIN": (0, (B_PIN[:-1], B_PIN + "0", B_PIN.replace(":", "/"))),
            "A_PIN": (1, (A_PIN[:-1] + "g", A_PIN.upper(), "0" * 32 + A_PIN[32:])),
            "C_PIN": (2, (C_PIN[:33] + "0" * 64, C_PIN[1:] + "0")),
        }
        for name, (index, spellings) in bad_pins.items():
            for variant, spelling in enumerate(spellings, 1):
                pins = list(PINS)
                pins[index] = spelling
                refuse(helper, scratch, scratch, f"{name} malformed variant {variant}",
                       (str(fd), *pins), fd, 2, name)
        duplicate_generation = B_PIN[:32] + C_PIN[32:]
        refuse(helper, scratch, scratch, "duplicate generation with different digest",
               (str(fd), B_PIN, A_PIN, duplicate_generation), fd, 1, "command.pin")

        (run / "install").rmdir()
        refuse(helper, scratch, scratch, "leased run missing install directory",
               args, fd, 1, "command.directories")
        with directory_fd(run) as probe:
            try:
                fcntl.flock(probe, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                pass
            else:
                raise AssertionError("cut refusal released the borrowed run lease")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--cut-helper", type=Path, required=True)
    options = parser.parse_args()
    helper = options.cut_helper.resolve(strict=True)
    with tempfile.TemporaryDirectory(prefix="deskproof-cut.", dir=os.environ["TMPDIR"]) as work:
        controls(helper, Path(work).resolve())


if __name__ == "__main__":
    main()
