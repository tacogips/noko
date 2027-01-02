"""Offscreen desktop owner journey. All timed children belong to this test."""
import os
from pathlib import Path
import signal
import socket
import subprocess
import sys
import time


def require(condition, message):
    if not condition:
        raise AssertionError(message)


def wait_for(predicate, label, seconds=8):
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        result = predicate()
        if result:
            return result
        time.sleep(0.01)
    raise AssertionError(f"timed out waiting for {label}")


class Fixture:
    def __init__(self, driver, scratch, existing_home=False):
        self.scratch = scratch
        self.home = scratch / "home"
        if existing_home:
            require(scratch.is_dir() and self.home.is_dir(), "missing private web fixture")
            require(not self.home.is_symlink() and self.home.stat().st_mode & 0o077 == 0,
                    "unsafe private web fixture")
        else:
            scratch.mkdir(mode=0o700)
            self.home.mkdir(mode=0o700)
        self.run = self.home / ".noko" / "nokoapp" / "run"
        self.driver = driver
        self.children = []

    def __enter__(self):
        return self

    def __exit__(self, kind, error, trace):
        for child, _ in self.children:
            if child.poll() is None:
                child.kill()
            child.wait(timeout=5)
        for index, (child, log) in enumerate(self.children):
            print(f"owner fixture {index} exit {child.returncode} log {log}")

    def start(self, *args):
        log = self.scratch / f"owner-{len(self.children)}.log"
        with log.open("wb") as output:
            child = subprocess.Popen(
                [str(self.driver), *(args[:1] or ("owner",)), str(self.scratch), *args[1:]],
                cwd=self.scratch, env={"HOME": str(self.home), "TMPDIR": str(self.scratch)},
                stdin=subprocess.DEVNULL, stdout=output, stderr=output,
            )
        pair = (child, log)
        self.children.append(pair)
        return pair

    def race(self):
        first, second = self.start(), self.start()

        def winner():
            pair = [item for item in (first, second) if "hidden" in item[1].read_text().splitlines()]
            require(len(pair) <= 1, "two shells opened")
            return pair[0] if pair else None

        own = wait_for(winner, "elected hidden shell")
        client = second if own == first else first
        self.exit(client, 0, ["attached"])
        wait_for(lambda: self.lines(own) == ["hidden", "open"], "one acknowledged Open")
        require(own[0].poll() is None and winner() == own, "the elected shell exited")
        return own

    def profile(self, action):
        self.exit(self.start("owner-profile", action), 0, [])

    def ready(self, profile):
        def read():
            try:
                image = (self.run / "app.ready").read_bytes()
            except FileNotFoundError:
                return None
            if len(image) >= 217 and image[185 : 185 + image[184]] == profile.encode():
                return image
            return None

        return wait_for(read, "rotated profile readiness")

    def put(self, name, value):
        # A private replacement gives the real decoder a complete, immutable
        # fixture record. Captured capability bytes stay in the private HOME.
        temp = self.run / "fixture.tmp"
        with os.fdopen(os.open(temp, os.O_WRONLY | os.O_EXCL | os.O_CREAT, 0o600), "wb") as stream:
            stream.write(value)
            stream.flush()
            os.fsync(stream.fileno())
        temp.replace(self.run / name)

    @staticmethod
    def lines(pair):
        return pair[1].read_text().splitlines()

    def exit(self, pair, status, output=None):
        actual = pair[0].wait(timeout=8)
        require(actual == status, f"unexpected exit {actual} in {pair[1]}")
        if output is not None:
            require(self.lines(pair) == output, f"unexpected events in {pair[1]}")


def owner_journey(driver, scratch):
    with Fixture(driver, scratch / "race") as f:
        with socket.socket() as occupied:
            occupied.bind(("127.0.0.1", 0))
            occupied.listen()
            old = f.race()
            lock = (f.run / "app.lock").stat()
            captured = bytearray((f.run / "app.reply").read_bytes())
            captured[7] = 2  # The recorded acknowledgement carries the exact Open fields.
            old[0].kill()
            f.exit(old, -signal.SIGKILL, ["hidden", "open"])
            f.put("app.open", captured)
            fresh = f.race()
            require((f.run / "app.lock").stat().st_ino == lock.st_ino, "app lock was replaced")
            f.put("app.open", b"damaged")
            wait_for(lambda: not (f.run / "app.open").exists(), "discarded malformed Open")
            f.put("app.open", captured)
            wait_for(lambda: not (f.run / "app.open").exists(), "discarded stale Open")
            f.exit(f.start(), 0, ["attached"])
            wait_for(lambda: f.lines(fresh) == ["hidden", "open", "open"], "fresh activation")
            (f.scratch / "quit").touch()
            f.exit(fresh, 0, ["hidden", "open", "open", "joined"])
            require(not (f.run / "app.ready").exists(), "readiness survived shutdown")

    with Fixture(driver, scratch / "shutdown") as f:
        owner = f.start()
        wait_for(lambda: f.lines(owner) == ["hidden"] and (f.run / "app.ready").exists(), "ready hidden shell")
        (f.scratch / "hold").touch()
        wait_for(lambda: f.lines(owner) == ["hidden", "held"], "held shell")
        before = (f.run / "app.ready").read_bytes()
        client = f.start()
        wait_for(lambda: (f.run / "app.ready").read_bytes() != before, "consumed challenge")
        (f.scratch / "quit").touch()
        f.exit(owner, 0, ["hidden", "held", "joined"])
        f.exit(client, 1, ["driver: owner refused"])

    with Fixture(driver, scratch / "expiry") as f:
        owner = f.start()
        wait_for(lambda: f.lines(owner) == ["hidden"] and (f.run / "app.ready").exists(), "ready shell")
        (f.scratch / "hold").touch()
        wait_for(lambda: f.lines(owner) == ["hidden", "held"], "held shell")
        f.exit(f.start(), 1, ["driver: owner refused"])
        (f.scratch / "hold").unlink()
        f.exit(f.start(), 0, ["attached"])
        wait_for(lambda: f.lines(owner) == ["hidden", "held", "open"], "one activation after expiry")
        (f.scratch / "quit").touch()
        f.exit(owner, 0, ["hidden", "held", "open", "joined"])

    with Fixture(driver, scratch / "replacement") as f:
        owner = f.start()
        wait_for(lambda: f.lines(owner) == ["hidden"] and (f.run / "app.ready").exists(), "owner ready")
        (f.run / "app.lock").rename(f.run / "previous.lock")
        (f.run / "app.lock").touch(mode=0o600)
        f.exit(f.start(), 1, ["driver: owner refused"])
        require((f.run / "previous.lock").is_file(), "the replaced lock was removed")
        (f.scratch / "quit").touch()
        f.exit(owner, 1, ["hidden", "driver: owner close failed"])

    with Fixture(driver, scratch / "profiles") as f:
        f.profile("init")
        f.profile("create")
        owner = f.race()
        default = f.ready("default")
        captured = bytearray((f.run / "app.reply").read_bytes())
        captured[7] = 2
        f.profile("switch")
        team = f.ready("team")
        f.profile("default")
        returned = f.ready("default")
        require(default[168:176] != returned[168:176], "A to B to A reused a generation")
        (f.scratch / "observe-settings").touch()
        wait_for(lambda: "settings ready" in f.lines(owner), "current Settings projection")
        (f.scratch / "block").touch()
        wait_for(lambda: "mutation held" in f.lines(owner), "held feed")
        (f.scratch / "post").touch()
        wait_for(lambda: "mutation queued" in f.lines(owner), "queued removal")
        f.profile("remove")
        f.profile("create")
        new_default = f.ready("default")
        require(new_default[168:176] != returned[168:176], "replacement did not retire displayed actions")
        (f.scratch / "block").unlink()
        wait_for(lambda: "mutation refused" in f.lines(owner), "retired removal")
        f.profile("switch")
        recreated = f.ready("team")
        require(team[160:168] != recreated[160:168], "deleted member generation was reused")
        f.put("app.open", captured)
        wait_for(lambda: not (f.run / "app.open").exists(), "discarded pre-switch Open")
        f.exit(f.start(), 0, ["attached"])
        wait_for(lambda: f.lines(owner).count("open") == 2, "one Open on the recreated profile")
        (f.scratch / "quit").touch()
        f.exit(owner, 0, ["hidden", "open", "settings ready", "mutation held", "mutation queued", "mutation refused", "open", "joined"])

    with Fixture(driver, scratch / "models") as f:
        for name in ("fixture-work", "fixture-home"):
            (f.home / name).mkdir(mode=0o700)
        for name, contents in (("fixture-exe", b"#!/bin/sh\nexit 0\n"),
                               ("fixture-replacement", b"#!/bin/sh\nexit 9\n")):
            image = f.home / name
            image.write_bytes(contents)
            image.chmod(0o700)
        model = f"fixture-{os.getpid():x}-{time.monotonic_ns():x}"
        f.exit(f.start("owner-models", model), 0, ["models reviewed 2"])

    with Fixture(driver, scratch / "paths") as f:
        f.run.mkdir(mode=0o700, parents=True)
        (f.home / ".noko").chmod(0o700)
        f.run.parent.chmod(0o700)
        victim = f.scratch / "keep"
        victim.write_bytes(b"owned fixture")
        (f.run / "app.lock").symlink_to(victim)
        f.exit(f.start(), 1, ["driver: owner refused"])
        require(victim.read_bytes() == b"owned fixture", "owner touched a linked target")
        require((f.run / "app.lock").is_symlink(), "owner removed a linked lock")
        (f.run / "app.lock").unlink()
        f.run.chmod(0o755)
        f.exit(f.start(), 1, ["driver: owner refused"])
        require(f.run.stat().st_mode & 0o777 == 0o755, "owner repaired unsafe permissions")


if __name__ == "__main__":
    driver, directory = (Path(value).resolve() for value in sys.argv[1:])
    owner_journey(driver, directory)
