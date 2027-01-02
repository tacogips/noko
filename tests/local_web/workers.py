#!/usr/bin/env python3
"""Acceptance of the local worker settings over real loopback HTTP.

Usage: workers.py WORK NOKO... Run by `verify:worker-settings`. Every HOME is
synthetic and lives below WORK. Each child is owned, bounded and reaped.
"""
import json
from pathlib import Path
import signal
import socket
import sys
import time

from cli import API_404, Fixture, Server, bootstrap, check, expect, gate, parse, read_all

W = "/api/v1/settings/workers"
JSON = "Content-Type: application/json"
INTENT = "X-Noko-Workers-Write: 1"


def document(enabled=False, count=1, phase="stopped", generation=0, live=0, completed=0, result=None, failure=None):
    """The exact snapshot bytes. A settled pool has nothing queued or busy."""
    return json.dumps({"enabled": enabled, "count": count, "phase": phase, "generation": generation, "live": live,
                       "queued": 0, "busy": 0, "completed": completed, "result": result, "failure": failure},
                      separators=(",", ":")).encode()


def setting(enabled, count):
    return json.dumps({"enabled": enabled, "count": count}).encode()


def fixture(work, binary, name, profile="default", enable=True, write=True):
    f = Fixture(work, binary, name)
    if enable:
        f.env["NOKO_WORKERS_PROFILE"] = profile
    if write:
        f.env["NOKO_WORKERS_WRITE_PROFILE"] = profile
    return f


# The exact capability arrays each startup grant supports.
UNGRANTED = ("workflows",)
READ_ONLY = ("workflows", "workers")
WRITABLE = ("workflows", "workers", "workers-write")


class Client:
    def __init__(self, server, profile="default", capabilities=WRITABLE):
        self.server = server
        self.token = bootstrap(server, profile, capabilities)
        self.origin = f"Origin: http://127.0.0.1:{server.port}"
        self.csrf = f"X-Noko-CSRF: {self.token}"
        self.profile = f"X-Noko-Profile: {profile}"

    def read_headers(self):
        return [self.profile, self.origin, self.csrf]

    def write_headers(self):
        return [*self.read_headers(), INTENT, JSON]

    def read(self):
        return self.server.get(W, self.read_headers())

    def put(self, body):
        return self.server.get(W, self.write_headers(), method="PUT", body=body)

    def start(self):
        return self.server.get(W + "/start", self.write_headers(), method="POST", body=b"{}")

    def stop(self):
        return self.server.get(W + "/stop", self.write_headers(), method="POST", body=b"{}")

    def settle(self, phase, completed):
        deadline = time.monotonic() + 10
        while True:
            status, _, body = self.read()
            check(status == 200, f"poll status {status}")
            view = json.loads(body)
            check(0 <= view["busy"] <= view["live"] <= view["count"] <= 4, "slot bound")
            check(view["queued"] + view["busy"] + view["completed"] <= 1, "one work item")
            if view["phase"] == phase and view["completed"] == completed:
                return body
            check(time.monotonic() < deadline, f"pool never settled in {phase}: {body}")
            time.sleep(0.02)

    def head(self, method, path, headers, length):
        lines = [f"{method} {path} HTTP/1.1", f"Host: 127.0.0.1:{self.server.port}", *headers]
        if length is not None:
            lines.append(f"Content-Length: {length}")
        return ("\r\n".join(lines) + "\r\n\r\n").encode()


def pinned(server, mutations_only=False):
    """The four historical responses. The mutations keep them when enabled."""
    origin = f"Origin: http://127.0.0.1:{server.port}"
    if not mutations_only:
        expect(server.get(W), 404, API_404)
    for method, path in (("PUT", W), ("POST", W + "/start"), ("POST", W + "/stop")):
        expect(server.get(path, [origin, JSON], method=method, body=b"{}"), 403, gate("invalid_csrf"))


def disabled(work, binary):
    f = fixture(work, binary, "disabled", enable=False, write=False)
    with Server(f, "--port", "0") as server:
        pinned(server)
        client = Client(server, capabilities=UNGRANTED)
        for response in (client.read(), client.put(setting(True, 2)), client.start(), client.stop()):
            expect(response, 404, API_404)
        server.stop()


def configuration(work, binary):
    cases = [{"NOKO_WORKERS_PROFILE": "other"}, {"NOKO_WORKERS_PROFILE": ""},
             {"NOKO_WORKERS_WRITE_PROFILE": "default"},
             {"NOKO_WORKERS_PROFILE": "default", "NOKO_WORKERS_WRITE_PROFILE": "other"}]
    for extra in cases:
        f = fixture(work, binary, "config", enable=False, write=False)
        f.env.update(extra)
        result = f.run("serve", "--port", "0")
        check(result.returncode == 2 and not result.stdout, f"startup accepted {extra}")
        check(result.stderr == b"noko serve: error: worker settings must name the selected profile\n", "diagnostic")
        check(not f.record.exists(), "refused startup published")


def read_only(work, binary):
    f = fixture(work, binary, "readonly", write=False)
    with Server(f, "--port", "0") as server:
        pinned(server, mutations_only=True)
        expect(server.get(W), 403, gate("worker_forbidden"))
        client = Client(server, capabilities=READ_ONLY)
        expect(client.read(), 200, document())
        for response in (client.put(setting(True, 2)), client.start(), client.stop()):
            expect(response, 403, gate("worker_forbidden"))
        expect(client.read(), 200, document())
        server.stop()


def journey(work, binary):
    f = fixture(work, binary, "journey", profile="team")
    with Server(f, "--port", "0", "--profile", "team") as server:
        client = Client(server, "team")
        expect(client.read(), 200, document())
        expect(client.start(), 409, gate("worker_conflict"))
        expect(client.stop(), 200, document())
        expect(client.put(setting(True, 3)), 200, document(True, 3))
        expect(client.start(), 202, document(True, 3, "starting", 1))
        running = document(True, 3, "running", 1, 3, 1, 6)
        check(client.settle("running", 1) == running, "running snapshot")
        for _ in range(3):
            expect(client.start(), 200, running)
        expect(client.put(setting(False, 1)), 409, gate("worker_conflict"))
        expect(client.read(), 200, running)
        status, _, body = client.stop()
        check(status == 202 and json.loads(body)["phase"] == "stopping", "pending stop")
        stopped = document(True, 3, "stopped", 1, 0, 1, 6)
        check(client.settle("stopped", 1) == stopped, "stopped snapshot")
        expect(client.stop(), 200, stopped)
        expect(client.put(setting(True, 4)), 200, document(True, 4, "stopped", 1, 0, 1, 6))
        expect(client.start(), 202, document(True, 4, "starting", 2))
        check(client.settle("running", 1) == document(True, 4, "running", 2, 4, 1, 10), "second run")
        old = client.token
        # Shutdown with live workers joins them and exits cleanly.
        server.stop(signal.SIGTERM)
    check(not f.record.exists(), "record left behind")

    with Server(f, "--port", "0", "--profile", "team") as server:
        client = Client(server, "team")
        expect(client.read(), 200, document())
        stale = [client.profile, client.origin, f"X-Noko-CSRF: {old}"]
        expect(server.get(W, stale), 403, gate("worker_forbidden"))
        expect(server.get(W + "/start", [*stale, INTENT, JSON], method="POST", body=b"{}"), 403, gate("invalid_csrf"))
        expect(client.put(setting(True, 4)), 200, document(True, 4))
        client.start()
        # Shutdown in the middle of the start transition.
        server.stop()


def refusals(work, binary):
    f = fixture(work, binary, "refusals")
    with Server(f, "--port", "0") as server:
        client = Client(server)
        expect(client.put(setting(True, 2)), 200, document(True, 2))
        idle = document(True, 2)

        def unchanged(response, status, code):
            expect(response, status, gate(code))
            expect(client.read(), 200, idle)

        profile, origin, csrf = client.profile, client.origin, client.csrf
        start = W + "/start"
        forbidden = [
            [origin, csrf, INTENT, JSON],
            ["X-Noko-Profile: other", origin, csrf, INTENT, JSON],
            ["X-Riela-Profile: default", origin, csrf, INTENT, JSON],
            [profile, origin, f"X-Riela-CSRF: {client.token}", INTENT, JSON],
            [profile, origin, csrf, JSON],
            [profile, origin, csrf, "X-Noko-Workers-Write: true", JSON],
            [profile, origin, csrf, INTENT, INTENT, JSON],
            [profile, origin, csrf, INTENT, JSON, "Authorization: Bearer synthetic"],
            [profile, origin, csrf, INTENT, JSON, "Cookie: a=b"],
        ]
        for headers in forbidden:
            unchanged(server.get(start, headers, method="POST", body=b"{}"), 403, "worker_forbidden")
        for headers in ([profile, csrf], [profile, origin], [origin, csrf],
                        [profile, f"Origin: http://localhost:{server.port}", csrf]):
            unchanged(server.get(W, headers), 403, "worker_forbidden")
        # Admission still rejects first, in its own order.
        unchanged(server.get(start, [profile, csrf, INTENT, JSON], method="POST", body=b"{}"), 403, "invalid_origin")
        unchanged(server.get(start, [profile, origin, "X-Noko-CSRF: " + "0" * 64, INTENT, JSON], method="POST",
                             body=b"{}"), 403, "invalid_csrf")
        unchanged(server.get(start, [profile, origin, csrf, INTENT], method="POST", body=b"{}"), 415,
                  "json_content_type_required")
        unchanged(server.get(W, client.read_headers(), host="example.test"), 403, "invalid_host")
        unchanged(server.get(W + "/", client.read_headers()), 400, "invalid_path")

        # Aliases, suffixes and wrong verbs never dispatch.
        for method, path in (("POST", start + "?a=1"), ("POST", W + "/%73tart"), ("POST", start + "x"),
                             ("GET", start), ("POST", W), ("DELETE", W), ("PUT", start)):
            expect(server.get(path, client.write_headers(), method=method, body=b"{}"), 404, API_404)
        expect(server.get(W + "?a=1", client.read_headers()), 404, API_404)
        expect(server.get(W, client.read_headers(), method="HEAD"), 404, API_404, head=True)
        expect(client.read(), 200, idle)

        for body in (b"", b"{}", b'{"enabled":true}', b'{"enabled":true,"count":5}', b'{"enabled":true,"count":2.0}',
                     b'{"enabled":true,"enabled":true}', b'{"enabled":true,"count":1,"x":1}',
                     b'{"enabled":true,"count":1}x', b"\xff"):
            unchanged(client.put(body), 400, "invalid_worker_request")
        for path in (start, W + "/stop"):
            for body in (b"", b"[]", b'{"a":1}'):
                unchanged(server.get(path, client.write_headers(), method="POST", body=body), 400,
                          "invalid_worker_request")
        unchanged(server.get(W, client.read_headers(), body=b"{}"), 400, "invalid_worker_request")
        server.stop()


def framing(work, binary):
    f = fixture(work, binary, "framing")
    with Server(f, "--port", "0") as server:
        client = Client(server)

        def send(data, finish=False, step=None):
            with socket.create_connection(("127.0.0.1", server.port), timeout=30) as sock:
                for at in range(0, len(data), step or len(data)):
                    sock.sendall(data[at:at + (step or len(data))])
                    if step:
                        time.sleep(0.005)
                if finish:
                    sock.shutdown(socket.SHUT_WR)
                return parse(read_all(sock))

        headers = client.write_headers()
        chunked = client.head("PUT", W, [*headers, "Transfer-Encoding: chunked"], None)
        body = setting(True, 2)
        pieces = b"%x\r\n%s\r\n%x\r\n%s\r\n0\r\n\r\n" % (5, body[:5], len(body) - 5, body[5:])
        expect(send(chunked + pieces, step=9), 200, document(True, 2))
        sized = client.head("PUT", W, headers, len(body))
        other = setting(True, 3)
        expect(send(client.head("PUT", W, headers, len(other)) + other, step=11), 200, document(True, 3))
        # Bytes after the declared body are ignored.
        expect(send(sized + body + setting(True, 4)), 200, document(True, 2))
        padded = body[:-1] + b" " * (1024 - len(body)) + b"}"
        expect(client.put(padded), 200, document(True, 2))
        kept = document(True, 2)

        def unchanged(response, status, code):
            expect(response, status, gate(code))
            expect(client.read(), 200, kept)

        unchanged(send(client.head("PUT", W, headers, 1025)), 413, "body_too_large")
        unchanged(send(chunked + b"401\r\n"), 413, "body_too_large")
        unchanged(send(chunked + b"zz\r\n"), 400, "invalid_request_body")
        replacement = setting(False, 1)
        short = client.head("PUT", W, headers, len(replacement)) + replacement[:-1]
        unchanged(send(short, finish=True), 400, "invalid_request_body")
        with socket.create_connection(("127.0.0.1", server.port), timeout=30) as sock:
            sock.sendall(short)
        expect(client.read(), 200, kept)

        # Authority is settled before 100 Continue.
        expectation = "Expect: 100-continue"
        refused = client.head("PUT", W, [client.profile, client.origin, client.csrf, JSON, expectation], len(body))
        unchanged(send(refused), 403, "worker_forbidden")
        with socket.create_connection(("127.0.0.1", server.port), timeout=30) as sock:
            sock.sendall(client.head("PUT", W, [*headers, expectation], len(body)))
            interim = sock.recv(25)
            while len(interim) < 25:
                interim += sock.recv(25 - len(interim))
            check(interim == b"HTTP/1.1 100 Continue\r\n\r\n", "interim response")
            sock.sendall(body)
            expect(parse(read_all(sock)), 200, kept)

        with socket.create_connection(("127.0.0.1", server.port), timeout=30) as slow:
            slow.sendall(short)
            unchanged(parse(read_all(slow)), 408, "read_timeout")
        server.stop()


def ownership(work, binary):
    f = fixture(work, binary, "owner")
    with Server(f, "--port", "0") as first:
        client = Client(first)
        expect(client.put(setting(True, 2)), 200, document(True, 2))
        client.start()
        client.settle("running", 1)

        result = f.run("serve", "--port", "0")
        check(result.returncode == 1 and not result.stdout, "second owner accepted")
        check(result.stderr == b"noko serve: error: cannot own the private control socket\n", "owner diagnostic")
        expect(client.read(), 200, document(True, 2, "running", 1, 2, 1, 3))

        # A newer publication for another profile ends the first host's authority.
        f.env["NOKO_WORKERS_PROFILE"] = f.env["NOKO_WORKERS_WRITE_PROFILE"] = "other"
        with Server(f, "--port", "0", "--profile", "other") as second:
            newer = Client(second, "other")
            expect(newer.read(), 200, document())
            # The replaced host stops advertising what it can no longer do.
            bootstrap(first, "default", UNGRANTED)
            for response in (client.read(), client.start(), client.stop(), client.put(setting(True, 1))):
                expect(response, 403, gate("worker_forbidden"))
            expect(newer.read(), 200, document())
            first.stop()
            expect(newer.read(), 200, document())
            second.stop()
    check(not f.record.exists(), "record left behind")


def main(argv):
    if len(argv) < 3:
        sys.exit("usage: workers.py WORK NOKO...")
    work = Path(argv[1]).resolve(strict=True)
    for binary in argv[2:]:
        binary = Path(binary).resolve(strict=True)
        for case in (disabled, configuration, read_only, journey, refusals, framing, ownership):
            case(work, binary)
            print(f"ok {binary.parent.name} {case.__name__}", flush=True)


if __name__ == "__main__":
    main(sys.argv)
