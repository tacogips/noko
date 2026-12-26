"""Gate for `noko voice` (odin/voice).

Usage: .raven/raven builds run -- python -B tests/voice/check.py

Stages: package boundaries and import controls, Lean proofs with a targeted
negative control, unit tests in checked and speed modes, the Quint model with
named witnesses and seeded traces replayed through the production decisions
with targeted mutants, then real debug and speed noko executables against a
test-built offline fixture helper. No audio API, microphone, permission,
device, network or personal file is used. Scratch is private (RAVEN_RUN_DIR).
Logs and traces stay under .raven."""
import hashlib
import json
import math
import os
from pathlib import Path
import re
import resource
import selectors
import shutil
import signal
import struct
import subprocess
import sys
import tempfile
import time
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
PKG = ROOT / "odin/voice"
TESTS = ROOT / "tests/voice"
UNIT_TESTS = 31
WITNESSES = 16
SEEDS = 20
# mutant: the named witness that must fail, and the replay field that differs
MUTANTS = {"comparator": ("full_scale_run", "active"), "odd_length": ("fragmented_frame_run", "status"),
           "cap": ("split_run", "status"), "reorder": ("pre_roll_order_run", "seg"),
           "double_flush": ("single_flush_run", "emitted"), "missing_reap": ("reap_run", "reaped"),
           "missing_stderr_close": ("reap_run", "errOpen"), "drop_pending": ("split_window_run", "pend"),
           "ignore_sink": ("failed_sink_run", "status"), "lost_frame": ("fragmented_frame_run", "frames"),
           "short_frame": ("fragmented_frame_run", "delivered")}
HELP = ("Usage: noko voice <listen|devices>\n\n  listen  Capture speech to an inbox\n  devices  List input devices\n\n"
        "Listen options: --inbox <dir> --device <uid> --threshold-db --min-speech-ms --silence-ms "
        "--max-utterance-ms --pre-roll-ms --retain-seconds --voice-processing <true|false> (default: true)\n").encode()
HEADER = b'{"protocol":1,"sampleRate":16000,"channels":1,"format":"s16le"}\n'
SHORT = ["--min-speech-ms", "10", "--silence-ms", "10", "--pre-roll-ms", "0"]
# One protocol step of a launched noko, and the wait for processes that a failed
# case left behind. The latter outlasts the fixture's own 120 second lifetime.
PROTOCOL_S = 30
FALLBACK_S = 150


def require(ok, detail):
    if not ok:
        raise ValueError(detail)


def mismatch(status, text, trace, field, at=None, values=None):
    """True only for a replay that failed on this field of this trace.

    at is (step, action) and values is (expected, actual), when they are fixed."""
    step, action = (str(at[0]), re.escape(at[1])) if at else (r"\d+", r"\S+")
    expected, actual = map(re.escape, values) if values else (r".+?", r".+")
    header = rf"^{re.escape(str(trace))} step {step} action {action} kind STATE_MISMATCH$"
    line = rf"^  field {re.escape(field)}: expected {expected} actual {actual}$"
    found = re.search(header, text, re.M)
    # The field must belong to this failure, so it is sought after its header.
    return status == 1 and found is not None and re.search(line, text[found.end():], re.M) is not None


def matcher_controls():
    head = "/e/t.itf.json step 3 action release kind STATE_MISMATCH\n  detail: d\n"
    good = head + "  field errOpen: expected true actual false\n  replay: r /e/t.itf.json\n"
    fixed = ((3, "release"), ("true", "false"))
    require(mismatch(1, good, "/e/t.itf.json", "errOpen", *fixed), "a scalar difference was refused")
    lists = head + "  field emittedLengths: expected [2] actual []\n  field emitted: expected [200, 200] actual []\n"
    require(mismatch(1, lists, "/e/t.itf.json", "emitted"), "a list difference was refused")
    for status, text, field in (
            (1, "/e/t.itf.json\n", "errOpen"),
            (1, "  replay: /w/replay-drop_pending /e/t.itf.json\n", "pend"),
            (1, "/e/t.itf.json step 3 action ? kind DECODE\n  detail: errOpen\n", "errOpen"),
            (1, good, "reaped"),
            (1, head + "  field emittedLengths: expected [2] actual []\n", "emitted"),
            (0, good, "errOpen"),
            (2, good, "errOpen"),
            (3, good, "errOpen")):
        require(not mismatch(status, text, "/e/t.itf.json", field), f"accepted {status} {field} {text!r}")
    require(not mismatch(1, good, "/e/t.itf.json", "errOpen", (4, "release")), "accepted the wrong step")
    require(not mismatch(1, good, "/e/t.itf.json", "errOpen", (3, "release"), ("false", "true")),
            "accepted inverted values")


def samples(*runs):
    """samples((1000, 160), (0, 160)) is 160 samples of 1000 then 160 zeros."""
    return [value for value, count in runs for _ in range(count)]


def pcm(values):
    return struct.pack("<%dh" % len(values), *values)


def frame(values):
    data = pcm(values)
    return struct.pack("<I", len(data)) + data


def wav(values):
    data = pcm(values)
    return (b"RIFF" + struct.pack("<I", len(data) + 36) + b"WAVEfmt " +
            struct.pack("<IHHIIHH", 16, 1, 1, 16000, 32000, 2, 16) + b"data" + struct.pack("<I", len(data)) + data)


def out(data):
    return "O " + data.hex()


SPEECH = samples((1000, 160), (0, 160))


def tree(root):
    seen = {}
    for base, dirs, files in os.walk(root):
        for name in dirs + files:
            path = os.path.join(base, name)
            info = os.lstat(path)
            body = Path(path).read_bytes() if os.path.isfile(path) and not os.path.islink(path) else b""
            seen[os.path.relpath(path, root)] = (info.st_mode, hashlib.sha256(body).hexdigest())
    return seen


def alive(pid):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    return True


def zombie(pid):
    """True once the process has exited and is not yet reaped."""
    done = subprocess.run(["ps", "-o", "stat=", "-p", str(pid)], stdout=subprocess.PIPE,
                          stderr=subprocess.DEVNULL, timeout=PROTOCOL_S)
    return done.stdout.strip().startswith(b"Z")


class Owned:
    """Owns one launch from spawn until it is collected. Every wait is bounded.

    Signals go only to the direct child, never to an id read from a log."""

    # Replaced only by owned_controls, which starts no process.
    popen = staticmethod(subprocess.Popen)
    selector_type = staticmethod(selectors.DefaultSelector)
    read = staticmethod(os.read)
    grace = 15

    def __init__(self, case, argv, stdout=subprocess.PIPE, preexec_fn=None):
        self.case, self.argv, self.stdout, self.preexec_fn = case, argv, stdout, preexec_fn
        self.process, self.selector, self.data = None, None, {}

    def __enter__(self):
        # Owned from here: whatever fails next goes through abandon.
        self.process = self.popen(self.argv, stdin=subprocess.DEVNULL, stdout=self.stdout,
                                  stderr=subprocess.PIPE, env=self.case.env, cwd=self.case.cwd,
                                  preexec_fn=self.preexec_fn)
        try:
            self.selector = self.selector_type()
            for name in ("stdout", "stderr"):
                stream = getattr(self.process, name)
                if stream is not None:
                    self.data[name] = bytearray()
                    self.selector.register(stream, selectors.EVENT_READ, name)
        except BaseException:
            self.abandon()
            raise
        return self

    def __exit__(self, kind, error, trace):
        if kind is not None:
            self.abandon()
            return False
        try:
            self.release()
            # The strict check comes first: waiting longer would let the
            # fixture's own lifetime hide a member that noko never killed.
            self.case.settled()
        except BaseException:
            try:
                self.case.account()
            except Exception as extra:
                print("cleanup:", extra, flush=True)
            raise
        return False

    def abandon(self):
        """Cleanup after a failure. The triggering error is the one that is
        reported, so secondary errors are only printed."""
        for step in (self.release, self.case.account):
            try:
                step()
            except Exception as extra:
                print("cleanup:", extra, flush=True)

    def pump(self, seconds):
        """Drains both pipes, keeping every byte."""
        if self.selector is None or not self.selector.get_map():
            time.sleep(min(seconds, 0.01))
            return
        for key, _ in self.selector.select(seconds):
            chunk = self.read(key.fileobj.fileno(), 65536)
            if chunk:
                self.data[key.data] += chunk
            else:
                self.selector.unregister(key.fileobj)

    def until(self, done, seconds, what):
        deadline = time.monotonic() + seconds
        while not done():
            left = deadline - time.monotonic()
            require(left > 0, f"{self.case.root.name} {self.argv[1:]}: no {what} within {seconds}s: "
                              f"{bytes(self.data.get('stderr', b''))[:300]!r}")
            self.pump(min(left, 0.05))

    def ready(self):
        marker = self.case.libexec / "ready"
        self.until(lambda: marker.exists() or self.process.poll() is not None, PROTOCOL_S, "helper readiness")
        require(marker.exists() and self.process.poll() is None, "helper never became ready")

    def first_line(self, seconds=PROTOCOL_S):
        """The whole first line. What follows it stays for finish."""
        self.until(lambda: b"\n" in self.data["stdout"] or not self.selector.get_map(), seconds, "first line")
        line, newline, rest = bytes(self.data["stdout"]).partition(b"\n")
        require(newline, f"{self.case.root.name}: ended without a first line: {line[:200]!r}")
        self.data["stdout"] = bytearray(rest)
        return line + newline

    def finish(self, seconds=PROTOCOL_S):
        self.until(lambda: not self.selector.get_map() and self.process.poll() is not None, seconds, "exit")
        stdout = self.data.get("stdout")
        return subprocess.CompletedProcess(self.argv[1:], self.process.returncode,
                                           None if stdout is None else bytes(stdout), bytes(self.data["stderr"]))

    def cancel(self):
        """Asks a running child to cancel and drains it for a bounded time."""
        if self.process.poll() is not None:
            return
        self.process.send_signal(signal.SIGINT)
        deadline = time.monotonic() + self.grace
        while self.process.poll() is None and time.monotonic() < deadline:
            self.pump(0.05)

    def collect(self):
        """Kills a child that is still running and waits for it."""
        if self.process.poll() is None:
            self.process.kill()
        self.process.wait(timeout=PROTOCOL_S)

    def release(self):
        """Collects the child and closes every handle. No failed step skips a
        later one. The first error is raised and the others are printed."""
        handles = (self.selector, self.process.stdout, self.process.stderr)
        errors = []
        for step in (self.cancel, self.collect, *(h.close for h in handles if h is not None)):
            try:
                step()
            except BaseException as error:
                errors.append(error)
        for extra in errors[1:]:
            print("cleanup:", extra, flush=True)
        if errors:
            raise errors[0]


class FakeStream:
    def __init__(self, number):
        self.number, self.closed = number, False

    def fileno(self):
        return self.number

    def close(self):
        self.closed = True


class FakeProcess:
    """A child that ignores SIGINT and ends only when killed."""

    def __init__(self, returncode=None):
        self.returncode, self.signals, self.kills, self.waits = returncode, [], 0, 0
        self.stdout, self.stderr = FakeStream(1), FakeStream(2)

    def poll(self):
        return self.returncode

    def send_signal(self, number):
        self.signals.append(number)

    def kill(self):
        self.kills += 1
        self.returncode = -signal.SIGKILL

    def wait(self, timeout):
        self.waits += 1
        require(self.returncode is not None, "waited for a child that was not killed")
        return self.returncode


class FakeSelector:
    def __init__(self, fail):
        self.fail, self.streams, self.closed = fail, {}, False

    def register(self, stream, events, name):
        if self.fail == "register" and self.streams:
            raise OSError("injected register")
        self.streams[stream] = selectors.SelectorKey(stream, stream.fileno(), events, name)

    def unregister(self, stream):
        del self.streams[stream]

    def get_map(self):
        return self.streams

    def select(self, seconds):
        if self.fail == "select":
            raise OSError("injected select")
        return [(key, selectors.EVENT_READ) for key in self.streams.values()]

    def close(self):
        self.closed = True


class FakeCase:
    env, cwd = {}, None

    def __init__(self):
        self.accounted, self.checked = 0, 0

    def account(self):
        self.accounted += 1

    def settled(self):
        self.checked += 1


def owned_controls():
    """Forced failures of setup and cleanup, without any process: the child is
    killed and collected, every handle closed and the first error reported."""

    def read_fails(number, size):
        raise OSError("injected read")

    # fault, body error, expected error, returncode before release
    rows = (("register", None, "injected register", None),
            ("select", ValueError("body failed"), "body failed", None),
            ("read", ValueError("body failed"), "body failed", None),
            ("select", None, "injected select", None),
            ("read", None, "injected read", None),
            (None, None, None, 0))
    for fault, body, expected, returncode in rows:
        case, process, selector = FakeCase(), FakeProcess(returncode), FakeSelector(fault)
        owned = Owned(case, ["fake"])
        owned.popen = lambda argv, **kw: process
        owned.selector_type = lambda: selector
        owned.read = read_fails if fault == "read" else lambda number, size: b""
        owned.grace = 0.05
        raised = None
        try:
            with owned:
                if body is not None:
                    raise body
        except (OSError, ValueError) as error:
            raised = str(error)
        name = f"owned control {fault} {body!r}"
        require(raised == expected, f"{name}: raised {raised!r}")
        if returncode is None:
            require(process.signals == [signal.SIGINT] and process.kills == 1, f"{name}: no bounded kill")
        else:
            require(process.signals == [] and process.kills == 0, f"{name}: signalled a collected child")
        require(process.waits == 1, f"{name}: not collected")
        require(selector.closed and process.stdout.closed and process.stderr.closed, f"{name}: a handle stayed open")
        require((case.accounted, case.checked) == ((0, 1) if expected is None else (1, 0)),
                f"{name}: accounted {case.accounted}, checked {case.checked}")


class Case:
    """One private layout: bin/noko, both helper slots, home, cwd and inbox."""

    def __init__(self, suite, name):
        self.root = suite.base / name
        self.bin, self.libexec = self.root / "bin", self.root / "libexec/noko"
        self.home, self.cwd, self.path = self.root / "home", self.root / "cwd", self.root / "path"
        for directory in (self.bin, self.libexec, self.home, self.cwd, self.path):
            directory.mkdir(parents=True)
        self.inbox = self.root / "inbox"
        self.noko = self.bin / "noko"
        shutil.copy(suite.noko, self.noko)
        self.fixture = suite.fixture
        self.env = {"HOME": str(self.home), "TMPDIR": str(self.root), "PATH": str(self.path),
                    "NOKO_CANARY": "CANARY-secret"}
        # A helper reachable only through PATH must never run.
        self.install(self.path, ["X 0"])

    def install(self, directory, capture=None, devices=None, digest=None):
        helper = directory / "noko-voice-capture"
        shutil.copy(self.fixture, helper)
        os.chmod(helper, 0o755)
        actual = hashlib.sha256(helper.read_bytes()).hexdigest()
        sidecar = directory / "noko-voice-capture.sha256"
        sidecar.write_text(actual + "  noko-voice-capture\n" if digest is None else digest)
        os.chmod(sidecar, 0o644)
        for name, lines in (("capture", capture), ("devices", devices)):
            if lines is not None:
                (directory / ("script-" + name)).write_text("\n".join(lines) + "\n")
        return helper

    def calls(self, directory=None):
        log = (directory or self.libexec) / "calls"
        if not log.exists():
            return []
        rows = []
        for line in log.read_text().split("\n"):
            if line:
                pid, env, args = line.split("\x1e")
                rows.append((int(pid), int(env), args.split("\x1f")))
        return rows

    def listen(self, *extra, inbox=None):
        return ["voice", "listen", "--inbox", str(inbox or self.inbox), *SHORT, *extra]

    def launch(self, args, **kw):
        return Owned(self, [str(self.noko), *args], **kw)

    def run(self, args, timeout=60, **kw):
        with self.launch(args, **kw) as owned:
            return owned.finish(timeout)

    def members(self):
        log = self.libexec / "members"
        return [int(line) for line in log.read_text().split()] if log.exists() else []

    def settled(self):
        """No helper or group member survives noko and the PATH decoy never ran."""
        # A killed member is reaped by the system, not by noko: allow it a moment.
        deadline = time.monotonic() + 10
        for pid in self.members():
            while alive(pid):
                require(time.monotonic() < deadline, f"{self.root.name}: group member {pid} survived")
                time.sleep(0.01)
        for directory in (self.libexec, self.bin):
            for pid, env, _ in self.calls(directory):
                require(not alive(pid), f"{self.root.name}: helper {pid} survived")
                require(env == 0, f"{self.root.name}: helper environment had {env} entries")
        require(self.calls(self.path) == [], f"{self.root.name}: a PATH helper ran")
        require(os.listdir(self.home) == [], f"{self.root.name}: wrote into HOME")

    def account(self):
        """After a failure: waits for every recorded helper and member to be
        gone. It signals nothing, since a logged id may have been reused."""
        deadline = time.monotonic() + FALLBACK_S
        pids = self.members() + [row[0] for place in (self.libexec, self.bin) for row in self.calls(place)]
        for pid in pids:
            while alive(pid):
                require(time.monotonic() < deadline, f"{self.root.name}: process {pid} outlived its lifetime")
                time.sleep(0.1)

    def files(self):
        return sorted(os.listdir(self.inbox)) if self.inbox.exists() else []


class Suite:
    def __init__(self, noko, fixture, base):
        self.noko, self.fixture, self.base = noko, fixture, base
        base.mkdir(parents=True)
        self.count = 0

    def case(self):
        self.count += 1
        return Case(self, f"case-{self.count}")

    def refused(self, case, args, status, message, timeout=60):
        done = case.run(args, timeout=timeout)
        require(done.returncode == status and done.stdout == b"",
                f"{case.root.name} {args}: {done.returncode} {done.stdout[:200]!r} {done.stderr[:300]!r}")
        require(message.encode() in done.stderr, f"{case.root.name} {args}: {done.stderr[:300]!r} lacks {message!r}")
        return done

    def admission(self):
        case = self.case()
        case.install(case.libexec, ["X 0"], ["X 0"])
        for args in (["voice", "--help"], ["voice", "-h"], ["voice", "listen", "--help"], ["voice", "devices", "-h"]):
            done = case.run(args)
            require((done.returncode, done.stdout, done.stderr) == (0, HELP, b""), f"help {args}: {done}")
        base = ["voice", "listen", "--inbox", str(case.inbox)]
        bad = [["voice"], ["voice", "CANARY"], ["voice", "devices", "--inbox", "x"], ["voice", "devices", "CANARY"],
               ["voice", "listen"], [*base, "--CANARY"], [*base, "--device"], [*base, "--device", "-x"],
               [*base, "--threshold-db", "NaN"], [*base, "--threshold-db", "inf"], [*base, "--threshold-db", "1"],
               [*base, "--threshold-db", "-121"], [*base, "--voice-processing", "CANARY"],
               [*base, "--silence-ms", "bad"], [*base, "--retain-seconds", "18446744073709551616"],
               [*base, "--max-utterance-ms", "0"], [*base, "--max-utterance-ms", "600001"],
               [*base, "--device", "x" * 4097], ["voice", "listen", *["--help"] * 64]]
        for args in bad:
            done = self.refused(case, args, 2, "noko voice: error:")
            require(b"CANARY" not in done.stderr, f"{args}: argv was echoed")
        require(case.calls() == [] and not case.inbox.exists(), "a refused argv had effects")
        # Near misses never reach the voice route.
        for args in (["Voice", "devices"], ["voices", "devices"]):
            case.run(args)
        require(case.calls() == [], "a near miss reached the helper")

    def missing_and_unsafe_helpers(self):
        case = self.case()
        self.refused(case, ["voice", "devices"], 1, "voice devices is unavailable")
        self.refused(case, case.listen(), 1, "voice listen is unavailable")
        require(not case.inbox.exists(), "an unavailable helper created the inbox")

        def unsafe(change, message):
            case = self.case()
            helper = case.install(case.libexec, ["X 0"], ["X 0"])
            # A good sibling must not rescue an unsafe first candidate.
            case.install(case.bin, ["X 0"], ["X 0"])
            change(helper, Path(str(helper) + ".sha256"))
            for args in (["voice", "devices"], case.listen()):
                self.refused(case, args, 1, message)
            require(case.calls() == [] and case.calls(case.bin) == [], "a refused helper ran")

        def linked(target):
            moved = Path(str(target) + ".real")
            target.rename(moved)
            target.symlink_to(moved)

        unsafe(lambda helper, side: side.unlink(), "digest is unavailable")
        unsafe(lambda helper, side: side.write_text("bad"), "digest mismatch")
        unsafe(lambda helper, side: side.write_text(""), "digest mismatch")
        unsafe(lambda helper, side: side.write_text(side.read_text().upper()), "digest mismatch")
        unsafe(lambda helper, side: helper.write_bytes(helper.read_bytes() + b"\0"), "digest mismatch")
        for mode in (0o775, 0o757):
            unsafe(lambda helper, side, mode=mode: os.chmod(helper, mode), "permissions")
        for mode in (0o664, 0o646):
            unsafe(lambda helper, side, mode=mode: os.chmod(side, mode), "permissions")
        unsafe(lambda helper, side: os.chmod(helper, 0o644), "not executable")
        unsafe(lambda helper, side: linked(helper), "permissions")
        unsafe(lambda helper, side: linked(side), "permissions")

    def devices(self):
        inventory = json.dumps([{"uid": "test-mic", "name": "Fixture \"A\"\n日本", "default": True, "x": [1]},
                                {"name": "B", "uid": "two", "default": False}], ensure_ascii=False).encode()
        want = ('{"isDefault":true,"name":"Fixture \\"A\\"\\n日本","uid":"test-mic"}\n'
                '{"isDefault":false,"name":"B","uid":"two"}\n').encode()
        case = self.case()
        case.install(case.libexec, devices=[out(inventory)])
        done = case.run(["voice", "devices"])
        require((done.returncode, done.stdout, done.stderr) == (0, want, b""), f"devices: {done}")
        require([row[2] for row in case.calls()] == [["devices"]], f"devices argv: {case.calls()}")
        # The sibling slot serves only when libexec is absent, and loses otherwise.
        case = self.case()
        case.install(case.bin, devices=[out(b"[]")])
        done = case.run(["voice", "devices"])
        require((done.returncode, done.stdout) == (0, b"\n") and len(case.calls(case.bin)) == 1, f"sibling: {done}")
        case.install(case.libexec, devices=[out(inventory)])
        done = case.run(["voice", "devices"])
        require(done.stdout == want and len(case.calls(case.bin)) == 1, f"preference: {done}")

        for script, message in (([out(b"{}")], "invalid voice device list"),
                                ([out(b'[{"uid":"u","name":"n"}]')], "invalid voice device list"),
                                ([out(inventory + b"x")], "invalid voice device list"),
                                ([out(inventory), "X 3"], "voice helper failed"),
                                ([out(b"[" + b" " * 1048575 + b"]")], "too large"),
                                # One budget covers silence, a partial list and a
                                # child that inherited the writer of a whole one.
                                (["B"], "timed out"),
                                ([out(b"["), "B"], "timed out"),
                                (["G", out(b"[]"), "X 0"], "timed out")):
            case = self.case()
            case.install(case.libexec, devices=script)
            self.refused(case, ["voice", "devices"], 1, message)
        # An inventory of exactly 1048576 bytes is still admitted.
        case = self.case()
        case.install(case.libexec, devices=[out(b"[" + b" " * 1048574 + b"]")])
        done = case.run(["voice", "devices"])
        require((done.returncode, done.stdout) == (0, b"\n"), f"maximum inventory: {done.returncode} {done.stderr[:300]!r}")
        case = self.case()
        case.install(case.libexec, devices=["F 200000", "X 3"])
        done = self.refused(case, ["voice", "devices"], 1, "voice helper failed")
        require(len(done.stderr) < 8192 + 200, f"stderr was not bounded: {len(done.stderr)}")

    def check_line(self, case, line, values, sequence):
        value = json.loads(line)
        require(list(value) == ["durationMs", "path", "peakDb"], f"keys {list(value)}")
        path = Path(value["path"])
        require(path.parent == case.inbox and re.fullmatch(r"voice-\d+-%d\.wav" % sequence, path.name), f"path {path}")
        require(value["durationMs"] == len(values) // 16, f"duration {value}")
        peak = max(abs(v) for v in values)
        require(math.isclose(value["peakDb"], 20 * math.log10(peak / 32768), rel_tol=1e-12), f"peak {value}")
        require(path.read_bytes() == wav(values), f"wav bytes {path}")
        require(os.stat(path).st_mode & 0o777 == 0o600, "segment mode")

    def capture(self):
        case = self.case()
        second = samples((-2000, 160), (0, 160))
        case.install(case.libexec, [out(HEADER + frame(SPEECH) + frame(second))])
        done = case.run(case.listen("--retain-seconds", "0"))
        require(done.returncode == 0 and done.stderr == b"", f"capture: {done}")
        lines = done.stdout.splitlines()
        require(len(lines) == 2, f"lines {done.stdout!r}")
        self.check_line(case, lines[0], SPEECH, 1)
        self.check_line(case, lines[1], second, 2)
        require(os.stat(case.inbox).st_mode & 0o777 == 0o700, "inbox mode")
        require(case.calls()[0][2] == ["capture", "--voice-processing", "true"], f"argv {case.calls()}")
        # Zero retention keeps earlier segments across invocations.
        done = case.run(case.listen("--retain-seconds", "0"))
        require(done.returncode == 0 and len(case.files()) == 4, f"second run {case.files()}")

        # Every byte of the header, prefix and samples arrives on its own.
        case = self.case()
        wire = HEADER + frame(SPEECH)
        script = []
        for index, byte in enumerate(wire):
            script.append(out(bytes([byte])))
            if index < len(HEADER) + 12 or index % 64 == 0:
                script.append("S 1")
        case.install(case.libexec, script + ["D mic 1"])
        done = case.run(case.listen("--device", "mic 1", "--voice-processing=false"))
        require(done.returncode == 0, f"fragmented: {done}")
        self.check_line(case, done.stdout.splitlines()[0], SPEECH, 1)
        require(case.calls()[0][2] == ["capture", "--device", "mic 1", "--voice-processing", "false"], "argv")

        # A short last window and a partial utterance flush at a clean end.
        case = self.case()
        tail = samples((1000, 400))
        case.install(case.libexec, [out(HEADER + frame(tail))])
        done = case.run(case.listen(inbox="relative"))
        require(done.returncode == 0, f"flush: {done}")
        require((case.cwd / "relative" / Path(json.loads(done.stdout)["path"]).name).read_bytes() == wav(tail), "tail")

        # The exact frame maximum is accepted.
        case = self.case()
        case.install(case.libexec, [out(HEADER + frame([0] * 524288) + frame(SPEECH))])
        done = case.run(case.listen(), timeout=300)
        require(done.returncode == 0 and len(done.stdout.splitlines()) == 1, f"maximum frame: {done}")

        # A header line of exactly 4096 bytes with its newline is admitted.
        case = self.case()
        case.install(case.libexec, [out(b" " * (4096 - len(HEADER)) + HEADER + frame(SPEECH))])
        done = case.run(case.listen())
        require(done.returncode == 0 and len(done.stdout.splitlines()) == 1, f"maximum header: {done}")

        # Diagnostics floods do not block a successful capture.
        case = self.case()
        case.install(case.libexec, ["F 300000", out(HEADER), "F 300000", out(frame(SPEECH))])
        done = case.run(case.listen())
        require(done.returncode == 0 and done.stderr == b"", f"flood: {done.returncode}")

    def corrupt(self):
        voiced = frame(samples((1000, 320)))
        for script, message in (
                ([out(HEADER + voiced + struct.pack("<I", 0))], "invalid voice frame length"),
                ([out(HEADER + voiced + struct.pack("<I", 3) + b"abc")], "invalid voice frame length"),
                ([out(HEADER + voiced + struct.pack("<I", 1048578))], "invalid voice frame length"),
                ([out(HEADER + voiced + b"\x02\x00")], "truncated voice frame"),
                ([out(HEADER + voiced + struct.pack("<I", 4) + b"ab")], "truncated voice frame"),
                ([out(HEADER + voiced), "X 4"], "voice helper failed"),
                ([out(HEADER + voiced), "C", "B"], "voice helper failed"),
                ([out(HEADER.replace(b'"protocol":1', b'"protocol":2') + voiced)], "protocol"),
                ([out(HEADER[:-1])], "missing capture header"),
                ([out(b" " * (4097 - len(HEADER)) + HEADER)], "protocol"),
                (["D test-mic", out(HEADER)], "unexpected device")):
            case = self.case()
            case.install(case.libexec, script)
            self.refused(case, case.listen("--device", "wrong-device"), 1, message)
            require(not case.inbox.exists(), f"{message}: undelivered or corrupt capture was published")
            require(len(case.calls()) == 1, f"{message}: the device was retried")

    def cancellation(self):
        for sig in (signal.SIGINT, signal.SIGTERM):
            case = self.case()
            case.install(case.libexec, ["M", "B"], ["M", "B"])
            for args, message in ((case.listen(), b"cancelled before capture started"),
                                  (["voice", "devices"], b"cancelled")):
                (case.libexec / "ready").unlink(missing_ok=True)
                with case.launch(args) as owned:
                    owned.ready()
                    owned.process.send_signal(sig)
                    done = owned.finish()
                require(done.returncode == 1 and done.stdout == b"" and message in done.stderr, f"{args}: {done.stderr!r}")
            require(not case.inbox.exists(), "startup cancellation published")
        both = samples((1000, 160), (0, 160), (3000, 160))
        for script in ([out(HEADER + frame(both)), "B"], ["I", out(HEADER + frame(both)), "B"]):
            case = self.case()
            case.install(case.libexec, script)
            with case.launch(case.listen()) as owned:
                self.check_line(case, owned.first_line(), both[:320], 1)
                started = time.monotonic()
                owned.process.send_signal(signal.SIGINT)
                done = owned.finish()
            require(done.returncode == 0 and done.stderr == b"", f"cancel: {done.returncode} {done.stderr!r}")
            require(time.monotonic() - started < 15, "cancellation was not bounded")
            lines = done.stdout.splitlines()
            require(len(lines) == 1, f"one flush after cancel: {done.stdout!r}")
            self.check_line(case, lines[0], both[320:], 2)

    def group_teardown(self):
        both = samples((1000, 160), (0, 160), (3000, 160))
        # The leader exits before cleanup begins, or on TERM. Either way a
        # member that ignores TERM holds the pipes and must die with the group.
        for script, gone_first in ((["G", out(HEADER + frame(both)), "X 0"], True),
                                   (["G", out(HEADER + frame(both)), "B"], False)):
            case = self.case()
            case.install(case.libexec, script)
            with case.launch(case.listen()) as owned:
                self.check_line(case, owned.first_line(), both[:320], 1)
                require(len(case.members()) == 1, "the member was not recorded")
                if gone_first:
                    leader = case.calls()[0][0]
                    owned.until(lambda: zombie(leader), PROTOCOL_S, "leader exit")
                started = time.monotonic()
                owned.process.send_signal(signal.SIGINT)
                done = owned.finish()
            require(done.returncode == 0 and done.stderr == b"", f"group: {done.returncode} {done.stderr!r}")
            require(time.monotonic() - started < 15, "group teardown was not bounded")
            lines = done.stdout.splitlines()
            require(len(lines) == 1, f"one flush after cancel: {done.stdout!r}")
            self.check_line(case, lines[0], both[320:], 2)

    def harness_controls(self):
        """Each forced failure of a case must end bounded, with its launch
        collected, no fixture process left and the first error reported."""
        both = samples((1000, 160), (0, 160), (3000, 160))
        # A member that dies before it is ready, or answers wrongly.
        for fault in ("exit", "wrong"):
            case = self.case()
            case.install(case.libexec, devices=["G " + fault, out(b"[]")])
            self.refused(case, ["voice", "devices"], 1, "voice helper failed")
            require(case.members() == [], f"a member that was never ready was recorded: {fault}")

        def fails(script, message, action, argv=None):
            case = self.case()
            case.install(case.libexec, script, script)
            owned = Owned(case, argv) if argv else case.launch(case.listen())
            try:
                with owned:
                    action(case, owned)
            except ValueError as error:
                require(message in str(error), f"control {message!r} raised {error}")
            else:
                require(False, f"control {message!r} passed")
            require(owned.process.returncode is not None, f"control {message!r} left its launch")
            case.settled()

        # No complete first line: none at all, and a prefix without a newline.
        fails([out(HEADER), "G", "B"], "no first line", lambda case, owned: owned.first_line(2))
        fails([], "no first line", lambda case, owned: owned.first_line(2),
              ["/bin/sh", "-c", "printf partial; exec /bin/sleep 60"])
        # The first WAV check fails while the helper still runs.
        fails(["G", out(HEADER + frame(both)), "B"], "duration",
              lambda case, owned: self.check_line(case, owned.first_line(), both, 1))
        fails([out(HEADER + frame(both)), "B"], "not recorded",
              lambda case, owned: (owned.first_line(), require(len(case.members()) == 1, "the member was not recorded")))
        # A device listing that the gate gives up on before noko does.
        case = self.case()
        case.install(case.libexec, devices=["G", "B"])
        try:
            with case.launch(["voice", "devices"]) as owned:
                owned.finish(2)
        except ValueError as error:
            require("no exit" in str(error), f"device timeout raised {error}")
        else:
            require(False, "the device timeout passed")
        require(owned.process.returncode is not None, "the device control left its launch")
        case.settled()

    def script_control(self):
        """The fixture interprets nothing unless it retained its whole script,
        and its control never forks."""
        case = self.case()
        helper = case.install(case.libexec)
        script = case.libexec / "script-control"

        def joined(*lines):
            return ("\n".join(lines) + "\n").encode()

        def control(fault, data):
            if data is None:
                script.unlink(missing_ok=True)
            else:
                script.write_bytes(data)
            return subprocess.run([str(helper), "control", fault], stdin=subprocess.DEVNULL, capture_output=True,
                                  env=case.env, cwd=case.cwd, timeout=PROTOCOL_S)

        def quiet():
            return (not (case.libexec / "ready").exists() and not (case.libexec / "attempt").exists()
                    and case.members() == [])

        # Every fault strikes after the first command is already in memory. The
        # padding makes the script outgrow both capacities of the growth faults.
        hello = joined(out(b"hello"))
        faulted = joined(out(b"hello"), "M", out(b"padding"), "G", "X 7")
        require(len(faulted) > 24 and len(hello) <= 16 and faulted.startswith(hello),
                f"the fault script cannot force both growths: {faulted!r}")
        for fault in ("read-error", "refused-growth", "short-growth", "close-error"):
            done = control(fault, faulted)
            require((done.returncode, done.stdout, done.stderr) == (91, b"", b""), f"script {fault}: {done}")
            require(quiet(), f"script {fault}: dispatched")
        # A fault that did not strike is not an accepted one: no file, then a
        # script that fits the first allocation.
        for fault, data in (("read-error", None), ("refused-growth", hello), ("short-growth", hello)):
            done = control(fault, data)
            require((done.returncode, done.stdout, done.stderr) == (99, b"", b""), f"uninjected {fault}: {done}")
            require(quiet(), f"uninjected {fault}: dispatched")
        done = control("interrupted", joined(out(b"hello"), "M", "X 7"))
        require((done.returncode, done.stdout) == (7, b"hello") and (case.libexec / "ready").exists()
                and case.members() == [], f"script interrupted: {done}")
        # The dispatch guard itself: a whole script that asks for a member.
        done = control("interrupted", joined(out(b"hello"), "G"))
        require((done.returncode, done.stdout) == (96, b"hello") and (case.libexec / "attempt").exists()
                and case.members() == [], f"script member attempt: {done}")

    def inbox(self):
        script = [out(HEADER + frame(SPEECH))]

        def seeded(mode=0o700):
            case = self.case()
            case.install(case.libexec, script)
            case.inbox.mkdir(mode=0o700)
            (case.inbox / "notes.txt").write_bytes(b"keep")
            os.chmod(case.inbox, mode)
            return case

        case = seeded(0o755)
        before = tree(case.inbox)
        self.refused(case, case.listen(), 1, "not a private directory")
        require(tree(case.inbox) == before, "a shared inbox changed")
        case = seeded()
        (case.root / "link").symlink_to(case.inbox)
        before = tree(case.inbox)
        self.refused(case, case.listen(inbox=case.root / "link"), 1, "not a private directory")
        require(tree(case.inbox) == before, "a linked inbox changed")

        # A real failed write: the file size limit stops the staged segment.
        def limited():
            signal.signal(signal.SIGXFSZ, signal.SIG_IGN)
            resource.setrlimit(resource.RLIMIT_FSIZE, (100, 100))

        case = seeded()
        before = tree(case.inbox)
        done = case.run(case.listen(), preexec_fn=limited)
        require(done.returncode == 1 and done.stdout == b"" and b"inbox write failed" in done.stderr, f"{done}")
        require(tree(case.inbox) == before, "a failed write changed the inbox")
        case = self.case()
        case.install(case.libexec, script)
        done = case.run(case.listen(inbox=case.root / "made/inbox"), preexec_fn=limited)
        require(done.returncode == 1 and not (case.root / "made").exists(), f"rollback left a new inbox: {done}")

        # Output failure is after publication. The committed file remains.
        case = seeded()
        reader, writer = os.pipe()
        os.close(reader)
        done = case.run(case.listen(), stdout=writer)
        os.close(writer)
        require(done.returncode == 1 and b"after publication" in done.stderr, f"broken output: {done}")
        require(len(case.files()) == 2, f"committed segment missing: {case.files()}")

        # Age removes strictly older regular files. Count keeps the newest 1000.
        case = seeded()
        now = time.time()
        for name, age in (("voice-stale.wav", 700), ("voice-recent.wav", 30)):
            (case.inbox / name).write_bytes(b"x")
            os.utime(case.inbox / name, (now - age, now - age))
        (case.inbox / "voice-dir.wav").mkdir()
        os.utime(case.inbox / "voice-dir.wav", (now - 700, now - 700))
        done = case.run(case.listen())
        require(done.returncode == 0, f"age: {done}")
        names = case.files()
        require("voice-stale.wav" not in names and {"voice-recent.wav", "voice-dir.wav", "notes.txt"} <= set(names),
                f"age pruning: {names}")
        case = seeded()
        now = time.time()
        for index in range(1000):
            path = case.inbox / ("voice-old-%04d.wav" % index)
            path.write_bytes(b"x")
            os.utime(path, (now - 500 + index * 0.1,) * 2)
        done = case.run(case.listen())
        require(done.returncode == 0, f"count: {done}")
        names = case.files()
        require(len(names) == 1001 and "voice-old-0000.wav" not in names and "voice-old-0001.wav" in names,
                f"count pruning kept {len(names)}")

    def run_all(self):
        self.admission()
        self.missing_and_unsafe_helpers()
        self.devices()
        self.capture()
        self.corrupt()
        self.cancellation()
        self.group_teardown()
        self.harness_controls()
        self.script_control()
        self.inbox()


def main():
    os.chdir(ROOT)
    require(sys.platform == "darwin", "the voice gate needs native macOS; other platforms are a documented gap")
    scratch_root = os.environ.get("RAVEN_RUN_DIR")
    if not scratch_root:
        sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
    (ROOT / ".raven").mkdir(exist_ok=True)
    evidence = Path(tempfile.mkdtemp(prefix="voice-check.", dir=ROOT / ".raven"))
    work = Path(os.path.realpath(tempfile.mkdtemp(prefix="voice-bin.", dir=scratch_root)))
    print("evidence", evidence.relative_to(ROOT), flush=True)
    env = dict(os.environ, TMPDIR=str(work), TMP=str(work), TEMP=str(work))

    def logged(name, argv, note=""):
        log = evidence / (name + ".log")
        with log.open("x") as output:
            result = subprocess.run([str(a) for a in argv], stdout=output, stderr=subprocess.STDOUT,
                                    timeout=1800, env=env, cwd=ROOT)
        print(name, "exit", result.returncode, note, flush=True)
        return result.returncode, log.read_text(errors="replace"), log.relative_to(ROOT)

    def run(name, argv, expect_fail=False):
        status, text, log = logged(name, argv, "(expected failure)" if expect_fail else "")
        if (status != 0) != expect_fail:
            raise RuntimeError(f"{name} failed, log {log}:\n{text[-3000:]}")
        return text

    def diverges(name, binary, trace, field, at=None, values=None):
        status, text, log = logged(name, [binary, trace], "(expected divergence)")
        if not mismatch(status, text, trace, field, at, values):
            raise RuntimeError(f"{name} did not diverge on {field}, exit {status}, log {log}:\n{text[-3000:]}")

    matcher_controls()
    owned_controls()

    deps = [sys.executable, "-B", ROOT / ".agents/skills/odin-package-design/scripts/deps.py"]
    apart = ["--forbid", "odin/adapter", "--forbid", "odin/aicli", "--forbid", "odin/flowrun",
             "--forbid", "odin/runhost", "--forbid", "odin/workerhost", "--forbid", "odin/tui",
             "--forbid", "odin/cmd", "--forbid", "vendor"]
    run("deps-package", [*deps, PKG, *apart])
    run("deps-replay", [*deps, PKG / "replay", "--require", PKG, "--require", "vendor/raven/quint-odin"])
    run("deps-consumer", [*deps, TESTS / "consumer", "--require", PKG, *apart])
    run("deps-fixture", [*deps, TESTS / "fixture", "--forbid", PKG, "--forbid", "vendor"])
    run("deps-root", [*deps, ROOT / "odin/cmd/noko", "--require", PKG])
    run("consumer-build", ["odin", "build", TESTS / "consumer", *check_modes.plain(), "-vet", "-vet-packages:main", f"-out:{work}/consumer"])
    run("consumer", [work / "consumer"])
    text = run("private-import", ["odin", "check", TESTS / "negative/private_access", "-thread-count:1"],
               expect_fail=True)
    require("discover_helper" in text or "Helper" in text, "the private import failed for the wrong reason")

    lean = PKG / "proofs/Voice.lean"
    code = re.sub(r"/-.*?-/", "", lean.read_text(), flags=re.S)
    code = "\n".join(line for line in code.splitlines() if not line.lstrip().startswith("--"))
    for banned in ("sorry", "admit", "axiom", "native_decide", "unsafe", "implemented_by", "extern"):
        require(re.search(r"\b" + banned + r"\b", code) is None, "proof uses " + banned)
    require(code.count("theorem") >= 15 and code.count("example") >= 18, "proof file lost theorems or witnesses")
    run("lean", [ROOT / ".raven/raven", "lean", "prove", lean])
    run("lean-baseline", [ROOT / ".raven/raven", "lean", "prove", TESTS / "negative/Baseline.lean"])
    text = run("lean-control", [ROOT / ".raven/raven", "lean", "prove", TESTS / "negative/Control.lean"],
               expect_fail=True)
    require("decide" in text and "false" in text, "the Lean control failed for the wrong reason")

    for mode in check_modes.select(("none", "speed")):
        text = run("unit-" + mode, ["odin", "test", PKG, "-vet", f"-o:{mode}", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
                                    "-define:ODIN_TEST_THREADS=1", f"-out:{work}/unit-{mode}"])
        require(re.search(r"\b%d tests\b" % UNIT_TESTS, text), f"expected {UNIT_TESTS} tests in {mode} mode")

    model = PKG / "model.qnt"
    run("quint-check", [ROOT / ".raven/raven", "quint", "check", model])
    run("quint-witnesses", ["quint", "test", model, "--backend", "rust", "--match", "_run$", "--seed=12345",
                            "--out-itf", str(evidence / "{test}.itf.json")])
    traces = sorted(evidence.glob("*.itf.json"))
    require(len(traces) == WITNESSES, f"expected {WITNESSES} witness traces, found {len(traces)}")
    run("quint-safety", ["quint", "run", model, "--backend", "rust", "--invariant", "safe", "--max-steps", "40",
                         "--max-samples", "2000", "--seed", "12345"])
    for seed in range(1, SEEDS + 1):
        target = evidence / f"seed-{seed}.itf.json"
        run(f"quint-seed-{seed}", ["quint", "run", model, "--backend", "rust", "--invariant", "safe", "--max-steps", "30",
                                   "--max-samples", "1", "--seed", str(seed), "--out-itf", target])
        traces.append(target)
    clean = work / "replay"
    run("replay-build", ["odin", "build", PKG / "replay", *check_modes.plain(), "-vet", "-vet-packages:main,voice", f"-out:{clean}"])
    run("replay", [clean, *traces])
    text = run("replay-frame-control", [clean, "--frame-control"])
    require("frame control passed" in text, "the replay frame control did not run")
    text = run("replay-ring-control", [clean, "--ring-control"])
    require("ring control passed" in text, "the replay ring control did not run")
    # The comparison must see the stderr state: flip only the last expectation.
    states = json.loads((evidence / "reap_run.itf.json").read_text())
    own = states["states"][-1]["cur"]["own"]
    require(own["errOpen"] is False, "reap_run does not end with stderr closed")
    own["errOpen"] = True
    target = evidence / "flipped-errOpen.itf.json"
    target.write_text(json.dumps(states))
    diverges("replay-flipped-errOpen", clean, target, "errOpen", (len(states["states"]) - 1, "release"),
             ("true", "false"))
    for mutant, (witness, field) in MUTANTS.items():
        binary = work / ("replay-" + mutant)
        run("replay-build-" + mutant, ["odin", "build", PKG / "replay", *check_modes.plain(), f"-define:VOICE_MUTANT={mutant}", f"-out:{binary}"])
        trace = evidence / (witness + ".itf.json")
        if mutant == "missing_stderr_close":
            # The first release is where the stream should have been closed.
            actions = [row["inp"]["op"] for row in json.loads(trace.read_text())["states"]]
            diverges("replay-" + mutant, binary, trace, field, (actions.index("release"), "release"), ("false", "true"))
        else:
            diverges("replay-" + mutant, binary, trace, field)

    fixture = work / "fixture"
    run("fixture-build", ["odin", "build", TESTS / "fixture", "-vet", "-vet-packages:main", check_modes.tool(), f"-out:{fixture}"])
    for label, flags in check_modes.select((("debug", ["-o:none", "-debug"]), ("speed", ["-o:speed"]))):
        noko = work / ("noko-" + label)
        run("build-noko-" + label, ["python", "-IB", str(ROOT / "scripts/noko_artifact.py"), "build", "--", "odin", "build", ROOT / "odin/cmd/noko", "-vet", "-vet-packages:main,voice",
                                    *flags, f"-out:{noko}"])
        suite = Suite(noko, fixture, work / ("cases-" + label))
        suite.run_all()
        print(label, "binary cases", suite.count, flush=True)
    print("voice check passed", evidence.relative_to(ROOT))


if __name__ == "__main__":
    main()
