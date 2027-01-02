#!/usr/bin/env python3
"""Run the offscreen Workflows screen with a synthetic local executable and HOME."""

import contextlib
import fcntl
import json
import os
from pathlib import Path
import selectors
import shutil
import struct
import subprocess
import sys
import tempfile
import time

TESTS = Path(__file__).resolve().parents[1]
OK, ACCEPTED, MISSING, CONFLICT, UNCERTAIN = 0, 1, 5, 6, 9

SOURCE = (
    '{"format":"noko-local-v1","id":"native-demo","entryStepId":"choose",'
    '"nodes":[{"id":"pick","kind":"literal","text":"left"},{"id":"keep","kind":"pass"}],'
    '"steps":[{"id":"choose","nodeId":"pick"},{"id":"one","nodeId":"keep"},'
    '{"id":"two","nodeId":"keep"}],"transitions":[{"fromStepId":"choose",'
    '"target":{"kind":"local","toStepId":"one","equals":"right"}},'
    '{"fromStepId":"choose","target":{"kind":"local","toStepId":"two","otherwise":true}}]}'
)

POINTS = {
    "tab": (1042, 30), "open": (270, 100), "project": (272, 138),
    "grant": (432, 138), "revise": (432, 237), "source": (582, 237),
    "node": (728, 237), "load": (865, 237), "copy missing": (265, 305),
    "previous": (270, 354), "next": (385, 354), "approve": (530, 354), "describe": (269, 450),
    "generate": (430, 450), "edit": (266, 553), "save": (600, 550),
    "inspect": (268, 551), "copy saved": (475, 551), "discard": (785, 553),
}


def wait(read, predicate, limit=12):
    end = time.monotonic() + limit
    while time.monotonic() < end:
        value = read()
        if predicate(value):
            return value
        time.sleep(0.04)
    raise AssertionError("bounded observation expired")


class Driver:
    def __init__(self, fixture, name):
        self.fixture = fixture
        self.name = name
        self.stderr = (fixture.root / f"{name}.stderr").open("wb")
        self.proc = subprocess.Popen([fixture.driver, str(fixture.root)], cwd=fixture.root,
                                     env=fixture.env, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                     stderr=self.stderr)
        self.buffer = b""
        self.selector = selectors.DefaultSelector()
        self.selector.register(self.proc.stdout, selectors.EVENT_READ)

    def read(self):
        deadline = time.monotonic() + 18
        while b"\n" not in self.buffer:
            remaining = deadline - time.monotonic()
            assert remaining > 0 and self.selector.select(remaining), "driver reply deadline"
            got = os.read(self.proc.stdout.fileno(), 16384)
            assert got, f"driver closed its response stream (exit {self.proc.poll()})"
            self.buffer += got
            assert len(self.buffer) < 65536, "oversized driver response"
        line, self.buffer = self.buffer.split(b"\n", 1)
        return json.loads(line)

    def call(self, data):
        self.proc.stdin.write(json.dumps(data).encode("utf-8") + b"\n")
        self.proc.stdin.flush()
        return self.read()

    def click(self, label, text="", code=OK):
        x, y = POINTS[label]
        got = self.call(dict(x=x, y=y, text=text, refused=code == -1))
        assert got["code"] == code, (label, code, got)
        print(json.dumps({"session": self.name, "event": label, "reply": got}), flush=True)
        return got

    def state(self, want):
        return wait(lambda: self.call({}), lambda value: value["state"] == want)

    def stop(self, successful):
        try:
            if self.proc.poll() is None:
                try:
                    self.proc.stdin.write(b'{"quit":true}\n')
                    self.proc.stdin.flush()
                    self.proc.stdin.close()
                except BrokenPipeError:
                    pass
                try:
                    self.proc.wait(timeout=18)
                except subprocess.TimeoutExpired:
                    self.proc.kill()
                    self.proc.wait(timeout=5)
            print(json.dumps({"session": self.name, "exit": self.proc.returncode,
                              "log": str(self.fixture.root / f"{self.name}.stderr")}), flush=True)
            if successful:
                assert self.proc.returncode == 0, "offscreen app did not join"
        finally:
            self.proc.stdout.close()
            self.selector.close()
            self.stderr.close()


class Fixture:
    def __init__(self, scratch, driver, noko):
        self.root = Path(tempfile.mkdtemp(prefix="authoring.", dir=scratch)).resolve()
        self.driver, self.noko = driver, noko
        self.home = self.root / "home"
        self.project = self.root / "projects"
        self.profile = self.project / "default"
        self.source = self.profile / "sources/native-demo/workflow.json"
        self.copy = self.profile / "copies/native-demo.rec"
        for folder in (self.home, self.project, self.profile, self.profile / "sources",
                       self.profile / "copies", self.root / "tmp", self.root / "fixture"):
            folder.mkdir(mode=0o700)
        self.env = {"HOME": str(self.home), "PATH": "/usr/bin:/bin", "TMPDIR": str(self.root / "tmp"),
                    "TMP": str(self.root / "tmp"), "TEMP": str(self.root / "tmp")}
        self.exe = self.root / "fixture/claude"
        self.answer_file = self.root / "fixture/answer"
        self.log = self.exe.with_suffix(".obs")
        # Keep argv[0] at the configured executable even when the fixture
        # interpreter is installed under a path containing spaces.
        import shlex
        wrapper = self.root / "fixture/fixture.py"
        source = (TESTS / "delegate_agents/fake.py").read_text(encoding="utf-8")
        wrapper.write_text("import sys\nsys.argv = sys.argv[1:]\n" + source, encoding="utf-8")
        self.exe.write_text(f'#!/bin/sh\nexec {shlex.quote(sys.executable)} -I -B '
                            f'{shlex.quote(str(wrapper))} "$0" "$@"\n', encoding="utf-8")
        self.exe.chmod(0o700)
        self.exe_bytes = self.exe.read_bytes()
        self.lock = self.root / "fixture/fixture.lock"
        self.lock.touch(mode=0o600)
        self.answer('{"id":"native-demo"}')
        self.cli("provider", "add", "--id", "draft-fixture", "--driver", "claude-code",
                 "--custom-model", "fixture-one", "--custom-model", "fixture-two",
                 "--expected-revision", "0")
        self.config = self.home / ".noko/nokoapp/workflow-authoring.conf"
        self.config.write_text(f"format=1\nprofile=default\nactor=local\nagent=claude-code\n"
                               f"instance=draft-fixture\nexecutable={self.exe}\n"
                               "access=read-only\ndeadline-ms=12000\n", encoding="utf-8")
        self.config.chmod(0o600)

    def cli(self, *args):
        result = subprocess.run([self.noko, *args], env=self.env, cwd=self.root, check=False,
                                stdin=subprocess.DEVNULL, capture_output=True, timeout=10)
        assert result.returncode == 0, (args, result.returncode, result.stderr[:256])
        return result.stdout

    def answer(self, value, scenario="ok"):
        self.answer_file.write_text(value, encoding="utf-8")
        self.exe.with_suffix(".cfg").write_text(json.dumps(
            {"scenario": scenario, "answer_file": str(self.answer_file)}), encoding="utf-8")

    def observations(self):
        if not self.log.exists():
            return []
        return [json.loads(line) for line in self.log.read_bytes().split(b"\n")[:-1]]

    def starts(self):
        return [record for record in self.observations() if "argv" in record]

    def custody_released(self):
        with self.lock.open("rb") as handle:
            try:
                fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
                return True
            except BlockingIOError:
                return False

    @contextlib.contextmanager
    def session(self, name):
        product = Driver(self, name)
        complete = False
        try:
            assert product.read() == {"ready": True}
            product.click("tab", code=-1)
            product.click("open")
            product.click("project", str(self.project))
            product.click("grant")
            yield product
            complete = True
        finally:
            product.stop(complete)

    def register(self, driver):
        first = driver.click("next")
        second = driver.click("next")
        assert first["selected"] == 0 and second["selected"] == 1 and second["models"] == 2
        assert driver.click("previous")["selected"] == 0
        assert driver.click("next")["selected"] == 1
        assert driver.click("approve")["approved"]

    def revision(self, driver):
        driver.click("revise")
        driver.click("source", "native-demo")
        driver.click("node", "pick")
        return driver.click("load")


def check(fixture):
    f = fixture
    with f.session("new-source") as app:
        f.register(app)
        app.click("source", "native-demo")
        app.click("describe", "Describe synthetic changelog")
        app.click("generate", code=ACCEPTED)
        app.state("rejected")
        starts = f.starts()
        assert len(starts) == 1
        argv = starts[0]["argv"]
        assert argv[argv.index("--model") + 1] == "fixture-two"
        assert argv[argv.index("--permission-mode") + 1] == "plan"
        assert any("Describe synthetic changelog" in item.get("stdin", "") for item in f.observations())
        app.click("edit", SOURCE)
        app.state("ready")
        app.click("save")
        assert app.click("inspect")["inspected"]
        assert f.source.read_text() == SOURCE
        app.click("discard")
        app.click("generate", code=CONFLICT)
        assert len(f.starts()) == 1

        assert f.revision(app)["copy_missing"]
        app.click("copy missing")
        f.answer("right")
        app.click("generate", code=ACCEPTED)
        app.state("ready")
        app.click("save")
        assert app.click("inspect")["inspected"]
        right_record = f.copy.read_bytes()
        assert any("Choices: left and right." in item.get("stdin", "") for item in f.observations())
        assert f.source.read_text() == SOURCE

    with f.session("stale-preview") as app:
        assert f.revision(app)["counter"] == 1
        f.register(app)
        app.click("describe", "Select the opposite synthetic branch")
        f.answer("left")
        with f.session("competing-editor") as other:
            assert f.revision(other)["counter"] == 1
            f.register(other)
            other.click("describe", "Restore the first branch")
            other.click("generate", code=ACCEPTED)
            other.state("ready")
            other.click("save")
            winner = f.copy.read_bytes()
            assert winner != right_record

            count = len(f.starts())
            app.click("generate", code=CONFLICT)
            assert len(f.starts()) == count
            assert app.click("load")["counter"] == 2
            f.answer("right")
            app.click("generate", code=ACCEPTED)
            app.state("ready")
            assert other.click("load")["counter"] == 2
            other.click("generate", code=ACCEPTED)
            other.state("ready")
            other.click("save")
            winner = f.copy.read_bytes()
            count = len(f.starts())
            app.click("save", code=CONFLICT)
            assert len(f.starts()) == count and f.copy.read_bytes() == winner
            assert f.source.read_text() == SOURCE
            app.click("discard")
            assert app.click("load")["counter"] == 3

        f.answer("left", "gate")
        app.click("generate", code=ACCEPTED)
        wait(f.starts, lambda got: len(got) == count + 1)
        assert app.click("discard")["state"] == "none"
        assert wait(f.custody_released, bool)
        f.exe.with_suffix(".release").touch(mode=0o600)
        assert app.call({"refresh": True})["state"] == "none"
        assert f.copy.read_bytes() == winner

        replacement = f.exe.with_suffix(".next")
        replacement.write_bytes(f.exe_bytes)
        replacement.chmod(0o700)
        os.replace(replacement, f.exe)
        changed = wait(lambda: app.call({"refresh": True}), lambda reply: not reply["approved"])
        assert changed["selected"] == -1 and len(f.starts()) == count + 1
        assert app.click("generate", code=-1)["panels"] == 0
        f.register(app)
        observations = f.home / ".noko/nokoapp/profiles/default/provider-observations"
        observations.write_text("local draft-fixture claude-code unavailable\n", encoding="utf-8")
        observations.chmod(0o600)
        f.cli("provider", "refresh", "draft-fixture", "--expected-revision", "1")
        disabled = wait(lambda: app.call({"refresh": True}), lambda reply: reply["models"] == 0)
        assert not disabled["approved"] and disabled["selected"] == -1
        f.cli("provider", "remove", "draft-fixture", "--expected-revision", "2")
        removed = app.call({"refresh": True})
        assert removed["models"] == 0 and not removed["approved"]
        assert app.click("generate", code=-1)["panels"] == 0
        assert len(f.starts()) == count + 1 and f.copy.read_bytes() == winner
    assert f.source.read_text() == SOURCE
    assert list((f.home / ".noko/nokoapp/drafts").iterdir()) == []
    assert not any(path.is_dir() for path in f.home.rglob("runs"))
    print(json.dumps({"source": "native-demo", "starts": len(f.starts()),
                      "source_bytes": f.source.stat().st_size, "copy_bytes": f.copy.stat().st_size,
                      "durable_winner_unchanged": True}), flush=True)


def check_uncertain_copy(f):
    f.env["NOKO_TEST_UNSYNCED_COPY"] = "native-demo"
    f.answer(SOURCE)
    source = SOURCE.encode("utf-8")
    project = f.profile.stat()
    expected = b"noko-editor-copy-v1\n" + struct.pack("<QQQ", project.st_dev, project.st_ino, 0)
    expected += b"".join(struct.pack("<Q", len(part)) + part
                         for part in (b"default", b"native-demo", source, source))
    reopened = "The copy reopened at the expected initial revision. Durability is unknown."

    with f.session("uncertain-copy-after-source-inspection") as app:
        f.register(app)
        app.click("source", "native-demo")
        app.click("describe", "Describe synthetic changelog")
        app.click("generate", code=ACCEPTED)
        app.state("ready")
        app.click("save")
        inspected = app.click("inspect")
        assert inspected["inspected"] and not inspected["uncertain"]
        assert "The document reopened with the expected identity and exact bytes." in inspected["labels"]
        assert f.source.read_bytes() == source and not f.copy.exists()

        published = app.click("copy saved", code=UNCERTAIN)
        assert published["uncertain"] and not published["inspected"]
        assert "Publication is visible but its durability is unknown. Inspect it before continuing." in published["labels"]
        assert "Inspect publication" in published["labels"] and reopened not in published["labels"]
        assert f.source.read_bytes() == source and f.copy.read_bytes() == expected
        assert not f.copy.with_suffix(".stage").exists()
        assert app.click("copy saved", code=-1)["panels"] == 0

        # A failed inspection must leave the copy unverified. Restore the same
        # record so the next explicit Inspect can verify the initial revision.
        held = f.copy.with_suffix(".held")
        f.copy.rename(held)
        missing = app.click("inspect", code=MISSING)
        assert missing["uncertain"] and not missing["inspected"]
        assert "The source or editable copy is missing." in missing["labels"]
        assert reopened not in missing["labels"]
        assert f.source.read_bytes() == source and held.read_bytes() == expected
        held.rename(f.copy)

        verified = app.click("inspect")
        assert verified["inspected"] and verified["uncertain"] and reopened in verified["labels"]
        assert app.click("copy saved", code=-1)["panels"] == 0
        assert f.source.read_bytes() == source and f.copy.read_bytes() == expected
        assert len(f.starts()) == 1


def main():
    args = sys.argv[1:]
    fault = args[-1:] == ["--copy-publication-fault"]
    if fault:
        args.pop()
    if len(args) != 3:
        raise SystemExit("usage: journey.py PRIVATE_SCRATCH OFFSCREEN_DRIVER NOKO [--copy-publication-fault]")
    scratch, driver, noko = (Path(arg).resolve(strict=True) for arg in args)
    assert scratch.is_dir() and not scratch.stat().st_mode & 0o077
    fixture = Fixture(scratch, str(driver), str(noko))
    try:
        (check_uncertain_copy if fault else check)(fixture)
    finally:
        (fixture.root / "fixture/closed").touch(mode=0o600)
        assert wait(fixture.custody_released, bool), "fixture process custody remained live"


if __name__ == "__main__":
    main()
