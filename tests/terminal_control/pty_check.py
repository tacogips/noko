"""Real `noko tui --control` sessions on private headless PTYs.

Usage: python -B pty_check.py NOKO_BINARY FAULT_BINARY WORK_DIR

WORK_DIR is private and empty. Profiles, stores, HOME, XDG and temporary files
stay inside it. Runs are created and inspected through the public CLI with the
synthetic agent fixture. FAULT_BINARY is the same command built with
TUI_CONTROL_FAULTS, which can lose or stall one worker reply. Only children of
the sessions started here are ever signalled.
"""
import codecs
import fcntl
import hashlib
import json
import os
import pty
import re
import select
import shutil
import signal
import struct
import subprocess
import sys
import termios
import time
import unicodedata
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
START, END = b"\x1b[200~", b"\x1b[201~"
CSI = re.compile(r"\x1b\[(\??)([0-9;]*)([A-Za-z])")
ATTEMPT = re.compile(r"attempt (\d) of 3")
PROMPT = "y confirm / n back"
FAILED = b"noko tui: terminal control failed\n"
USAGE = b"noko tui --control --profile-dir DIR --profile NAME --run-id ID\n"
CASES = 16


class Screen:
    def __init__(self, rows, cols):
        self.decoder = codecs.getincrementaldecoder("utf-8")()
        self.pending = ""
        self.stale = False
        self.attempts = 0
        self.resize(rows, cols)

    def resize(self, rows, cols):
        self.rows, self.cols = rows, cols
        self.cells = [[" "] * cols for _ in range(rows)]
        self.y = self.x = 0

    def feed(self, data):
        text = self.pending + self.decoder.decode(data)
        self.pending = ""
        i = 0
        while i < len(text):
            if text[i] == "\x1b":
                match = CSI.match(text, i)
                if not match:
                    self.pending = text[i:]
                    assert len(self.pending) < 16, repr(self.pending)
                    return
                private, args, final = match.groups()
                if not private:
                    self.note()
                    if final == "H":
                        row, col = (int(v) for v in args.split(";"))
                        self.y, self.x = row - 1, col - 1
                    elif final == "J":
                        self.cells = [[" "] * self.cols for _ in range(self.rows)]
                    else:
                        assert final == "m", match.group()
                i = match.end()
                continue
            self.put(text[i])
            i += 1
        self.note()

    def note(self):
        """Remember transient connection lines that a later frame replaces."""
        if self.rows > 2:
            line = self.row(2)
            self.stale = self.stale or line.startswith("STALE")
            found = ATTEMPT.search(line)
            if found:
                self.attempts = max(self.attempts, int(found.group(1)))

    def put(self, char):
        inside = 0 <= self.y < self.rows
        if unicodedata.combining(char):
            if inside:
                x = min(self.x, self.cols) - 1
                while x > 0 and self.cells[self.y][x] == "":
                    x -= 1
                self.cells[self.y][x] += char
            return
        width = 2 if unicodedata.east_asian_width(char) in "WF" else 1
        if inside and self.x + width <= self.cols:
            self.cells[self.y][self.x] = char
            if width == 2:
                self.cells[self.y][self.x + 1] = ""
        self.x += width

    def row(self, y):
        return "".join(self.cells[y])

    def footer(self):
        return self.row(self.rows - 1)

    def revision(self):
        found = re.search(r"revision (\d+)", self.row(0))
        return found.group(1) if found else None


def children(pid):
    found = subprocess.run(["/usr/bin/pgrep", "-P", str(pid)], capture_output=True, text=True)
    return [int(v) for v in found.stdout.split()]


def gone(pid):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return True
    return False


class Terminal:
    def __init__(self, cmd, env, rows=12, cols=100, separate_output=False):
        self.master, self.slave = pty.openpty()
        self.output = pty.openpty() if separate_output else None
        self.saved = termios.tcgetattr(self.slave)
        self.screen = Screen(rows, cols)
        self.raw = b""
        out = self.output[1] if self.output else self.slave
        self.reading = self.output[0] if self.output else self.master
        self.size(rows, cols)
        self.proc = subprocess.Popen(cmd, stdin=self.slave, stdout=out, stderr=subprocess.PIPE, env=env, cwd=ROOT)

    def size(self, rows, cols):
        for fd in [self.slave] + ([self.output[1]] if self.output else []):
            fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", rows, cols, 0, 0))

    def resize(self, rows, cols):
        self.drain(0.05)
        self.screen.resize(rows, cols)
        self.size(rows, cols)

    def drain(self, seconds):
        limit = time.monotonic() + seconds
        while True:
            if self.reading is None:
                time.sleep(max(0, limit - time.monotonic()))
                return
            ready, _, _ = select.select([self.reading], [], [], max(0, limit - time.monotonic()))
            if not ready:
                return
            data = os.read(self.reading, 65536)
            self.raw += data
            self.screen.feed(data)

    def until(self, predicate, what, seconds=12):
        limit = time.monotonic() + seconds
        while not predicate(self.screen):
            assert time.monotonic() < limit, (what, [self.screen.row(y) for y in range(self.screen.rows)])
            assert self.proc.poll() is None, (what, self.proc.returncode, self.raw[-300:])
            self.drain(0.02)

    def link(self, text, seconds=12):
        self.until(lambda s: s.row(2).startswith(text), ("link", text), seconds)

    def footer(self, text, seconds=12):
        self.until(lambda s: text in s.footer(), ("footer", text), seconds)

    def send(self, data):
        os.write(self.master, data)
        self.drain(0.05)

    def arm(self):
        self.send(b"c")
        self.footer(PROMPT)

    def finish(self, code=0, seconds=8):
        limit = time.monotonic() + seconds
        while self.proc.poll() is None:
            assert time.monotonic() < limit, "the program did not exit"
            self.drain(0.05)
        self.drain(0.1)
        error = self.proc.stderr.read()
        assert self.proc.returncode == code, (self.proc.returncode, error)
        assert error == (b"" if code == 0 else FAILED), error
        assert termios.tcgetattr(self.slave) == self.saved, "terminal attributes were not restored"
        if self.reading is not None and code == 0:
            order = [b"\x1b[?1049h", b"\x1b[?2004h", b"\x1b[?2004l", b"\x1b[?1049l"]
            places = [self.raw.index(mode) for mode in order]
            assert places == sorted(places) and all(self.raw.count(mode) == 1 for mode in order), places

    def close(self):
        if self.proc.poll() is None:
            self.proc.kill()
            self.proc.wait()
        self.proc.stderr.close()
        os.close(self.master)
        os.close(self.slave)
        if self.output:
            if self.reading is not None:
                os.close(self.output[0])
            os.close(self.output[1])


def tree(root):
    """Every regular file below root except the lock, with its digest."""
    return {str(p.relative_to(root)): hashlib.sha256(p.read_bytes()).hexdigest()
            for p in sorted(Path(root).rglob("*")) if p.is_file() and p.name != "owner.lock"}


def waiting_workflow():
    literal = {"id": "seed", "kind": "literal", "text": "go"}
    fan = {"items": ["left", "right"], "concurrency": 1,
           "question": {"item": 1, "prompt": "Proceed?", "response": "boolean"}}
    return {"format": "noko-local-v1", "id": "t", "entryStepId": "start",
            "nodes": [literal, {"id": "ag", "kind": "agent"}, {"id": "cp", "kind": "pass"}],
            "steps": [{"id": "start", "nodeId": "seed"}, {"id": "each", "nodeId": "ag"}, {"id": "end", "nodeId": "cp"}],
            "transitions": [{"fromStepId": "start", "target": {
                "kind": "fanout", "targetStepId": "each", "joinStepId": "end", "fanoutDecl": fan}}]}


class World:
    """Two profiles sharing run 7, a custom store leaf and a decoy run 8."""

    def __init__(self, binary, work, name, env):
        self.binary, self.env = str(binary), env
        self.dir = work / name
        self.dir.mkdir()
        self.profiles = self.dir / "profiles"
        self.profiles.mkdir(mode=0o700)
        agent_home, self.workdir = self.dir / "agent-home", self.dir / "wd"
        agent_home.mkdir()
        self.workdir.mkdir()
        self.claude = self.dir / "claude"
        self.claude.write_text(f"#!{sys.executable}\n" + (ROOT / "odin/flowrun/tests/claude_fixture.py").read_text())
        self.claude.chmod(0o755)
        rules = [{"prompt": p, "action": "reply", "text": f"{p}-out"} for p in ("left", "right", "true", "false")]
        (agent_home / "script.json").write_text(json.dumps({"rules": rules}))
        self.agent_home = agent_home
        workflow = self.dir / "wf.json"
        workflow.write_text(json.dumps(waiting_workflow()))
        for profile in ("alpha", "beta"):
            self.ok("config", "init", "--profile-dir", self.profiles, "--profile", profile)
        self.ok("config", "set", "run_store", "alpha-custom", "--expected-revision", "1",
                "--profile-dir", self.profiles, "--profile", "alpha")
        self.ok("config", "set", "run_store", "beta-custom", "--expected-revision", "1",
                "--profile-dir", self.profiles, "--profile", "beta")
        self.store = self.profiles / "alpha" / "alpha-custom"
        self.other = self.profiles / "beta" / "beta-custom"
        self.questions = {}
        for store, runs in ((self.store, (7, 8)), (self.other, (7,))):
            store.mkdir(mode=0o700)
            for run in runs:
                text = self.ok("workflow", "run", "--store", store, "--run-id", run, *self.grant(), workflow)
                self.questions[(store, run)] = json.loads(text)["pending_question"]
        self.decoys = (self.state(self.store, 8), self.state(self.other, 7), tree(self.other))

    def grant(self):
        return ["--authorize-launch", "--claude", self.claude, "--workdir", self.workdir, "--home", self.agent_home]

    def ok(self, *args):
        done = subprocess.run([self.binary, *map(str, args)], capture_output=True, env=self.env, cwd=ROOT, timeout=60)
        assert done.returncode == 0, (args, done.returncode, done.stdout, done.stderr)
        return done.stdout.decode()

    def revision(self, store=None, run=7):
        text = self.ok("session", "status", run, "--store", store or self.store, "--output", "json")
        return str(json.loads(text)["session"]["revision"])

    def state(self, store=None, run=7):
        """The independent plain view of one run."""
        return self.ok("tui", "--store", store or self.store, "--run-id", run)

    def command(self, binary=None):
        return [str(binary or self.binary), "tui", "--control", "--profile-dir", str(self.profiles),
                "--profile", "alpha", "--run-id", "7"]

    def decoys_untouched(self):
        assert (self.state(self.store, 8), self.state(self.other, 7), tree(self.other)) == self.decoys

    def launches(self):
        log = self.agent_home / "launches.log"
        return log.read_text().count("\n") if log.exists() else 0


def session(world, function, binary=None, **options):
    terminal = Terminal(world.command(binary), world.env, **options)
    try:
        function(world, terminal)
    finally:
        terminal.close()


def live(t):
    t.link("live")


def quit_cleanly(t):
    workers = children(t.proc.pid)
    assert len(workers) == 1, workers
    t.send(b"q")
    t.finish(0)
    assert gone(workers[0]), "the worker survived"


def cancel_once(world, t):
    live(t)
    before, launches = world.revision(), world.launches()
    assert t.screen.revision() == before and t.screen.row(1).startswith("Waiting for answer")
    t.arm()
    assert f"Cancel alpha run 7 rev {before}?" in t.screen.footer()
    assert world.revision() == before, "arming changed the run"
    t.send(b"y")
    t.footer("cancel confirmed")
    after = world.revision()
    assert int(after) > int(before) and "Cancelled" in world.state()
    assert t.screen.revision() == after and t.screen.row(1).startswith("Cancelled")
    stored = tree(world.store)
    t.send(b"c")
    t.footer("nothing to cancel now")
    t.send(b"y")
    t.drain(2.5)
    assert world.revision() == after and tree(world.store) == stored, "a second dispatch"
    assert world.launches() == launches, "cancel launched an agent"
    world.decoys_untouched()
    quit_cleanly(t)


def unconfirmed_keys_do_nothing(world, t):
    live(t)
    stored = tree(world.store)
    t.send(b"y")
    t.send(b"cy")
    t.footer("cancel not sent")
    t.arm()
    t.send(b"n")
    t.until(lambda s: PROMPT not in s.footer(), "backed out")
    t.send(b"y")
    t.send(START + b"cyq" + END)
    t.footer("paste ignored")
    t.arm()
    t.send(START + b"y" + END)
    t.until(lambda s: PROMPT not in s.footer(), "paste disarmed")
    t.send(b"y")
    t.arm()
    t.resize(12, 20)
    t.until(lambda s: s.row(0).startswith("Noko") and "Cancel" not in s.footer(), "prompt hidden")
    t.resize(12, 100)
    t.link("live")
    t.send(b"y")
    t.arm()
    t.send(b"j")
    t.until(lambda s: PROMPT not in s.footer(), "moved away")
    t.send(b"y")
    t.send("/é界cy".encode())
    t.footer("Find> é界cy")
    t.send(b"\x07r")
    t.drain(2.5)
    assert tree(world.store) == stored, "an unconfirmed key changed the store"
    world.decoys_untouched()
    quit_cleanly(t)


def quit_while_armed(world, t):
    live(t)
    stored = tree(world.store)
    t.arm()
    quit_cleanly(t)
    assert tree(world.store) == stored


def another_cancel_wins(world, t):
    live(t)
    t.arm()
    world.ok("workflow", "cancel", "--store", world.store, "--run-id", "7")
    after, stored = world.revision(), tree(world.store)
    t.send(b"y")
    t.footer("cancel refused")
    t.until(lambda s: s.revision() == after and s.row(1).startswith("Cancelled"), "external cancel shown")
    assert tree(world.store) == stored
    quit_cleanly(t)


def completion_wins(world, t):
    live(t)
    t.arm()
    question = world.questions[(world.store, 7)]
    world.ok("workflow", "continue", "--store", world.store, "--run-id", "7", "--question-id", question["id"],
             "--if-revision", question["revision"], "--answer", "true", *world.grant())
    after, stored = world.revision(), tree(world.store)
    t.send(b"y")
    t.footer("cancel refused")
    t.until(lambda s: s.revision() == after and s.row(1).startswith("Succeeded"), "completion shown")
    assert tree(world.store) == stored and "Succeeded" in world.state()
    quit_cleanly(t)


def replaced_profile_is_not_rebound(world, t):
    live(t)
    t.arm()
    world.ok("config", "set", "artifact_root", "elsewhere", "--expected-revision", "2",
             "--profile-dir", world.profiles, "--profile", "alpha")
    stored = tree(world.store)
    t.send(b"y")
    t.footer("target changed")
    t.link("STALE   offline")
    t.send(b"r")
    t.link("STALE   connecting")
    t.link("STALE   offline")
    t.footer("target changed")
    # Offline, so no later reply replaces the refusal notice.
    t.send(b"c")
    t.footer("nothing to cancel now")
    assert tree(world.store) == stored
    quit_cleanly_offline(t)


def quit_cleanly_offline(t):
    t.send(b"q")
    t.finish(0)


def replaced_store_is_not_rebound(world, t):
    live(t)
    t.arm()
    old = world.store.with_name("original")
    world.store.rename(old)
    shutil.copytree(old, world.store, symlinks=True)
    stored, original = tree(world.store), tree(old)
    t.send(b"y")
    # The copy is either a different pinned target or unreadable. Neither is
    # accepted and neither is written.
    t.link("STALE   offline")
    assert "target changed" in t.screen.footer() or "connection lost" in t.screen.footer(), t.screen.footer()
    assert tree(world.store) == stored and tree(old) == original
    quit_cleanly_offline(t)


def held_owner_is_busy(world, t):
    live(t)
    before, stored = world.revision(), tree(world.store)
    t.arm()
    fd = os.open(world.store / "owner.lock", os.O_RDWR)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        t.send(b"y")
        t.footer("owner busy")
        assert tree(world.store) == stored, "a refused cancel left a marker"
    finally:
        os.close(fd)
    t.drain(3.0)
    assert world.revision() == before and tree(world.store) == stored, "a later automatic write"
    t.link("live")
    t.arm()
    t.send(b"y")
    t.footer("cancel confirmed")
    assert "Cancelled" in world.state()
    quit_cleanly(t)


def crashed_worker_is_replaced(world, t):
    live(t)
    stored = tree(world.store)
    first = children(t.proc.pid)
    assert len(first) == 1
    t.screen.stale = False
    os.kill(first[0], signal.SIGKILL)
    t.until(lambda s: s.stale, "stale view shown")
    t.link("live")
    second = children(t.proc.pid)
    assert len(second) == 1 and second != first, (first, second)
    assert t.screen.revision() == world.revision() and tree(world.store) == stored
    quit_cleanly(t)


def outage_is_bounded(world, t):
    live(t)
    stored = tree(world.store)
    hidden = world.store.with_name("hidden")
    t.screen.attempts = 0
    world.store.rename(hidden)
    started = time.monotonic()
    t.link("STALE   offline")
    assert time.monotonic() - started < 9, "recovery did not stop in time"
    assert t.screen.attempts == 3, t.screen.attempts
    assert t.screen.row(0).startswith("Noko") and t.screen.revision() is not None, "the last view was dropped"
    hidden.rename(world.store)
    t.drain(3.0)
    assert t.screen.row(2).startswith("STALE   offline"), "an automatic retry after exhaustion"
    t.send(b"c")
    t.footer("nothing to cancel now")
    t.send(b"r")
    t.link("live")
    assert t.screen.revision() == world.revision() and tree(world.store) == stored
    quit_cleanly(t)


def lost_reply_is_never_resent(world, t):
    live(t)
    before = world.revision()
    (world.profiles / "tui-control-fault").write_text("drop-cancel-reply")
    t.arm()
    t.send(b"y")
    t.footer("outcome unknown")
    t.link("live")
    after = world.revision()
    assert int(after) > int(before)
    t.until(lambda s: s.revision() == after and s.row(1).startswith("Cancelled"), "recovered state")
    stored = tree(world.store)
    t.send(b"c")
    t.footer("nothing to cancel now")
    t.drain(2.5)
    assert tree(world.store) == stored and world.revision() == after
    quit_cleanly(t)


def blocked_worker_keeps_input_live(world, t):
    t.link("STALE   connecting")
    t.send("/é".encode())
    t.footer("Find> é")
    t.resize(10, 90)
    t.footer("Find> é")
    t.send(b"\x07")
    t.link("STALE   offline")
    assert t.screen.revision() is None and t.screen.row(1).startswith("No status yet")
    (world.profiles / "tui-control-fault").unlink()
    t.send(b"r")
    t.link("live")
    quit_cleanly(t)


def quit_while_waiting(world, t):
    t.link("STALE   connecting")
    stored = tree(world.store)
    limit = time.monotonic() + 5
    while not (workers := children(t.proc.pid)):
        assert time.monotonic() < limit, "no worker was started"
        t.drain(0.02)
    t.send(b"q")
    t.finish(0, seconds=3)
    assert all(gone(pid) for pid in workers), "a stalled worker survived"
    assert tree(world.store) == stored


def split_paste_is_inert(world, t):
    live(t)
    stored = tree(world.store)
    t.arm()
    # Both markers and every command byte arrive in separate reads.
    for part in (START[:1], START[1:4], START[4:], b"c", b"y", b"q", b"n", END[:3], END[3:]):
        t.send(part)
    t.footer("paste ignored")
    t.send(b"y")
    t.drain(2.5)
    assert tree(world.store) == stored, "a split paste changed the store"
    world.decoys_untouched()
    quit_cleanly(t)


def oversized_paste_ends_without_a_write(world, t):
    live(t)
    stored = tree(world.store)
    workers = children(t.proc.pid)
    assert len(workers) == 1, workers
    t.arm()
    # Past the body limit with no end marker. The session fails closed.
    data = START + b"cyq\r" * 1100
    for at in range(0, len(data), 128):
        part = data[at:at + 128]
        while part:
            part = part[os.write(t.master, part):]
        t.drain(0.02)
    t.finish(1)
    assert b"\x1b[?2004l" in t.raw and b"\x1b[?1049l" in t.raw, "modes were not restored"
    assert all(gone(pid) for pid in workers), "the worker survived"
    assert tree(world.store) == stored, "an oversized paste changed the store"
    world.decoys_untouched()


def broken_output_restores_input(world, t):
    live(t)
    workers = children(t.proc.pid)
    os.close(t.output[0])
    t.reading = None
    os.write(t.master, b"/abc")
    t.finish(1)
    assert all(gone(pid) for pid in workers)


def refusals(world):
    base = world.command()
    stored = tree(world.profiles)
    piped = subprocess.run(base, capture_output=True, env=world.env, stdin=subprocess.DEVNULL, timeout=30)
    assert piped.returncode == 1 and piped.stdout == b"" and b"needs a terminal" in piped.stderr
    for argv in (base + ["--plain"], base[:-1] + ["07"], base[:-2], base + ["--control"],
                 base[:2] + base[3:] + ["--control"], base[:4] + ["relative"] + base[5:],
                 base[:6] + ["Bad"] + base[7:], base[:3] + base[5:7] + base[3:5] + base[7:],
                 base[:5] + base[3:5] + base[7:], base[:4] + [""] + base[5:], base[:6] + ["-x"] + base[7:], base[:2] + ["--store", str(world.store), "--control"]):
        done = subprocess.run(argv, capture_output=True, env=world.env, stdin=subprocess.DEVNULL, timeout=30)
        assert (done.returncode, done.stdout, done.stderr) == (2, b"", USAGE), (argv, done)
    # Valid, reordered, duplicate, missing, extra and invalid selections. Without
    # the controller's pipes the private entry refuses each one silently.
    selection = base[3:]
    for args in (selection, selection[2:4] + selection[:2] + selection[4:],
                 selection[:2] * 2 + selection[4:], selection[:-2], selection + ["--plain"],
                 selection[:-1] + ["07"]):
        private = subprocess.run([world.binary, "tui", "__control-worker", *args], capture_output=True,
                                 env=world.env, stdin=subprocess.DEVNULL, timeout=30)
        assert (private.returncode, private.stdout, private.stderr) == (2, b"", b""), (args, private)
    assert b"--control" not in subprocess.check_output([world.binary, "tui", "--help"], env=world.env)
    assert tree(world.profiles) == stored


def main():
    binary, faulty, work = (Path(v).resolve() for v in sys.argv[1:4])
    env = {"PATH": os.environ["PATH"], "LANG": "C"}
    for name in ("HOME", "XDG_CONFIG_HOME", "XDG_DATA_HOME", "XDG_STATE_HOME", "XDG_CACHE_HOME", "TMPDIR", "TMP", "TEMP"):
        directory = work / name.lower()
        directory.mkdir()
        env[name] = str(directory)

    passed = []

    def case(function, binary_used=None, prepare=None, **options):
        world = World(binary, work, function.__name__, env)
        if prepare:
            prepare(world)
        session(world, function, binary_used, **options)
        passed.append(function.__name__)
        print("case", function.__name__, "passed", flush=True)

    for function in (cancel_once, unconfirmed_keys_do_nothing, quit_while_armed, another_cancel_wins,
                     completion_wins, replaced_profile_is_not_rebound, replaced_store_is_not_rebound,
                     held_owner_is_busy, crashed_worker_is_replaced, outage_is_bounded,
                     split_paste_is_inert, oversized_paste_ends_without_a_write):
        case(function)
    case(quit_while_waiting, faulty,
         prepare=lambda w: (w.profiles / "tui-control-fault").write_text("stall-read"))
    case(lost_reply_is_never_resent, faulty)
    case(blocked_worker_keeps_input_live, faulty,
         prepare=lambda w: (w.profiles / "tui-control-fault").write_text("stall-read"))
    case(broken_output_restores_input, separate_output=True)

    world = World(binary, work, "refusals", env)
    refusals(world)
    # The shipped build has no fault hook.
    (world.profiles / "tui-control-fault").write_text("stall-read")

    def fault_is_inert(w, t):
        live(t)
        quit_cleanly(t)

    session(world, fault_is_inert)
    assert len(passed) == CASES, passed
    print(f"terminal control PTY cases passed: {len(passed)}")


if __name__ == "__main__":
    main()
