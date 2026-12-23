#!/usr/bin/env python3
"""Ordering of the offline fixture fake_worker.py. No process, clock or network.

usage: python -B tests/durable_window/test_fixture_order.py

The fixture runs in this process through runpy, with stdin replaced and os.write
intercepted, so each point between two of its steps is visited deterministically.
An observer is a second fixture worker held on "start-0": it either returns, which
means the barrier is released, or reaches its poll sleep, which means it is held.
"""
import contextlib
import io
import json
import os
import runpy
import sys
import tempfile
import time
from pathlib import Path
from types import SimpleNamespace
from unittest import mock

SOURCE = (Path(__file__).resolve().parent / "fake_worker.py").read_text()
REAL_WRITE = os.write
HOLD = {"0": "release", "1": "start-0"}


class Held(BaseException):
    """The fixture reached its poll sleep: the barrier it waits for is closed."""


def require(cond, what):
    if not cond:
        raise AssertionError(what)


class Fixture:
    def __init__(self, root, name, hold):
        self.rec = Path(root) / name
        self.rec.mkdir()
        (self.rec / "control.json").write_text(json.dumps({"hold": hold}))
        self.script = self.rec / "claude.py"
        self.script.write_text(SOURCE.replace("__RECORD__", str(self.rec)))

    def run(self, k, note=""):
        """Runs worker K to its reply ("done") or to a closed barrier ("held")."""
        record = {"message": {"content": [{"text": f"@@{k}@@{note}"}]}}
        stdin = SimpleNamespace(buffer=io.BytesIO(json.dumps(record).encode()))
        with mock.patch.object(sys, "stdin", stdin), mock.patch.object(time, "sleep", side_effect=Held), \
                contextlib.redirect_stdout(io.StringIO()):
            try:
                runpy.run_path(str(self.script), run_name="__main__")
            except Held:
                return "held"
        return "done"

    def ledger(self):
        """Ledger lines without their PID column."""
        path = self.rec / "ledger.log"
        return [line.rsplit(" ", 1)[0] for line in path.read_text().splitlines()] if path.exists() else []


@contextlib.contextmanager
def at_write(prefix, action):
    """Calls action once, in place of the first os.write of data with this prefix."""
    hits = []

    def write(fd, data):
        if not hits and data.startswith(prefix):
            hits.append(data)
            return action(fd, data)
        return REAL_WRITE(fd, data)

    with mock.patch.object(os, "write", write):
        yield
    require(len(hits) == 1, f"the fixture never wrote {prefix!r}")


def test_start_barrier_waits_for_the_ledger_line(root):
    f = Fixture(root, "gap", HOLD)
    seen = []

    def gap(fd, data):
        seen.append(f.run(1))
        return REAL_WRITE(fd, data)

    with at_write(b"start 0 ", gap):
        require(f.run(0) == "held", "worker 0 stays held until it is released")
    require(seen == ["held"], f"start-0 is closed before the start line of 0 is appended: {seen}")
    # Worker 0 is still unreleased, so publication does not wait for its own hold.
    require(f.run(1) == "done", "start-0 is open once the start line of 0 is appended")


def test_incomplete_append_publishes_nothing(root):
    def short(fd, data):
        return REAL_WRITE(fd, data[:-1])

    def failed(fd, data):
        raise OSError("injected")

    for name, action in (("short", short), ("failed", failed)):
        f = Fixture(root, name, HOLD)
        raised = False
        with at_write(b"start 0 ", action):
            try:
                f.run(0)
            except OSError:
                raised = True
        require(raised, f"a {name} start append fails the worker")
        require(f.run(1) == "held", f"start-0 stays closed after a {name} start append")


def test_duplicate_is_claimed_before_the_prompt_write(root):
    f = Fixture(root, "duplicate", {})

    def during_prompt_write(fd, data):
        require(f.run(0, " second") == "done", "the repeated worker replies")
        return REAL_WRITE(fd, data)

    with at_write(b"@@0@@ first", during_prompt_write):
        require(f.run(0, " first") == "done", "the first worker replies")
    require(f.ledger()[:2] == ["dup 0", "start 0"], f"the repeat is recorded as a duplicate: {f.ledger()}")
    require((f.rec / "prompt-0").read_bytes() == b"@@0@@ first", "a duplicate never writes the prompt")


def main():
    with tempfile.TemporaryDirectory(prefix="fixture-order-") as root:
        for name, test in list(globals().items()):
            if name.startswith("test_"):
                test(root)
                print(f"ok {name}", flush=True)


if __name__ == "__main__":
    main()
