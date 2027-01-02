#!/usr/bin/env python3
"""Exercise foreground custody through the native desktopjobs owner and real CLI.

Usage: python3 -B tests/app_instances/desktop_jobs.py NOKO DRIVER PRIVATE_SCRATCH

The two executables are copied into a private installation for each case. The
driver uses the same public custody service as the shell without opening a
window. Each case leaves complete logs, including the deliberately killed
parent's exit, under PRIVATE_SCRATCH.
"""

from contextlib import contextmanager
import fcntl
import hashlib
import json
import os
from pathlib import Path
import selectors
import shutil
import signal
import subprocess
import sys
import tempfile
import time

MARKER = "desktop-job-synthetic-literal"
PLAN = {
    "format": "noko-local-v1",
    "id": "custody",
    "entryStepId": "s",
    "nodes": [{"kind": "literal", "id": "n", "text": MARKER}],
    "steps": [{"id": "s", "nodeId": "n"}],
    "transitions": [],
}


def require(condition, explanation):
    if not condition:
        raise AssertionError(explanation)


def until(check, label, seconds=8):
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        found = check()
        if found:
            return found
        time.sleep(0.01)
    raise AssertionError(f"timed out waiting for {label}")


def gone(pid):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return True
    return False


def available(path):
    with path.open("rb") as handle:
        try:
            fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return False
        return True


class Case:
    def __init__(self, base, name, noko, driver):
        self.base = base / name
        self.base.mkdir(mode=0o700)
        self.home = self.base / "home"
        self.home.mkdir(mode=0o700)
        self.install = self.base / "bin"
        self.install.mkdir(mode=0o700)
        self.binary = Path(shutil.copy2(noko, self.install / "noko"))
        self.driver = Path(shutil.copy2(driver, self.install / "desktop-job-driver"))
        self.env = {"HOME": str(self.home), "TMPDIR": str(self.base), "PATH": "/usr/bin:/bin"}
        self.app = self.home / ".noko" / "nokoapp"
        self.run = self.app / "runs" / "1"
        self.slot = self.app / "run"
        self.ordinal = 0
        self.token = None
        (self.base / "images.json").write_text(json.dumps({
            p.name: {"sha256": hashlib.sha256(p.read_bytes()).hexdigest(), "mode": oct(p.stat().st_mode)}
            for p in (self.binary, self.driver)
        }) + "\n")

    def cli(self, *args, code=0):
        with self.process(self.binary, args) as p:
            data = self.finish(p, expect=code)
        return data

    def seed(self):
        source = self.base / "custody.json"
        source.write_text(json.dumps(PLAN) + "\n")
        source.chmod(0o600)
        self.cli("workflow", "register", source.name)
        self.cli("workflow", "list")
        detail = json.loads(self.cli("workflow", "catalog", "show", "custody"))
        self.token = detail["snapshot"]
        require(self.token.endswith("/custody/1"), "seeded snapshot")

    @contextmanager
    def process(self, path, args):
        self.ordinal += 1
        log = self.base / f"{self.ordinal:02d}-{path.name}.log"
        with subprocess.Popen([str(path), *args], cwd=self.base, env=self.env, stdin=subprocess.DEVNULL,
                              stdout=subprocess.PIPE, stderr=subprocess.STDOUT) as p:
            p.log_path = log
            p.prefix = b""
            try:
                yield p
            finally:
                if not log.exists():
                    if p.poll() is None:
                        p.kill()
                    out, _ = p.communicate(timeout=10)
                    self.record(p, p.prefix + out)

    def record(self, p, data):
        p.log_path.write_bytes(repr(p.args).encode() + b"\n" + data + f"\n[exit {p.returncode}]\n".encode())
        print(f"exit {p.returncode} {p.log_path}", flush=True)

    def finish(self, p, expect, timeout=16):
        out, _ = p.communicate(timeout=timeout)
        data = p.prefix + out
        self.record(p, data)
        require(p.returncode == expect, f"expected exit {expect}, see {p.log_path}")
        return data

    def first_line(self, p, prefix):
        with selectors.DefaultSelector() as events:
            events.register(p.stdout, selectors.EVENT_READ)
            require(events.select(8), f"no {prefix!r} report from {p.args[0]}")
        p.prefix = p.stdout.readline()
        require(p.prefix.startswith(prefix), f"did not observe {prefix!r}: {p.prefix!r}")
        return p.prefix.decode().split()

    def invoke(self, mode):
        return self.process(self.driver, (mode, str(self.home), self.token))

    def no_journal(self):
        require(self.run.is_dir() and not list(self.run.iterdir()), "unexpected journal or run effect")


def normal(base, noko, driver):
    c = Case(base, "normal", noko, driver)
    c.seed()
    # A copied public command after the private verb has no inherited peer,
    # owner or slot and cannot publish anything.
    c.cli("__desktop-job", "workflow", "run", "--store", str(c.run),
          "--run-id", "1", "--catalog-snapshot", c.token, code=2)
    require(not c.run.exists(), "bare private entry opened a run")
    with c.invoke("normal") as p:
        require(b"job Completed true 0 false\n" in c.finish(p, 0), "missing exact owned wait")
    status = json.loads(c.cli("workflow", "status", "--store", str(c.run), "--run-id", "1"))
    require(status["terminal"]["cause"] == "succeeded" and len(status["receipts"]) == 1, "terminal winner and exactly one execution receipt")
    expected_hash = hashlib.sha256(MARKER.encode()).hexdigest()
    require(status["terminal"]["sink"]["hash"] == expected_hash, "confirmed workflow fixture output missing")
    require(available(c.slot / "desktop-0.lock"), "lifetime lock leaked")
    require(len(list(c.run.glob("h-*"))) == 1, "duplicate launch created another run")


def swapped_image(base, noko, driver):
    c = Case(base, "substitution", noko, driver)
    c.seed()
    with c.invoke("swapped") as p:
        c.first_line(p, b"ready")
        replacement = c.install / "replacement"
        replacement.write_bytes(b"synthetic substituted image\n")
        replacement.chmod(0o700)
        replacement.replace(c.binary)
        (c.slot / "release").touch(mode=0o600)
        require(b"job Failed false 0 false\n" in c.finish(p, 0), "substitution was issued")
    c.no_journal()


def parent_loss(base, noko, driver):
    c = Case(base, "parent-loss-before-release", noko, driver)
    c.seed()
    child = None
    try:
        with c.invoke("hold-intent") as p:
            _, index, pid, generation = c.first_line(p, b"intent")
            require(generation == "1", "unexpected first generation")
            child = int(pid)
            os.kill(child, signal.SIGSTOP)
            lock = c.slot / f"desktop-{index}.lock"
            record = c.slot / f"desktop-{index}.record"
            require(not available(lock), "child has no lifetime lock")
            before = record.read_bytes()
            # Only the elected parent is killed. The actual child is kept
            # alive independently through replacement.
            p.kill()
            c.finish(p, -signal.SIGKILL)
        with c.invoke("recover") as p:
            require(b"recovery true false false\n" in c.finish(p, 0), "replacement reused a live child's slot")
        require(record.read_bytes() == before, "replacement rewrote unresolved intent")
        require(not available(lock), "replacement released the old child's lock")
        os.kill(child, signal.SIGCONT)
        until(lambda: gone(child), "kernel exit of the original child")
        child = None
        require(available(lock), "lifetime remained held after independent exit")
        with c.invoke("recover") as p:
            require(b"recovery true true false\n" in c.finish(p, 0), "orphan exit was lost or mistaken for waitpid")
        require(record.read_bytes() == before, "indeterminate catalog intent was retired as a winner")
        c.no_journal()
    finally:
        if child is not None and not gone(child):
            os.kill(child, signal.SIGKILL)
            until(lambda: gone(child), "fixture child cleanup")


def main():
    if len(sys.argv) != 4:
        raise SystemExit(__doc__)
    noko, driver, scratch = map(lambda p: Path(p).resolve(strict=True), sys.argv[1:])
    require(scratch.is_dir() and scratch.stat().st_mode & 0o777 == 0o700, "PRIVATE_SCRATCH must have mode 0700")
    base = Path(tempfile.mkdtemp(prefix="desktop-jobs.", dir=scratch))
    normal(base, noko, driver)
    swapped_image(base, noko, driver)
    parent_loss(base, noko, driver)


if __name__ == "__main__":
    main()
