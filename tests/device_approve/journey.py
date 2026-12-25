#!/usr/bin/env python3
"""A waiting device approved and revoked with the real `noko serve` and `noko auth`.

Usage: journey.py WORK NOKO...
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
import subprocess
import sys
import tempfile
import threading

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
    def __init__(self, fixture, devices=True, port=0):
        env = dict(fixture.env)
        if not devices:
            del env["NOKO_DEVICE_AUTH_ROOT"]
        self.fixture = fixture
        self.process = subprocess.Popen(
            [fixture.binary, "serve", "--port", str(port), "--auth-root", str(fixture.accounts),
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


def concurrent(fixture, server, secrets):
    """The command reads the clock beside a busy server. A stress test of
    invariant 7, not a proof that the race cannot happen."""
    device = server.start()
    secrets.append(device["deviceSecret"])
    statuses = []

    def polls():
        for _ in range(200):
            statuses.append(server.poll(device)[0])

    thread = threading.Thread(target=polls)
    thread.start()
    try:
        for _ in range(20):
            code, _, err = fixture.auth("devices")
            check(code == 0 and err == b"", "list beside the server")
    finally:
        thread.join(timeout=600)
    check(not thread.is_alive() and statuses == [200] * 200, "a poll failed beside the command")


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
        concurrent(fixture, server, secrets)
        server.stop()
    finally:
        server.kill()
    restarts(fixture, secrets, port)
    no_secret_left(fixture, secrets)


def main():
    check(len(sys.argv) >= 3, "usage: journey.py WORK NOKO...")
    work = Path(sys.argv[1]).resolve(strict=True)
    for binary in sys.argv[2:]:
        journey(work, Path(binary).resolve(strict=True))
    print(f"device approval journey ok with {len(sys.argv) - 2} noko build(s)")


if __name__ == "__main__":
    main()
