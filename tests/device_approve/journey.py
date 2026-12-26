#!/usr/bin/env python3
"""A waiting device approved and revoked with the real `noko serve` and `noko auth`.

Usage: journey.py WORK LISTENER EVIDENCE NOKO...
(docs/migration/noko-device-approve.md, section 7). Every HOME, store and record
is synthetic and lives below WORK, a private directory. Only loopback is used.
Each child is owned, bounded and reaped. Secrets and tokens are compared, never
printed. Standard library only.
"""
import http.client
import json
import os
from pathlib import Path
import re
import select
import signal
import sqlite3
import subprocess
import sys
import tempfile
import threading
import time

ORIGIN = "http://localhost:8787"
PREFIX = "/api/v1/auth/device/"
TOKEN = re.compile(r"[A-Za-z0-9_-]{43}")
CODE = re.compile(r"[A-Z0-9_-]{8}")
INVITED = re.compile(rb"#invitation=([A-Za-z0-9_-]{43})\n")
MISSING = b"noko auth: device not found, expired or already answered\n"
SHAPE = b"noko auth: a device is its 8 character code or its 43 character ID\n"


def check(condition, what):
    if not condition:
        raise AssertionError(what)


class Fixture:
    def __init__(self, work, binary):
        self.binary = str(binary)
        self.root = Path(tempfile.mkdtemp(prefix="journey.", dir=work))
        self.home = self.root / "home"
        self.tmp = self.root / "tmp"
        self.devices = self.root / "device"
        for path in (self.home, self.tmp, self.devices):
            path.mkdir(mode=0o700)
        self.accounts = self.home / ".noko" / "web-auth"
        self.env = {"HOME": str(self.home), "PATH": "/usr/bin:/bin", "TMPDIR": str(self.tmp), "TMP": str(self.tmp),
                    "TEMP": str(self.tmp), "XDG_CONFIG_HOME": str(self.root / "config"),
                    "XDG_DATA_HOME": str(self.root / "data"), "XDG_STATE_HOME": str(self.root / "state"),
                    "XDG_CACHE_HOME": str(self.root / "cache"), "NOKO_WEB_ORIGIN": ORIGIN,
                    "NOKO_DEVICE_AUTH_ROOT": str(self.devices)}
        # Everything noko printed, searched for secrets at the end.
        self.printed = []

    def auth(self, *args, **changes):
        env = {key: value for key, value in {**self.env, **changes}.items() if value is not None}
        done = subprocess.run([self.binary, "auth", *args], env=env, cwd=self.root, stdin=subprocess.DEVNULL,
                              capture_output=True, timeout=120)
        self.printed += [done.stdout, done.stderr]
        return done.returncode, done.stdout, done.stderr

    def expect(self, args, code, out=b"", err=b"", label="", **changes):
        got = self.auth(*args, **changes)
        check(got == (code, out, err), f"{label or args[0]}: exit {got[0]} stdout {got[1][:300]!r} stderr {got[2][:300]!r}")

    def listed(self):
        code, out, err = self.auth("devices", "--output", "json")
        check(code == 0 and err == b"", "list")
        value = json.loads(out)
        check(list(value) == ["devices", "truncated"] and value["truncated"] is False, "list members")
        return {row["id"]: row for row in value["devices"]}


class Server:
    def __init__(self, fixture, devices=True, port=0, binary=None, env=None):
        env = {**fixture.env, **(env or {})}
        if not devices:
            del env["NOKO_DEVICE_AUTH_ROOT"]
        self.fixture = fixture
        self.process = subprocess.Popen(
            [str(binary or fixture.binary), "serve", "--port", str(port), "--auth-root", str(fixture.accounts),
             "--auth-origin", ORIGIN],
            env=env, cwd=fixture.root, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        try:
            ready, _, _ = select.select([self.process.stdout], [], [], 120)
            check(ready, "no readiness line")
            line = os.read(self.process.stdout.fileno(), 256)
            match = re.fullmatch(rb"http://127\.0\.0\.1:([1-9][0-9]*)\n", line)
            check(match, "readiness line shape")
            self.port = int(match.group(1))
        except BaseException:
            self.kill()
            raise

    def request(self, method, path, body=None, headers=None):
        connection = http.client.HTTPConnection("127.0.0.1", self.port, timeout=120)
        try:
            connection.request(method, path, body=body, headers=headers or {})
            response = connection.getresponse()
            return response.status, response.read()
        finally:
            connection.close()

    def device(self, route, value):
        return self.request("POST", PREFIX + route, json.dumps(value).encode(), {"Content-Type": "application/json"})

    def start(self):
        status, body = self.device("start", {})
        check(status == 200, f"start: status {status}")
        value = json.loads(body)
        check(CODE.fullmatch(value["code"]), "code shape")
        check(TOKEN.fullmatch(value["deviceID"]) and TOKEN.fullmatch(value["deviceSecret"]), "token shapes")
        return value

    def poll(self, device):
        return self.device("poll", {"deviceID": device["deviceID"], "deviceSecret": device["deviceSecret"]})

    def signed_in(self, token, user, label):
        status, body = self.request("GET", "/api/v1/auth/status", headers={"Cookie": "noko_session=" + token})
        check(status == 200, f"{label}: status {status}")
        check(json.loads(body) == {"method": "passkey", "origin": ORIGIN,
                                   "status": "signed-in" if user else "signed-out", "user": user}, f"{label}: body")

    def stop(self):
        self.process.send_signal(signal.SIGTERM)
        out, err = self.process.communicate(timeout=120)
        self.fixture.printed += [out, err]
        check(self.process.returncode == 0 and out == b"" and err == b"", "clean shutdown")

    def kill(self):
        if self.process.poll() is None:
            self.process.kill()
        self.process.communicate(timeout=120)


def invite(fixture, name):
    code, out, err = fixture.auth("invite", name)
    check(code == 0 and err == b"" and INVITED.search(out), "invite")


def collect(server, device, user):
    status, body = server.poll(device)
    check(status == 200, f"authorized poll: status {status}")
    value = json.loads(body)
    check(list(value) == ["status", "token", "user"], "authorized members")
    check(value["status"] == "authorized" and value["user"] == user, "authorized body")
    check(TOKEN.fullmatch(value["token"]), "token shape")
    return value["token"]


def approve_and_revoke(fixture, server, secrets):
    device = server.start()
    secrets.append(device["deviceSecret"])
    ident, code = device["deviceID"], device["code"]
    row = fixture.listed()[ident]
    check((row["code"], row["status"], row["user"]) == (code, "waiting", None), "waiting row")
    check(isinstance(row["expiresAt"], int), "waiting end")
    text = fixture.auth("devices")
    check(text == (0, f"{ident}\t{code}\twaiting\t\n".encode(), b""), "text list")
    # A code may start with "-", so it follows "--".
    fixture.expect(["approve-device", "--", code.lower(), "kim"], 0, f"Approved device {ident} for kim\n".encode())
    row = fixture.listed()[ident]
    check((row["status"], row["user"]) == ("approved", "kim"), "approved row")
    token = collect(server, device, "kim")
    secrets.append(token)
    server.signed_in(token, "kim", "after the poll")
    row = fixture.listed()[ident]
    check((row["status"], row["user"], row["expiresAt"]) == ("used", "kim", None), "used row")
    fixture.expect(["revoke-device", "--", ident], 0, f"Revoked device {ident}\n".encode())
    server.signed_in(token, None, "after revocation")
    check(ident not in fixture.listed(), "a revoked device is listed")


def refuse(fixture, server, secrets):
    device = server.start()
    secrets.append(device["deviceSecret"])
    ident, code = device["deviceID"], device["code"]
    fixture.expect(["revoke-device", "--", code], 0, f"Refused device {ident}\n".encode())
    status, _ = server.poll(device)
    check(status == 410, f"refused poll: status {status}")
    fixture.expect(["approve-device", "--", code, "kim"], 1, err=MISSING, label="approve a refused device")


def refusals(fixture, server, secrets):
    device = server.start()
    secrets.append(device["deviceSecret"])
    code = device["code"]
    invite(fixture, "lee")
    fixture.expect(["revoke-user", "lee"], 0)
    selected = ["approve-device", "--", code]
    fixture.expect([*selected, "nobody"], 1, err=b"noko auth: passkey user or credential not found\n",
                   label="unknown user")
    fixture.expect([*selected, "lee"], 1, err=b"noko auth: passkey user is disabled\n", label="disabled user")
    fixture.expect(["approve-device", "A" * 43, "kim"], 1, err=MISSING, label="unknown device")
    fixture.expect(["approve-device", "abc", "kim"], 2, err=SHAPE, label="wrong length")
    fixture.expect([*selected, "kim"], 2, err=b"noko auth: NOKO_DEVICE_AUTH_ROOT is required\n",
                   label="no device root", NOKO_DEVICE_AUTH_ROOT=None)
    fixture.expect([*selected, "kim"], 2, err=b"noko auth: NOKO_DEVICE_AUTH_ROOT must be an absolute directory\n",
                   label="relative device root", NOKO_DEVICE_AUTH_ROOT="relative")
    fixture.expect([*selected, "kim"], 2, err=b"noko auth: NOKO_WEB_ORIGIN is required\n",
                   label="no origin", NOKO_WEB_ORIGIN=None)
    check(server.poll(device) == (200, b'{"status":"pending"}'), "a refused command changed the device")


def restarts(fixture, secrets, port):
    """The device store is pinned to the first server's origin, so every server
    of one fixture reuses that port."""
    server = Server(fixture, port=port)
    try:
        device = server.start()
        secrets.append(device["deviceSecret"])
        fixture.expect(["approve-device", "--", device["deviceID"], "kim"], 0,
                       f"Approved device {device['deviceID']} for kim\n".encode())
        token = collect(server, device, "kim")
        secrets.append(token)
        server.stop()
    finally:
        server.kill()
    for devices, user, label in ((True, "kim", "after a restart"), (False, None, "without the device store"),
                                 (True, "kim", "with the device store again")):
        server = Server(fixture, devices, port)
        try:
            server.signed_in(token, user, label)
            server.stop()
        finally:
            server.kill()


PENDING = (200, b'{"status":"pending"}')
UNAVAILABLE = (503, b'{"error":{"code":"service_unavailable","message":"service_unavailable"}}')


def idle(fixture, server, device, expected_failures=()):
    bad = []
    for command in range(20):
        code, _, err = fixture.auth("devices")
        check(code == 0 and err == b"", "idle command")
        for poll in range(10):
            response = server.poll(device)
            if response != PENDING:
                bad.append((command * 10 + poll + 1, response == UNAVAILABLE))
    check(tuple(bad) == expected_failures, f"idle poll refused: {bad}")
    if expected_failures:
        print(f"idle fault control reproduced and rejected {bad}", flush=True)


def take_trace(trace, count):
    check({p.name for p in trace.iterdir()} == {str(i) for i in range(1, count + 1)},
          "missing, extra or duplicated listener poll records")
    records = []
    for i in range(1, count + 1):
        match = re.fullmatch(r"(-?\d+) (true|false)", (trace / str(i)).read_text())
        check(match is not None, f"malformed listener poll record {i}")
        records.append((int(match[1]), match[2] == "true"))
    return records


def observed_poll(server, device):
    began = time.monotonic_ns()
    try:
        reply = server.poll(device)
        result = "pending" if reply == PENDING else "503" if reply == UNAVAILABLE else "other"
    except (OSError, http.client.HTTPException) as error:
        result = type(error).__name__
    return began, time.monotonic_ns(), result


def concurrent(fixture, server, device, trace, evidence, clock_control=False):
    """Judge every response against its own SQLite step and command interval."""
    observations, commands = [], []
    start = threading.Barrier(2, timeout=10)

    def polls():
        start.wait()
        for _ in range(200):
            observations.append(observed_poll(server, device))

    thread = threading.Thread(target=polls)
    thread.start()
    try:
        start.wait()
        for _ in range(20):
            began = time.monotonic_ns()
            code, _, err = fixture.auth("devices")
            commands.append((began, time.monotonic_ns(), code == 0 and err == b""))
    finally:
        thread.join(timeout=600)
        if thread.is_alive():
            server.kill()
            thread.join()
            raise AssertionError("concurrent poll thread exceeded its limit")
        evidence.write_text(json.dumps({"commands": commands, "polls": observations}))

    check(len(commands) == 20 and all(ok for _, _, ok in commands), "command failed beside listener")
    check(len(observations) == 200, "concurrent poll did not record all 200 responses")
    records = take_trace(trace, 200)
    evidence.write_text(json.dumps({"commands": commands, "polls": observations, "listener": records}))
    overlaps = 0
    bad = []
    for ordinal, ((began, ended, response), (rc, restored)) in enumerate(zip(observations, records), 1):
        overlap = any(began < finish and begin < ended for begin, finish, _ in commands)
        overlaps += overlap
        if response == "pending" and rc == 101 and restored:
            continue
        if response == "503" and rc == 5 and restored and overlap:
            continue
        bad.append((ordinal, response, rc, restored, overlap))
    check(overlaps > 0, "no poll overlapped a completed device command")
    if clock_control:
        check(any(response == "503" and rc == 101 and restored and overlap
                  for _, response, rc, restored, overlap in bad), "overlapping clock control did not reach its oracle")
        check(all(response == "503" and rc == 101 and restored for _, response, rc, restored, _ in bad),
              "clock control failed for another reason")
        print(f"overlapping clock refusals rejected: {len(bad)} of 200, evidence {evidence}", flush=True)
    else:
        check(not bad, f"a poll failed without proven contention: {bad}")


def traced_journey(work, binary, listener, evidence, control=""):
    fixture = Fixture(work, binary)
    trace = fixture.root / "trace"
    trace.mkdir(mode=0o700)
    server = Server(fixture, binary=listener, env={"NOKO_TEST_POLL_TRACE": str(trace),
                                                   "NOKO_TEST_POLL_CONTROL": control})
    secrets = []
    try:
        device = server.start()
        secrets.append(device["deviceSecret"])
        if control == "idle":
            idle(fixture, server, device, expected_failures=((1, True),))
            records = take_trace(trace, 200)
            check(records == [(101, True)] * 200, "idle control did not reach the clock rejection")
            evidence.write_text(json.dumps(records))
        else:
            concurrent(fixture, server, device, trace, evidence, clock_control=control == "clock")
        if not control:
            connection = sqlite3.connect(fixture.devices / "device_auth.sqlite", isolation_level=None)
            try:
                connection.execute("BEGIN IMMEDIATE")
                check(server.poll(device) == UNAVAILABLE, "a held writer did not refuse the poll")
            finally:
                connection.close()
            check(server.poll(device) == PENDING, "poll failed after writer release")
            recovery = take_trace(trace, 202)[-2:]
            check(recovery == [(5, True), (101, True)], "held writer and recovery lack exact SQLite results")
            evidence.write_text(json.dumps({**json.loads(evidence.read_text()), "held_and_released": recovery}))
        server.stop()
    finally:
        server.kill()
    no_secret_left(fixture, secrets)


def no_secret_left(fixture, secrets):
    stored = [path.read_bytes() for folder in (fixture.devices, fixture.accounts)
              for path in sorted(folder.rglob("*")) if path.is_file()]
    check(stored, "no store files to search")
    # The authorized poll is the one delivery of a token and is not in here.
    for haystack in stored + fixture.printed:
        for secret in secrets:
            check(secret.encode() not in haystack, "a secret or token was written down")


def journey(work, binary):
    fixture = Fixture(work, binary)
    secrets = []
    invite(fixture, "kim")
    server = Server(fixture)
    port = server.port
    try:
        approve_and_revoke(fixture, server, secrets)
        refuse(fixture, server, secrets)
        refusals(fixture, server, secrets)
        device = server.start()
        secrets.append(device["deviceSecret"])
        idle(fixture, server, device)
        server.stop()
    finally:
        server.kill()
    restarts(fixture, secrets, port)
    no_secret_left(fixture, secrets)


def main():
    check(len(sys.argv) >= 5, "usage: journey.py WORK LISTENER EVIDENCE NOKO...")
    work, listener, evidence = (Path(arg).resolve(strict=True) for arg in sys.argv[1:4])
    for index, arg in enumerate(sys.argv[4:]):
        binary = Path(arg).resolve(strict=True)
        journey(work, binary)
        for control in ("", "clock", "idle"):
            traced_journey(work, binary, listener, evidence / f"polls-{index}-{control or 'clean'}.json", control)
    print(f"device approval journey ok with {len(sys.argv) - 4} noko build(s)")


if __name__ == "__main__":
    main()
