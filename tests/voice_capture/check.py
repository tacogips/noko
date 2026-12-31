"""Offline Darwin voice producer acceptance. See main() for arguments.

Pass already-built production CLI executables and a private coordinator scratch
directory under .raven. Only the synthetic helper is ever executed.
"""

import argparse
from array import array
import fcntl
import hashlib
import importlib.util
import json
import math
import os
from pathlib import Path
import plistlib
import re
import selectors
import shutil
import signal
import stat
import struct
import subprocess
import sys
import tempfile
import termios
import time
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
SOURCE = ROOT / "odin/voicehelper"
SYNTHETIC = Path(__file__).with_name("Synthetic.swift").resolve()
HELPER = "noko-voice-capture"
SIDECAR = HELPER + ".sha256"
SCENARIO = "noko-synthetic-fixture.json"
HEADER = b'{"protocol":1,"sampleRate":16000,"channels":1,"format":"s16le"}\n'
DEFAULT_UID = 'desk"mic'
OTHER_UID = "remote mic 2"
ROWS = [
    {"id": 83, "uid": OTHER_UID, "name": 'Aux "B"\\line\t日本', "isDefault": False},
    {"id": 17, "uid": DEFAULT_UID, "name": "Desk\ninput", "isDefault": True},
]
CLI_ROWS = (
    '{"isDefault":false,"name":"Aux \\"B\\"\\\\line\\t日本","uid":"remote mic 2"}\n'
    '{"isDefault":true,"name":"Desk\\ninput","uid":"desk\\"mic"}\n'
).encode()
# 4800 speech and 11200 silence with both the speech-to-silence transition
# and the detector's normal delivery sizes inside producer frames.
DEFAULT_FRAMES = [
    [(4096, 17)], [(4096, 3561)], [(4096, 1222), (0, 633)],
    [(0, 5003)], [(0, 55)], [(0, 5509)],
]
DEFAULT_PCM = b"\x00\x10" * 4800 + b"\x00\x00" * 11200
LIMIT = 12


def require(condition, message):
    if not condition:
        raise ValueError(message)


def digest(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest().encode("ascii") + b"\n"


def products(prefix, binaries):
    bindir = prefix / "bin"
    bindir.mkdir(parents=True)
    for name, original in binaries.items():
        destination = bindir / name
        shutil.copyfile(original, destination)
        destination.chmod(0o755)
    return bindir


def mark(text):
    print(text, flush=True)


def present(query, identity):
    try:
        query(identity, 0)
    except ProcessLookupError:
        return False
    return True


class Child:
    """Collect both protocol pipes to EOF and reap the direct child once."""

    def __init__(self, argv, cwd, env, *, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, tool_group=False):
        self.argv, self.cwd, self.env = argv, cwd, env
        self.stdin, self.stdout = stdin, stdout
        self.tool_group = tool_group
        self.bytes = {"stdout": bytearray(), "stderr": bytearray()}

    def __enter__(self):
        self.process = subprocess.Popen(self.argv, cwd=self.cwd, env=self.env, stdin=self.stdin,
                                        stdout=self.stdout, stderr=subprocess.PIPE, start_new_session=True)
        try:
            self.selector = selectors.DefaultSelector()
            for name in self.bytes:
                pipe = getattr(self.process, name)
                if pipe is not None:
                    self.selector.register(pipe, selectors.EVENT_READ, name)
        except BaseException:
            self.__exit__(*sys.exc_info())
            raise
        return self

    def pump(self, seconds, *, drain_stdout=True, read_size=65536):
        if not self.selector.get_map():
            time.sleep(seconds)
            return
        for key, _ in self.selector.select(seconds):
            if not drain_stdout and key.data == "stdout":
                continue
            block = os.read(key.fd, read_size if key.data == "stdout" else 65536)
            if block:
                self.bytes[key.data].extend(block)
                require(len(self.bytes[key.data]) <= 4 * 1024 * 1024, f"excess output from {self.argv}")
            else:
                self.selector.unregister(key.fileobj)

    def until(self, condition, what, *, timeout=LIMIT, drain_stdout=True, read_size=65536):
        deadline = time.monotonic() + timeout
        while not condition():
            left = deadline - time.monotonic()
            require(left > 0, f"{self.argv}: timed out waiting for {what}; stderr={self.bytes['stderr'][:400]!r}")
            self.pump(min(left, 0.02), drain_stdout=drain_stdout, read_size=read_size)
            if not drain_stdout:
                # The readable stdout is intentionally left queued.
                time.sleep(min(left, 0.01))

    def finish(self, timeout=LIMIT):
        self.until(lambda: not self.selector.get_map() and self.process.poll() is not None,
                   "pipe EOF and exit", timeout=timeout)
        mark(f"exit {self.process.returncode} {self.argv!r}")
        return self.process.returncode, bytes(self.bytes["stdout"]), bytes(self.bytes["stderr"])

    def close_stdout(self):
        self.selector.unregister(self.process.stdout)
        self.process.stdout.close()

    def __exit__(self, kind, error, trace):
        try:
            if self.tool_group and self.process.returncode is None:
                # On a tool deadline even the compiler's descendants are
                # ours. The unreaped leader still reserves this group ID.
                try:
                    os.killpg(self.process.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
                self.process.wait(timeout=5)
            if self.process.poll() is None:
                # Give a CLI its ordinary cancellation and group teardown first.
                self.process.send_signal(signal.SIGINT)
                try:
                    self.process.wait(timeout=8)
                except subprocess.TimeoutExpired:
                    try:
                        os.killpg(self.process.pid, signal.SIGKILL)
                    except ProcessLookupError:
                        pass
                    self.process.wait(timeout=5)
        finally:
            if hasattr(self, "selector"):
                self.selector.close()
            for pipe in (self.process.stdin, self.process.stdout, self.process.stderr):
                if pipe is not None:
                    pipe.close()
        if kind is not None:
            mark(f"failed command {self.argv!r}, exit {self.process.returncode}, stderr={self.bytes['stderr'][:800]!r}")


def offline_env(base, path):
    env = {"PATH": path, "LC_ALL": "C"}
    for key, leaf in (
        ("HOME", "home"), ("XDG_CONFIG_HOME", "config"), ("XDG_DATA_HOME", "data"),
        ("XDG_STATE_HOME", "state"), ("XDG_CACHE_HOME", "cache"),
        ("XDG_RUNTIME_DIR", "runtime"), ("TMPDIR", "tmp"),
    ):
        directory = base / leaf
        directory.mkdir(exist_ok=True)
        env[key] = str(directory)
    return env


def tool(argv, cwd, env, *, status=0):
    with Child(argv, cwd, env, tool_group=True) as child:
        result = child.finish(timeout=180)
        require(result[0] == status, f"{argv}: {result[0]}, stdout={result[1]!r}, stderr={result[2]!r}")
        return result


def stage_probe(prefix, audit_file, fault):
    """Wrap stage.py's real entry point in a separate, time-bounded process."""
    spec = importlib.util.spec_from_file_location("stage_voice", SOURCE / "stage.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    upstream_run = subprocess.run

    def record(argv, **kwargs):
        with open(audit_file, "a", encoding="utf-8") as stream:
            stream.write(json.dumps(argv) + "\n")
        if fault == "compiler" and argv[0] == "/usr/bin/xcrun":
            # A failed compiler may leave an owned partial regular file.
            Path(HELPER).write_bytes(b"partial compiler output")
            raise subprocess.CalledProcessError(71, argv)
        if fault == "signing" and argv[:3] == ["/usr/bin/codesign", "--force", "--sign"]:
            raise subprocess.CalledProcessError(72, argv)
        outcome = upstream_run(argv, **kwargs)
        if fault == "cli-identity" and argv[:3] == ["/usr/bin/codesign", "--verify", "--strict"]:
            # Change identity without changing bytes, mode, or mtime.
            cli = Path(prefix) / "bin/noko"
            replacement = cli.with_suffix(".replacement")
            shutil.copy2(cli, replacement)
            os.replace(replacement, cli)
        return outcome

    def partial_digest(fd, value):
        require(os.write(fd, value[:7]) == 7, "could not inject partial digest")
        raise OSError("injected digest write failure")

    digest_writer = partial_digest if fault == "digest" else module.write_digest
    with patch.object(module.subprocess, "run", record), patch.object(module, "write_digest", digest_writer):
        sys.argv = [str(SOURCE / "stage.py"), prefix]
        return module.main()


def stage(prefix, base, env, *, fault="", error=None):
    audit = base / f"{prefix.name}-{fault or 'normal'}.commands"
    # A fresh file distinguishes retry from a failed attempt.
    audit.unlink(missing_ok=True)
    child_code = (
        "import runpy, sys\n"
        "probe = runpy.run_path(sys.argv[1])['stage_probe']\n"
        "raise SystemExit(probe(*sys.argv[2:]))\n"
    )
    rc, stdout, stderr = tool([sys.executable, "-B", "-c", child_code, str(Path(__file__).resolve()),
                               str(prefix), str(audit), fault], base, env, status=int(error is not None))
    require(rc == int(error is not None) and stdout == b"", f"staging output: {stdout!r}")
    if error is not None:
        require(error in stderr and b"cleanup incomplete" not in stderr, f"wrong staging failure: {stderr!r}")
    commands = [json.loads(line) for line in audit.read_text().splitlines()] if audit.exists() else []
    return commands


def inspect_macho(binary):
    # A single arm64 Mach-O with an embedded __TEXT,__info_plist section.
    image = binary.read_bytes()
    magic, cpu, _, kind, count, command_bytes, _, _ = struct.unpack_from("<8I", image)
    require((magic, cpu, kind) == (0xFEEDFACF, 0x0100000C, 2), "invalid arm64 Mach-O executable")
    end = 32 + command_bytes
    require(end <= len(image), "truncated Mach-O commands")
    pos = 32
    plists = []
    for _ in range(count):
        command, size = struct.unpack_from("<2I", image, pos)
        require(size >= 8 and pos + size <= end, "invalid Mach-O load command")
        if command == 0x19:  # LC_SEGMENT_64
            segment = image[pos + 8:pos + 24].rstrip(b"\0")
            sections, = struct.unpack_from("<I", image, pos + 64)
            require(size == 72 + 80 * sections, "invalid Mach-O sections")
            if segment == b"__TEXT":
                for index in range(sections):
                    section = pos + 72 + 80 * index
                    if image[section:section + 16].rstrip(b"\0") == b"__info_plist":
                        length, offset = struct.unpack_from("<QI", image, section + 40)
                        require(length > 0 and offset + length <= len(image), "invalid embedded plist")
                        plists.append(plistlib.loads(image[offset:offset + length]))
        pos += size
    require(pos == end, "unaccounted Mach-O load commands")
    require(plists == [{
        "CFBundleIdentifier": "dev.noko.voice-capture",
        "CFBundleName": "Noko Voice Capture",
        "NSMicrophoneUsageDescription": "Noko uses the microphone to capture voice segments you request.",
    }], f"embedded plist: {plists!r}")
    require(SCENARIO.encode() not in image and b"voice-events" not in image, "fixture marker in real product")


def cli_fingerprints(bindir):
    return {path.name: (digest(path), stat.S_IMODE(path.stat().st_mode)) for path in bindir.iterdir()}


def artifact_checks(base, binaries):
    mark("Inspecting the relocated production artifact without executing it")
    base.mkdir()
    env = offline_env(base, "/usr/bin:/bin")
    prefix = base / "build-prefix"
    bindir = products(prefix, binaries)
    cli_before = cli_fingerprints(bindir)
    commands = stage(prefix, base, env)
    require(commands == [
        ["/usr/bin/xcrun", "--no-cache", "--sdk", "macosx", "swiftc", "-target", "arm64-apple-macosx11.0",
         "-O", str(SOURCE / "VoiceCapture.swift"), str(SOURCE / "Native.swift"), "-o", HELPER,
         "-Xlinker", "-sectcreate", "-Xlinker", "__TEXT", "-Xlinker", "__info_plist",
         "-Xlinker", str(SOURCE / "Info.plist")],
        ["/usr/bin/codesign", "--force", "--sign", "-", "--timestamp=none", HELPER],
        ["/usr/bin/codesign", "--verify", "--strict", HELPER],
    ], f"production staging inputs or signature command changed: {commands!r}")
    relocated = base / "relocated"
    prefix.rename(relocated)
    slot = relocated / "libexec/noko"
    helper, sidecar = slot / HELPER, slot / SIDECAR
    require(set(slot.iterdir()) == {helper, sidecar}, "staged slot has extra or missing leaves")
    require(set(slot.parent.iterdir()) == {slot}, "staging left scratch directories")
    require(cli_fingerprints(relocated / "bin") == cli_before, "staging changed the CLI pair")
    for path, mode in ((slot, 0o700), (helper, 0o755), (sidecar, 0o644)):
        info = path.lstat()
        require(info.st_uid == os.geteuid() and stat.S_IMODE(info.st_mode) == mode, f"bad owner/mode: {path}")
        require(stat.S_ISDIR(info.st_mode) if path == slot else
                stat.S_ISREG(info.st_mode) and info.st_nlink == 1, f"invalid staged entry: {path}")
    require(sidecar.read_bytes() == digest(helper), "sidecar differs from the signed relocated bytes")
    inspect_macho(helper)
    tool(["/usr/bin/codesign", "--verify", "--strict", str(helper)], base, env)
    sig = tool(["/usr/bin/codesign", "--display", "--verbose=4", str(helper)], base, env)[2]
    require(b"Signature=adhoc" in sig, "production helper is not ad-hoc signed")
    links = tool(["/usr/bin/otool", "-L", str(helper)], base, env)[1]
    for framework in (b"AVFoundation.framework", b"CoreAudio.framework", b"AudioToolbox.framework"):
        require(framework in links, f"missing native binding: {framework!r}")
    imports = tool(["/usr/bin/nm", "-u", str(helper)], base, env)[1]
    for symbol in (b"_AudioObjectGetPropertyData", b"_AudioUnitSetProperty", b"_AudioUnitGetProperty"):
        require(symbol in imports.split(), f"missing native import: {symbol!r}")

    # Both a linked libexec and a linked destination point to a sentinel.
    outside = base / "outside"
    outside.mkdir()
    sentinel = outside / "keep"
    sentinel.write_bytes(b"owned sentinel")
    for label in ("linked-parent", "linked-slot", "occupied"):
        candidate = base / label
        observed_bin = products(candidate, binaries)
        before = cli_fingerprints(observed_bin)
        libexec = candidate / "libexec"
        if label == "linked-parent":
            libexec.symlink_to(outside, target_is_directory=True)
        else:
            libexec.mkdir()
            if label == "linked-slot":
                (libexec / "noko").symlink_to(outside, target_is_directory=True)
            else:
                (libexec / "noko").mkdir()
                (libexec / "noko/keep").write_bytes(b"occupied sentinel")
        require(stage(candidate, base, env, error=b"staging failed:") == [], "unsafe slot reached local tools")
        require(list(outside.iterdir()) == [sentinel] and sentinel.read_bytes() == b"owned sentinel",
                "stage changed linked target")
        if label == "linked-parent":
            require(libexec.is_symlink() and libexec.resolve() == outside, "stage changed linked libexec")
        else:
            require(set(libexec.iterdir()) == {libexec / "noko"}, "stage left entries beside refused slot")
            if label == "linked-slot":
                require((libexec / "noko").is_symlink() and (libexec / "noko").resolve() == outside,
                        "stage changed linked destination")
            else:
                keep = libexec / "noko/keep"
                require(set(keep.parent.iterdir()) == {keep} and keep.read_bytes() == b"occupied sentinel",
                        "stage changed occupied destination")
        require(cli_fingerprints(observed_bin) == before, "staging refusal changed CLI bytes")

    for fault, message, steps in (
        ("compiler", b"exit status 71", 1),
        ("signing", b"exit status 72", 2),
        ("digest", b"injected digest write failure", 3),
        ("cli-identity", b"CLI programs changed while staging", 3),
    ):
        candidate = base / fault
        observed_bin = products(candidate, binaries)
        before = cli_fingerprints(observed_bin)
        inode = (observed_bin / "noko").stat().st_ino
        keep = candidate / "libexec/keep"
        keep.parent.mkdir()
        keep.write_bytes(b"keep through failure and retry")
        require(stage(candidate, base, env, fault=fault, error=message) == commands[:steps],
                f"failure at unexpected staging step: {fault}")
        require(set(keep.parent.iterdir()) == {keep} and keep.read_bytes() == b"keep through failure and retry",
                f"failed {fault} left work or removed a sentinel")
        require(cli_fingerprints(observed_bin) == before, f"failed {fault} changed CLI bytes")
        require(((observed_bin / "noko").stat().st_ino != inode) == (fault == "cli-identity"),
                f"unexpected CLI identity after {fault}")
        require(stage(candidate, base, env) == commands, f"{fault}: wrong retry commands")
        retry_helper = keep.parent / "noko" / HELPER
        retry_sidecar = retry_helper.with_name(SIDECAR)
        require(set(keep.parent.iterdir()) == {keep, retry_helper.parent} and
                set(retry_helper.parent.iterdir()) == {retry_helper, retry_sidecar} and
                retry_sidecar.read_bytes() == digest(retry_helper) and
                keep.read_bytes() == b"keep through failure and retry" and cli_fingerprints(observed_bin) == before,
                f"{fault}: incorrect retry output")


class Case:
    """A relocated executable tree whose only discoverable helpers are synthetic."""

    def __init__(self, base, name, binaries, fixture):
        self.name = name
        self.root = base / name
        self.root.mkdir()
        self.env = offline_env(self.root, "")
        self.cwd = self.root / "unrelated"
        self.cwd.mkdir()
        self.inbox = self.root / "inbox"
        self.fixture = fixture
        before = self.root / "initial"
        products(before, {"noko": binaries["noko"]})
        self.prefix = self.root / "relocated"
        before.rename(self.prefix)
        self.bin = self.prefix / "bin"
        self.preferred = self.prefix / "libexec/noko"
        self.noko = self.bin / "noko"

    def install(self, *, slot=None, rows=ROWS, frames=(), mode="hold", pause_after=None):
        slot = slot or self.preferred
        slot.mkdir(parents=True, exist_ok=True)
        helper = slot / HELPER
        shutil.copyfile(self.fixture, helper)
        helper.chmod(0o755)
        sidecar = slot / SIDECAR
        sidecar.write_bytes(digest(helper))
        sidecar.chmod(0o644)
        (slot / SCENARIO).write_text(json.dumps({
            "rows": rows,
            "frames": [[{"value": sample, "count": count} for sample, count in frame] for frame in frames],
            "mode": mode, "pauseAfter": pause_after,
        }), encoding="utf-8")
        return helper, sidecar

    def launch(self, *args, **pipes):
        return Child([str(self.noko), "voice", *args], self.cwd, self.env, **pipes)

    def listen(self, *args, **pipes):
        return self.launch("listen", "--inbox", str(self.inbox), *args, **pipes)

    def direct(self, *args, env=None, **pipes):
        helper = self.preferred / HELPER
        require(digest(helper) == digest(self.fixture), "direct invocation requires the synthetic image")
        return Child([str(helper), *args], self.cwd, {} if env is None else env, **pipes)

    def events(self, slot=None):
        path = (slot or self.preferred) / "voice-events"
        try:
            raw = path.read_bytes()
        except FileNotFoundError:
            return []
        # An in-progress append cannot satisfy a synchronization predicate.
        return [line.decode("ascii") for line in raw.split(b"\n")[:-1]]

    def wait_event(self, child, event, **kwargs):
        child.until(lambda: event in self.events(), event, **kwargs)

    def release(self):
        (self.preferred / "voice-release").touch(exist_ok=False)

    def files(self):
        return sorted(self.inbox.iterdir()) if self.inbox.exists() else []

    def observed(self, wanted, *, slot=None, child_pid=None, control_environment=None):
        raw = self.events(slot)
        processes = [line for line in raw if line.startswith("process ")]
        if not wanted:
            require(not raw, f"{self.name}: unexpected fixture observations: {raw!r}")
            return
        require(len(processes) == 1 and raw[0] == processes[0], f"{self.name}: fixture launch count: {raw!r}")
        _, pid, group, launch_env, runtime_env = processes[0].split()
        pid, group = int(pid), int(group)
        require(pid > 1 and pid == group, f"{self.name}: bad helper process group: {processes}")
        require(child_pid is None or child_pid == pid, f"{self.name}: fixture is not the direct child")
        require(not present(os.kill, pid) and not present(os.killpg, group),
                f"{self.name}: fixture process {pid} or group {group} survived")
        if control_environment is None:
            require(launch_env == "empty" and runtime_env in ("empty", "corefoundation"),
                    f"{self.name}: bad helper launch/runtime environment: {launch_env} {runtime_env}")
        else:
            require((launch_env, runtime_env) == control_environment,
                    f"{self.name}: fixture missed intentionally supplied environment")
        require([line for line in raw if not line.startswith("process ")] == wanted,
                f"{self.name}: observations {raw!r}, expected {wanted!r}")
        mark(f"{self.name} {slot or self.preferred}: {raw!r}")

    def drained(self, start, *, slot=None):
        """Require a single start, stop and join, with no worker work after join."""
        raw = self.events(slot)[1:]
        require(raw[:3] == ["inventory", start, "activate"] and
                raw.count("stop") == raw.count("worker-end") == raw.count("joined") == 1 and
                raw[-1] == "joined", f"{self.name}: lifecycle {raw!r}")
        begins = [int(line.split()[1]) for line in raw if line.startswith("begin ")]
        ends = [int(line.split()[1]) for line in raw if line.startswith("end ")]
        require(begins == ends == list(range(len(ends))) and all(
            raw.index(f"end {index}") < raw.index("worker-end") for index in ends
        ), f"{self.name}: callbacks did not finish in order: {raw!r}")
        self.observed(raw, slot=slot)


def account_after_failure(cases):
    # CLI children have their own groups. The driver's cleanup first asks
    # the CLI to join them. If that failed, wait out the fixture's watchdog.
    # PIDs from evidence are never used to send a signal.
    pids = {
        int(process.group(1))
        for row in cases for slot in (row.preferred, row.bin) for event in row.events(slot)
        if (process := re.match(r"process ([1-9][0-9]*) [1-9][0-9]* ", event))
    }
    deadline = time.monotonic() + 30
    while pids:
        pids = {pid for pid in pids if present(os.kill, pid) or present(os.killpg, pid)}
        if not pids or time.monotonic() >= deadline:
            break
        time.sleep(0.02)
    if pids:
        mark(f"cleanup incomplete: observed fixture PIDs/groups still present: {sorted(pids)!r}")


def result(child, expected, *, stdout=b"", diagnostic=None, timeout=LIMIT):
    status, output, error = child.finish(timeout)
    require(status == expected and output == stdout, f"{child.argv}: exit={status}, stdout={output[:400]!r}, stderr={error!r}")
    if diagnostic is None:
        require(not error, f"{child.argv}: unexpected stderr {error!r}")
    else:
        require(diagnostic in error, f"{child.argv}: expected {diagnostic!r} in {error!r}")
    return error


def failure(name):
    return ('{"error":"' + name + '"}\n').encode("ascii")


def pcm(runs):
    return b"".join(struct.pack("<h", value) * length for value, length in runs)


def wav_header(samples):
    size = 2 * samples
    return struct.pack("<4sI8sIHHIIHH4sI", b"RIFF", size + 36, b"WAVEfmt ", 16, 1, 1,
                       16000, 32000, 2, 16, b"data", size)


def read_wav(case, announcement, *, duration, peak, expected):
    require(announcement.endswith(b"\n") and announcement.count(b"\n") == 1,
            f"{case.name}: expected one complete announcement: {announcement!r}")
    row = json.loads(announcement)
    require(list(row) == ["durationMs", "path", "peakDb"], f"{case.name}: announcement fields {row!r}")
    path = Path(row["path"])
    require(path.parent == case.inbox.resolve(strict=True) and
            re.fullmatch(r"voice-\d+-1\.wav", path.name) and case.files() == [path],
            f"{case.name}: wrong canonical path or WAV count: {row!r}")
    info = path.lstat()
    require(stat.S_ISREG(info.st_mode) and stat.S_IMODE(info.st_mode) == 0o600 and
            info.st_uid == os.geteuid() and info.st_nlink == 1, f"{case.name}: WAV is not private")
    require(type(row["durationMs"]) is int and row["durationMs"] == duration, f"{case.name}: duration {row!r}")
    require(math.isclose(row["peakDb"], peak, abs_tol=1e-9), f"{case.name}: peak {row!r}")
    require(path.read_bytes() == wav_header(len(expected) // 2) + expected,
            f"{case.name}: WAV bytes differ from the input")
    return path


def inventory_checks(case):
    mark("Checking inventory, both selector slots and exact CLI output")
    for name, rows, lines in (("ordered", ROWS, CLI_ROWS), ("empty", [], b"\n")):
        direct = case(f"inventory-direct-{name}")
        direct.install(rows=rows)
        with direct.direct("devices") as child:
            status, wire, stderr = child.finish()
            require(status == 0 and not stderr, f"{name}: raw devices failed: {stderr!r}")
            require(0 < len(wire) <= 1_048_576 and wire.endswith(b"\n") and wire.count(b"\n") == 1,
                    f"{name}: malformed raw inventory line: {wire!r}")
            require(wire == b"[]\n" if not rows else b'\\"B\\"' in wire and b"\\n" in wire and b"\\t" in wire,
                    f"{name}: raw inventory escaping: {wire!r}")
            want = [{"uid": row["uid"], "name": row["name"], "default": row["isDefault"]} for row in rows]
            decoded = json.loads(wire.decode("utf-8"))
            require(decoded == want and all(type(row["default"]) is bool for row in decoded),
                    f"{name}: inventory types, values or order: {wire!r}")
            direct.observed(["inventory"], child_pid=child.process.pid)
        cli = case(f"inventory-cli-{name}")
        cli.install(rows=rows)
        with cli.launch("devices") as child:
            result(child, 0, stdout=lines)
        cli.observed(["inventory"])

    both = case("both-slots")
    preferred, _ = both.install()
    both.install(slot=both.bin, rows=[])
    with both.launch("devices") as child:
        result(child, 0, stdout=CLI_ROWS)
    both.observed(["inventory"])
    both.observed([], slot=both.bin)
    preferred.unlink()  # Keep the preferred sidecar present.
    with both.launch("devices") as child:
        result(child, 0, stdout=b"\n")
    both.observed(["inventory"], slot=both.bin)
    both.observed(["inventory"])


def environment_checks(case):
    mark("Checking that the public devices launch strips synthetic ambient variables")
    encoding = {"__CF_USER_TEXT_ENCODING": "0x7E57:0x0:0x0"}
    ambient = dict(encoding, NOKO_VOICE_CAPTURE_ENV_CANARY="synthetic-voice-capture")
    # A correctly shaped entry supplied at exec must still be distinguishable
    # from a CoreFoundation entry added after an empty launch.
    for name, env, runtime_kind in (
        ("encoding-only", encoding, "corefoundation"),
        ("extra-variable", ambient, "unexpected"),
    ):
        control = case(f"environment-direct-{name}")
        control.install(rows=[])
        with control.direct("devices", env=env) as child:
            result(child, 0, stdout=b"[]\n")
        control.observed(["inventory"], child_pid=child.process.pid,
                         control_environment=("present", runtime_kind))

    cli = case("environment-cli-isolation")
    cli.install()
    cli.env.update(ambient)
    with cli.launch("devices") as child:
        result(child, 0, stdout=CLI_ROWS)
    cli.observed(["inventory"])


def selection_checks(case):
    mark("Checking UID and processing admission and startup failures")
    for name, args, mode, rows, error, start in (
        ("unknown", ["--device", "unknown"], "hold", ROWS, "selection", None),
        ("no-default", [], "hold", ROWS[:1], "selection", None),
        ("permission", ["--device", OTHER_UID], "permission", ROWS, "permission", "start 83 true"),
        ("processing", ["--device", OTHER_UID], "processing", ROWS, "processing", "start 83 true"),
        ("failed-start", [], "start", ROWS, "start", "start 17 true"),
    ):
        direct = case(f"{name}-direct")
        direct.install(mode=mode, rows=rows)
        with direct.direct("capture", *args, "--voice-processing", "true") as child:
            stderr = result(child, 1, diagnostic=failure(error))
            require(stderr == failure(error), f"{name}: unexpected raw diagnostic: {stderr!r}")
        wanted = ["inventory"] + ([start, "stop", "joined"] if start else [])
        direct.observed(wanted)
        cli = case(f"{name}-cli")
        cli.install(mode=mode, rows=rows)
        cli.install(slot=cli.bin, mode="hold")
        with cli.listen(*args) as child:
            result(child, 1, diagnostic=failure(error))
        cli.observed(wanted)
        cli.observed([], slot=cli.bin)
        require(not cli.files(), f"{name}: failure published audio")

    declined = case("arguments")
    declined.install()
    for args in (("capture", "--device"), ("capture", "--voice-processing", "yes"),
                 ("capture", "--device", OTHER_UID, "--device", DEFAULT_UID), ("devices", "extra")):
        with declined.direct(*args) as child:
            stderr = result(child, 1, diagnostic=failure("arguments"))
            require(stderr == failure("arguments"), f"raw argument error {stderr!r}")
    for args in (("--help",), ("listen", "--help"), ("devices", "-h")):
        with declined.launch(*args) as child:
            code, output, err = child.finish()
            require(code == 0 and output.startswith(b"Usage: noko voice") and not err, f"help {args}: {err!r}")
    for args in (("devices", "extra"), ("listen",), ("listen", "--inbox", str(declined.inbox),
                                                   "--voice-processing", "yes")):
        with declined.launch(*args) as child:
            result(child, 2, diagnostic=b"noko voice: error:")
    declined.observed([])
    require(not declined.files(), "argument rejection published audio")

    # Explicit false and a nondefault UID must reach the endpoint together.
    selected = case("explicit-cli")
    selected.install(frames=DEFAULT_FRAMES)
    with selected.listen("--device", OTHER_UID, "--voice-processing", "false") as child:
        child.until(lambda: b"\n" in child.bytes["stdout"], "explicit-device announcement")
        announcement = bytes(child.bytes["stdout"])
        child.process.send_signal(signal.SIGINT)
        result(child, 0, stdout=announcement)
    selected.drained("start 83 false")
    read_wav(selected, announcement, duration=1000, peak=20 * math.log10(1 / 8), expected=DEFAULT_PCM)


def expect_header(child):
    child.until(lambda: len(child.bytes["stdout"]) >= len(HEADER), "raw protocol header", read_size=1)
    require(bytes(child.bytes["stdout"]) == HEADER, f"raw header: {child.bytes['stdout']!r}")


def decode_frames(wire, expected):
    require(wire[:len(HEADER)] == HEADER, f"protocol header: {wire[:len(HEADER)]!r}")
    offset = len(HEADER)
    for number, want in enumerate(expected):
        require(offset + 4 <= len(wire), f"missing frame prefix {number}")
        size, = struct.unpack_from("<I", wire, offset)
        offset += 4
        require(2 <= size <= 1_048_576 and size % 2 == 0 and size == len(want),
                f"frame {number} length {size}, expected {len(want)}")
        require(wire[offset:offset + size] == want, f"frame {number} lost or changed signed PCM")
        offset += size
    require(offset == len(wire), "unexpected bytes after last frame")


def backpressure(child):
    """Observe queued PCM in a pipe with enough outstanding data to block."""
    def queued():
        count = array("i", [0])
        fcntl.ioctl(child.process.stdout.fileno(), termios.FIONREAD, count, True)
        return count[0] > 4 and count[0] < 1_048_580

    child.until(queued, "partly queued maximum-size frame", drain_stdout=False)


def raw_protocol_checks(case):
    mark("Checking raw helper framing, short writes, broken readers and EOF")
    signed_frames = [[(-32768, 1), (-1, 1), (0, 1), (1, 1), (32767, 1)],
                     [(-12345, 13), (256, 8)], [(19, 524287), (-32768, 1)]]
    expected = [pcm(frame) for frame in signed_frames]
    signed = case("wire-short-writes")
    signed.install(frames=signed_frames, pause_after=2)
    with signed.direct("capture", "--device", OTHER_UID, stdin=subprocess.PIPE) as child:
        # Leave stdin open throughout streaming. Once the small frames have
        # arrived, make the largest legal frame traverse a smaller pipe.
        small_size = len(HEADER) + sum(4 + len(frame) for frame in expected[:2])
        child.until(lambda: len(child.bytes["stdout"]) >= small_size, "signed small frames")
        require(len(child.bytes["stdout"]) == small_size, "fixture emitted before release")
        signed.wait_event(child, "paused")
        signed.release()
        backpressure(child)
        size = small_size + 4 + len(expected[2])
        child.until(lambda: len(child.bytes["stdout"]) >= size, "complete short-written frame", read_size=4093)
        signed.wait_event(child, "holding")
        child.process.stdin.close()
        status, wire, err = child.finish()
        require(status == 0 and not err, f"interactive EOF failed: {status}, {err!r}")
        decode_frames(wire, expected)
    signed.drained("start 83 false")
    require(signed.events().count("holding") == 1, "raw capture did not stay open before pipe EOF")

    # With /dev/null, the same boundary must hold until a signal even after
    # all frames have been written. Check the exact uneven default vector.
    wire_case = case("wire-default-vector")
    wire_case.install(frames=DEFAULT_FRAMES)
    with wire_case.direct("capture", "--voice-processing", "true") as child:
        size = len(HEADER) + len(DEFAULT_PCM) + 4 * len(DEFAULT_FRAMES)
        child.until(lambda: len(child.bytes["stdout"]) >= size, "default-vector frames")
        wire_case.wait_event(child, "holding")
        child.process.send_signal(signal.SIGTERM)
        status, wire, err = child.finish()
        require(status == 0 and not err, f"/dev/null capture exit: {status}, {err!r}")
        decode_frames(wire, [pcm(frame) for frame in DEFAULT_FRAMES])
    wire_case.drained("start 17 true")

    for broken in (False, True):
        blocked = case("wire-broken-reader" if broken else "wire-terminate-blocked")
        blocked.install(frames=[signed_frames[-1]], pause_after=0)
        with blocked.direct("capture") as child:
            expect_header(child)
            blocked.wait_event(child, "paused", drain_stdout=False)
            blocked.release()
            backpressure(child)
            blocked.wait_event(child, "begin 0 524288", drain_stdout=False)
            require("end 0" not in blocked.events(), "expected an active blocked callback")
            if broken:
                child.close_stdout()
                err = result(child, 1, stdout=HEADER, diagnostic=failure("output"))
                require(err == failure("output"), f"broken pipe diagnostic {err!r}")
            else:
                child.process.send_signal(signal.SIGTERM)
                # Leave the pipe unread until join proves the writer can stop
                # with its reader still open and full.
                blocked.wait_event(child, "joined", drain_stdout=False)
                status, wire, err = child.finish()
                require(status == 0 and not err and HEADER + struct.pack("<I", 1_048_576) == wire[:len(HEADER) + 4]
                        and len(HEADER) + 4 < len(wire) < len(HEADER) + 4 + 1_048_576,
                        f"blocked writer cancellation: {status}, {len(wire)} bytes, {err!r}")
        blocked.drained("start 17 false")
        require("end 0" in blocked.events(), "blocked callback never returned")


def capture_checks(case):
    mark("Checking CLI default publication, cancellation, and teardown")
    normal = case("default-publication")
    normal.install(frames=DEFAULT_FRAMES, mode="silence-tail")
    with normal.listen() as child:
        child.until(lambda: b"\n" in child.bytes["stdout"], "announcement before EOF")
        announcement = bytes(child.bytes["stdout"])
        published = read_wav(normal, announcement, duration=1000, peak=20 * math.log10(1 / 8),
                             expected=DEFAULT_PCM)
        require(child.process.poll() is None, "capture exited before explicit cancellation")
        normal.wait_event(child, "tail")
        child.process.send_signal(signal.SIGINT)
        result(child, 0, stdout=announcement, timeout=8)
    normal.drained("start 17 true")
    require(normal.files() == [published] and published.read_bytes() == wav_header(16000) + DEFAULT_PCM,
            "cancellation changed the committed file or published again")

    early = case("cancel-before-header")
    early.install(mode="stall-start")
    with early.listen() as child:
        early.wait_event(child, "start 17 true")
        require(not child.bytes["stdout"], "output before header admission")
        child.process.send_signal(signal.SIGTERM)
        result(child, 1, diagnostic=b"cancelled before capture started", timeout=8)
    early.observed(["inventory", "start 17 true", "startup-cancelled", "stop", "joined"])
    require(not early.files(), "cancellation before admission published audio")

    # A completed maximum-size callback proves its predecessor was drained:
    # the transport cannot hold both frames. It does not prove how much of
    # the following speech the CLI delivered before observing cancellation.
    # Accept only an exact, ordered delivered prefix, published exactly once.
    active = case("cancel-active")
    active.install(frames=[[(4096, 4800)], [(-2048, 524288)]])
    with active.listen("--max-utterance-ms", "40000") as child:
        active.wait_event(child, "holding")
        require(not child.bytes["stdout"] and not active.files(), "active speech published before stop")
        child.process.send_signal(signal.SIGINT)
        status, output, error = child.finish(timeout=8)
        require(status == 0 and not error and output.endswith(b"\n") and output.count(b"\n") == 1,
                f"active cancel: {status}, {output!r}, {error!r}")
    active.drained("start 17 true")
    # Use the actual private file's length only to locate the cancellation
    # boundary; independently construct its entire expected contents.
    files = active.files()
    require(len(files) == 1, "active flush produced other than one file")
    size = files[0].lstat().st_size
    first = 4800
    require(size % 2 == 0 and 44 + 2 * first <= size <= 44 + 2 * (first + 524288),
            f"active flush outside delivered vector: {size}")
    count = (size - 44) // 2
    read_wav(active, output, duration=count // 16, peak=20 * math.log10(1 / 8),
             expected=b"\x00\x10" * first + b"\x00\xf8" * (count - first))

    lost = case("device-loss")
    lost.install(frames=[[(4096, 4800)]], mode="device-loss")
    lost.install(slot=lost.bin)
    with lost.listen() as child:
        result(child, 1, diagnostic=failure("deviceLost"))
    lost.drained("start 17 true")
    require("device-loss" in lost.events() and "end 0" in lost.events() and not lost.files(),
            "device loss did not exercise nonzero exit before publication")
    lost.observed([], slot=lost.bin)

    broken = case("cli-broken-result")
    broken.install(frames=DEFAULT_FRAMES, mode="silence-tail")
    read_fd, write_fd = os.pipe()
    os.close(read_fd)
    try:
        with broken.listen(stdout=write_fd) as child:
            result(child, 1, diagnostic=b"after publication")
    finally:
        os.close(write_fd)
    broken.drained("start 17 true")
    files = broken.files()
    require(len(files) == 1 and files[0].read_bytes() == wav_header(16000) + DEFAULT_PCM,
            "broken result pipe lost the already-committed WAV")


def refusal_checks(case):
    mark("Checking discovery refusals and the inventory deadline")

    def link(path):
        backing = path.with_suffix(path.suffix + ".real")
        path.rename(backing)
        path.symlink_to(backing)

    def corrupt_image(helper, sidecar):
        helper.write_bytes(b"invalid executable")
        sidecar.write_bytes(digest(helper))

    def change_bytes(path):
        with path.open("ab") as stream:
            stream.write(b"\0")

    def missing_both(row, helper, sidecar):
        helper.unlink()
        sidecar.unlink()
        (row.bin / HELPER).unlink()
        (row.bin / SIDECAR).unlink()

    for name, change, message in (
        ("missing", missing_both, b"is unavailable"),
        ("sidecar-missing", lambda _, h, s: s.unlink(), b"digest is unavailable"),
        ("wrong-digest", lambda _, h, s: s.write_bytes(b"0" * 64 + b"\n"), b"digest mismatch"),
        ("changed-image", lambda _, h, s: change_bytes(h), b"digest mismatch"),
        ("invalid-image-valid-digest", lambda _, h, s: corrupt_image(h, s), b"cannot start"),
        ("not-executable", lambda _, h, s: h.chmod(0o644), b"not executable"),
        ("helper-link", lambda _, h, s: link(h), b"unsafe ownership or permissions"),
        ("sidecar-link", lambda _, h, s: link(s), b"unsafe ownership or permissions"),
        ("helper-group-write", lambda _, h, s: h.chmod(0o775), b"unsafe ownership or permissions"),
        ("helper-other-write", lambda _, h, s: h.chmod(0o757), b"unsafe ownership or permissions"),
        ("sidecar-group-write", lambda _, h, s: s.chmod(0o664), b"unsafe ownership or permissions"),
        ("sidecar-other-write", lambda _, h, s: s.chmod(0o646), b"unsafe ownership or permissions"),
    ):
        row = case(name)
        helper, sidecar = row.install()
        row.install(slot=row.bin, rows=[])
        change(row, helper, sidecar)
        for launch in (row.launch("devices"), row.listen()):
            with launch as child:
                result(child, 1, diagnostic=message)
        row.observed([])
        row.observed([], slot=row.bin)
        require(not row.files(), f"{name}: refused helper published audio")

    stalled = case("stalled-inventory")
    stalled.install(mode="stall-inventory")
    stalled.install(slot=stalled.bin)
    before = time.monotonic()
    with stalled.launch("devices") as child:
        stalled.wait_event(child, "inventory")
        result(child, 1, diagnostic=b"timed out", timeout=16)
    elapsed = time.monotonic() - before
    require(9.5 <= elapsed <= 16, f"inventory deadline and teardown: {elapsed:.2f}s")
    stalled.observed(["inventory"])
    stalled.observed([], slot=stalled.bin)
    require(not stalled.files(), "stalled inventory published audio")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--noko", required=True, type=Path)
    parser.add_argument("--noko-storage", required=True, type=Path)
    parser.add_argument("--scratch", required=True, type=Path, help="coordinator-owned private directory under .raven")
    args = parser.parse_args()

    require(sys.platform == "darwin" and os.uname().machine == "arm64", "requires native Darwin arm64")
    scratch = args.scratch.resolve(strict=True)
    require(scratch.is_dir() and scratch.stat().st_uid == os.geteuid() and not scratch.stat().st_mode & 0o077,
            "scratch must be a private directory owned by the invoking user")
    binaries = {"noko": args.noko.resolve(strict=True), "noko-storage": args.noko_storage.resolve(strict=True)}
    require(all(path.is_file() and os.access(path, os.X_OK) for path in binaries.values()),
            "pass the existing production CLI executables")
    previous_umask = os.umask(0o077)
    try:
        with tempfile.TemporaryDirectory(prefix="voice-capture-", dir=scratch) as run:
            base = Path(run)
            artifact_checks(base / "artifact", binaries)
            separate = base / "synthetic"
            separate.mkdir()
            build_env = offline_env(separate, "/usr/bin:/bin")
            fixture = separate / "synthetic-producer"
            mark("Building the common production entry point with only the synthetic endpoint")
            tool(["/usr/bin/xcrun", "--no-cache", "--sdk", "macosx", "swiftc", "-target",
                  "arm64-apple-macosx11.0", "-module-cache-path", str(separate / "module-cache"),
                  str(SOURCE / "VoiceCapture.swift"), str(SYNTHETIC), "-o", str(fixture)], separate, build_env)
            # Make the offline signature explicit and independent of linker defaults.
            tool(["/usr/bin/codesign", "--force", "--sign", "-", "--timestamp=none", str(fixture)],
                 separate, build_env)
            tool(["/usr/bin/codesign", "--verify", "--strict", str(fixture)], separate, build_env)
            require(SCENARIO.encode() in fixture.read_bytes(), "synthetic driver lacks its fixture marker")

            cases = []

            def case(name):
                created = Case(separate, name, binaries, fixture)
                cases.append(created)
                return created

            try:
                inventory_checks(case)
                environment_checks(case)
                selection_checks(case)
                raw_protocol_checks(case)
                capture_checks(case)
                refusal_checks(case)
            except BaseException:
                try:
                    account_after_failure(cases)
                except (OSError, ValueError) as error:
                    mark(f"could not complete fixture cleanup accounting: {error}")
                raise
    finally:
        os.umask(previous_umask)
    mark("Voice capture acceptance passed")


if __name__ == "__main__":
    main()
