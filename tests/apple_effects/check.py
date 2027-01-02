"""Offline Apple effects consumer with a signed fixture helper."""
import argparse
import base64
import errno
import fcntl
import hmac
import importlib.util
import json
import os
from pathlib import Path
import re
import shutil
import signal
import struct
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parents[2]
HERE = Path(__file__).resolve().parent
HELPER = ROOT / "odin/connectors/applehelper"
sys.path.insert(0, str(ROOT / "scripts"))
import check_modes

HOST_ID = "com.tacogips.noko"
HELPER_ID = "com.tacogips.noko-apple.notifier"
HOST_SIGN = ["/usr/bin/codesign", "-f", "-s", "-", "-i", HOST_ID]
TEL = "tel:+12025550123"
KEY = bytes(range(32))
SECRET = b"apple-effect-private-canary"
LIMIT = 25_165_824
VET = ("-vet", "-vet-packages:main,connector_apple", "-vet-nil-deref", "-vet-uninitialized", "-vet-atomic-access")


def require(ok, detail):
    if not ok:
        raise AssertionError(detail)


def build(argv, folder):
    home = folder / "build-home"
    home.mkdir(mode=0o700, exist_ok=True)
    scratch = folder / "build-tmp"
    scratch.mkdir(mode=0o700, exist_ok=True)
    env = {**os.environ, "HOME": str(home), "TMPDIR": str(scratch), "TMP": str(scratch), "TEMP": str(scratch)}
    if "-sanitize:address" in argv:
        env["ASAN_OPTIONS"] = "detect_stack_use_after_return=1"
    result = subprocess.run(argv, cwd=ROOT, env=env, capture_output=True, text=True, timeout=300)
    with (folder / "build.log").open("a") as log:
        print(repr([str(part) for part in argv]), result.stdout, result.stderr, f"exit {result.returncode}", file=log)
    require(result.returncode == 0, f"build failure in {folder / 'build.log'}: {result.stderr}")
    return result.stdout + result.stderr


def cdhash(path, folder):
    output = build(["/usr/bin/codesign", "-dvvv", path], folder)
    found = re.search(r"^CDHash=([0-9a-f]{40})$", output, flags=re.M)
    require(found, "codesign did not report a CDHash")
    return found[1]


def signed_fixture(folder, package, mutant=None, export_fault=None):
    folder.mkdir(mode=0o700)
    host = folder / "noko"
    flags = ["-define:APPLE_EFFECT_TEST_TRUST=true"]
    if mutant:
        flags.append(f"-define:APPLE_MUTANT={mutant}")
    if export_fault:
        flags.append(f"-define:APPLE_EFFECT_EXPORT_FAULT={export_fault}")
    build(["odin", "build", package, *VET, check_modes.tool(), *flags, f"-out:{host}"], folder)
    build([*HOST_SIGN, host], folder)
    pin = cdhash(host, folder)
    pinned = folder / "HostPin.swift"
    pinned.write_text(f'let fixtureHostHash = "{pin}"\n')
    bundle = folder / "NokoAppleNotifier.app"
    contents = bundle / "Contents"
    exe = contents / "MacOS/NokoAppleNotifier"
    exe.parent.mkdir(parents=True)
    (contents / "Resources").mkdir()
    (contents / "Resources/fixture.txt").write_text("sealed resource\n")
    shutil.copyfile(HELPER / "Info.plist", contents / "Info.plist")
    build(["/usr/bin/xcrun", "swiftc", "-Onone", "-D", "FIXTURE", HELPER / "Protocol.swift",
           HELPER / "Endpoint.swift", HELPER / "main.swift", HERE / "Fixture.swift", pinned, "-o", exe], folder)
    build(["/usr/bin/codesign", "-s", "-", "-i", HELPER_ID, bundle], folder)
    build(["/usr/bin/codesign", "--verify", "--strict", bundle], folder)
    return host, cdhash(bundle, folder)


def absolute_private(path):
    path.mkdir(mode=0o700)
    return path.resolve()


def provision(path, content):
    temporary = path.with_name(path.name + ".new")
    with os.fdopen(os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "wb") as file:
        file.write(content)
    temporary.replace(path)


def gone(pid):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return True
    return False


class Case:
    def __init__(self, directory, host, hash_, note="note-1"):
        self.directory = absolute_private(directory)
        self.home = absolute_private(self.directory / "home")
        self.scratch = absolute_private(self.directory / "scratch")
        self.private = absolute_private(absolute_private(self.home / ".noko") / "apple")
        self.exports = absolute_private(self.private / "exports")
        self.fixture = absolute_private(self.home / "fixture")
        self.host = host
        self.hash = hash_
        self.note = note
        self.retained_stages = set()
        self.state = dict(
            attachments=[
                dict(account="account", note=note, id="item-1", revision="r1", filename="same.txt"),
                dict(account="account", note="other-note", id="item-2", revision="r2", filename="same.txt"),
            ],
            notifications=[
                dict(owner=HELPER_ID, id="a", title="テスト", body="delivered"),
                dict(owner=HELPER_ID, id="b", title="own", body="keep"),
                dict(owner="foreign", id="a", title=SECRET.decode(), body="foreign"),
            ],
            authorization=2,
            devices=[dict(id=7, name="Loopback", uid="fixture-device", supported=True)],
            buttons=[dict(process="com.apple.FaceTime", role="AXButton", title="終了", enabled=True,
                          uri=TEL, stable="active-call-end")],
        )
        self.save_state()
        provision(self.fixture / "key.opens", b"")
        provision(self.private / "attachment.key", KEY)
        self.policy()

    def save_state(self):
        provision(self.fixture / "state.json", json.dumps(self.state).encode())

    def policy(self, grants=(), phone=False, generation=1, **fields):
        value = dict(version=1, generation=generation, helper_cdhash=self.hash, phone_calls=phone, grants=list(grants))
        provision(self.private / "effects.json", json.dumps(value | fields).encode())

    def control(self, name):
        (self.fixture / name).touch()

    def events(self):
        log = self.fixture / "events"
        return log.read_text().splitlines() if log.exists() else []

    def start(self, *args, host=None):
        env = dict(HOME=str(self.home), TMPDIR=str(self.scratch), TMP=str(self.scratch), TEMP=str(self.scratch),
                   PATH="/usr/bin:/bin", NOKO_EFFECT_CANARY=SECRET.decode())
        return subprocess.Popen([host or self.host, "apple", *args], cwd=self.scratch, env=env,
                                stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)

    def finish(self, child, pcm=b"", timeout=40):
        status, out = self.collect(child, pcm, timeout)
        return status, decode_envelope(status, out)

    def collect(self, child, pcm=b"", timeout=40):
        try:
            out, err = child.communicate(input=pcm, timeout=timeout)
        except BaseException:
            child.kill()
            child.communicate()
            raise
        with (self.directory / "commands.log").open("ab") as log:
            # Log only status, never arguments, output handles or fixture bytes.
            log.write(f"exit {child.returncode}\n".encode())
        require(SECRET not in out and SECRET not in err and TEL.encode() not in out + err, "secret exposed")
        require(not err, f"unexpected diagnostic {err!r}")
        for line in self.events():
            if line.startswith("launch "):
                require(gone(int(line.split()[1])), "helper is still live")
        stages = {p.name for p in self.exports.iterdir() if p.name.startswith(".noko-export-")}
        require(stages == self.retained_stages, "staging leaked or a live stage was removed")
        return child.returncode, out

    def run(self, *args, pcm=b"", host=None):
        return self.finish(self.start(*args, host=host), pcm)

    def stop_at(self, child, event, previous=0, marker=False):
        deadline = time.monotonic() + 12
        try:
            while not ((self.fixture / event).exists() if marker else self.events().count(event) > previous):
                require(child.poll() is None, f"child exited before {event}")
                require(time.monotonic() < deadline, f"barrier timeout for {event}")
                time.sleep(0.005)
        except BaseException:
            if child.poll() is None:
                child.send_signal(signal.SIGTERM)
            child.communicate(timeout=10)
            raise


def decode_envelope(status, out):
    try:
        return json.loads(out)
    except ValueError as error:
        raise AssertionError(f"missing envelope, status {status}, stdout={out[:100]!r}") from error


def grant(scope, **selectors):
    return dict(scope=scope, **selectors)


def data(reply):
    status, body = reply
    require(status == 0 and body.get("ok") is True, f"expected success, got {status}, {body}")
    return body["data"]


def refused(reply, code, number, outcome=None):
    status, body = reply
    require((status, body.get("code"), body.get("write_outcome")) == (number, code, outcome),
            f"unexpected refusal {status}, {body}")


def select(c):
    rows = data(c.run("notes", "attachments", "--id", c.note))
    require(len(rows) == 1 and rows[0]["id"] == "item-1" and rows[0]["filename"] == "same.txt", "wrong attachment")
    return rows[0]["handle"]


def decode64(value):
    return base64.urlsafe_b64decode(value + "=" * (-len(value) % 4))


def encode64(value):
    return base64.urlsafe_b64encode(value).rstrip(b"=").decode()


def handle_inspect(token, note):
    encoded, tag = token.split(".")
    payload = decode64(encoded)
    require(hmac.compare_digest(hmac.digest(KEY, payload, "sha256"), decode64(tag)), "wrong handle authentication")
    offset = 0
    fields = []
    for _ in range(6):
        length, = struct.unpack_from(">I", payload, offset)
        offset += 4
        fields.append(payload[offset:offset+length].decode())
        offset += length
    require(fields == ["noko.apple.notes.attachment.v1", "account", note, "item-1", "r1", "same.txt"],
            f"unexpected handle fields {fields}")
    generation, issued, expires = struct.unpack_from(">QQQ", payload, offset)
    require(generation == 1 and issued <= int(time.time()) < expires and expires - issued == 3600, "wrong handle times")
    return payload, offset


def attachment_cases(c):
    read = grant("notes_attachments", note_id=c.note)
    write = grant("file_export", note_id=c.note, attachment_id="item-1", leaf="file.bin")
    c.policy([read, write])
    token = select(c)
    payload, offset = handle_inspect(token, c.note)

    def export(value=token):
        return c.run("attachments", "export", "--handle", value, "--to", "file.bin")

    target = c.exports / "file.bin"
    for content in (b"", b"\x00binary\xff\x00", b"a" * LIMIT):
        (c.fixture / "attachment.bin").write_bytes(content)
        require(data(export()) is True and target.read_bytes() == content, "incorrect exported bytes")
        require(target.stat().st_mode & 0o777 == 0o600, "export mode")
        refused(export(), "CONFLICT", 2, "not_dispatched")
        require(target.read_bytes() == content, "existing file overwritten")
        target.unlink()

    # A prior interrupted attempt can leave a stage behind. Reopen under
    # a second attempt while another stage still has its exclusive lock.
    abandoned = c.exports / (".noko-export-" + "a"*32)
    live = c.exports / (".noko-export-" + "b"*32)
    for stage in (abandoned, live):
        stage.mkdir(mode=0o700)
        provision(stage / "payload", b"other attempt")
        provision(c.exports / (stage.name + ".new"), b"other attempt")
    fd = os.open(live, os.O_RDONLY | os.O_DIRECTORY)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX)
        c.retained_stages = {live.name, live.name + ".new"}
        require(data(export()) is True, "reopen export after abandonment failed")
        require(not abandoned.exists() and not (c.exports / (abandoned.name + ".new")).exists(),
                "abandoned stage was retained")
        require((live / "payload").read_bytes() == b"other attempt", "live stage was reclaimed")
        target.unlink()
    finally:
        os.close(fd)
    c.retained_stages.clear()
    (c.exports / (live.name + ".new")).unlink()
    (live / "payload").unlink()
    live.rmdir()

    c.policy([read])
    events = c.events()
    opens = (c.fixture / "key.opens").read_bytes()
    refused(export(), "PERMISSION_DENIED", 4, "not_dispatched")
    require(c.events() == events, "a missing file grant let the helper start")
    require((c.fixture / "key.opens").read_bytes() == opens, "a missing file grant opened the attachment key")
    c.policy([read, write])
    new_time = int(time.time())
    expired = payload[:offset] + struct.pack(">QQQ", 1, new_time - 3600, new_time)
    substituted = payload.replace(c.note.encode(), b"other-note")
    for forged in (encode64(payload) + "." + encode64(bytes(32)),
                   encode64(expired) + "." + encode64(hmac.digest(KEY, expired, "sha256")),
                   encode64(substituted) + "." + token.split(".")[1], token + "="):
        refused(export(forged), "PERMISSION_DENIED", 4, "not_dispatched")
    require(c.events() == events, "a rejected token let the helper start")
    refused(c.run("attachments", "export", "--handle", token, "--to", "../escape"), "INVALID_ARGUMENT", 2)
    target.symlink_to(c.scratch / "outside")
    refused(export(), "CONFLICT", 2, "not_dispatched")
    target.unlink()
    c.state["attachments"][0]["revision"] = "changed"
    c.save_state()
    refused(export(), "CONFLICT", 2, "not_dispatched")
    c.state["attachments"][0]["revision"] = "r1"
    c.state["attachments"].append(c.state["attachments"][0].copy())
    c.save_state()
    refused(c.run("notes", "attachments", "--id", c.note), "AMBIGUOUS_TARGET", 2)
    c.state["attachments"].pop()
    c.save_state()
    provision(c.private / "attachment.key", b"short")
    refused(export(), "PERMISSION_DENIED", 4, "not_dispatched")
    provision(c.private / "attachment.key", KEY)
    (c.fixture / "attachment.bin").write_bytes(b"a" * (LIMIT + 1))
    refused(export(), "FILE_TOO_LARGE", 2, "not_dispatched")
    (c.fixture / "attachment.bin").write_bytes(b"attachment")
    c.control("short")
    refused(export(), "NATIVE_FAILURE", 6, "not_dispatched")
    (c.fixture / "short").unlink()
    c.control("lost-reply")
    previous = c.events().count("attachment save")
    refused(export(), "NATIVE_FAILURE", 6, "not_dispatched")
    require(c.events().count("attachment save") == previous + 1 and not target.exists(), "export was repeated or published")


def notification_cases(c):
    read = grant("notifications_read")
    dismiss = grant("notifications_dismiss", id="a")
    c.policy([read])
    require(data(c.run("notifications", "settings")) == {"authorization": "authorized"}, "wrong settings")
    require([r["id"] for r in data(c.run("notifications", "list"))] == ["a", "b"], "foreign delivery returned")
    refused(c.run("notifications", "dismiss", "--id", "a"), "PERMISSION_DENIED", 4, "not_dispatched")
    c.policy([read, dismiss, grant("notifications_dismiss", id="missing")])
    refused(c.run("notifications", "dismiss", "--id", "missing"), "NOT_FOUND", 5, "not_dispatched")
    c.state["notifications"].append(c.state["notifications"][0].copy())
    c.save_state()
    refused(c.run("notifications", "dismiss", "--id", "a"), "AMBIGUOUS_TARGET", 2, "not_dispatched")
    c.state["notifications"].pop()
    c.save_state()
    require(data(c.run("notifications", "dismiss", "--id", "a")) is True, "dismiss acknowledgment")
    require([r["id"] for r in data(c.run("notifications", "list"))] == ["b"], "dismissed wrong delivery")
    records = json.loads((c.fixture / "state.json").read_bytes())["notifications"]
    require(records == c.state["notifications"][1:], "fixture persisted a foreign or extra removal")
    require(c.events().count("dismiss attempt") == 1, "incorrect dismissal count")
    c.state["notifications"] = [
        dict(owner=HELPER_ID, id=f"size-{i}", title=chr(1)*4096, body=chr(1)*4096)
        for i in range(100)
    ]
    c.save_state()
    refused(c.run("notifications", "list"), "FILE_TOO_LARGE", 2)
    c.state["authorization"] = 1
    c.save_state()
    require(data(c.run("notifications", "settings")) == {"authorization": "denied"}, "denied not observable")
    refused(c.run("notifications", "list"), "PERMISSION_DENIED", 4)


def revoked(c):
    c.policy([grant("notifications_dismiss", id="a")])
    c.control("hold-prepare")
    child = c.start("notifications", "dismiss", "--id", "a")
    c.stop_at(child, "prepared")
    c.policy()
    c.control("release")
    reply = c.finish(child)
    require("dismiss attempt" not in c.events(), "[apple_skip_final_grant] forbidden dismissal attempted")
    refused(reply, "PERMISSION_DENIED", 4, "not_dispatched")


def cross_consent(c):
    pcm = bytes.fromhex("0000 0180 ff7f")
    c.policy([grant("continuity_call", uri=TEL)], phone=True)
    reply = c.run("phone", "audio", "--device", "Loopback", pcm=pcm)
    require("audio start" not in c.events(), "[apple_audio_call_grant] forbidden audio started")
    refused(reply, "PERMISSION_DENIED", 4, "not_dispatched")
    c.policy([grant("phone_audio", device="Loopback", uid="fixture-device")], phone=True)
    refused(c.run("phone", "call", "--uri", TEL), "PERMISSION_DENIED", 4, "not_dispatched")
    require("call attempt" not in c.events(), "audio grant let dialing through")


def phone_cases(c):
    call = grant("continuity_call", uri=TEL)
    end = grant("continuity_end", uri=TEL)
    audio = grant("phone_audio", device="loopback", uid="fixture-device")
    pcm = bytes.fromhex("0000 0180 ff7f")
    c.policy([call, end, audio])
    refused(c.run("phone", "call", "--uri", TEL), "PERMISSION_DENIED", 4, "not_dispatched")
    c.policy([call, end, audio], phone=True)
    for uri in ("tel:", "tel:+12#", "tel:+12;ext=7", "tel:%31", "tel:１２３", "tel:+1234567890123456"):
        refused(c.run("phone", "call", "--uri", uri), "INVALID_ARGUMENT", 2)
    refused(c.run("phone", "call", "--uri", "tel:999"), "PERMISSION_DENIED", 4, "not_dispatched")
    require(data(c.run("phone", "call", "--uri", TEL)) is True, "dial acceptance")
    require("end attempt" not in c.events() and "audio start" not in c.events(), "call caused a second effect")
    button = c.state["buttons"][0]
    for key, wrong in (("process", "other"), ("title", "Answer"), ("role", "AXGroup"), ("uri", "tel:999")):
        c.state["buttons"] = [button | {key: wrong}]
        c.save_state()
        refused(c.run("phone", "end", "--id", TEL), "NOT_FOUND", 5, "not_dispatched")
    c.state["buttons"] = [button, button | {"stable": "other"}]
    c.save_state()
    refused(c.run("phone", "end", "--id", TEL), "AMBIGUOUS_TARGET", 2, "not_dispatched")
    c.state["buttons"] = [button]
    c.save_state()
    require(data(c.run("phone", "end", "--id", TEL)) is True, "end acknowledgment")
    for raw in (b"", b"1"):
        refused(c.run("phone", "audio", "--device", "loopback", pcm=raw), "INVALID_ARGUMENT", 2)
    refused(c.run("phone", "audio", "--device", "loopback", pcm=b"a" * 320002), "FILE_TOO_LARGE", 2, "not_dispatched")
    device = c.state["devices"][0]
    c.state["devices"].append(device | {"id": 8, "uid": "other"})
    c.save_state()
    refused(c.run("phone", "audio", "--device", "loopback", pcm=pcm), "AMBIGUOUS_TARGET", 2, "not_dispatched")
    c.state["devices"].pop()
    c.save_state()
    require(data(c.run("phone", "audio", "--device", "loopback", pcm=pcm)) ==
            {"uid": "fixture-device", "frames": 3}, "audio acknowledgment")
    require((c.fixture / "pcm.bin").read_bytes() == pcm, "audio samples differ")
    require((c.fixture / "uid").read_text() == device["uid"], "audio was routed to the wrong device")
    require(c.events().count("audio start") == c.events().count("audio teardown") == 1, "audio lifecycle")


def loss_cases(c):
    c.policy([grant("notifications_dismiss", id="a"), grant("continuity_call", uri=TEL),
              grant("continuity_end", uri=TEL), grant("phone_audio", device="Loopback", uid="fixture-device")], phone=True)
    c.control("lost-reply")
    for args, event, pcm in (
        (("notifications", "dismiss", "--id", "a"), "dismiss attempt", b""),
        (("phone", "call", "--uri", TEL), "call attempt", b""),
        (("phone", "end", "--id", TEL), "end attempt", b""),
        (("phone", "audio", "--device", "Loopback"), "audio start", b"\x00\x00"),
    ):
        refused(c.run(*args, pcm=pcm), "NATIVE_FAILURE", 6, "unknown")
        require(c.events().count(event) == 1, f"{event} was repeated after a lost reply")

    (c.fixture / "lost-reply").unlink()
    c.control("hold-audio")
    child = c.start("phone", "audio", "--device", "Loopback")
    child.stdin.write(bytes(2))
    child.stdin.close()
    child.stdin = None
    c.stop_at(child, "audio running")
    child.send_signal(signal.SIGTERM)
    refused(c.finish(child, None), "TIMEOUT", 6, "unknown")
    require(c.events().count("audio start") == 2 and c.events().count("audio teardown") == 2,
            "interrupt did not drain the fixture playback session")
    (c.fixture / "hold-audio").unlink()

    c.control("stalled")
    c.control("descendant")
    child = c.start("phone", "call", "--uri", TEL)
    c.stop_at(child, "stalled")
    child.send_signal(signal.SIGTERM)
    refused(c.finish(child), "TIMEOUT", 6, "unknown")
    require(c.events().count("call attempt") == 2, "cancelled action retried")
    descendants = [int(row.split()[1]) for row in c.events() if row.startswith("descendant ")]
    require(len(descendants) == 1, "descendant fixture did not start")
    deadline = time.monotonic() + 2
    while not gone(descendants[0]) and time.monotonic() < deadline:
        time.sleep(0.01)
    require(gone(descendants[0]), "cancelled helper left a descendant")
    (c.fixture / "descendant").unlink()
    c.policy([grant("notifications_read")])
    started = time.monotonic()
    refused(c.run("notifications", "list"), "TIMEOUT", 6)
    require(29 <= time.monotonic() - started < 36, "stalled exchange exceeded its bounded deadline")


def observe_launch(c):
    provision(c.fixture / "child.calls", b"")
    provision(c.fixture / "child.entry", b"")


def check_launch(c, decision):
    rows = [(name, *map(int, values)) for name, *values in
            (row.split() for row in (c.fixture / "child.calls").read_text().splitlines())]
    calls = iter(rows)

    def take(event):
        row = next(calls, None)
        require(row is not None and row[0] == event and len(row) == 5,
                f"expected {event} in launch transcript, got {row}; calls={rows}")
        return list(row[1:])

    def close_fd(fd):
        require(take("close") == [fd, 0, 0, 0], f"expected one successful close of {fd}")

    def signal_to(target, signum, results):
        actual, sent, error, unused = take("signal")
        require((actual, sent, unused) == (target, signum, 0) and error in results,
                f"unexpected signal {(actual, sent, error)}")
        return error

    pid, flags, error, group = take("spawn")
    require(pid > 1 and (flags, error, group) == (0x408E, 0, pid), "expected a suspended private group spawn")
    send, receive, peer_in, peer_out = take("streams")
    require(len({send, receive, peer_in, peer_out}) == 4 and min(send, receive, peer_in, peer_out) > 2,
            "expected four distinct pipe ends")
    if decision == "peer-close":
        require(take("close") == [peer_in, 1, 1, 0], "expected failure on the first peer close")
    else:
        close_fd(peer_in)
        close_fd(peer_out)
        require(take("setup") == [pid, errno.EBADF if decision == "setup" else 0, 0, 0],
                "unexpected parent pipe setup verdict")
    if decision not in ("peer-close", "setup"):
        require(take("live") == [pid, int(decision != "live"), 0, 0], "unexpected live identity verdict")
    resumed = decision in ("allow", "grace", "lost-wait")
    if resumed or decision in ("binding", "authority", "resume"):
        require(take("binding") == [pid, int(decision != "binding"), 0, 0], "unexpected path recheck verdict")
    if resumed or decision in ("authority", "resume"):
        require(take("authority") == [pid, int(decision != "authority"), 0, 0], "unexpected final grant verdict")

    if resumed:
        signal_to(pid, signal.SIGCONT, (0,))
        require(take("write") == [send, 32, 0, 0], "wrong request header write")
        req_fd, count, _, _ = take("write")
        require(req_fd == send and count == 8 + len(os.fsencode(c.home)), "wrong request body write")
        close_fd(send)
        close_fd(receive)
        if decision != "grace":
            require(take("observe") == [pid, pid, 0, 0], "normal finish did not observe its exited leader")
        else:
            signal_to(-pid, signal.SIGTERM, (0,))
            require(take("grace") == [300, 0, 0, 0], "resumed teardown omitted its TERM grace")
        group_error = signal_to(-pid, signal.SIGKILL, (0, errno.ESRCH, errno.EPERM))
    else:
        resumes = [row for row in rows if row[:3] == ("signal", pid, signal.SIGCONT)]
        if decision == "resume":
            require(resumes == [("signal", pid, signal.SIGCONT, errno.EPERM, 1)] and
                    take("signal") == [pid, signal.SIGCONT, errno.EPERM, 1], "expected a single failed resume")
        else:
            require(not resumes, "[apple_cleanup_resume] cleanup attempted SIGCONT on a rejected suspended leader")
        group_error = signal_to(-pid, signal.SIGKILL, (0, errno.ESRCH, errno.EPERM))
        signal_to(pid, signal.SIGKILL, (0, errno.ESRCH))
        if decision == "peer-close":
            close_fd(peer_out)
        close_fd(send)
        close_fd(receive)

    if decision == "lost-wait":
        require(take("fixture-consumed-wait") == [pid, pid, 0, 0], "fixture did not consume the terminal observation")
    interrupted = 0
    while True:
        target, returned, status, error = take("wait")
        require(target == pid, "wait used the wrong leader")
        if returned == -1 and error == errno.EINTR:
            interrupted += 1
            continue
        if decision == "lost-wait":
            require(returned == -1 and error == errno.ECHILD, "expected ownership loss at wait")
            break
        require(returned == pid and error == 0, "wait did not collect its leader")
        if decision == "allow":
            require(os.WIFEXITED(status) and os.WEXITSTATUS(status) == 0, "expected terminal exit zero")
        else:
            signals = (signal.SIGTERM, signal.SIGKILL) if resumed else (signal.SIGKILL,)
            require(os.WIFSIGNALED(status) and os.WTERMSIG(status) in signals, "wrong terminal signal")
        break

    if decision == "interrupted-wait":
        require(interrupted >= 1, "interrupted wait control did not reach cleanup")
    group_confirmed = True
    if group_error == errno.EPERM:
        group_confirmed = decision != "lost-wait"
        if group_confirmed:
            require(take("group-probe") == [-pid, 0, errno.ESRCH, 0],
                    "group denial was not resolved by terminal wait and proven absence")
    require(take("stop") == [int(decision != "lost-wait"), int(decision != "peer-close"), int(group_confirmed), 0]
            and next(calls, None) is None,
            "unexpected cleanup outcome or repeated cleanup")
    entries = (c.fixture / "child.entry").read_text().splitlines()
    require(entries == ([str(pid)] if resumed else []), "unexpected helper process entry")
    launches = [line for line in c.events() if line.startswith("launch ")]
    require(launches == ([f"launch {pid}"] if resumed else []), "unexpected fixture endpoint entry")
    require(gone(pid), "collected leader remains visible")


def suspended_case(c, decision):
    c.policy([grant("notifications_read")])
    observe_launch(c)
    if decision in ("peer-close", "setup", "resume", "interrupted-wait", "lost-wait"):
        c.control(f"fault-{decision}")
    if decision == "allow":
        require(data(c.run("notifications", "settings")) == {"authorization": "authorized"},
                "verified helper did not return the fixture setting")
    elif decision == "grace":
        c.control("stalled")
        child = c.start("notifications", "settings")
        c.stop_at(child, "stalled")
        child.send_signal(signal.SIGTERM)
        refused(c.finish(child), "TIMEOUT", 6)
    elif decision in ("peer-close", "setup", "resume", "lost-wait"):
        reply = c.run("notifications", "settings")
        code, status = ("APP_UNAVAILABLE", 5) if decision == "resume" else ("NATIVE_FAILURE", 6)
        refused(reply, code, status)
        require(reply[1].get("process_exit") == ("unconfirmed" if decision == "lost-wait" else None),
                "wrong reap diagnostic")
    else:
        c.control("hold-suspended")
        child = c.start("notifications", "settings")
        c.stop_at(child, "suspended-ready", marker=True)
        bundle = c.host.parent / "NokoAppleNotifier.app"
        moved = bundle.with_name("fixture-suspended.app")
        try:
            if decision == "authority":
                c.policy(generation=2)
            elif decision == "binding":
                bundle.rename(moved)
                shutil.copytree(moved, bundle)
                (bundle / "Contents/Resources/fixture.txt").write_text("replacement after live verification")
                build(["/usr/bin/codesign", "-f", "-s", "-", "-i", HELPER_ID, bundle], c.directory)
                require(cdhash(bundle, c.directory) != c.hash, "replacement has identical CDHash")
            elif decision in ("cancel", "interrupted-wait"):
                child.send_signal(signal.SIGTERM)
            if decision in ("authority", "binding"):
                c.control("release-suspended")
            code, status = {"authority": ("PERMISSION_DENIED", 4), "binding": ("APP_UNAVAILABLE", 5),
                            "cancel": ("TIMEOUT", 6), "expiry": ("TIMEOUT", 6),
                            "interrupted-wait": ("TIMEOUT", 6)}[decision]
            reply = c.finish(child)
            refused(reply, code, status)
            require("process_exit" not in reply[1], "cleanup reported an unconfirmed reap")
        finally:
            if child.poll() is None:
                child.send_signal(signal.SIGTERM)
                c.finish(child)
            if moved.exists():
                if bundle.exists():
                    shutil.rmtree(bundle)
                moved.rename(bundle)
    check_launch(c, decision)


def suspended_cancel(c):
    suspended_case(c, "cancel")


def suspended_cases(c):
    for decision in ("allow", "grace", "binding", "authority", "cancel", "expiry", "peer-close", "setup", "resume",
                     "interrupted-wait", "lost-wait"):
        suspended_case(Case(c.directory / decision, c.host, c.hash), decision)


READ_POLICY_CUTS = ("withdrawn", "generation", "pin")


def notification_read_release(c, operation, decision):
    read = grant("notifications_read")
    c.policy([read])
    if operation == "settings":
        c.state["authorization"] = 1
        c.save_state()
        expected = {"authorization": "denied"}
        event = "settings read"
    else:
        expected = [
            {"id": "a", "title": "テスト", "body": "delivered"},
            {"id": "b", "title": "own", "body": "keep"},
        ]
        event = "notifications read"
    observe_launch(c)
    c.control("hold-notification-read")
    child = c.start("notifications", operation)
    c.stop_at(child, "notification read ready")
    try:
        if decision == "withdrawn":
            c.policy()
        elif decision == "generation":
            c.policy([read], generation=2)
        elif decision == "pin":
            # Change the enrolled pin only. The verified fixture bundle stays in place.
            new_pin = ("2" if c.hash[0] == "1" else "1") + c.hash[1:]
            c.policy([read], helper_cdhash=new_pin)
        elif decision == "cancel":
            child.send_signal(signal.SIGTERM)
        if decision != "cancel":
            c.control("release-notification-read")
    except BaseException:
        if child.poll() is None:
            child.send_signal(signal.SIGTERM)
        c.finish(child)
        raise
    # A missed cancellation would otherwise look like the normal 30-second timeout.
    status, out = c.collect(child, timeout=12 if decision == "cancel" else 40)

    # Cancellation keeps the result held until teardown. Every other cut must
    # send the terminal frame and exit zero, even when disclosure is refused.
    check_launch(c, "grace" if decision == "cancel" else "allow")
    events = [line for line in c.events() if not line.startswith("launch ")]
    expected_events = [event, "notification read ready"]
    if decision != "cancel":
        expected_events.append("notification read released")
    require(events == expected_events, f"unexpected events for {operation}/{decision}: {events}")

    if decision == "allow" or (decision in READ_POLICY_CUTS and status == 0):
        require(data((status, decode_envelope(status, out))) == expected,
                f"wrong successful notification result for {operation}/{decision}")
        require(decision == "allow", f"[apple_skip_read_release] forbidden {operation} result after {decision}")
        return
    if decision == "cancel":
        code, number = "TIMEOUT", 6
        message = "The Apple effect was interrupted or exceeded its deadline."
    else:
        code, number = "PERMISSION_DENIED", 4
        message = "The Apple effect lacks current permission or a matching private grant."
    failure = json.dumps(dict(ok=False, code=code, message=message), separators=(",", ":")).encode() + b"\n"
    require((status, out) == (number, failure),
            f"wrong status or unsanitized output for {operation}/{decision} (exit {status})")


def notification_read_release_cases(c):
    for operation in ("list", "settings"):
        for decision in ("allow", *READ_POLICY_CUTS, "cancel"):
            name = f"{operation}-{decision}"
            notification_read_release(Case(c.directory / name, c.host, c.hash), operation, decision)
            print(f"PASS notification read release {name}", flush=True)


def dispatch_barriers(c):
    read = grant("notes_attachments", note_id=c.note)
    file = grant("file_export", note_id=c.note, attachment_id="item-1", leaf="chosen")
    c.policy([read, file, grant("continuity_end", uri=TEL),
              grant("phone_audio", device="Loopback", uid="fixture-device")], phone=True)
    token = select(c)
    (c.fixture / "attachment.bin").write_bytes(b"\x00exact")
    args = ("attachments", "export", "--handle", token, "--to", "chosen")
    c.control("hold-prepare")
    child = c.start(*args)
    c.stop_at(child, "prepared")
    child.send_signal(signal.SIGTERM)
    refused(c.finish(child), "TIMEOUT", 6, "not_dispatched")
    require("attachment save" not in c.events(), "interrupted preparation reached Notes save")

    # Rename the pinned export directory while the helper is prepared.
    # It may fill its original stage but cannot publish in either directory.
    previous = c.events().count("prepared")
    child = c.start(*args)
    c.stop_at(child, "prepared", previous)
    original = c.private / "moved"
    c.exports.rename(original)
    c.exports.mkdir(mode=0o700)
    c.control("release")
    refused(c.finish(child), "CONFLICT", 2, "not_dispatched")
    require(not list(original.iterdir()) and not list(c.exports.iterdir()), "directory swap escaped staging")
    (c.fixture / "release").unlink()

    previous = c.events().count("prepared")
    child = c.start("phone", "end", "--id", TEL)
    c.stop_at(child, "prepared", previous)
    c.state["buttons"][0]["stable"] = "replacement"
    c.save_state()
    c.control("release")
    refused(c.finish(child), "CONFLICT", 2, "unknown")
    require("end attempt" not in c.events(), "a changed button was pressed")
    (c.fixture / "release").unlink()

    previous = c.events().count("prepared")
    child = c.start("phone", "audio", "--device", "Loopback")
    child.stdin.write(b"\x00\x00")
    child.stdin.close()
    child.stdin = None
    c.stop_at(child, "prepared", previous)
    c.state["devices"][0]["uid"] = "replacement"
    c.save_state()
    c.control("release")
    refused(c.finish(child, None), "CONFLICT", 2, "unknown")
    require("audio start" not in c.events(), "audio reached the replacement device")


def identity_cases(c, shipped):
    c.policy([grant("notifications_read"), grant("notes_attachments", note_id=c.note)])
    bundle = c.host.parent / "NokoAppleNotifier.app"
    helper = bundle / "Contents/MacOS/NokoAppleNotifier"
    reply = subprocess.run([helper], cwd=c.scratch, env={}, input=b"direct", capture_output=True, timeout=5)
    require(reply.returncode == 6 and not reply.stdout and not c.events(), "direct helper invocation reached endpoint")
    refused(c.run("notifications", "list", host=shipped), "APP_UNAVAILABLE", 5)
    help_child = c.start("--help", host=shipped)
    try:
        help_text, error = help_child.communicate(timeout=5)
    except BaseException:
        help_child.kill()
        help_child.communicate()
        raise
    require(help_child.returncode == 0 and not error and b"phone audio --device" in help_text and
            b"attachments export --handle" in help_text, "shipped help omitted an effects command")
    refused(c.run("phone", "end", "--id", "tel:12#3", host=shipped), "INVALID_ARGUMENT", 2)
    policy = c.private / "effects.json"
    old_policy = policy.read_bytes()
    policy.unlink()
    refused(c.run("notifications", "list", host=shipped), "PERMISSION_DENIED", 4)
    provision(policy, old_policy)
    moved = bundle.with_name("fixture-saved.app")
    bundle.rename(moved)
    try:
        refused(c.run("notifications", "list"), "APP_UNAVAILABLE", 5)
        bundle.symlink_to(moved)
        try:
            refused(c.run("notifications", "list"), "APP_UNAVAILABLE", 5)
        finally:
            bundle.unlink()
    finally:
        moved.rename(bundle)
    resource = bundle / "Contents/Resources/fixture.txt"
    original = resource.read_bytes()
    resource.write_bytes(b"tampered")
    try:
        refused(c.run("notifications", "list"), "APP_UNAVAILABLE", 5)
        refused(c.run("notes", "attachments", "--id", c.note), "APP_UNAVAILABLE", 5)
    finally:
        resource.write_bytes(original)
    require(not c.events(), "an untrusted image ran")
    require((c.fixture / "key.opens").read_bytes() == b"", "wrong identity opened the attachment key")
    bundle.rename(moved)
    try:
        shutil.copytree(moved, bundle)
        build(["/usr/bin/codesign", "--remove-signature", bundle / "Contents/MacOS/NokoAppleNotifier"], c.directory)
        refused(c.run("notifications", "list"), "APP_UNAVAILABLE", 5)
        build(["/usr/bin/codesign", "-f", "-s", "-", "-i", "fixture.wrong", bundle], c.directory)
        c.hash = cdhash(bundle, c.directory)
        c.policy([grant("notifications_read")])
        refused(c.run("notifications", "list"), "APP_UNAVAILABLE", 5)
    finally:
        shutil.rmtree(bundle)
        moved.rename(bundle)
        c.hash = cdhash(bundle, c.directory)
        c.policy([grant("notifications_read")])
    require(not c.events(), "unsigned or incorrectly signed helper ran")

    # The test host checks the original bundle before crossing the barrier,
    # then starts the replacement suspended and rejects its live identity.
    observe_launch(c)
    c.control("hold-launch")
    child = c.start("notifications", "list")
    c.stop_at(child, "before-launch", marker=True)
    bundle.rename(moved)
    try:
        shutil.copytree(moved, bundle)
        (bundle / "Contents/Resources/fixture.txt").write_text("replaced signed resource")
        build(["/usr/bin/codesign", "-f", "-s", "-", "-i", HELPER_ID, bundle], c.directory)
        require(cdhash(bundle, c.directory) != c.hash, "replacement has identical CDHash")
        c.control("release-launch")
        refused(c.finish(child), "APP_UNAVAILABLE", 5)
    finally:
        if child.poll() is None:
            c.control("release-launch")
            child.communicate(timeout=40)
        shutil.rmtree(bundle)
        moved.rename(bundle)
    (c.fixture / "hold-launch").unlink()
    require(not c.events(), "swapped executable reached its endpoint")
    check_launch(c, "live")
    (c.fixture / "child.calls").rename(c.directory / "swap-child.calls")
    (c.fixture / "child.entry").rename(c.directory / "swap-child.entry")

    for mode, code, status in [("malformed", "NATIVE_FAILURE", 6), ("excess", "FILE_TOO_LARGE", 2)]:
        c.control(mode)
        refused(c.run("notifications", "list"), code, status)
        (c.fixture / mode).unlink()
    for mode in ("wrong-selector", "trailing-frame"):
        c.control(mode)
        refused(c.run("notifications", "settings"), "NATIVE_FAILURE", 6)
        (c.fixture / mode).unlink()


def policy_cases(c):
    before = c.events()
    opens = (c.fixture / "key.opens").read_bytes()
    provision(c.private / "effects.json", b'{"version":1,"version":1}')
    refused(c.run("notes", "attachments", "--id", c.note), "PERMISSION_DENIED", 4)
    c.policy([grant("notifications_read", uri=TEL)])
    refused(c.run("notifications", "list"), "PERMISSION_DENIED", 4)
    c.policy([grant("notifications_read")], extra=True)
    refused(c.run("notifications", "list"), "PERMISSION_DENIED", 4)
    c.policy([grant("notifications_read"), grant("notifications_read")])
    refused(c.run("notifications", "list"), "PERMISSION_DENIED", 4)
    c.policy([grant("notifications_read")])
    policy = c.private / "effects.json"
    valid = policy.read_bytes()
    for invalid in (valid + b"\x00trailing", valid.replace(b'"version": 1', b'"version": 01'),
                    valid.replace(b'"generation": 1', b'"generation": 1.0')):
        provision(policy, invalid)
        refused(c.run("notifications", "list"), "PERMISSION_DENIED", 4)
    require(c.events() == before, "policy denial let the helper start")
    require((c.fixture / "key.opens").read_bytes() == opens, "policy denial opened the attachment key")


def note_from_reader(folder, host):
    driver = folder / "notes-driver"
    build(["odin", "build", ROOT / "tests/apple_read/driver", *VET, check_modes.tool(), f"-out:{driver}"], folder)
    spec = importlib.util.spec_from_file_location("reader", ROOT / "tests/apple_read/check.py")
    reader = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(reader)
    from types import SimpleNamespace
    case = reader.Case(SimpleNamespace(dir=folder, driver=driver, noko=host), "notes-source")
    world = reader.notes_world(reader.note("fixture-note", "body"))
    listed = case.apple("notes", "list", "--folder", "F", world=world).data()["items"]
    require(len(listed) == 1, "unexpected Notes selection")
    identifier = listed[0]["id"]
    require(case.apple("notes", "get", "--id", identifier, world=world).data()["id"] == identifier, "Notes get")
    return identifier


def unit_cases(folder):
    path = absolute_private(folder)
    # The test processes get a private home with a valid but unrelated grant.
    home = absolute_private(path / "build-home")
    private = absolute_private(absolute_private(home / ".noko") / "apple")
    provision(private / "effects.json", json.dumps(dict(version=1, generation=1, helper_cdhash="0"*40,
              phone_calls=False, grants=[grant("notifications_read")])).encode())
    for mode in ("plain", "address", "thread"):
        flags = [] if mode == "plain" else ["-debug", f"-sanitize:{mode}"]
        build(["odin", "test", HERE / "consumer", *VET, check_modes.tool(), *flags,
               "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", "-define:ODIN_TEST_THREADS=1",
               f"-out:{path / mode}"], path)
        print(f"PASS external unit tests {mode}", flush=True)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("directory", type=Path)
    parser.add_argument("--consumer", action="store_true", help="focused external consumer with no shared build")
    parser.add_argument("cases", nargs="*")
    options = parser.parse_intermixed_args()
    folder = absolute_private(options.directory)
    package = HERE / "consumer" if options.consumer else ROOT / "odin/cmd/noko"
    host, hash_ = signed_fixture(folder / "fixture-bin", package)
    def fixture(name, **kwargs):
        return Case(folder / name, host, hash_, **kwargs)
    cases = dict(policy=policy_cases, attachments=attachment_cases, notifications=notification_cases,
                 revoked=revoked, consent=cross_consent, phone=phone_cases, loss=loss_cases, barriers=dispatch_barriers,
                 suspended=suspended_cases)
    cases["read-release"] = notification_read_release_cases
    chosen = options.cases or ["units", "policy", "identity", "attachments", "notifications", "revoked", "consent",
                              "phone", "loss", "barriers", "suspended", "read-release"]
    if "units" in chosen:
        unit_cases(folder / "unit-tests")
    if "identity" in chosen:
        shipped = check_modes.noko()
        if options.consumer:
            shipped = host.parent / "production-noko"
            build(["odin", "build", package, *VET, check_modes.tool(), f"-out:{shipped}"], host.parent)
        else:
            build(["/usr/bin/xcrun", "swiftc", "-Onone", *sorted(HELPER.glob("*.swift")),
                   "-o", folder / "native-helper"], folder)
            # Put the ordinary binary alongside the same valid fixture bundle.
            staged = host.parent / "production-noko"
            shutil.copyfile(shipped, staged)
            staged.chmod(0o700)
            shipped = staged
        identity_cases(fixture("identity"), shipped)
        print("PASS identity", flush=True)
    for name in chosen:
        if name in ("identity", "units"):
            continue
        kwargs = {}
        if name == "attachments" and not options.consumer:
            kwargs["note"] = note_from_reader(folder, host)
        cases[name](fixture(name, **kwargs))
        print(f"PASS {name}", flush=True)


if __name__ == "__main__":
    main()
