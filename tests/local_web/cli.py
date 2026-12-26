#!/usr/bin/env python3
"""Acceptance of `noko serve` and its probes with real executables.

Usage: cli.py WORK NOKO... Every HOME, record, profile and socket is synthetic
and lives below WORK. Only loopback is used. Each child is owned, bounded and
reaped. Secrets are compared, never printed.
"""
import contextlib
import fcntl
import json
import os
from pathlib import Path
import re
import select
import shutil
import signal
import socket
import stat
import subprocess
import sys
import tempfile
import threading
import time

import harness_controls
from owner import Owner, announced_port
from owned_server import Owned  # found through the path `owner` adds
from workflow_process import PROCESS_LIMIT

CANARY = "CANARY-web-7d1e"
# configadmin.DEFAULT_PORT, the number reported for an unset port.
DEFAULT_PORT = 8080
BASE_HEADERS = ["Content-Type: application/json", "Content-Length", "Connection: close",
                "X-Content-Type-Options: nosniff", "X-Frame-Options: DENY", "Referrer-Policy: no-referrer"]
NO_STORE = "Cache-Control: no-store"
OVERVIEW_EMPTY = b'{"activeInstances":0,"instances":0,"serviceName":"noko"}'
OVERVIEW_DOWN = b'{"error":"unavailable","serviceName":"noko"}'
HEALTH = b'{"serviceName":"noko"}'
API_404 = b'{"error":{"code":"not_found","message":"Unknown API route"},"revision":2}'
AUTH_503 = b'{"error":{"code":"service_unavailable","message":"service_unavailable"}}'
AUTH_404 = b'{"error":{"code":"not_found","message":"not_found"}}'
# The reason phrases of webhost's status lines; any other status reads
# Internal Server Error.
REASONS = {200: "OK", 201: "Created", 202: "Accepted", 400: "Bad Request", 401: "Unauthorized", 403: "Forbidden",
           404: "Not Found", 405: "Method Not Allowed", 408: "Request Timeout", 409: "Conflict", 410: "Gone",
           413: "Payload Too Large", 415: "Unsupported Media Type", 422: "Unprocessable Entity",
           429: "Too Many Requests", 431: "Request Header Fields Too Large", 500: "Internal Server Error",
           503: "Service Unavailable"}
GRAPHQL_USAGE = b"Usage: noko serve graphql\n\nQuery the running server's GraphQL endpoint.\n"
MISSING_STATE = b"server state is missing or invalid"
# Why `serve` must refuse to start over each unsafe state of unsafe_startup.
STARTUP_CAUSES = {"lock": b"cannot publish server state", "link": b"cannot publish server state",
                  "loose": b"private server state is unavailable"}
AUTH_PATHS = ["status", "logout", "register/options", "register/finish", "login/options", "login/finish",
              "device/start", "device/info", "device/poll", "device/cancel"]


def check(condition, what):
    if not condition:
        raise AssertionError(what)


def gate(code):
    return b'{"error":"' + code.encode() + b'"}'


class Fixture:
    def __init__(self, work, binary, name):
        self.binary = str(binary)
        self.root = Path(tempfile.mkdtemp(prefix=name + ".", dir=work))
        self.home = self.root / "home"
        self.tmp = self.root / "tmp"
        for path in (self.home, self.tmp):
            path.mkdir(mode=0o700)
        self.env = {"HOME": str(self.home), "PATH": "/usr/bin:/bin", "TMPDIR": str(self.tmp), "TMP": str(self.tmp),
                    "TEMP": str(self.tmp), "XDG_CONFIG_HOME": str(self.root / "config"),
                    "XDG_DATA_HOME": str(self.root / "data"), "XDG_STATE_HOME": str(self.root / "state"),
                    "XDG_CACHE_HOME": str(self.root / "cache")}
        self.state = self.home / ".noko"
        self.record = self.state / "serve-web.json"
        self.app = self.state / "nokoapp"

    def run(self, *args, timeout=PROCESS_LIMIT):
        return subprocess.run([self.binary, *args], env=self.env, cwd=self.root, stdin=subprocess.DEVNULL,
                              capture_output=True, timeout=timeout)

    def private_dir(self, path):
        path.mkdir(mode=0o700, exist_ok=True)
        path.chmod(0o700)

    def private_file(self, path, data, mode=0o600):
        path.write_bytes(data)
        path.chmod(mode)


class Server:
    popen = staticmethod(subprocess.Popen)

    def __init__(self, fixture, *args):
        self.fixture = fixture
        self.process = self.popen([fixture.binary, "serve", *args], env=fixture.env, cwd=fixture.root,
                                  stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        self.owned = Owned(self.process, "web host")
        try:
            self.port = announced_port(self.process.stdout.fileno())
        except BaseException as error:
            self.owned.release(error)
            raise

    def __enter__(self):
        return self

    def __exit__(self, _kind, error, _trace):
        self.owned.release(error)

    def kill(self):
        self.owned.release()

    def stop(self, signum=signal.SIGINT):
        self.process.send_signal(signum)
        out, err = self.process.communicate(timeout=PROCESS_LIMIT)
        check(self.process.returncode == 0, f"host exit {self.process.returncode}")
        check(out == b"", "stdout carries only the readiness line")
        check(err == b"", "host wrote diagnostics")

    def get(self, path, headers=(), method="GET", body=b"", host=None, length=None):
        lines = [f"{method} {path} HTTP/1.1"]
        if host is not False:
            lines.append(f"Host: {host or f'127.0.0.1:{self.port}'}")
        lines += list(headers)
        if length is not None or body:
            lines.append(f"Content-Length: {len(body) if length is None else length}")
        return exchange(self.port, ("\r\n".join(lines) + "\r\n\r\n").encode() + body)


# No host reply of these harnesses comes near either bound.
REPLY_BYTES = 16 * 1024 * 1024
REPLY_SECONDS = 120.0


def read_all(sock, limit=REPLY_BYTES, seconds=REPLY_SECONDS, clock=time.monotonic):
    """Everything the peer sends before it closes: at most `limit` bytes before
    one deadline. The socket's own timeout still bounds each read."""
    data, deadline, per_read = bytearray(), clock() + seconds, sock.gettimeout()
    while True:
        left = deadline - clock()
        check(left > 0, "reply deadline")
        sock.settimeout(left if per_read is None else min(per_read, left))
        chunk = sock.recv(min(65536, limit + 1 - len(data)))
        if not chunk:
            return bytes(data)
        data += chunk
        check(len(data) <= limit, "reply too long")


def queued(port, request, count, connect=socket.create_connection):
    """Sends `count` requests before any reply is read. Each socket is owned as
    soon as it exists and closed once. An earlier failure stays the error;
    otherwise the first failed close is raised after all were attempted."""
    clients, failures = [], []
    try:
        for _ in range(count):
            clients.append(connect(("127.0.0.1", port), timeout=30))
        for sock in clients:
            sock.sendall(request)
        replies = [parse(read_all(sock)) for sock in clients]
    finally:
        for sock in clients:
            try:
                sock.close()
            except BaseException as error:
                failures.append(error)
    if failures:
        raise failures[0]
    return replies


def parse(data):
    head, separator, body = data.partition(b"\r\n\r\n")
    check(separator, "incomplete response")
    lines = head.decode("ascii").split("\r\n")
    status = re.fullmatch(r"HTTP/1\.1 ([0-9]{3}) ([A-Za-z ]+)", lines[0])
    check(status and REASONS.get(int(status[1]), REASONS[500]) == status[2], "status line")
    return int(status[1]), lines[1:], body


def exchange(port, data, finish=False):
    with socket.create_connection(("127.0.0.1", port), timeout=30) as sock:
        sock.sendall(data)
        if finish:
            sock.shutdown(socket.SHUT_WR)
        return parse(read_all(sock))


def expect(response, status, body, no_store=True, head=False):
    got_status, headers, got_body = response
    check(got_status == status, f"status {got_status} wanted {status}")
    check(got_body == (b"" if head else body), f"body of {status} response")
    wanted = list(BASE_HEADERS)
    wanted[1] = f"Content-Length: {len(body)}"
    if no_store:
        wanted.append(NO_STORE)
    check(headers == wanted, f"headers of {status} response")


def refused(server, response, status, code, head=False):
    """A refusal, followed by valid traffic on the same host."""
    expect(response, status, gate(code), head=head)
    expect(server.get("/healthz"), 200, HEALTH, no_store=False)


@contextlib.contextmanager
def reserved_ports(count, make=socket.socket):
    """`count` distinct loopback ports, all held bound until the block ends.
    Every socket made is closed once. An earlier failure stays the error;
    otherwise the first failed close is raised after all were attempted."""
    sockets, failures = [], []
    try:
        for _ in range(count):
            sockets.append(make())
            sockets[-1].bind(("127.0.0.1", 0))
        yield [sock.getsockname()[1] for sock in sockets]
    finally:
        for sock in sockets:
            try:
                sock.close()
            except BaseException as error:
                failures.append(error)
    if failures:
        raise failures[0]


def free_ports(count, make=socket.socket):
    """Distinct because they were held together; released before they are used."""
    with reserved_ports(count, make) as ports:
        return ports


def free_port():
    return free_ports(1)[0]


def mode(path):
    return stat.S_IMODE(os.lstat(path).st_mode)


def helped(result, usage):
    return result.returncode == 0 and result.stdout == usage and not result.stderr


def usage_refused(result):
    return (result.returncode == 2 and not result.stdout and result.stderr.startswith(b"noko serve: error: ")
            and len(result.stderr) < 200)


def arguments(work, binary):
    f = Fixture(work, binary, "args")
    for args in (["--help"], ["-h"], ["status", "--help"], ["health", "-h"], ["overview", "--help"]):
        result = f.run("serve", *args)
        check(result.returncode == 0 and result.stdout.startswith(b"Usage: noko serve") and not result.stderr,
              f"help {args}")
    for flag in ("--help", "-h"):
        check(helped(f.run("serve", "graphql", flag), GRAPHQL_USAGE), f"help graphql {flag}")
    bad = [["--host", "0.0.0.0"], ["--host=localhost"], ["--port", "65536"], ["--port", "x"], ["--port"],
           ["--profile", ".."], ["--profile", "bad/name"], ["--profile", "bad name"], ["--profile="],
           ["--session-store", "x"], ["--pairing-address", "x"], ["--pairing-scope", "x"], ["--web-root", "x"],
           ["--before-snapshot"], ["--before-snapshot=true"], ["graphql", "extra"], ["status", "extra"], ["nope"],
           ["--nope", CANARY]]
    for args in bad:
        result = f.run("serve", *args)
        check(usage_refused(result), f"usage refusal {args}")
        check(CANARY.encode() not in result.stderr, "argument echoed")
    check(b"use noko workflow versions --before-snapshot" in f.run("serve", "--before-snapshot").stderr, "snapshot hint")
    for probe in ("status", "health", "overview", "graphql"):
        check(failed_probe(f.run("serve", probe), MISSING_STATE), f"{probe} without state")
    check(not f.state.exists(), "help, usage or probe created state")
    with socket.socket() as busy:
        busy.bind(("127.0.0.1", 0))
        busy.listen(1)
        result = f.run("serve", "--port", str(busy.getsockname()[1]))
        check(result.returncode == 1 and not result.stdout, "occupied port")
        check(result.stderr == b"noko serve: error: cannot bind the loopback port\n", "bind diagnostic")
    check(not f.record.exists(), "failed bind published")


def publication(f, server):
    data = f.record.read_bytes()
    match = re.fullmatch(rb'\{"host":"127\.0\.0\.1","pid":([0-9]+),"port":([0-9]+),"probe_token":"([0-9a-f]{64})"\}', data)
    check(match, "record bytes")
    check(int(match.group(1)) == server.process.pid and int(match.group(2)) == server.port, "record identity")
    check(mode(f.record) == 0o600 and mode(f.state) == 0o700 and mode(f.state / "serve-web.lock") == 0o600, "modes")
    return match.group(3).decode()


def bootstrap(server, profile, capabilities=("workflows",), configured=None, enabled=True, revision=0):
    """Compare the exact bytes. Defaults describe a host without a configuration grant."""
    response = server.get("/api/v1/bootstrap")
    token = json.loads(response[2])["csrfToken"]
    check(re.fullmatch(r"[0-9a-f]{64}", token), "csrf shape")
    configured = server.port if configured is None else configured
    expect(response, 200, bootstrap_document(server.port, token, profile, capabilities, configured, enabled, revision))
    return token


def bootstrap_document(bound, token, profile, capabilities, configured, enabled, revision):
    restart = not enabled or configured != bound
    return ('{"apiVersion":"v1","capabilities":%s,"csrfToken":"%s","hostKind":"server","profile":"%s",'
            '"revision":%d,"server":{"boundPort":%d,"configuredPort":%d,"isEnabled":%s,"restartRequired":%s,'
            '"revision":%d,"state":"running"}}' % (
                json.dumps(list(capabilities), separators=(",", ":")), token, profile, revision, bound,
                configured, json.dumps(enabled), json.dumps(restart), revision)).encode()


def queued_snapshot(replies, body):
    """All three queued reads answer with the current document, not only alike."""
    check(len(replies) == 3, f"{len(replies)} queued replies")
    for reply in replies:
        expect(reply, 200, body)


def probes(f, overview=OVERVIEW_EMPTY):
    for name in ("status", "health"):
        result = f.run("serve", name)
        check(result.returncode == 0 and result.stdout == HEALTH + b"\n" and not result.stderr, name)
    result = f.run("serve", "overview")
    if overview == OVERVIEW_EMPTY:
        check(result.returncode == 0 and result.stdout == overview + b"\n" and not result.stderr, "overview probe")
    else:
        check(result.returncode == 1 and not result.stdout, "unavailable overview probe")
        check(result.stderr == b"noko serve: error: HTTP 503\n", "unavailable overview diagnostic")


def routes(server, token):
    own = f"127.0.0.1:{server.port}"
    origin = f"Origin: http://{own}"
    csrf = f"X-Noko-CSRF: {token}"
    json_type = "Content-Type: application/json"
    for _ in range(3):
        expect(server.get("/healthz"), 200, HEALTH, no_store=False)
    expect(server.get("/healthz?x=1", host=f"localhost:{server.port}"), 200, HEALTH, no_store=False)
    expect(server.get("/overview"), 200, OVERVIEW_EMPTY)
    for name in AUTH_PATHS:
        expect(server.get("/api/v1/auth/" + name), 503, AUTH_503)
    expect(server.get("/api/v1/auth/nope"), 404, AUTH_404)
    expect(server.get("/api/v1/workflows"), 404, API_404)
    expect(server.get("/api/v1/bootstrap", method="POST"), 404, API_404)
    for path in ("/api/v1/pairing/redeem", "/distributed/v1/worker", "/api/v1/workflow-editor/generations/1",
                 "/graphql/x", "/", "/nope"):
        expect(server.get(path), 404, gate("not_found"))
    for path in ("/healthz", "/overview"):
        refused(server, server.get(path, method="POST"), 405, "method_not_allowed")
    refused(server, server.get("/healthz", method="HEAD"), 405, "method_not_allowed", head=True)
    for path in ("//healthz", "/healthz/", "/api/%2e%2e", "/api/%2f", "/api/%zz", "/api/%ff"):
        refused(server, server.get(path), 400, "invalid_path")
    for host in (f"127.0.0.1:{server.port + 1}", "example.test", "127.0.0.1", False):
        refused(server, server.get("/healthz", host=host), 403, "invalid_host")
    refused(server, server.get("/healthz", [f"Host: {own}"]), 403, "invalid_host")
    duplicates = [([json_type, json_type], 415, "json_content_type_required"),
                  ([origin, origin], 403, "invalid_origin"), ([csrf, csrf], 403, "invalid_csrf"),
                  ([csrf, f"X-Riela-CSRF: {token}"], 403, "invalid_csrf"),
                  (["X-Noko-Profile: a", "X-Noko-Profile: a"], 403, "invalid_profile"),
                  (["X-Noko-Profile: a", "X-Riela-Profile: a"], 403, "invalid_profile"),
                  (["Authorization: Bearer a", "Authorization: Bearer a"], 401, "invalid_bearer"),
                  (["Authorization: Basic a"], 401, "invalid_bearer")]
    for headers, status, code in duplicates:
        refused(server, server.get("/healthz", headers), status, code)
    # The bearer cap is 256 bytes including the scheme.
    expect(server.get("/healthz", ["Authorization: Bearer " + "a" * 249]), 200, HEALTH, no_store=False)
    refused(server, server.get("/healthz", ["Authorization: Bearer " + "a" * 250]), 401, "invalid_bearer")

    def post(*headers):
        return server.get("/api/v1/x", list(headers), method="POST", body=b"{}")

    expect(post(origin, csrf, json_type), 404, API_404)
    expect(post(origin, f"X-Riela-CSRF: {token}", json_type), 404, API_404)
    expect(post(f"Origin: http://localhost:{server.port}", csrf, json_type), 403, gate("invalid_origin"))
    expect(post(csrf, json_type), 403, gate("invalid_origin"))
    expect(post(origin, "X-Noko-CSRF: " + "0" * 64, json_type), 403, gate("invalid_csrf"))
    expect(post(origin, json_type, "Authorization: Bearer " + CANARY), 403, gate("invalid_csrf"))
    expect(post(origin, csrf), 415, gate("json_content_type_required"))
    local = f"localhost:{server.port}"
    expect(server.get("/api/v1/x", [f"Origin: http://{local}", csrf, json_type], method="POST", body=b"{}", host=local),
           404, API_404)
    for name in ("X-Noko-Profile: a", "X-Riela-Profile: a"):
        expect(post(name, json_type), 403, gate("invalid_origin"))
        expect(post(name, origin, csrf, json_type), 404, API_404)
    expect(server.get("/" + CANARY, ["Authorization: Bearer " + CANARY]), 404, gate("not_found"))


# The reply to a body of exactly the route's limit.
CAP_REPLIES = {"/api/v1/auth/logout": (503, AUTH_503), "/api/v1/x": (404, API_404)}


def framing(server):
    own = f"Host: 127.0.0.1:{server.port}\r\n"
    refused(server, server.get("/healthz", length=1), 413, "body_too_large")
    refused(server, server.get("/overview", length=1), 413, "body_too_large")
    for path, cap in (("/api/v1/auth/logout", 65536), ("/api/v1/x", 2 * 1024 * 1024)):
        expect(server.get(path, method="POST", body=b"a" * cap), *CAP_REPLIES[path])
        refused(server, server.get(path, method="POST", length=cap + 1), 413, "body_too_large")
    chunked = f"POST /api/v1/auth/logout HTTP/1.1\r\n{own}Transfer-Encoding: chunked\r\n\r\n".encode()
    expect(exchange(server.port, chunked + b"10000\r\n" + b"a" * 65536 + b"\r\n0\r\n\r\n"), 503, AUTH_503)
    refused(server, exchange(server.port, chunked + b"10001\r\n"), 413, "body_too_large")
    refused(server, exchange(server.port, chunked + b"zz\r\n"), 400, "invalid_request_body")
    start = f"GET /healthz HTTP/1.1\r\n{own}X-Pad: ".encode()
    exact = start + b"a" * (32768 - len(start) - 4) + b"\r\n\r\n"
    expect(exchange(server.port, exact), 200, HEALTH, no_store=False)
    over = start + b"a" * (32769 - len(start) - 4) + b"\r\n\r\n"
    refused(server, exchange(server.port, over), 431, "headers_too_large")
    refused(server, exchange(server.port, b"GET /heal", finish=True), 400, "invalid_request")
    refused(server, exchange(server.port, b"garbage\r\n\r\n"), 400, "invalid_request")
    short = f"POST /api/v1/x HTTP/1.1\r\n{own}Content-Length: 4\r\n\r\nab".encode()
    refused(server, exchange(server.port, short, finish=True), 400, "invalid_request_body")
    both = f"POST /api/v1/x HTTP/1.1\r\n{own}Content-Length: 4\r\nTransfer-Encoding: chunked\r\n\r\n".encode()
    refused(server, exchange(server.port, both), 400, "invalid_request")
    request = f"GET /healthz HTTP/1.1\r\n{own}\r\n".encode()
    expect(exchange(server.port, request + request), 200, HEALTH, no_store=False)
    with socket.create_connection(("127.0.0.1", server.port), timeout=30) as sock:
        for at in range(0, len(request), 7):
            sock.sendall(request[at:at + 7])
            time.sleep(0.01)
        expect(parse(read_all(sock)), 200, HEALTH, no_store=False)
    with socket.create_connection(("127.0.0.1", server.port), timeout=30) as sock:
        sock.sendall(b"GET /heal")
    expect(server.get("/healthz"), 200, HEALTH, no_store=False)
    with socket.create_connection(("127.0.0.1", server.port), timeout=30) as slow:
        started = time.monotonic()
        slow.sendall(b"GET /heal")
        expect(server.get("/healthz"), 200, HEALTH, no_store=False)
        expect(parse(read_all(slow)), 408, gate("read_timeout"))
        check(14 <= time.monotonic() - started <= 25, "read deadline")


def inventory(f, server, scope, sibling):
    def state(overview):
        expect(server.get("/overview"), 200 if overview == OVERVIEW_EMPTY else 503, overview)
        expect(server.get("/healthz"), 200, HEALTH, no_store=False)
        probes(f, overview)

    state(OVERVIEW_EMPTY)
    if sibling is not None:
        f.private_file(sibling, b"{}")
        state(OVERVIEW_EMPTY)
        sibling.unlink()
    data = scope / "instance.json"
    f.private_file(data, b"{}")
    state(OVERVIEW_DOWN)
    data.unlink()
    state(OVERVIEW_EMPTY)
    logs = scope / "logs"
    f.private_dir(logs)
    state(OVERVIEW_EMPTY)
    logs.chmod(0o755)
    state(OVERVIEW_DOWN)
    logs.chmod(0o700)
    f.private_file(logs / "one", b"")
    state(OVERVIEW_DOWN)
    (logs / "one").unlink()
    logs.rmdir()
    os.symlink(f.tmp, logs)
    state(OVERVIEW_DOWN)
    logs.unlink()
    state(OVERVIEW_EMPTY)


def lifecycle(work, binary):
    f = Fixture(work, binary, "default")
    with Server(f, "--port", "0") as server:
        probe_token = publication(f, server)
        token = bootstrap(server, "default")
        check(token != probe_token, "tokens must be independent")
        probes(f)
        routes(server, token)
        framing(server)
        f.private_dir(f.app / "profiles")
        f.private_dir(f.app / "profiles" / "other")
        inventory(f, server, f.app, f.app / "profiles" / "other" / "x")
        server.stop()
    check(not f.record.exists(), "record left behind")
    port = free_port()
    with Server(f, f"--port={port}", "--profile", "team") as server:
        check(server.port == port, "fixed port")
        check(publication(f, server) != probe_token, "probe token repeated")
        fresh = bootstrap(server, "team")
        check(fresh != token, "csrf survived restart")
        headers = [f"Origin: http://127.0.0.1:{port}", f"X-Noko-CSRF: {token}", "Content-Type: application/json"]
        expect(server.get("/api/v1/x", headers, method="POST"), 403, gate("invalid_csrf"))
        scope = f.app / "profiles" / "team"
        inventory(f, server, scope, f.app / "root-data")
        shutil.rmtree(scope)
        expect(server.get("/overview"), 503, OVERVIEW_DOWN)
        check(not scope.exists(), "overview recreated the scope")
        f.private_dir(scope)
        expect(server.get("/overview"), 200, OVERVIEW_EMPTY)
        server.stop(signal.SIGTERM)
    check(not f.record.exists(), "record left after SIGTERM")

    with Server(f, "--port", str(port)) as server:
        with socket.create_connection(("127.0.0.1", port), timeout=30) as partial:
            partial.sendall(b"GET /heal")
            time.sleep(0.5)
            server.process.send_signal(signal.SIGTERM)
            expect(parse(read_all(partial)), 503, gate("Server stopping"))
        out, err = server.process.communicate(timeout=PROCESS_LIMIT)
        check(server.process.returncode == 0, "exit with outstanding request")
        check(out == b"" and err == b"", "output with outstanding request")
    check(not f.record.exists(), "record left with outstanding request")
    with socket.socket() as sock:
        sock.settimeout(2)
        check(sock.connect_ex(("127.0.0.1", port)) != 0, "port still listening")

    replacement = b'{"host":"127.0.0.1","port":1}'
    with Server(f, "--port", str(port)) as server:
        staged = f.state / "replacement"
        f.private_file(staged, replacement)
        os.replace(staged, f.record)
        server.stop()
    check(f.record.read_bytes() == replacement, "successor record removed")
    with Server(f, "--port", "0") as server:
        f.record.unlink()
        server.stop()
    check(not f.record.exists(), "missing record recreated")


def unsafe_startup(work, binary):
    def refused(f, case):
        check(failed_probe(f.run("serve", "--port", "0"), STARTUP_CAUSES[case]), f"unsafe startup: {case}")

    f = Fixture(work, binary, "lock")
    f.private_dir(f.state)
    f.private_file(f.state / "serve-web.lock", b"", 0o644)
    refused(f, "lock")
    check(not f.record.exists() and mode(f.state / "serve-web.lock") == 0o644, "unsafe lock changed")

    f = Fixture(work, binary, "link")
    f.private_dir(f.state)
    target = f.root / "target"
    f.private_file(target, b"keep")
    os.symlink(target, f.record)
    refused(f, "link")
    check(f.record.is_symlink() and target.read_bytes() == b"keep", "unsafe record changed")

    f = Fixture(work, binary, "loose")
    f.state.mkdir()
    f.state.chmod(0o755)
    refused(f, "loose")
    check(mode(f.state) == 0o755, "loose directory changed")
    check(not f.record.exists(), "published in a loose directory")

    f = Fixture(work, binary, "announce")
    reader, writer = os.pipe()
    os.close(reader)
    try:
        result = subprocess.run([f.binary, "serve", "--port", "0"], env=f.env, cwd=f.root, stdin=subprocess.DEVNULL,
                                stdout=writer, stderr=subprocess.PIPE, timeout=PROCESS_LIMIT)
    finally:
        os.close(writer)
    check(result.returncode == 1, "failed announcement exit")
    check(result.stderr == b"noko serve: error: cannot announce readiness\n", "announce diagnostic")
    check(not f.record.exists(), "record left after failed announcement")


# The bounds on one request head and on the heads a responder keeps.
REQUEST_BYTES = 64 * 1024
REQUEST_SECONDS = 10.0
REQUESTS_KEPT = 4


class Responder:
    """One owned loopback listener. It answers a request head with `reply` and
    keeps at most REQUESTS_KEPT of them. A head above REQUEST_BYTES or not
    finished within `seconds` is dropped. `close` wakes a blocked read."""

    def __init__(self, reply, delay=0.0, seconds=REQUEST_SECONDS):
        self.reply, self.delay, self.seconds, self.requests = reply, delay, seconds, []
        self.done = threading.Event()
        self.lock = threading.Lock()
        self.client = None  # the accepted socket, under `lock`
        self.listener = socket.socket()
        try:
            self.listener.bind(("127.0.0.1", 0))
            self.listener.listen(4)
            self.listener.settimeout(0.1)
            self.port = self.listener.getsockname()[1]
            self.thread = threading.Thread(target=self.serve)
            self.thread.start()
        except BaseException:
            self.listener.close()
            raise

    def serve(self):
        while not self.done.is_set():
            try:
                client, _ = self.listener.accept()
            except TimeoutError:
                continue
            except OSError:
                return
            with client:
                with self.lock:
                    if self.done.is_set():
                        return
                    self.client = client
                try:
                    self.answer(client)
                except OSError:
                    pass
                finally:
                    with self.lock:
                        self.client = None

    def head(self, client):
        """The request up to its blank line or the peer's end. None when dropped."""
        data, deadline = bytearray(), time.monotonic() + self.seconds
        while True:
            left = deadline - time.monotonic()
            if left <= 0:
                return None
            client.settimeout(left)
            chunk = client.recv(min(4096, REQUEST_BYTES + 1 - len(data)))
            if self.done.is_set():
                return None
            start = max(0, len(data) - 3)  # a blank line may straddle two reads
            data += chunk
            if len(data) > REQUEST_BYTES:
                return None
            if not chunk or data.find(b"\r\n\r\n", start) >= 0:
                return bytes(data)

    def answer(self, client):
        data = self.head(client)
        if data is None or len(self.requests) >= REQUESTS_KEPT:
            return
        self.requests.append(data)
        if not self.done.wait(self.delay):
            client.settimeout(self.seconds)
            client.sendall(self.reply)

    def close(self):
        self.done.set()
        with self.lock:
            if self.client is not None:
                try:
                    self.client.shutdown(socket.SHUT_RDWR)
                except OSError:
                    pass  # the peer has already gone
        try:
            self.thread.join(timeout=30)
            check(not self.thread.is_alive(), "responder did not stop")
        finally:
            self.listener.close()


def answered(result):
    """The whole verdict of a probe that succeeded."""
    return result.returncode == 0 and result.stdout == b"ok\n" and not result.stderr


def failed_probe(result, message):
    """The whole verdict of a probe that failed with `message`."""
    return (result.returncode == 1 and not result.stdout
            and result.stderr == b"noko serve: error: " + message + b"\n")


def timed_out(result):
    """The whole verdict of a probe that gave up."""
    return failed_probe(result, b"probe response timed out")


def probe_request(name, port):
    """The whole request of one probe; it carries no credential."""
    path = "/overview" if name == "overview" else "/healthz"
    return f"GET {path} HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nConnection: close\r\n\r\n".encode()


def probe_sent(data, name, port):
    return data == probe_request(name, port)


def client(work, binary):
    f = Fixture(work, binary, "client")
    f.private_dir(f.state)

    def publish(port):
        f.private_file(f.record, json.dumps({"host": "127.0.0.1", "port": port}).encode())

    def probe(reply, name="status", delay=0.0):
        responder = Responder(reply, delay)
        try:
            publish(responder.port)
            result = f.run("serve", name)
        finally:
            responder.close()
        check(len(responder.requests) == 1, "one request per probe")
        check(probe_sent(responder.requests[0], name, responder.port), "probe request")
        return result

    good = b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok"
    for name in ("status", "health", "overview"):
        check(answered(probe(good, name)), "host-port-only record")
    for reply in (b"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n2\r\nok\r\n0\r\n\r\n",
                  b"HTTP/1.1 200 OK\r\nConnection: close\r\n\r\nok"):
        check(answered(probe(reply)), "alternate framing")
    refused = [
        (b"HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1:1/\r\nContent-Length: 0\r\n\r\n", b"HTTP 302"),
        (b"HTTP/1.1 503 Service Unavailable\r\nContent-Length: 11\r\n\r\n" + CANARY[:11].encode(), b"HTTP 503"),
        (b"HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\nabc", b"invalid probe response"),
        (b"HTTP/1.1 200 OK\r\nContent-Length: 1048577\r\n\r\n", b"invalid probe response"),
        (b"HTTP/1.1 200 OK\r\n\r\n" + b"a" * 1048577, b"invalid probe response"),
        (b"HTTP/1.1 200 OK\r\nContent-Length: 1\r\n\r\n\xff", b"invalid probe response"),
        (b"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n2\r\nok\r\n", b"invalid probe response"),
        (b"nonsense\r\n\r\n", b"invalid probe response"),
    ]
    for reply, message in refused:
        result = probe(reply)
        check(failed_probe(result, message), f"refusal {message}")
        check(CANARY[:11].encode() not in result.stderr, "error body printed")
    started = time.monotonic()
    result = probe(good, delay=8.0)
    check(timed_out(result), "slow reply")
    check(time.monotonic() - started < 9, "probe deadline")

    responder = Responder(good)
    try:
        valid = json.dumps({"host": "127.0.0.1", "port": responder.port}).encode()
        other = f.state / "other"

        def invalid(what):
            result = f.run("serve", "status")
            check(result.returncode == 1 and not result.stdout, what)
            check(result.stderr == b"noko serve: error: server state is missing or invalid\n", what)

        f.record.unlink()
        invalid("absent")
        for data in (b"x" * 16385, b"{", valid + b"{}", b'{"host":"10.0.0.1","port":1}', b'{"host":"127.0.0.1","port":0}'):
            f.private_file(f.record, data)
            invalid("bad bytes")
        f.record.unlink()
        f.private_file(other, valid)
        os.symlink(other, f.record)
        invalid("symlink")
        f.record.unlink()
        os.link(other, f.record)
        invalid("hard link")
        f.record.unlink()
        other.unlink()
        f.private_file(f.record, valid, 0o644)
        invalid("loose mode")
        check(not responder.requests, "invalid state was dialed")
        publish(free_port())
        result = f.run("serve", "status")
        check(result.returncode == 1 and not result.stdout and
              result.stderr == b"noko serve: error: connection to the server failed\n", "stale closed port")
        f.private_file(f.record, valid)
        check(answered(f.run("serve", "status")), "restored record")
    finally:
        responder.close()


UNAVAILABLE = gate("unavailable")
# localweb.API_BODY_MAX
API_BODY_MAX = 2 * 1024 * 1024
# The owner lock wait is two seconds. Anything faster than this never waited.
UNBLOCKED_SECONDS = 1.0


def grant_args(owner, *args):
    return [*args, "--profile-dir", str(owner.root)]


def granted(work, binary):
    # Held for the whole case, so neither released port below can equal it and
    # no ephemeral bind can be given it.
    with reserved_ports(1) as (held,):
        granted_ports(work, binary, held)


def granted_ports(work, binary, held):
    f = Fixture(work, binary, "granted")
    owner = Owner(binary, f.root, f.env)
    port, other = free_ports(2)
    owner.http(configuredPort=port, isEnabled=True)

    def seen(server, configured, enabled=True):
        return bootstrap(server, "default", configured=configured, enabled=enabled, revision=owner.revision)

    with Server(f, *grant_args(owner, "--port", str(port))) as server:
        token = seen(server, port)
        check(seen(server, port) == token, "unchanged read")
        owner.http(configuredPort=other)
        check(seen(server, other) == token, "changed port keeps the listener")
        owner.http(configuredPort=port, isEnabled=False)
        check(seen(server, port, False) == token, "disabled at equal ports")
        owner.http(isEnabled=True)
        check(seen(server, port) == token, "restored")
        owner.stale_http(configuredPort=other)
        seen(server, port)
        probes(f)
        expect(server.get("/healthz"), 200, HEALTH, no_store=False)
        expect(server.get("/overview"), 200, OVERVIEW_EMPTY)
        owner.http(configuredPort=other)
        seen(server, other)
        server.stop()

    with Server(f, *grant_args(owner, "--port", str(other))) as server:
        check(seen(server, other) != token, "csrf survived restart")
        headers = [f"Origin: http://127.0.0.1:{other}", f"X-Noko-CSRF: {token}", "Content-Type: application/json"]
        expect(server.get("/api/v1/x", headers, method="POST"), 403, gate("invalid_csrf"))
        server.stop()

    # A zero request stays a request. The configured number never follows it.
    owner.http(configuredPort=held)
    with Server(f, *grant_args(owner, "--port", "0")) as server:
        check(server.port != held, "ephemeral port differs")
        seen(server, held)
        server.stop()


def unset(work, binary):
    f = Fixture(work, binary, "unset")
    owner = Owner(binary, f.root, f.env)
    owner.adopt()
    with Server(f, *grant_args(owner, "--port", "0")) as server:
        bootstrap(server, "default", configured=DEFAULT_PORT, enabled=False, revision=owner.revision)
        owner.http(isEnabled=True)
        bootstrap(server, "default", configured=DEFAULT_PORT, revision=owner.revision)
        server.stop()


def refused_grants(work, binary):
    f = Fixture(work, binary, "grants")
    owner = Owner(binary, f.root, f.env)
    root = str(owner.root)
    for args in (["--profile-dir"], ["--profile-dir", "relative"], ["--profile-dir", root, "--profile-dir", root],
                 ["status", "--profile-dir", root], ["--profile-dir", root, "status"]):
        result = f.run("serve", *args)
        check(result.returncode == 2 and not result.stdout, f"usage exit {args}")
        check(result.stderr.startswith(b"noko serve: error: ") and root.encode() not in result.stderr,
              f"usage text {args}")

    def refused(args, what):
        result = f.run("serve", "--port", "0", *args)
        check(result.returncode == 1 and not result.stdout, f"{what}: exit {result.returncode}")
        check(result.stderr == b"noko serve: error: cannot validate the configuration grant\n", what)
        check(not f.record.exists(), f"{what}: published")

    refused(["--profile-dir", root], "root without an adopted image")
    owner.adopt()
    refused(["--profile-dir", root, "--profile", "team"], "another active profile")
    refused(["--profile-dir", str(f.root / "absent")], "missing root")
    owner.root.chmod(0o755)
    refused(["--profile-dir", root], "loose root")
    owner.root.chmod(0o700)
    image = owner.root / ".profiles"
    saved = image.read_bytes()
    image.write_bytes(CANARY.encode())
    refused(["--profile-dir", root], "corrupt image")
    check(image.read_bytes() == CANARY.encode(), "a refused grant wrote")
    image.write_bytes(saved)


# Refused before the configuration is read, in the order live_refusals asks.
LOCKED_REPLIES = ((403, gate("invalid_host")), (403, gate("invalid_origin")), (401, gate("invalid_bearer")),
                  (403, gate("invalid_csrf")), (404, API_404), (400, gate("invalid_path")))


def live_refusals(work, binary):
    f = Fixture(work, binary, "live")
    owner = Owner(binary, f.root, f.env)
    port = free_port()
    owner.http(configuredPort=port, isEnabled=True)
    with Server(f, *grant_args(owner, "--port", "0")) as server:
        def healthy():
            return bootstrap(server, "default", configured=port, revision=owner.revision)

        def unavailable():
            expect(server.get("/api/v1/bootstrap"), 503, UNAVAILABLE)
            expect(server.get("/healthz"), 200, HEALTH, no_store=False)

        token = healthy()
        image = owner.root / ".profiles"
        saved = image.read_bytes()
        image.write_bytes(CANARY.encode())
        unavailable()
        image.write_bytes(saved)
        healthy()

        owner.root.chmod(0o755)
        unavailable()
        owner.root.chmod(0o700)
        healthy()

        # An identical copy under the same name is not the pinned root.
        kept = f.root / "kept"
        owner.root.rename(kept)
        unavailable()
        shutil.copytree(kept, owner.root)
        unavailable()
        shutil.rmtree(owner.root)
        kept.rename(owner.root)
        healthy()

        owner.create_profile("team")
        owner.switch_profile("team")
        unavailable()
        owner.switch_profile("default")
        check(healthy() == token, "recovery keeps the listener")

        request = f"GET /api/v1/bootstrap HTTP/1.1\r\nHost: 127.0.0.1:{server.port}\r\n\r\n".encode()
        replies = queued(server.port, request, 3)
        queued_snapshot(replies, bootstrap_document(server.port, token, "default", ("workflows",), port, True,
                                                    owner.revision))

        lock = os.open(owner.root, os.O_RDONLY)
        try:
            fcntl.flock(lock, fcntl.LOCK_EX)
            # Refusals precede configuration reads, so none of them waits.
            own = f"127.0.0.1:{server.port}"
            origin = f"Origin: http://{own}"
            locked = (
                ("/api/v1/bootstrap", [f"Host: {own}"], "GET"),
                ("/api/v1/bootstrap", [origin, origin], "GET"),
                ("/api/v1/bootstrap", ["Authorization: Basic a"], "GET"),
                ("/api/v1/bootstrap", [origin, "Content-Type: application/json"], "POST"),
                ("/api/v1/bootstrap", [], "POST"),
                ("/api/v1/%zz", [], "GET"))
            for (path, headers, method), (status, body) in zip(locked, LOCKED_REPLIES, strict=True):
                started = time.monotonic()
                expect(server.get(path, headers, method=method), status, body)
                check(time.monotonic() - started < UNBLOCKED_SECONDS, f"refusal {status} read the owner")
            # A foreign authority and an oversized announcement are refused the same way.
            for options, status, code in (
                    ({"host": f"127.0.0.1:{server.port + 1}"}, 403, "invalid_host"),
                    ({"host": "example.test"}, 403, "invalid_host"),
                    ({"length": API_BODY_MAX + 1}, 413, "body_too_large")):
                started = time.monotonic()
                expect(server.get("/api/v1/bootstrap", **options), status, gate(code))
                check(time.monotonic() - started < UNBLOCKED_SECONDS, f"refusal {code} read the owner")
            with socket.create_connection(("127.0.0.1", server.port), timeout=30) as waiting:
                started = time.monotonic()
                waiting.sendall(request)
                expect(server.get("/healthz"), 200, HEALTH, no_store=False)
                check(time.monotonic() - started < UNBLOCKED_SECONDS, "the listener waited for the owner")
                expect(parse(read_all(waiting)), 503, UNAVAILABLE)
                check(time.monotonic() - started >= UNBLOCKED_SECONDS, "contention did not reach the owner")
        finally:
            os.close(lock)
        healthy()

        # Shutdown answers a pending read and joins it.
        lock = os.open(owner.root, os.O_RDONLY)
        try:
            fcntl.flock(lock, fcntl.LOCK_EX)
            with socket.create_connection(("127.0.0.1", server.port), timeout=30) as waiting:
                waiting.sendall(request)
                time.sleep(0.3)
                server.process.send_signal(signal.SIGTERM)
                expect(parse(read_all(waiting)), 503, gate("Server stopping"))
            out, err = server.process.communicate(timeout=PROCESS_LIMIT)
            check(server.process.returncode == 0 and out == b"" and err == b"", "exit with a pending read")
        finally:
            os.close(lock)
    check(not f.record.exists(), "record left behind")


# The editor mount over a project whose sources folder is empty, so `demo` is
# absent: (status, body) of each request.
EDITOR_REPLIES = {
    "unmounted": (404, API_404),
    "read": (404, gate("not_found")),
    "denied": (403, gate("write_denied")),
    "launch": (404, gate("not_found")),
}


def routed(name, response):
    expect(response, *EDITOR_REPLIES[name])


def mounts(work, binary):
    f = Fixture(work, binary, "mounts")
    projects = f.root / "projects"
    f.private_dir(projects)
    f.private_dir(projects / "default")
    f.private_dir(projects / "default" / "sources")
    mount = ["--port", "0", "--profile", "default", "--editor-root", str(projects)]
    body = json.dumps({"sourceId": "demo", "expectedRevision": "0" * 64}).encode()
    launch = "/api/v1/workflow-editor/launches"

    def headers(server, token):
        return [f"Origin: http://127.0.0.1:{server.port}", f"X-Noko-CSRF: {token}", "X-Noko-Profile: default",
                "Content-Type: application/json"]

    with Server(f, "--port", "0") as server:
        token = bootstrap(server, "default")
        routed("unmounted", server.get(launch, headers(server, token), method="POST", body=body))
        server.stop()
    with Server(f, *mount) as server:
        token = bootstrap(server, "default", ("workflows", "workflow-editor"))
        routed("denied", server.get(launch, headers(server, token), method="POST", body=body))
        view = json.dumps({"sourceId": "demo", "view": "source"}).encode()
        routed("read", server.get("/api/v1/workflow-editor/definition", headers(server, token), method="POST",
                                  body=view))
        server.stop()
    with Server(f, *mount, "--editor-write") as server:
        token = bootstrap(server, "default", ("workflows", "workflow-editor", "workflow-editor-write"))
        routed("launch", server.get(launch, headers(server, token), method="POST", body=body))
        server.stop()


def main(argv):
    if len(argv) < 3:
        sys.exit("usage: cli.py WORK NOKO...")
    work = Path(argv[1]).resolve(strict=True)
    harness_controls.check_harness(sys.modules[__name__], work)
    print("ok harness controls", flush=True)
    for binary in argv[2:]:
        binary = Path(binary).resolve(strict=True)
        for case in (arguments, lifecycle, unsafe_startup, client, granted, unset, refused_grants, live_refusals,
                     mounts):
            case(work, binary)
            print(f"ok {binary.parent.name} {case.__name__}", flush=True)


if __name__ == "__main__":
    main(sys.argv)
