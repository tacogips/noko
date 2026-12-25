#!/usr/bin/env python3
"""Loopback acceptance of the device authorization routes of `noko serve`.

Usage: check.py WORK APPROVE NOKO... APPROVE is the test-only caller of the
approval seam. Every HOME, store and record is synthetic and lives below WORK.
Only loopback is used. Each child is owned, bounded and reaped. Secrets are
compared, never printed.
"""
import http.client
import json
import os
from pathlib import Path
import re
import select
import signal
import socket
import sqlite3
import subprocess
import sys
import tempfile
import time

PREFIX = "/api/v1/auth/device/"
ROUTES = ["start", "info", "poll", "cancel"]
UNMOUNTED = b'{"error":{"code":"service_unavailable","message":"service_unavailable"}}'
JSON_TYPE = {"Content-Type": "application/json"}
TOKEN = re.compile(r"[A-Za-z0-9_-]{43}")
CODE = re.compile(r"[A-Z0-9_-]{8}")
DATABASE = "device_auth.sqlite"
STARTS_PER_MINUTE = 60


def check(condition, what):
    if not condition:
        raise AssertionError(what)


def envelope(code):
    return ('{"error":{"code":"%s","message":"%s"}}' % (code, code)).encode()


class Fixture:
    def __init__(self, work, binary, name):
        self.binary = str(binary)
        self.root = Path(tempfile.mkdtemp(prefix=name + ".", dir=work))
        self.home = self.root / "home"
        self.tmp = self.root / "tmp"
        self.store = self.root / "device"
        for path in (self.home, self.tmp, self.store):
            path.mkdir(mode=0o700)
        self.env = {"HOME": str(self.home), "PATH": "/usr/bin:/bin", "TMPDIR": str(self.tmp), "TMP": str(self.tmp),
                    "TEMP": str(self.tmp), "XDG_CONFIG_HOME": str(self.root / "config"),
                    "XDG_DATA_HOME": str(self.root / "data"), "XDG_STATE_HOME": str(self.root / "state"),
                    "XDG_CACHE_HOME": str(self.root / "cache")}


class Server:
    def __init__(self, fixture, store, port=0):
        env = dict(fixture.env)
        if store is not None:
            env["NOKO_DEVICE_AUTH_ROOT"] = str(store)
        self.process = subprocess.Popen([fixture.binary, "serve", "--port", str(port)], env=env, cwd=fixture.root,
                                        stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        try:
            ready, _, _ = select.select([self.process.stdout], [], [], 30)
            check(ready, "no readiness line")
            line = os.read(self.process.stdout.fileno(), 256)
            match = re.fullmatch(rb"http://127\.0\.0\.1:([1-9][0-9]*)\n", line)
            check(match, "readiness line shape")
            self.port = int(match.group(1))
            self.origin = f"http://127.0.0.1:{self.port}"
        except BaseException:
            self.kill()
            raise

    def request(self, method, path, body=None, headers=None):
        connection = http.client.HTTPConnection("127.0.0.1", self.port, timeout=20)
        try:
            connection.request(method, path, body=body, headers=headers or {})
            response = connection.getresponse()
            return response.status, response.reason, dict(response.getheaders()), response.read()
        finally:
            connection.close()

    def device(self, route, value, headers=None):
        status, reason, sent, body = self.request("POST", PREFIX + route, json.dumps(value).encode(),
                                                  JSON_TYPE if headers is None else headers)
        check(sent.get("Content-Type") == "application/json", "content type")
        check(sent.get("Cache-Control") == "no-store", "cache control")
        check(sent.get("X-Content-Type-Options") == "nosniff", "nosniff")
        if status == 410:
            check(reason == "Gone", "410 reason")
        if status == 429:
            check(reason == "Too Many Requests", "429 reason")
        return status, body

    def raw(self, data):
        with socket.create_connection(("127.0.0.1", self.port), timeout=20) as connection:
            connection.sendall(data)
            received = b""
            while True:
                chunk = connection.recv(4096)
                if not chunk:
                    return received
                received += chunk

    def head(self, route, *lines):
        parts = [f"POST {PREFIX}{route} HTTP/1.1", f"Host: 127.0.0.1:{self.port}", "Content-Type: application/json",
                 *lines, "", ""]
        return "\r\n".join(parts).encode()

    def stop(self):
        self.process.send_signal(signal.SIGTERM)
        out, err = self.process.communicate(timeout=30)
        check(self.process.returncode == 0 and out == b"" and err == b"", "clean shutdown")

    def kill(self):
        if self.process.poll() is None:
            self.process.kill()
        self.process.communicate(timeout=30)


def expect(answer, status, code):
    check(answer == (status, envelope(code)), f"wanted {status} {code}, got {answer[0]}")


def started(server):
    status, body = server.device("start", {})
    check(status == 200, "start status")
    value = json.loads(body)
    check(list(value) == ["code", "deviceID", "deviceSecret", "verificationURL"], "start members")
    check(CODE.fullmatch(value["code"]), "code shape")
    check(TOKEN.fullmatch(value["deviceID"]) and TOKEN.fullmatch(value["deviceSecret"]), "token shapes")
    check(value["deviceID"] != value["deviceSecret"], "distinct tokens")
    check(value["verificationURL"] == f"{server.origin}/#/auth/device/{value['deviceID']}", "verification URL")
    return value


def bound(value):
    return {"deviceID": value["deviceID"], "deviceSecret": value["deviceSecret"]}


def unmounted(work, binary):
    fixture = Fixture(work, binary, "unmounted")
    server = Server(fixture, None)
    try:
        for route in ROUTES:
            status, _, _, body = server.request("POST", PREFIX + route, b"{}", JSON_TYPE)
            check((status, body) == (503, UNMOUNTED), f"unmounted {route}")
        server.stop()
    finally:
        server.kill()
    check(not (fixture.store / DATABASE).exists(), "unmounted host wrote a store")
    for value, code in (("relative/store", 2), (str(fixture.root / "absent"), 1)):
        env = dict(fixture.env, NOKO_DEVICE_AUTH_ROOT=value)
        result = subprocess.run([fixture.binary, "serve", "--port", "0"], env=env, cwd=fixture.root,
                                stdin=subprocess.DEVNULL, capture_output=True, timeout=30)
        check(result.returncode == code and result.stdout == b"", "unusable store root started a listener")


def exchange(work, approve, binary):
    fixture = Fixture(work, binary, "exchange")
    server = Server(fixture, fixture.store)

    def grant(value, user, *extra):
        result = subprocess.run([str(approve), str(fixture.store), value["deviceID"], user, *extra], env=fixture.env,
                                cwd=fixture.root, stdin=subprocess.DEVNULL, capture_output=True, timeout=30)
        check(result.returncode == 0, "approval seam")

    try:
        status, _, _, body = server.request("GET", "/api/v1/bootstrap")
        check(status == 200, "bootstrap")
        csrf = json.loads(body)["csrfToken"]
        browser = dict(JSON_TYPE, **{"Origin": server.origin, "X-Noko-CSRF": csrf})

        first = started(server)
        identity = {"deviceID": first["deviceID"]}
        expected = ('{"code":"%s","origin":"%s"}' % (first["code"], server.origin)).encode()
        check(server.device("info", identity, browser) == (200, expected), "info")
        check(server.device("poll", bound(first)) == (200, b'{"status":"pending"}'), "pending poll")

        second = started(server)
        wrong = {"deviceID": first["deviceID"], "deviceSecret": second["deviceSecret"]}
        for route in ("poll", "cancel"):
            expect(server.device(route, wrong), 410, "expired")
            expect(server.device(route, dict(wrong, deviceSecret="short")), 410, "expired")
            expect(server.device(route, bound(first), browser), 403, "invalid_origin")
        status, _, _, body = server.request("POST", PREFIX + "poll", json.dumps(bound(first)).encode(),
                                            dict(JSON_TYPE, Origin=server.origin))
        check((status, body) == (403, b'{"error":"invalid_csrf"}'), "origin without token")
        expect(server.device("info", identity), 403, "invalid_origin")
        expect(server.device("info", {"deviceID": "A" * 43}, browser), 410, "expired")
        status, _, _, body = server.request("GET", PREFIX + "poll")
        check((status, body) == (405, envelope("method_not_allowed")), "method")
        expect(server.device("poll", bound(first), {"Content-Type": "text/plain"}), 415, "json_content_type_required")
        expect(server.device("poll", dict(bound(first), extra="x")), 400, "invalid_request")
        expect(server.device("start", {"deviceID": "x"}), 400, "invalid_request")
        over = server.raw(server.head("poll", "Content-Length: 65537"))
        check(over.startswith(b"HTTP/1.1 413 "), "oversize body")
        surplus = server.raw(server.head("start", "Content-Length: 2") + b"{}x")
        check(surplus.startswith(b"HTTP/1.1 400 ") and surplus.endswith(envelope("invalid_request")), "surplus bytes")
        chunked = server.raw(server.head("poll", "Transfer-Encoding: chunked") + b"zz\r\n")
        check(chunked.startswith(b"HTTP/1.1 400 ") and chunked.endswith(envelope("invalid_request")), "bad chunk")
        # Neither a query nor a trailing slash reaches the store.
        for path, refusal in ((PREFIX + "start?x=1", (503, UNMOUNTED)),
                              (PREFIX + "start/", (400, b'{"error":"invalid_path"}'))):
            status, _, _, body = server.request("POST", path, b"{}", JSON_TYPE)
            check((status, body) == refusal, "alias reached the store")
        # A chunked request is framed the same way.
        text = json.dumps(bound(first)).encode()
        framed = server.raw(server.head("poll", "Transfer-Encoding: chunked") +
                            b"%x\r\n%s\r\n0\r\n\r\n" % (len(text), text))
        check(framed.startswith(b"HTTP/1.1 200 ") and framed.endswith(b'{"status":"pending"}'), "chunked poll")

        grant(first, "kim")
        expect(server.device("info", identity, browser), 410, "expired")
        status, body = server.device("poll", bound(first))
        check(status == 200, "authorized poll")
        granted = json.loads(body)
        check(list(granted) == ["status", "token", "user"], "authorized members")
        check(granted["status"] == "authorized" and granted["user"] == "kim", "authorized user")
        check(TOKEN.fullmatch(granted["token"]) and granted["token"] != first["deviceSecret"], "session token")
        expect(server.device("poll", bound(first)), 410, "expired")
        expect(server.device("cancel", bound(first)), 410, "expired")

        expect(server.device("cancel", dict(bound(second), deviceSecret=first["deviceSecret"])), 410, "expired")
        check(server.device("cancel", bound(second)) == (200, b'{"status":"cancelled"}'), "cancel")
        expect(server.device("poll", bound(second)), 410, "expired")
        expect(server.device("info", {"deviceID": second["deviceID"]}, browser), 410, "expired")

        stored = (fixture.store / DATABASE).read_bytes()
        check(first["deviceID"].encode() in stored, "device record is durable")
        for secret in (first["deviceSecret"], second["deviceSecret"], granted["token"]):
            check(secret.encode() not in stored, "plaintext secret in the store")

        # The store is pinned to the first origin. A second host on another port
        # must not serve it.
        other = Fixture(work, binary, "pinned")
        env = dict(other.env, NOKO_DEVICE_AUTH_ROOT=str(fixture.store))
        result = subprocess.run([other.binary, "serve", "--port", "0"], env=env, cwd=other.root,
                                stdin=subprocess.DEVNULL, capture_output=True, timeout=30)
        check(result.returncode == 1 and result.stdout == b"", "another origin opened the store")

        # A pending device survives a restart on the same origin. A revoked
        # approval is then refused once as unauthorized.
        third = started(server)
        port = server.port
        server.stop()
        server = Server(fixture, fixture.store, port)
        check(server.port == port, "restart port")
        check(server.device("poll", bound(third)) == (200, b'{"status":"pending"}'), "pending after restart")
        expect(server.device("poll", bound(first)), 410, "expired")
        grant(third, "lee", "revoke")
        expect(server.device("poll", bound(third)), 401, "unauthorized")
        expect(server.device("poll", bound(third)), 410, "expired")
        server.stop()
    finally:
        server.kill()


def refused_busy(answer):
    """A 503 whose whole body is the service_unavailable envelope."""
    head, separator, body = answer.partition(b"\r\n\r\n")
    return bool(separator) and head.startswith(b"HTTP/1.1 503 ") and body == envelope("service_unavailable")


def control_connect(fixture):
    """The private control socket of the default profile, connected by its short
    name because the full path may exceed the address limit."""
    sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    before = os.getcwd()
    try:
        sock.settimeout(20)
        os.chdir(fixture.home / ".noko" / "serve-control" / "default")
        sock.connect("control.sock")
    except BaseException:
        sock.close()
        raise
    finally:
        os.chdir(before)
    return sock


def read_to_close(sock, deadline):
    received = b""
    while True:
        remaining = deadline - time.monotonic()
        check(remaining > 0, "a staged request stalled")
        sock.settimeout(remaining)
        chunk = sock.recv(4096)
        if not chunk:
            return received
        received += chunk


def staged(server, fixture, value):
    """Several partial polls, a bootstrap and one control status frame are held
    open, then completed together. Every answer arrives under one deadline,
    shorter than a single busy wait, while the other writer still holds the
    store."""
    text = json.dumps(bound(value)).encode()
    poll = server.head("poll", f"Content-Length: {len(text)}") + text
    bootstrap = f"GET /api/v1/bootstrap HTTP/1.1\r\nHost: 127.0.0.1:{server.port}\r\n\r\n".encode()
    # Version 1, the status verb, the profile and an identity. With no instance
    # store the answer is Unconfigured.
    payload = bytes([1, 0, 7]) + b"default" + bytes([5]) + b"probe"
    frame = len(payload).to_bytes(2, "big") + payload
    requests = [poll, poll, poll, poll, bootstrap, frame]
    sockets = []
    try:
        for data in requests[:-1]:
            sockets.append(socket.create_connection(("127.0.0.1", server.port), timeout=20))
            sockets[-1].sendall(data[:-1])
        sockets.append(control_connect(fixture))
        sockets[-1].sendall(frame[:-1])
        for sock, data in zip(sockets, requests):
            sock.sendall(data[-1:])
        sockets[-1].shutdown(socket.SHUT_WR)
        deadline = time.monotonic() + 2
        answers = [read_to_close(sock, deadline) for sock in sockets]
    finally:
        for sock in sockets:
            sock.close()
    refusal = b"HTTP/1.1 503 Service Unavailable\r\n\r\n" + envelope("service_unavailable")
    padded = refusal.replace(b"\r\n\r\n", b"\r\n\r\nx")
    check(refused_busy(refusal) and not refused_busy(padded), "the refusal check accepts extra bytes")
    for answer in answers[:4]:
        check(refused_busy(answer), "a staged poll was not refused")
    check(answers[4].startswith(b"HTTP/1.1 200 "), "a staged bootstrap stalled")
    check(answers[5] == b"\x00\x02\x01\x03", "the control reply differs")


def contention(work, approve, binary):
    """Another writer holds the store: every change is refused at once and the
    listener and the control socket keep serving."""
    fixture = Fixture(work, binary, "contention")
    server = Server(fixture, fixture.store)
    writer = None
    try:
        value = started(server)
        result = subprocess.run([str(approve), str(fixture.store), value["deviceID"], "kim"], env=fixture.env,
                                cwd=fixture.root, stdin=subprocess.DEVNULL, capture_output=True, timeout=30)
        check(result.returncode == 0, "approval seam")
        writer = sqlite3.connect(fixture.store / DATABASE, isolation_level=None)
        writer.execute("BEGIN IMMEDIATE")
        devices = writer.execute("SELECT count(*) FROM devices").fetchone()
        began = time.monotonic()
        for _ in range(5):
            expect(server.device("poll", bound(value)), 503, "service_unavailable")
        expect(server.device("start", {}), 503, "service_unavailable")
        # One busy wait of the normal policy is two seconds.
        check(time.monotonic() - began < 2, "the listener slept on the writer")
        check(server.request("GET", "/api/v1/bootstrap")[0] == 200, "an unrelated route stalled")
        staged(server, fixture, value)
        writer.execute("ROLLBACK")
        check(writer.execute("SELECT count(*) FROM devices").fetchone() == devices, "a refused start issued a device")
        status, body = server.device("poll", bound(value))
        check(status == 200 and json.loads(body)["status"] == "authorized", "the device was not collected")
        expect(server.device("poll", bound(value)), 410, "expired")
        # A stop is not delayed by a held writer.
        writer.execute("BEGIN IMMEDIATE")
        expect(server.device("start", {}), 503, "service_unavailable")
        server.stop()
    finally:
        if writer is not None:
            writer.close()
        server.kill()


def capacity(work, binary):
    fixture = Fixture(work, binary, "capacity")
    server = Server(fixture, fixture.store)
    try:
        for _ in range(STARTS_PER_MINUTE):
            check(server.device("start", {})[0] == 200, "start within the rate")
        expect(server.device("start", {}), 429, "capacity")
        server.stop()
    finally:
        server.kill()


def main():
    work, approve, *binaries = sys.argv[1:]
    check(len(binaries) in (1, 2), "one build per selected mode is required")
    for binary in binaries:
        unmounted(work, binary)
        exchange(work, approve, binary)
        contention(work, approve, binary)
        capacity(work, binary)
        print("loopback device authorization ok", Path(binary).parent.name, flush=True)


if __name__ == "__main__":
    main()
