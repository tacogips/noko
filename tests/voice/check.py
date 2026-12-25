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
UNIT_TESTS = 17
WITNESSES = 13
SEEDS = 20
# mutant: replay field that must differ
MUTANTS = {"comparator": "active", "odd_length": "status", "cap": "status", "reorder": "seg",
           "double_flush": "emitted", "missing_reap": "reaped"}
HELP = ("Usage: noko voice <listen|devices>\n\n  listen  Capture speech to an inbox\n  devices  List input devices\n\n"
        "Listen options: --inbox <dir> --device <uid> --threshold-db --min-speech-ms --silence-ms "
        "--max-utterance-ms --pre-roll-ms --retain-seconds --voice-processing <true|false> (default: true)\n").encode()
HEADER = b'{"protocol":1,"sampleRate":16000,"channels":1,"format":"s16le"}\n'
SHORT = ["--min-speech-ms", "10", "--silence-ms", "10", "--pre-roll-ms", "0"]


def require(ok, detail):
    if not ok:
        raise ValueError(detail)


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

    def run(self, args, timeout=60, **kw):
        kw.setdefault("stdout", subprocess.PIPE)
        done = subprocess.run([str(self.noko), *args], stdin=subprocess.DEVNULL, stderr=subprocess.PIPE,
                              env=self.env, cwd=self.cwd, timeout=timeout, **kw)
        self.settled()
        return done

    def start(self, args):
        return subprocess.Popen([str(self.noko), *args], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                stderr=subprocess.PIPE, env=self.env, cwd=self.cwd)

    def settled(self):
        """No helper survives noko and the PATH decoy never ran."""
        for directory in (self.libexec, self.bin):
            for pid, env, _ in self.calls(directory):
                require(not alive(pid), f"{self.root.name}: helper {pid} survived")
                require(env == 0, f"{self.root.name}: helper environment had {env} entries")
        require(self.calls(self.path) == [], f"{self.root.name}: a PATH helper ran")
        require(os.listdir(self.home) == [], f"{self.root.name}: wrote into HOME")

    def wait_ready(self, process):
        deadline = time.monotonic() + 30
        while not (self.libexec / "ready").exists():
            require(process.poll() is None and time.monotonic() < deadline, "helper never became ready")
            time.sleep(0.01)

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
                                ([out(b"[" + b" " * 1048575 + b"]")], "too large")):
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
                process = case.start(args)
                case.wait_ready(process)
                process.send_signal(sig)
                stdout, stderr = process.communicate(timeout=30)
                require(process.returncode == 1 and stdout == b"" and message in stderr, f"{args}: {stderr!r}")
                case.settled()
            require(not case.inbox.exists(), "startup cancellation published")
        both = samples((1000, 160), (0, 160), (3000, 160))
        for script in ([out(HEADER + frame(both)), "B"], ["I", out(HEADER + frame(both)), "B"]):
            case = self.case()
            case.install(case.libexec, script)
            process = case.start(case.listen())
            first = process.stdout.readline()
            self.check_line(case, first, both[:320], 1)
            started = time.monotonic()
            process.send_signal(signal.SIGINT)
            stdout, stderr = process.communicate(timeout=30)
            require(process.returncode == 0 and stderr == b"", f"cancel: {process.returncode} {stderr!r}")
            require(time.monotonic() - started < 15, "cancellation was not bounded")
            lines = stdout.splitlines()
            require(len(lines) == 1, f"one flush after cancel: {stdout!r}")
            self.check_line(case, lines[0], both[320:], 2)
            case.settled()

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

    def run(name, argv, expect_fail=False):
        log = evidence / (name + ".log")
        with log.open("x") as output:
            result = subprocess.run([str(a) for a in argv], stdout=output, stderr=subprocess.STDOUT,
                                    timeout=1800, env=env, cwd=ROOT)
        print(name, "exit", result.returncode, "(expected failure)" if expect_fail else "", flush=True)
        text = log.read_text(errors="replace")
        if (result.returncode != 0) != expect_fail:
            raise RuntimeError(f"{name} failed, log {log.relative_to(ROOT)}:\n{text[-3000:]}")
        return text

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
    require(code.count("theorem") >= 11 and code.count("example") >= 14, "proof file lost theorems or witnesses")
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
    for mutant, field in MUTANTS.items():
        binary = work / ("replay-" + mutant)
        run("replay-build-" + mutant, ["odin", "build", PKG / "replay", *check_modes.plain(), f"-define:VOICE_MUTANT={mutant}", f"-out:{binary}"])
        text = run("replay-" + mutant, [binary, *traces[:WITNESSES]], expect_fail=True)
        require(field in text, f"mutant {mutant} never diverged on {field}")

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
