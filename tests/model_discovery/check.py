#!/usr/bin/env python3
"""Model discovery through the real CLI (design section 11, cases 1 to 9).

    check.py WORK DEBUG_NOKO SPEED_NOKO TIMING_NOKO

Every run has a synthetic private HOME. Lists come from a loopback server and a
fake `codex`, providers are recording fakes, and every model name is invented.
TIMING_NOKO is built with -define:MODELFETCH_TIME_DIVISOR=20 and only serves
the stalled and trickled cases. Expected bytes are computed here, with this
file's own models.conf renderer.
"""

from __future__ import annotations

import contextlib
import errno
import fcntl
import io
import json
import os
import pathlib
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
from peer import lost_peer  # noqa: E402

HERE = pathlib.Path(__file__).resolve().parent
ROOT = HERE.parents[1]

ROUTES = ("claude-code", "codex", "cursor", "cursor-acp", "kiro-acp", "muse-acp", "opencode-acp", "pi-rpc",
          "antigravity", "openai", "anthropic", "gemini", "openrouter", "cursor-api")
TOKEN = "loopback-fixture-token"
# Every owned launcher or writer is stopped after this long.
OWNED_LIMIT = 1800.0
# Writers of one round that may run at once.
WRITERS_AT_ONCE = 2
# Bytes of a failed writer's standard error that are reported.
DIAGNOSTIC_LIMIT = 4096
# The loopback server: bytes of one request head and of one whole request,
# requests served at once, the total time to read one, and the time all workers
# together get to end.
HEAD_LIMIT = 65536
REQUEST_LIMIT = 1 << 20
WORKERS_AT_ONCE = 16
REQUEST_SECONDS = 10.0
STOP_SECONDS = 60.0
# What one server keeps: connections it records (the seed and twenty refreshes
# of one server stay below it), request bytes of all of them, and errors.
CONNECTIONS_LIMIT = 64
CAPTURE_LIMIT = 4 << 20
FAILURES_LIMIT = 8


def check(condition, message):
    if not condition:
        raise SystemExit(f"FAIL: {message}")


def render(revision, routes):
    """The canonical models.conf bytes of {route: {user, default, previous, source, fetched, models}}."""
    out = ["format=noko-models-1", f"revision={revision}"]
    for route in ROUTES:
        entry = routes.get(route)
        if not entry:
            continue
        out.append(f"route={route}")
        if entry.get("user"):
            out.append(f"user={entry['user']}")
        if entry.get("source"):
            for key in ("default", "previous"):
                if entry.get(key):
                    out.append(f"{key}={entry[key]}")
            out.append(f"source={entry['source']}")
            out.append(f"fetched={entry['fetched']}")
            out += [f"model={name}" for name in entry["models"]]
    return ("\n".join(out) + "\n").encode()


class Home:
    count = 0

    def __init__(self, work):
        Home.count += 1
        self.path = work / f"home{Home.count:03d}"
        self.path.mkdir(mode=0o700)
        self.file = self.path / ".noko" / "nokoapp" / "models.conf"

    def env(self, extra=None):
        env = {"PATH": "/usr/bin:/bin", "HOME": str(self.path), "TMPDIR": str(self.path)}
        env.update(extra or {})
        return env

    def write(self, data: bytes):
        for directory in (self.path / ".noko", self.file.parent):
            directory.mkdir(mode=0o700, exist_ok=True)
            directory.chmod(0o700)
        self.file.write_bytes(data)
        self.file.chmod(0o600)

    def state(self):
        """Identity and bytes of the file, to show that nothing was published."""
        if not self.file.exists():
            return None
        info = self.file.stat()
        return info.st_ino, info.st_mtime_ns, self.file.read_bytes()


def run(binary, home, *args, extra=None, stdin=b"", pass_fds=(), timeout=OWNED_LIMIT, cwd=None):
    return subprocess.run([binary, *args], env=home.env(extra), input=stdin, capture_output=True,
                          timeout=timeout, pass_fds=pass_fds, cwd=cwd or str(home.path))


def framing(head: bytes):
    """(request line, headers, body length) of a complete head, or a refusal text.

    The length is unambiguous: at most one Content-Length of digits and no
    Transfer-Encoding.
    """
    lines = head.decode("latin-1").split("\r\n")
    headers = {}
    lengths = []
    for line in lines[1:]:
        name, colon, value = line.partition(":")
        if not colon or not name or name != name.strip():
            return "malformed header"
        name, value = name.lower(), value.strip()
        if name == "transfer-encoding":
            return "transfer encoding"
        if name == "content-length":
            lengths.append(value)
        headers[name] = value
    if len(lengths) > 1 or any(not (v.isascii() and v.isdigit()) or len(v) > 7 for v in lengths):
        return "invalid length"
    return lines[0], headers, int(lengths[0]) if lengths else 0


def read_request(conn, capture, seconds, clock=time.monotonic):
    """The one complete request of `conn`, or the text of why there is none.

    Every received byte goes to `capture` as it arrives, also of a request that
    is refused. `capture` returns False to refuse the connection.
    """
    deadline = clock() + seconds
    data = b""
    parsed = None
    while True:
        if parsed is None:
            head, end, body = data.partition(b"\r\n\r\n")
            # Without the terminator, its first bytes may already be here.
            partial = 0 if end else next(n for n in (3, 2, 1, 0) if data.endswith(b"\r\n\r\n"[:n]))
            if len(head) - partial > HEAD_LIMIT:
                return "oversize"
            if end:
                parsed = framing(head)
                if isinstance(parsed, str):
                    return parsed
                if len(head) + 4 + parsed[2] > REQUEST_LIMIT:
                    return "oversize"
        if parsed is not None:
            line, headers, length = parsed
            body = data.partition(b"\r\n\r\n")[2]
            if len(body) > length:
                return "bytes after the body"
            if len(body) == length:
                return {"line": line, "headers": headers, "body": body}
        remaining = deadline - clock()
        if remaining <= 0:
            return "deadline"
        try:
            conn.settimeout(remaining)
            piece = conn.recv(65536)
        except OSError as error:
            if not lost_peer(error):
                raise
            return "deadline" if isinstance(error, TimeoutError) else "client lost"
        if not piece:
            return "end of stream"
        if capture(piece) is False:
            return "capture limit"
        data += piece


class Server:
    """A raw loopback HTTP server: `answer(conn, request)` writes whatever it likes.

    Only a complete request is answered. `streams` holds every byte received,
    one ordered capture for each connection, and `refused` why a connection got
    no answer. A lost client is expected; any other error of a worker, and a
    connection or byte past the server's limits, fails `close`.
    """

    def __init__(self, answer, seconds=REQUEST_SECONDS, records=CONNECTIONS_LIMIT, room=CAPTURE_LIMIT):
        self.answer = answer
        self.seconds = seconds
        self.records = records
        self.room = room
        self.requests = []
        self.refused = []
        self.failures = []
        self.streams = []
        self.kept = 0
        self.lock = threading.Lock()
        self.slots = threading.BoundedSemaphore(WORKERS_AT_ONCE)
        self.connections = 0
        self.listener = socket.socket()
        self.listener.bind(("127.0.0.1", 0))
        self.listener.listen(16)
        self.listener.settimeout(0.05)
        self.port = self.listener.getsockname()[1]
        self.stopping = threading.Event()
        self.threads = []
        self.thread = threading.Thread(target=self.serve)
        self.thread.start()

    def fail(self, error):
        """Latch an error for `close`; only the first few are kept, as text."""
        with self.lock:
            if len(self.failures) < FAILURES_LIMIT:
                self.failures.append(repr(error)[:DIAGNOSTIC_LIMIT])

    def admit(self, conn):
        """The capture of a new connection, or None with `conn` closed."""
        with self.lock:
            self.connections += 1
            stream = bytearray() if len(self.streams) < self.records else None
            if stream is not None:
                self.streams.append(stream)
        if stream is None:
            self.fail(RuntimeError("connection limit"))
            conn.close()
        return stream

    def serve(self):
        try:
            while not self.stopping.is_set():
                try:
                    conn, _ = self.listener.accept()
                except TimeoutError:
                    continue
                stream = self.admit(conn)
                if stream is None:
                    continue
                if not self.slots.acquire(blocking=False):
                    self.fail(RuntimeError("too many connections at once"))
                    conn.close()
                    continue
                worker = threading.Thread(target=self.work, args=(conn, stream))
                try:
                    worker.start()
                except BaseException:
                    self.slots.release()
                    conn.close()
                    raise
                self.threads.append(worker)
        except BaseException as error:
            self.fail(error)

    def work(self, conn, stream):
        try:
            self.handle(conn, stream)
        finally:
            self.slots.release()

    def capture(self, stream, piece):
        """Keep `piece` if the server still has room for it."""
        with self.lock:
            fits = len(piece) <= self.room - self.kept
            if fits:
                self.kept += len(piece)
                stream += piece
        if not fits:
            self.fail(RuntimeError("capture limit"))
        return fits

    def handle(self, conn, stream=None):
        if stream is None:
            stream = self.admit(conn)
            if stream is None:
                return
        try:
            with conn:
                request = read_request(conn, lambda piece: self.capture(stream, piece), self.seconds)
                if isinstance(request, str):
                    self.refused.append(request)
                    return
                self.requests.append(request)
                try:
                    conn.settimeout(self.seconds)
                    self.answer(conn, request)
                except OSError as error:
                    # The client went away, or did not read in time.
                    if not lost_peer(error):
                        raise
        except BaseException as error:
            self.fail(error)

    def close(self):
        """Stop and join every thread; a survivor or a latched error fails."""
        self.stopping.set()
        deadline = time.monotonic() + STOP_SECONDS
        self.thread.join(STOP_SECONDS)
        for worker in self.threads:
            worker.join(max(0.0, deadline - time.monotonic()))
        self.listener.close()
        alive = sum(t.is_alive() for t in (self.thread, *self.threads))
        check(alive == 0, f"loopback server: {alive} threads did not stop")
        check(not self.failures, f"loopback server: {self.failures!r}")


class ScriptedConn:
    """A connection that serves `pieces` and then ends; each read costs `cost`.

    A callable piece runs when it is reached, which orders two connections.
    """

    def __init__(self, pieces, clock=None, cost=0.0, error=None, send_error=None):
        self.pieces, self.clock, self.cost, self.error = list(pieces), clock, cost, error
        self.send_error = send_error
        self.sent = b""
        self.closed = False

    def __enter__(self):
        return self

    def __exit__(self, *_):
        self.close()

    def close(self):
        self.closed = True

    def settimeout(self, seconds):
        check(seconds > 0, "a read without a deadline")

    def recv(self, size):
        if self.clock is not None:
            self.clock.now += self.cost
        while self.pieces and callable(self.pieces[0]):
            self.pieces.pop(0)()
        if not self.pieces:
            if self.error is not None:
                raise self.error
            return b""
        return self.pieces.pop(0)

    def sendall(self, data):
        if self.send_error is not None:
            raise self.send_error
        self.sent += data


def privacy_leaks(server, done, words):
    """The words that left the process, on one connection or one standard stream."""
    streams = [*server.streams, done.stdout, done.stderr]
    return [word for word in words if any(word in stream for stream in streams)]


def closing(server):
    """The text of the failure that closing `server` raises, or None."""
    try:
        server.close()
    except SystemExit as error:
        return str(error)
    return None


def while_served(server, talk):
    """`talk(port)` against `server`, which is closed on every path."""
    try:
        return talk(server.port)
    finally:
        server.close()


def server_controls():
    """The loopback server's refusals, its capture, its limits and its shutdown."""
    head = b"POST /x HTTP/1.1\r\nContent-Length: "
    split = [b"POST /x HTTP/1.1\r\nContent-", b"Length: 10\r\n\r", b"\nabc-", b"canary"]
    start = b"GET /x HTTP/1.1\r\nX: "
    widest = start + b"a" * (HEAD_LIMIT - len(start))
    rows = (
        ("end of stream", [b"GET /x HTTP/1.1\r\nHost: a\r\n"], "end of stream"),
        ("short body", [head + b"5\r\n\r\nab"], "end of stream"),
        ("invalid length", [head + b"-1\r\n\r\n"], "invalid length"),
        ("two lengths", [head + b"0\r\nContent-Length: 0\r\n\r\n"], "invalid length"),
        ("chunked", [b"POST /x HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n"], "transfer encoding"),
        ("oversize body", [head + str(REQUEST_LIMIT).encode() + b"\r\n\r\n"], "oversize"),
        ("oversize head", [b"GET /x HTTP/1.1\r\nX: " + b"a" * HEAD_LIMIT], "oversize"),
        ("head over by one, then ended", [widest, b"a\r\n\r\n"], "oversize"),
        ("widest head", [widest, b"\r\n", b"\r\n"], None),
        ("extra bytes", [head + b"1\r\n\r\nab"], "bytes after the body"),
        ("split", split, None),
    )
    for name, pieces, refusal in rows:
        server = Server(lambda conn, request: conn.sendall(b"answer"))
        conn = ScriptedConn(pieces)
        try:
            server.handle(conn)
        finally:
            server.close()
        check(conn.closed, f"server control {name}: left open")
        check(server.streams == [b"".join(pieces)], f"server control {name}: captured {len(server.streams)} streams")
        check(server.refused == ([refusal] if refusal else []), f"server control {name}: {server.refused}")
        check(conn.sent == (b"" if refusal else b"answer"), f"server control {name}: sent {conn.sent!r}")
        check(len(server.requests) == (0 if refusal else 1), f"server control {name}: {len(server.requests)} requests")
        if name == "split":
            done = subprocess.CompletedProcess([], 0, b"", b"")
            check(server.requests[0]["body"] == b"abc-canary", f"server control {name}: {server.requests[0]['body']!r}")
            check(privacy_leaks(server, done, (b"canary", b"absent")) == [b"canary"], "server control: the canary was not seen")

    # A word is found within one connection, also when another one's bytes
    # arrive between its halves, and never across two.
    silent = subprocess.CompletedProcess([], 0, b"", b"")
    for name, first, second, want in (("within one", [b"can", None, b"ary"], [b"zzz"], [b"canary"]),
                                      ("across two", [b"can", None], [b"ary"], [])):
        server = Server(reply(b"{}"))
        other = ScriptedConn(second)
        conn = ScriptedConn([(lambda: server.handle(other)) if piece is None else piece for piece in first])
        try:
            server.handle(conn)
        finally:
            server.close()
        check(server.refused == ["end of stream"] * 2, f"server control {name}: {server.refused}")
        leaked = privacy_leaks(server, silent, (b"canary",))
        check(leaked == want, f"server control {name}: {leaked!r}")

    # Both limits close the connection and fail the shutdown.
    server = Server(reply(b"{}"), records=2)
    conns = [ScriptedConn([]) for _ in range(FAILURES_LIMIT * 3)]
    for conn in conns:
        server.handle(conn)
    failure = closing(server)
    check(failure is not None and "connection limit" in failure, f"server control records: {failure!r}")
    check(len(server.streams) == 2 and len(server.refused) == 2 and len(server.failures) == FAILURES_LIMIT
          and server.connections == len(conns) and all(conn.closed for conn in conns),
          f"server control records: {len(server.streams)} streams, {len(server.failures)} failures")
    server = Server(reply(b"{}"), room=8)
    conns = [ScriptedConn([b"abcd", b"efgh", b"i"]), ScriptedConn([b"j"])]
    for conn in conns:
        server.handle(conn)
    failure = closing(server)
    check(failure is not None and "capture limit" in failure, f"server control room: {failure!r}")
    check(server.streams == [b"abcdefgh", b""] and server.refused == ["capture limit"] * 2
          and all(conn.closed for conn in conns), f"server control room: {server.streams} {server.refused}")

    # A trickle ends at the total deadline, however short each wait is.
    clock = FakeClock()
    conn = ScriptedConn([b"G"] * 100, clock, cost=1.0)
    captured = bytearray()
    outcome = read_request(conn, captured.extend, 10.0, clock)
    check(outcome == "deadline" and len(captured) == 10, f"server control trickle: {outcome} {len(captured)}")

    # An unexpected error of a read or an answer fails the close; a lost client
    # does not.
    request = [b"GET /x HTTP/1.1\r\n\r\n"]
    for name, conn, fails in (
        ("receive EIO", ScriptedConn([], error=OSError(errno.EIO, "receive")), True),
        ("answer EIO", ScriptedConn(request, send_error=OSError(errno.EIO, "answer")), True),
        ("broken", ScriptedConn([], error=ValueError("broken")), True),
        ("receive reset", ScriptedConn([], error=ConnectionResetError()), False),
        ("answer broken pipe", ScriptedConn(request, send_error=BrokenPipeError()), False),
    ):
        server = Server(reply(b"{}"))
        server.handle(conn)
        failure = closing(server)
        check((failure is not None) == fails and conn.closed, f"server control {name}: {failure!r}")
        check(not fails or ("broken" if name == "broken" else name.split()[0]) in failure,
              f"server control {name}: the wrong failure {failure!r}")

    # A real connection: the worker is joined and nothing is left listening, also
    # when the client fails.
    def ask(port):
        with socket.create_connection(("127.0.0.1", port), timeout=OWNED_LIMIT) as client:
            client.sendall(request[0])
            answered = b""
            while piece := client.recv(4096):
                answered += piece
        return answered

    def break_off(port):
        with socket.create_connection(("127.0.0.1", port), timeout=OWNED_LIMIT) as client:
            client.sendall(b"GET")
            raise RuntimeError("client failed")

    for name, talk in (("live", ask), ("client failure", break_off)):
        server = Server(reply(b"{}"))
        answered, failure = b"", None
        try:
            answered = while_served(server, talk)
        except RuntimeError as error:
            failure = str(error)
        check(failure == (None if talk is ask else "client failed"), f"server control {name}: {failure!r}")
        check(talk is not ask or answered.startswith(b"HTTP/1.1 200 OK") and server.connections == 1,
              f"server control {name}: {answered!r}")
        check(server.listener.fileno() == -1 and not any(t.is_alive() for t in (server.thread, *server.threads)),
              f"server control {name}: a listener or worker survives")


def reply(body, status="200 OK", kind="application/json", extra="", length=None):
    def answer(conn, _request):
        head = f"HTTP/1.1 {status}\r\nContent-Type: {kind}\r\nConnection: close\r\n{extra}"
        head += f"Content-Length: {len(body) if length is None else length}\r\n\r\n"
        conn.sendall(head.encode() + body)
    return answer


def data_list(*names):
    return json.dumps({"data": [{"id": n} for n in names], "has_more": False}).encode()


# source -> (route, request line, provider headers, body, listed names)
SOURCES = {
    "anthropic-models-api": ("anthropic", "GET /v1/models?limit=1000 HTTP/1.1",
                             {"authorization": f"Bearer {TOKEN}", "anthropic-version": "2026-10-21"},
                             data_list("fake-a1", "vend/fake@1:free[x]"), ["fake-a1", "vend/fake@1:free[x]"]),
    "openai-models-api": ("openai", "GET /v1/models HTTP/1.1", {"authorization": f"Bearer {TOKEN}"},
                          data_list("fake-o1", "fake-o2"), ["fake-o1", "fake-o2"]),
    "gemini-models-api": ("gemini", "GET /v1beta/models?pageSize=1000 HTTP/1.1", {"x-goog-api-key": TOKEN},
                          b'{"models":[{"name":"models/fake-g1"}]}', ["fake-g1"]),
    "openrouter-models-api": ("openrouter", "GET /api/v1/models HTTP/1.1", {},
                              data_list("vend/fake-r1"), ["vend/fake-r1"]),
    "models-dev": ("claude-code", "GET /api.json HTTP/1.1", {},
                   json.dumps({"anthropic": {"models": {"fake-d1": {}, "fake-d2": {}}},
                               "other": {"models": {"nope": {}}}}).encode(), ["fake-d1", "fake-d2"]),
}


def refresh(binary, home, route, source, port, **kw):
    return run(binary, home, "model", "refresh", "--route", route, "--source", source,
               "--test-loopback", str(port), **kw)


def case_success(binary, work):
    for source, (route, line, headers, body, names) in SOURCES.items():
        home = Home(work)
        server = Server(reply(body))
        before = int(time.time())
        try:
            done = refresh(binary, home, route, source, server.port)
        finally:
            server.close()
        check(done.returncode == 0, f"{source}: exit {done.returncode} {done.stderr!r}")
        check(len(server.requests) == 1, f"{source}: {len(server.requests)} requests")
        request = server.requests[0]
        check(request["line"] == line, f"{source}: request line {request['line']!r}")
        want = {"host": f"127.0.0.1:{server.port}", "accept": "application/json", "user-agent": "noko", "connection": "close", **headers}
        got = dict(request["headers"])
        check(got.pop("content-length", "0") == "0" and got == want, f"{source}: headers {request['headers']}")
        data = home.file.read_bytes()
        fetched = next(int(row[8:]) for row in data.decode().splitlines() if row.startswith("fetched="))
        check(before <= fetched <= int(time.time()), f"{source}: fetch time {fetched}")
        expected = render(1, {route: {"source": "test-loopback", "fetched": fetched, "models": names}})
        check(data == expected, f"{source}: file {data!r}")
        hint = f"set a default with: noko model default set --route {route} MODEL\n"
        check(done.stdout.decode() == f"route: {route}\nsource: test-loopback\nmodels: {len(names)}\n"
              f"default: none\nprevious: none\nrevision: 1\n{hint}", f"{source}: output {done.stdout!r}")
    print("case 1: each HTTP source sends the fixed request and publishes the expected bytes")


def stalled(conn, _request):
    time.sleep(3)


def trickled(conn, _request):
    conn.sendall(b"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 1000\r\n\r\n")
    for _ in range(40):
        time.sleep(0.2)
        conn.sendall(b" ")


def case_failures(binary, timing, work):
    home = Home(work)
    good = Server(reply(data_list("fake-kept")))
    try:
        check(refresh(binary, home, "openai", "openai-models-api", good.port).returncode == 0, "seed refresh")
    finally:
        good.close()
    check(run(binary, home, "model", "default", "set", "--route", "openai", "fake-user").returncode == 0, "seed user")
    state = home.state()

    second = Server(reply(data_list("fake-evil")))
    closed = socket.socket()
    closed.bind(("127.0.0.1", 0))
    closed_port = closed.getsockname()[1]
    closed.close()
    cases = (
        ("401", reply(b"{}", "401 Unauthorized"), "status", binary),
        ("429", reply(b"{}", "429 Too Many Requests"), "status", binary),
        ("500", reply(b"{}", "500 Internal Server Error"), "status", binary),
        ("stalled head", stalled, "timeout", timing),
        ("trickled body", trickled, "timeout", timing),
        ("short body", reply(b'{"data":[', length=100), "truncated", binary),
        ("oversized body", reply(b"", length=5 * 1024 * 1024), "too_large", binary),
        ("redirect", reply(b"", "302 Found", extra=f"Location: http://127.0.0.1:{second.port}/v1/models\r\n"), "redirect", binary),
        ("content type", reply(data_list("fake"), kind="text/html"), "content_type", binary),
        ("encoding", reply(data_list("fake"), extra="Content-Encoding: gzip\r\n"), "malformed", binary),
        ("empty list", reply(data_list()), "empty", binary),
        ("malformed", reply(b'{"data":[}'), "malformed", binary),
        ("has_more", reply(b'{"data":[{"id":"fake"}],"has_more":true}'), "partial", binary),
        ("bad model", reply(data_list("fake", "bad name")), "bad_model", binary),
        ("closed port", None, "connect", binary),
    )
    try:
        for label, answer, reason, program in cases:
            server = None if answer is None else Server(answer)
            try:
                done = refresh(program, home, "openai", "openai-models-api", closed_port if server is None else server.port)
            finally:
                if server is not None:
                    server.close()
            check(done.returncode == 1 and done.stdout == b"", f"{label}: exit {done.returncode} {done.stdout!r}")
            check(done.stderr.decode() == f"noko: error: model: refresh openai: {reason}\n", f"{label}: {done.stderr!r}")
            check(home.state() == state, f"{label}: the file changed")
            shown = run(binary, home, "model", "default", "show", "--route", "openai")
            check(shown.returncode == 0 and b"model=fake-user origin=user" in shown.stdout, f"{label}: show {shown.stdout!r}")
        check(second.connections == 0, "the redirect target was contacted")
    finally:
        second.close()
    check(b"MODELFETCH" not in pathlib.Path(binary).read_bytes(), "the production binary names the timing define")
    print(f"case 2: {len(cases)} failures report their reason and leave the file untouched")


def key_file(work, name, data: bytes, mode=0o600):
    path = work / name
    path.write_bytes(data)
    path.chmod(mode)
    return path


def case_privacy(binary, work):
    home = Home(work)
    home.write(render(3, {"openrouter": {"user": "canary-stored-model"}}))
    trap = Server(reply(b"{}"))
    canaries = {
        "USER": "canary-user", "LOGNAME": "canary-user", "HOSTNAME": "canary-host",
        "OPENAI_API_KEY": "canary-openai-key", "ANTHROPIC_API_KEY": "canary-anthropic-key",
        "http_proxy": f"http://127.0.0.1:{trap.port}", "https_proxy": f"http://127.0.0.1:{trap.port}",
        "HTTP_PROXY": f"http://127.0.0.1:{trap.port}", "ALL_PROXY": f"http://127.0.0.1:{trap.port}",
    }
    cwd = work / "canary-cwd"
    cwd.mkdir()
    try:
        for source, (route, _, _, body, _) in SOURCES.items():
            server = Server(reply(body))
            try:
                done = refresh(binary, home, route, source, server.port, extra=canaries, cwd=str(cwd))
            finally:
                server.close()
            check(done.returncode == 0, f"privacy {source}: {done.stderr!r}")
            leaked = privacy_leaks(server, done, (b"canary", str(home.path).encode()))
            check(not leaked, f"privacy {source}: {leaked!r} left the process")
        check(trap.connections == 0, "a proxy variable was used")

        # A key never reaches a keyless source: refused before any connection.
        server = Server(reply(data_list("fake")))
        try:
            with key_file(work, "key", b"canary-secret-key\n").open("rb") as key:
                done = run(binary, home, "model", "refresh", "--route", "openrouter",
                           "--credential-fd", str(key.fileno()), pass_fds=(key.fileno(),))
            check(done.returncode == 2 and b"canary" not in done.stderr, f"keyless with key: {done.returncode} {done.stderr!r}")
            with key_file(work, "key2", b"canary-secret-key\n").open("rb") as key:
                done = run(binary, home, "model", "refresh", "--route", "openai", "--test-loopback", str(server.port),
                           "--credential-fd", str(key.fileno()), pass_fds=(key.fileno(),))
            check(done.returncode == 2, f"loopback with key: {done.returncode} {done.stderr!r}")
            check(server.connections == 0, "a refused command connected")
        finally:
            server.close()

        # A key file others can read, or with control bytes, is refused unread by any server.
        for name, data, mode in (("loose", b"canary-secret-key\n", 0o644), ("ctrl", b"canary\x01key\n", 0o600),
                                 ("empty", b"\n", 0o600), ("long", b"k" * 4097, 0o600)):
            with key_file(work, name, data, mode).open("rb") as key:
                done = run(binary, home, "model", "refresh", "--route", "openai",
                           "--credential-fd", str(key.fileno()), pass_fds=(key.fileno(),))
            check(done.returncode == 1 and done.stderr.endswith(b"refresh openai: credential\n") and b"canary" not in done.stderr,
                  f"key {name}: {done.returncode} {done.stderr!r}")
    finally:
        trap.close()
    print("case 3: nothing about the user or host is sent, proxies are ignored, keys stay with their provider")


FAKE_CODEX = '''#!{python} -I
import json, os, sys, time
scenario = {scenario!r}
record = {record!r}
with open(record, "a") as out:
    out.write(json.dumps({{"argv": sys.argv[1:], "env": sorted(os.environ), "cwd": os.getcwd(),
                          "listing": os.listdir("."), "pid": os.getpid()}}) + "\\n")
def emit(value):
    print(json.dumps(value), flush=True)
page = 0
for line in sys.stdin:
    message = json.loads(line)
    method = message.get("method")
    if method == "initialize":
        emit({{"id": message["id"], "result": {{}}}})
    elif method == "model/list":
        page += 1
        assert message["params"]["limit"] == 200 and message["params"]["includeHidden"] is False
        emit({{"method": "account/updated", "params": {{}}}})
        rows = [{{"model": "fake-c%d" % page, "isDefault": False}}]
        cursor = None
        if scenario == "default":
            rows.append({{"model": "fake-default-1", "isDefault": True}})
        if scenario == "two_defaults":
            rows = [{{"model": "a", "isDefault": True}}, {{"model": "b", "isDefault": True}}]
        if scenario == "two_pages":
            cursor = None if page == 2 else "next"
            assert page == 1 or message["params"]["cursor"] == "next"
        if scenario == "endless":
            cursor = "more%d" % page
        if scenario == "garbage":
            print("not json", flush=True)
            continue
        if scenario == "early_exit":
            sys.exit(3)
        if scenario == "hang":
            time.sleep(30)
        emit({{"id": message["id"], "result": {{"data": rows, "nextCursor": cursor}}}})
'''


def gone(pid):
    for _ in range(100):
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            return True
        time.sleep(0.05)
    return False


def case_codex(binary, timing, work):
    cases = (
        ("default", None, "fake-default-1", ["fake-c1", "fake-default-1"]),
        ("no_default", None, "", ["fake-c1"]),
        ("two_pages", None, "", ["fake-c1", "fake-c2"]),
        ("two_defaults", "malformed", None, None),
        ("endless", "partial", None, None),
        ("garbage", "malformed", None, None),
        ("early_exit", "child", None, None),
        ("hang", "timeout", None, None),
        ("missing", "launch", None, None),
    )
    for scenario, reason, default, names in cases:
        home = Home(work)
        base = home.path
        record = base / "record"
        codex = base / "codex"
        if scenario != "missing":
            codex.write_text(FAKE_CODEX.format(python=sys.executable, scenario=scenario, record=str(record)))
            codex.chmod(0o700)
        done = run(timing if scenario == "hang" else binary, home, "model", "refresh", "--route", "codex",
                   "--authorize-launch", "--codex", str(codex), extra={"CODEX_HOME": str(base), "CANARY_VAR": "x"})
        if reason is None:
            check(done.returncode == 0, f"codex {scenario}: {done.stderr!r}")
            data = home.file.read_bytes()
            fetched = next(int(row[8:]) for row in data.decode().splitlines() if row.startswith("fetched="))
            entry = {"source": "codex-app-server", "fetched": fetched, "models": names, "default": default}
            check(data == render(1, {"codex": entry}), f"codex {scenario}: {data!r}")
        else:
            check(done.returncode == 1 and done.stderr.decode() == f"noko: error: model: refresh codex: {reason}\n",
                  f"codex {scenario}: {done.returncode} {done.stderr!r}")
            check(not home.file.exists(), f"codex {scenario}: a file appeared")
        if scenario == "missing":
            continue
        seen = json.loads(record.read_text().splitlines()[0])
        check(seen["argv"] == ["app-server"], f"codex {scenario}: argv {seen['argv']}")
        extras = {"LC_CTYPE", "__CF_USER_TEXT_ENCODING"}
        check(sorted(set(seen["env"]) - extras) == ["CODEX_HOME", "HOME", "LANG", "PATH", "TMPDIR"],
              f"codex {scenario}: env {seen['env']}")
        check(seen["listing"] == [] and not os.path.exists(seen["cwd"]), f"codex {scenario}: working directory")
        check(gone(seen["pid"]), f"codex {scenario}: the child remains")
    print("case 4: codex listing fakes")


def bounded_round(commands, start, limit=WRITERS_AT_ONCE, seconds=OWNED_LIMIT,
                  clock=time.monotonic, sleep=time.sleep, errors_file=tempfile.TemporaryFile):
    """Run every command with at most `limit` children alive, all under one deadline.

    `start(args, errors)` returns a child whose standard error goes to the file
    `errors`, so no pipe can fill while another child is awaited. A failed
    start, a nonzero exit or the deadline fails the round, after every started
    child is stopped and collected. A reaped child is never signalled.
    """
    deadline = clock() + seconds

    def left():
        remaining = deadline - clock()
        check(remaining > 0, "the writer round outlived its deadline")
        return remaining

    waiting = list(commands)
    active = []
    primary = None
    try:
        while waiting or active:
            while waiting and len(active) < limit:
                left()
                errors = errors_file()
                try:
                    left()
                    active.append((start(waiting.pop(0), errors), errors))
                except BaseException:
                    # The first error stays the round's; the close is tried once.
                    try:
                        errors.close()
                    except BaseException as secondary:
                        print(f"writer round cleanup: {secondary!r}", file=sys.stderr)
                    raise
            for child in list(active):
                proc, errors = child
                if proc.poll() is None:
                    continue
                if proc.returncode != 0:
                    errors.seek(0)
                    check(False, f"exit {proc.returncode}: {errors.read(DIAGNOSTIC_LIMIT)!r}")
                active.remove(child)
                errors.close()
            if active:
                sleep(min(0.01, left()))
        left()
    except BaseException as error:
        primary = error
    failures = collect_round(active, clock() + seconds, clock)
    for failure in failures:
        print(f"writer round cleanup: {failure!r}", file=sys.stderr)
    if primary is not None:
        raise primary
    if failures:
        raise failures[0]


def collect_round(active, deadline, clock):
    """Stop, collect and close every owned child; the errors met on the way."""
    failures = []

    def attempt(step):
        try:
            step()
        except BaseException as error:
            failures.append(error)
            return False
        return True

    def stop(proc):
        if proc.poll() is None:
            proc.kill()

    # Every peer is stopped before any wait; a refused stop is tried once more
    # at once, after a live poll.
    for proc, _ in active:
        if not attempt(lambda: stop(proc)):
            attempt(lambda: stop(proc))
    for index, (proc, errors) in enumerate(active):
        def collect(parts):
            # The children not yet collected share what is left, and the first
            # wait takes half a share: a child that outlives it can still be
            # stopped and reaped before the deadline.
            share = max(0.0, deadline - clock()) / (len(active) - index)
            proc.wait(timeout=share / parts)

        if not attempt(lambda: collect(2)):
            attempt(lambda: stop(proc))
            attempt(lambda: collect(1))
        attempt(errors.close)
    return failures


class FakeClock:
    """Time that moves only when the round sleeps or a child is polled."""

    def __init__(self, jump=0.0):
        self.now, self.jump = 0.0, jump

    def __call__(self):
        return self.now

    def sleep(self, seconds):
        self.now += seconds + self.jump


class FakeChild:
    """A child that exits with `status`, or stays alive when status is None.

    Each entry of `refuse` makes that operation fail once. With a `clock`, a
    wait that times out takes its whole timeout, and a killed child exits
    `tick` seconds after the signal.
    """

    def __init__(self, status, events, refuse=(), on_poll=None, clock=None, tick=0.0):
        self.status, self.events = status, events
        self.refuse, self.on_poll = list(refuse), on_poll
        self.clock, self.tick, self.exit_at = clock, tick, 0.0
        self.returncode = None
        self.collected = False
        self.waits = []

    def _exited(self):
        return self.status is not None and (self.clock is None or self.clock.now >= self.exit_at)

    def _refused(self, name):
        if name in self.refuse:
            self.refuse.remove(name)
            raise OSError(f"refused {name}")

    def poll(self):
        if self.on_poll:
            self.on_poll()
        if self.returncode is None and self._exited():
            self.returncode, self.collected = self.status, True
        return self.returncode

    def kill(self):
        self.events.append("signal after reap" if self.collected else "kill")
        self._refused("kill")
        self.status = -signal.SIGKILL
        if self.clock is not None:
            self.exit_at = self.clock.now + self.tick

    def wait(self, timeout):
        self.waits.append(timeout)
        self._refused("wait")
        if self.clock is not None and self.returncode is None:
            if self.status is None or self.exit_at - self.clock.now > timeout:
                self.clock.now += timeout
                raise subprocess.TimeoutExpired("writer", timeout)
            self.clock.now = max(self.clock.now, self.exit_at)
        if self.status is None:
            raise subprocess.TimeoutExpired("writer", timeout)
        self.returncode, self.collected = self.status, True
        return self.returncode


class FakeErrors:
    """An error file that records its close and can fail it once."""

    def __init__(self, refuse):
        self.refuse, self.closes = refuse, 0

    def seek(self, offset):
        pass

    def read(self, size):
        return b"fake diagnostic"

    def close(self):
        self.closes += 1
        if self.refuse and self.closes == 1:
            raise OSError("refused close")


def round_controls():
    """The round's own failure paths, with fake children and a scripted clock."""
    hang = (None, None, 0)
    # name, what each start does (an exit status, None to hang, "refuse"), and:
    #   seconds  the round's deadline on the fake clock
    #   jump     added to every sleep
    #   late     the child (by index) whose poll moves the clock past the deadline
    #   first    operations the first child refuses, once for each entry
    #   tick     waits cost clock time and a killed child exits this much later
    #   close    the index of the error file that refuses to close
    #   expiring the index of the error file whose creation passes the deadline
    #   primary  the exact failure the round must raise
    #   starts   how many starts are expected, None for any
    rows = (
        ("partial spawn", (None, "refuse", 0), {"starts": 2}),
        ("expiry with two writers", hang, {"seconds": 1.0, "starts": 2}),
        ("expiry during a sleep", (None, 0, 0), {"seconds": 1.0, "jump": 2.0, "starts": 2}),
        ("expiry while collecting", (0, 0, 0), {"seconds": 1.0, "late": 1, "starts": 2}),
        ("expiry at completion", (0, 0), {"seconds": 1.0, "late": 1, "starts": 2}),
        ("nonzero first exit", (1, None, 0), {}),
        ("kill refused", hang, {"seconds": 1.0, "first": ("kill",), "starts": 2}),
        ("wait refused", hang, {"seconds": 1.0, "first": ("wait",), "starts": 2}),
        ("close refused", hang, {"seconds": 1.0, "close": 0, "starts": 2}),
        ("kill refused, late exit", hang, {"seconds": 1.0, "first": ("kill",), "tick": 0.05, "starts": 2}),
        ("kill refused twice, late exit", hang, {"seconds": 1.0, "first": ("kill", "kill"), "tick": 0.05, "starts": 2}),
        ("failed start and close", (None, "refuse"), {"close": 1, "primary": "refused", "starts": 2}),
        ("expiry at a new error file", (None, 0), {"seconds": 1.0, "close": 1, "expiring": 1, "starts": 1,
                                                  "primary": "FAIL: the writer round outlived its deadline"}),
        ("healthy", (0, 0, 0), {"starts": 3}),
    )
    for name, script_, options in rows:
        children, events, alive, files = [], [], [], []
        seconds = options.get("seconds", OWNED_LIMIT)
        clock = FakeClock(options.get("jump", 0.0))

        def expire():
            clock.now = max(clock.now, seconds)

        def errors_file():
            if options.get("expiring") == len(files):
                expire()
            files.append(FakeErrors(options.get("close") == len(files)))
            return files[-1]

        def start(status, _errors):
            alive.append(sum(not child.collected for child in children) + 1)
            if status == "refuse":
                raise OSError("refused")
            refuse = options.get("first", ()) if not children else ()
            on_poll = expire if options.get("late") == len(children) else None
            tick = options.get("tick")
            children.append(FakeChild(status, events, refuse, on_poll, None if tick is None else clock, tick or 0.0))
            return children[-1]

        failure = None
        reported = io.StringIO()
        try:
            with contextlib.redirect_stderr(reported):
                bounded_round(script_, start, seconds=seconds, clock=clock, sleep=clock.sleep, errors_file=errors_file)
        except (SystemExit, OSError) as error:
            failure = str(error)
        check((failure is None) == (name == "healthy"), f"round control {name}: {failure!r}")
        check("primary" in options or not name.startswith("expiry") and "first" not in options and "close" not in options
              or "deadline" in failure, f"round control {name}: the first failure was lost: {failure!r}")
        check(options.get("primary") in (None, failure), f"round control {name}: raised {failure!r}")
        check("close" not in options or "writer round cleanup: OSError('refused close')" in reported.getvalue(),
              f"round control {name}: the close failure was not reported: {reported.getvalue()!r}")
        # Expiry takes `seconds` and the collection at most as long again.
        check("tick" not in options or clock.now <= 2 * seconds + 0.05, f"round control {name}: collected at {clock.now}")
        check(options.get("starts") in (None, len(alive)), f"round control {name}: {len(alive)} starts")
        check(max(alive) <= WRITERS_AT_ONCE, f"round control {name}: {max(alive)} children at once")
        check(all(child.collected for child in children), f"round control {name}: a child was not collected")
        check(all(0 <= t <= seconds for child in children for t in child.waits), f"round control {name}: unbounded wait")
        check(all(file.closes == 1 for file in files), f"round control {name}: {[file.closes for file in files]} closes")
        check("signal after reap" not in events, f"round control {name}: signalled a reaped child")
        check(name != "healthy" or (len(children) == 3 and not events), f"round control {name}: {events}")


def case_user_wins_and_parallel(binary, work):
    home = Home(work)
    server = Server(reply(data_list("fake-list")))
    try:
        check(run(binary, home, "model", "default", "set", "--route", "openai", "fake-user").returncode == 0, "set")
        check(refresh(binary, home, "openai", "openai-models-api", server.port).returncode == 0, "refresh")
        check(b"user=fake-user\n" in home.file.read_bytes(), "the user default did not survive a refresh")
        accepted = 2
        for round_ in range(20):
            commands = (
                ["model", "default", "set", "--route", "openrouter", f"fake-{round_}"],
                ["model", "default", "clear", "--route", "cursor"],
                ["model", "refresh", "--route", "openai", "--source", "openai-models-api", "--test-loopback", str(server.port)],
            )
            # Each round starts another pair first, so every two writers overlap.
            turn = round_ % len(commands)
            bounded_round(commands[turn:] + commands[:turn], lambda args, errors: subprocess.Popen(
                [binary, *args], env=home.env(), stdout=subprocess.DEVNULL, stderr=errors))
            accepted += len(commands)
            data = home.file.read_bytes()
            check(f"revision={accepted}\n".encode() in data, f"parallel round {round_}: revision {data!r}")
            check(b"user=fake-user\n" in data and f"user=fake-{round_}\n".encode() in data, f"lost a user value {data!r}")
            shown = run(binary, home, "model", "default", "show")
            check(shown.returncode == 0, f"parallel round {round_}: file invalid {shown.stderr!r}")
    finally:
        server.close()
    print("case 5: a user default survives refresh and parallel writers lose nothing")


RECORDER = '''#!{python} -I
import json, sys
with open({record!r}, "w") as out:
    out.write(json.dumps(sys.argv[1:]))
sys.exit(3)
'''

OPEN_NAME = "vend/fake@1:free[x]"
# route -> the model for its rule
NAMES = {
    "claude-code": "Fake.model_1:x-2", "codex": "Fake.model_1:x-2", "cursor": "Fake.model_1-2", "pi-rpc": "openrouter/fake:x",
    "antigravity": OPEN_NAME, "cursor-acp": OPEN_NAME, "kiro-acp": OPEN_NAME, "opencode-acp": OPEN_NAME, "muse-acp": OPEN_NAME,
    "openai": OPEN_NAME, "anthropic": OPEN_NAME, "openrouter": OPEN_NAME, "cursor-api": OPEN_NAME, "gemini": "fake-1.0_x",
}
HTTP_BASE = {"openai": "/v1", "anthropic": "/v1", "gemini": "/v1beta", "openrouter": "/api/v1", "cursor-api": "/v0"}
PROTOCOLS = ("pi-rpc", "cursor-acp", "kiro-acp", "opencode-acp", "muse-acp")
FETCHABLE = ("claude-code", "codex", "openai", "anthropic", "gemini", "openrouter")
def agent_workflow(*steps):
    """A literal prompt followed by a chain of agent steps."""
    chain = ["seed", *steps]
    return {
        "format": "noko-local-v1", "id": "t", "entryStepId": "seed",
        "nodes": [{"id": "say", "kind": "literal", "text": "ask"}, {"id": "ag", "kind": "agent"}],
        "steps": [{"id": step, "nodeId": "say" if step == "seed" else "ag"} for step in chain],
        "transitions": [{"fromStepId": a, "target": {"kind": "local", "toStepId": b}} for a, b in zip(chain, chain[1:])],
    }


def private_dir(path):
    path.mkdir(mode=0o700, parents=True)
    path.chmod(0o700)
    return path


def script(path, text):
    path.write_text(text)
    path.chmod(0o700)
    return path


def peer_model(route, observed):
    """The model a protocol peer was given, "" for none, read from its observations."""
    seen = set()
    for row in (json.loads(line) for line in observed.read_text().splitlines()):
        if row.get("name") == "session/set_model":
            seen.add(row["model"])
        if row.get("model_arg"):
            seen.add(row["model_arg"])
        if row.get("name") == "set_model":
            check(row["provider"] == "openrouter", f"{route}: provider {row['provider']}")
            seen.add(row["model"])
        if row.get("kind") == "start" and "--model" in row["argv"]:
            seen.add(row["argv"][row["argv"].index("--model") + 1])
        if row.get("kind") == "opencode_config":
            seen.add(json.loads(row["config"]).get("model", ""))
    check(len(seen) <= 1, f"{route}: two models {seen}")
    return seen.pop() if seen else ""


class Route:
    """One launch of one route in a private tree, and the model it delivered."""

    def __init__(self, work, route):
        self.route = route
        self.home = Home(work)
        self.base = self.home.path

    def launch(self, binary, explicit):
        route, base = self.route, self.base
        for name in ("run", "store"):
            shutil.rmtree(base / name, ignore_errors=True)
        tree = private_dir(base / "run")
        flags = [] if explicit is None else ["--model", explicit]
        if route in ("claude-code", "cursor"):
            record = tree / "argv"
            exe = script(tree / "launcher", RECORDER.format(python=sys.executable, record=str(record)))
            work, home, tmp = (private_dir(tree / n) for n in ("work", "home", "tmp"))
            if route == "claude-code":
                args = ["ai", "run", "--authorize-launch", "--claude", str(exe), "--workdir", str(work), "--home", str(home), *flags]
            else:
                pair = [] if explicit is None else ["--model", explicit, "--grant-model", explicit]
                args = ["ai", "run", "--authorize-launch", "--cursor", str(exe), "--trusted-profile", "--workdir", str(work),
                        "--home", str(home), "--tmp-dir", str(tmp), *pair]
            done = run(binary, self.home, *args, "--", "hello")
            if not record.exists():
                return None, done
            argv = json.loads(record.read_text())
            return (argv[argv.index("--model") + 1] if "--model" in argv else ""), done
        if route in ("codex", "antigravity"):
            record = private_dir(tree / "record")
            role = "codex" if route == "codex" else "agy"
            fake = (ROOT / "tests/launch_profiles/fake_provider.py").read_text().replace("__RECORD__", str(record))
            exe = script(tree / role, f"#!{sys.executable}\n{fake}")
            wd = private_dir(tree / "wd")
            log = record / "launches.log"
            # The fake agy refuses a model it did not offer.
            (record / "offer-agy").write_text(NAMES["antigravity"])
            if route == "codex":
                home = private_dir(wd / "home")
                args = ["ai", "run", "--authorize-launch", "--codex", str(exe), "--trusted-profile", "--workdir", str(wd),
                        "--home", str(home), *flags, "--", "hello"]
            else:
                root = private_dir(tree / "root")
                wf = tree / "wf.json"
                wf.write_text(json.dumps(agent_workflow("a")))
                grant = [] if explicit is None else ["--grant-model", explicit]
                args = ["workflow", "run", "--store", str(private_dir(base / "store")), "--run-id", "1", "--authorize-launch", "--workdir", str(wd), "--default-profile", "agy",
                        "--profile", "agy", str(exe), str(root), *grant, str(wf)]
            done = run(binary, self.home, *args)
            if not log.exists():
                return None, done
            return json.loads(log.read_text().splitlines()[0])["model"], done
        if route in PROTOCOLS:
            child = (ROOT / "tests/protocol_routes/child.py").read_text()
            exe = script(tree / "peer", f"#!{sys.executable} -I\n{child}")
            options = "models" if route in ("cursor-acp", "kiro-acp") else ""
            pathlib.Path(f"{exe}.scenario").write_text(f"ok {options}".strip() + "\n")
            work, scratch = private_dir(tree / "work"), private_dir(tree / "scratch")
            pair = [] if explicit is None else ["--model", explicit, "--grant-model", explicit]
            done = run(binary, self.home, "ai", "run", "--authorize-launch", "--protocol", route, "--grant-launcher", route,
                       "--executable", str(exe), "--workdir", str(work), "--scratch-root", str(scratch), *pair, "--", "hello")
            observed = pathlib.Path(f"{exe}.obs")
            if not observed.exists():
                return None, done
            return peer_model(route, observed), done
        server = Server(reply(b"{}", "500 Internal Server Error"))
        try:
            url = f"http://127.0.0.1:{server.port}{HTTP_BASE[route]}"
            pair = [] if explicit is None else ["--model", explicit, "--grant-model", explicit]
            done = run(binary, self.home, "ai", "run", "--authorize-launch", "--http", route, "--grant-provider", route,
                       "--endpoint", url, "--grant-endpoint", url, "--test-loopback", *pair, "--", "hello")
        finally:
            server.close()
        if not server.requests:
            check(server.connections == 0, f"{route}: a connection without a request")
            return None, done
        request = server.requests[0]
        if route == "gemini":
            return request["line"].split("/models/")[1].split(":streamGenerateContent")[0], done

        def models(node):
            if isinstance(node, dict):
                for key, value in node.items():
                    if key == "model":
                        yield value if isinstance(value, str) else value.get("id")
                    else:
                        yield from models(value)
            elif isinstance(node, list):
                for value in node:
                    yield from models(value)
        found = list(models(json.loads(request["body"])))
        check(len(found) == 1, f"{route}: body {request['body']!r}")
        return found[0], done


def case_passthrough(binary, work):
    checked = 0
    for route in ROUTES:
        name = NAMES[route]
        launcher = Route(work, route)
        sources = [("explicit", name, None), ("user", None, {"user": name})]
        if route in FETCHABLE:
            fetched = {"source": "test-loopback", "fetched": 1, "default": name, "models": [name]}
            sources.append(("fetched", None, fetched))
        for origin, explicit, entry in sources:
            if entry is None:
                # An explicit model wins over a configured one and needs no usable file.
                launcher.home.write(b"corrupt\n")
            else:
                launcher.home.write(render(1, {route: entry}))
            got, done = launcher.launch(binary, explicit)
            check(got == name, f"{route} {origin}: delivered {got!r}, want {name!r}; {done.returncode} {done.stderr[-400:]!r}")
            checked += 1
    print(f"case 6: {checked} launches deliver the exact model bytes")


def case_none(binary, work):
    optional = ("claude-code", "codex")
    for route in ROUTES:
        launcher = Route(work, route)
        got, done = launcher.launch(binary, None)
        if route in optional:
            check(got in ("", None) and done.returncode != 2, f"{route}: without a model {got!r} {done.stderr!r}")
            if route == "claude-code":
                check(got == "", "plain claude must launch without --model")
        else:
            refreshable = route in ("claude-code", "codex", "openai", "anthropic", "gemini", "openrouter")
            hint = f"noko model refresh --route {route} or " if refreshable else ""
            want = (f"noko: error: model: {route} needs a model: pass one, or run {hint}"
                    f"noko model default set --route {route} MODEL\n")
            check(got is None and done.returncode == 2 and done.stderr.decode() == want,
                  f"{route}: {got!r} {done.returncode} {done.stderr!r}")
            stored = launcher.base / "store"
            check(not stored.exists() or not list(stored.iterdir()), f"{route}: a run was recorded")
        # A corrupt file refuses every defaulted launch.
        launcher.home.write(b"corrupt\n")
        got, done = launcher.launch(binary, None)
        check(got is None and done.returncode == 1 and done.stderr == b"noko: error: model: models_config_corrupt\n",
              f"{route} corrupt: {got!r} {done.returncode} {done.stderr!r}")
    print("case 7: no model means no argument or a refusal before any launch")


def held_fake(record, body):
    """`body` as a fake that holds a shared lock on RECORD/alive while it lives.

    The kernel drops the lock on any exit, so the harness learns that the fake
    is gone without signalling a process by a number read from a file.
    """
    return ("import fcntl, os\n"
            f"_alive = os.open({str(record / 'alive')!r}, os.O_RDWR | os.O_CREAT, 0o600)\n"
            "fcntl.flock(_alive, fcntl.LOCK_SH)\n" + body)


def fake_gone(record):
    fd = os.open(record / "alive", os.O_RDWR | os.O_CREAT, 0o600)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        return False
    finally:
        os.close(fd)
    return True


def interrupt_held(first, record, role, confirm=OWNED_LIMIT, release=None):
    """Kill the owned launcher `first` while its fake is held; True if it was.

    Only a live launcher whose fake left the marker and holds the lock is
    interrupted. Otherwise the run is abandoned: the answer is False, which the
    caller treats as a failure. On every path, also after an error in an earlier
    step, the fake is released, the launcher drained and reaped, its pipes
    closed and the fake's exit awaited. The first error is raised.
    """
    marker = record / f"launch-{role}"
    release = release or (lambda: (record / f"release-{role}").write_text(""))
    failures = []
    held = False

    def attempt(step):
        try:
            step()
        except BaseException as error:
            failures.append(error)
            return False
        return True

    def interrupt():
        nonlocal held
        deadline = time.monotonic() + confirm
        while not marker.exists() and first.poll() is None and time.monotonic() < deadline:
            time.sleep(0.02)
        held = marker.exists() and first.poll() is None and not fake_gone(record)
        if held:
            first.send_signal(signal.SIGKILL)

    def stop():
        if first.poll() is None:
            first.kill()

    def await_fake():
        deadline = time.monotonic() + OWNED_LIMIT
        while not fake_gone(record):
            check(time.monotonic() < deadline, "the released fake did not exit")
            time.sleep(0.02)

    attempt(interrupt)
    attempt(release)
    if not held:
        attempt(stop)
    if not attempt(lambda: first.communicate(timeout=OWNED_LIMIT)):
        attempt(stop)
        attempt(lambda: first.wait(timeout=OWNED_LIMIT))
    attempt(first.stdout.close)
    attempt(first.stderr.close)
    attempt(await_fake)
    if failures:
        for failure in failures[1:]:
            print(f"durable cleanup: also failed: {failure!r}", file=sys.stderr)
        raise failures[0]
    return held


# The launcher of the cleanup controls: it starts the fake in its own session,
# as a supervised provider would be, and then stays.
CONTROL_LAUNCHER = """
import subprocess, sys, time
subprocess.Popen([sys.executable, "-I", sys.argv[1]], start_new_session=True,
                 stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
time.sleep(1800)
"""

CONTROL_FAKE = """import time
with open({launch!r}, "w") as out:
    out.write({logged!r})
end = time.monotonic() + {lifetime}
while not os.path.exists({release!r}) and time.monotonic() < end:
    time.sleep(0.02)
if os.path.exists({release!r}):
    open({seen!r}, "w").close()
"""


class RecordedLauncher:
    """An owned launcher that records what is done to it."""

    def __init__(self, proc, refuse_collection):
        self.proc, self.refuse_collection, self.calls = proc, refuse_collection, []
        self.stdout, self.stderr = proc.stdout, proc.stderr

    def poll(self):
        return self.proc.poll()

    def send_signal(self, number):
        self.calls.append("interrupt")
        self.proc.send_signal(number)

    def kill(self):
        self.calls.append("stop")
        self.proc.kill()

    def communicate(self, timeout):
        self.calls.append("collect")
        if self.refuse_collection:
            raise subprocess.TimeoutExpired("launcher", timeout)
        return self.proc.communicate(timeout=timeout)

    def wait(self, timeout):
        self.calls.append("wait")
        return self.proc.wait(timeout=timeout)


def durable_cleanup_controls(work):
    """interrupt_held against stale and partial markers, an early exit and failing steps.

    Every signal the harness sends is recorded. One aimed at anything but the
    owned launcher, such as the logged ID, is recorded and not delivered.
    """
    stale = "1"
    # name, text of the marker, whether a signal is expected to interrupt
    rows = (
        ("stale id", stale, True),
        ("partial marker", "", True),
        ("early exit", "", False),
        ("failed collection", "", True),
        ("failed release", "", True),
        ("unconfirmed hold", "", False),
    )
    for name, logged, interrupts in rows:
        record = private_dir(work / name.replace(" ", "-"))
        fake = record / "fake.py"
        # An unconfirmed hold is a live, locked fake that never leaves the marker.
        up = record / ("up" if name == "unconfirmed hold" else "launch-claude")
        lifetime = 5 if name == "failed release" else 40
        fake.write_text(held_fake(record, CONTROL_FAKE.format(
            launch=str(up), logged=logged, lifetime=lifetime,
            release=str(record / "release-claude"), seen=str(record / "released"))))
        code = "pass" if name == "early exit" else CONTROL_LAUNCHER
        proc = subprocess.Popen([sys.executable, "-I", "-c", code, str(fake)],
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        first = RecordedLauncher(proc, name == "failed collection")
        attempts, foreign = [], []

        def release():
            attempts.append(name)
            if name == "failed release":
                raise OSError("refused release")
            (record / "release-claude").write_text("")

        kill = os.kill

        def recording(pid, number):
            if pid == proc.pid:
                kill(pid, number)
            else:
                foreign.append((pid, number))

        held, failure, confirm = None, None, OWNED_LIMIT
        try:
            if name == "unconfirmed hold":
                deadline = time.monotonic() + OWNED_LIMIT
                while not up.exists():
                    check(proc.poll() is None and time.monotonic() < deadline, f"cleanup control {name}: no fake")
                    time.sleep(0.02)
                confirm = 0.0
            os.kill = recording
            try:
                held = interrupt_held(first, record, "claude", confirm=confirm, release=release)
            except (OSError, subprocess.TimeoutExpired) as error:
                failure = error
            finally:
                os.kill = kill
            closed = proc.stdout.closed and proc.stderr.closed
        finally:
            # Fixture fallback only; the helper must already have done all of it.
            if proc.poll() is None:
                proc.kill()
                proc.wait(timeout=OWNED_LIMIT)
            proc.stdout.close()
            proc.stderr.close()
        want = {"failed collection": subprocess.TimeoutExpired, "failed release": OSError}.get(name)
        check(type(failure) is want if want else failure is None, f"cleanup control {name}: {failure!r}")
        check(want is not None or held == interrupts, f"cleanup control {name}: held={held}")
        check(("interrupt" in first.calls) == interrupts, f"cleanup control {name}: {first.calls}")
        check(("stop" in first.calls) == (name == "unconfirmed hold") or name == "failed collection",
              f"cleanup control {name}: {first.calls}")
        check("collect" in first.calls and ("wait" in first.calls) == (name == "failed collection"),
              f"cleanup control {name}: {first.calls}")
        check(attempts == [name], f"cleanup control {name}: released {len(attempts)} times")
        check(proc.returncode is not None, f"cleanup control {name}: the launcher was not reaped")
        check(closed, f"cleanup control {name}: a pipe was left open")
        check(fake_gone(record), f"cleanup control {name}: the fake survives")
        check(name in ("early exit", "failed release") or (record / "released").exists(),
              f"cleanup control {name}: the fake did not leave on its release")
        check(not foreign, f"cleanup control {name}: signalled {foreign}")


def case_durable(binary, work):
    home = Home(work)
    base = home.path
    old, new = "fake-sealed-1", "fake-sealed-2"
    record, store = private_dir(base / "record"), private_dir(base / "store")
    wd, root = private_dir(base / "wd"), private_dir(base / "root")
    fake = (ROOT / "tests/launch_profiles/fake_provider.py").read_text().replace("__RECORD__", str(record))
    exe = script(base / "claude", f"#!{sys.executable}\n" + held_fake(record, fake))
    wf = base / "wf.json"
    wf.write_text(json.dumps(agent_workflow("a", "b")))
    (record / "hold-claude").write_text("")

    def config(revision, model):
        entry = {"source": "test-loopback", "fetched": 1, "default": model, "models": [model]}
        home.write(render(revision, {"claude-code": entry}))

    ident = ["--store", str(store), "--run-id", "1"]
    grant = ["--authorize-launch", "--workdir", str(wd), "--default-profile", "claude",
             "--profile", "claude", str(exe), str(root)]
    config(1, old)
    first = subprocess.Popen([binary, "workflow", "run", *ident, *grant, str(wf)], env=home.env(),
                             stdout=subprocess.PIPE, stderr=subprocess.PIPE, start_new_session=True)
    check(interrupt_held(first, record, "claude"), f"durable: the fake was never held {first.returncode}")
    config(2, new)
    launches = (record / "launches.log").read_text().splitlines()
    check(len(launches) == 1 and json.loads(launches[0])["model"] == old, f"durable: {launches}")

    other = run(binary, home, "workflow", "resume", *ident, *grant, "--grant-model", new)
    check(other.returncode == 1 and other.stderr == b"noko: workflow resume: denied\n",
          f"durable: a different explicit model {other.returncode} {other.stderr!r}")
    inspect = run(binary, home, "workflow", "model", "inspect", *ident)
    check(inspect.returncode == 0 and old.encode() in inspect.stdout and new.encode() not in inspect.stdout,
          f"durable: inspect {inspect.stdout!r} {inspect.stderr!r}")
    resumed = run(binary, home, "workflow", "resume", *ident, *grant)
    check(b"denied" not in resumed.stderr and b'"ambiguous"' in resumed.stdout,
          f"durable: resume without --grant-model {resumed.returncode} {resumed.stdout[-300:]!r} {resumed.stderr!r}")
    after = (record / "launches.log").read_text().splitlines()
    check(after == launches, "durable: resume launched again")
    inspect = run(binary, home, "workflow", "model", "inspect", *ident)
    check(old.encode() in inspect.stdout and new.encode() not in inspect.stdout, "durable: the sealed model changed")
    print("case 8: a sealed run keeps its model after the default moves")


def case_list(binary, work):
    home = Home(work)
    done = run(binary, home, "model", "list", "--output", "json")
    check(done.returncode == 0 and done.stdout == b'{"models":[]}\n', f"list without config: {done.stdout!r} {done.stderr!r}")
    check(not (home.path / ".noko" / "nokoapp" / "models.conf").exists(), "list wrote a config")
    entry = {"source": "test-loopback", "fetched": 1, "default": "fake-x1", "models": ["fake-x1", "fake-x2"]}
    home.write(render(1, {"codex": entry}))
    done = run(binary, home, "model", "list", "--output", "json")
    check(done.returncode == 0, f"list: {done.stderr!r}")
    rows = {(m["backend"], m["id"]): m["sources"] for m in json.loads(done.stdout)["models"]}
    check(rows == {("codex", "fake-x1"): ["Default", "Reported"], ("codex", "fake-x2"): ["Reported"]}, f"list: {rows}")
    home.write(b"corrupt\n")
    done = run(binary, home, "model", "list")
    check(done.returncode == 1 and done.stderr == b"noko: error: model: models_config_corrupt\n", f"list corrupt: {done.stderr!r}")
    print("case 9: model list shows Default and Reported only from the file")


def main(argv):
    if len(argv) != 4:
        print(__doc__, file=sys.stderr)
        return 2
    work = pathlib.Path(argv[0]).resolve()
    work.mkdir(mode=0o700, parents=True, exist_ok=False)
    debug, speed, timing = [str(pathlib.Path(a).resolve()) if a else "" for a in argv[1:]]
    round_controls()
    server_controls()
    durable_cleanup_controls(private_dir(work / "cleanup"))
    for label, binary in check_modes.given((("debug", debug), ("speed", speed))):
        out = private_dir(work / label)
        print(f"== {label}", flush=True)
        case_success(binary, out)
        case_failures(binary, timing, out)
        case_privacy(binary, out)
        case_codex(binary, timing, out)
        case_user_wins_and_parallel(binary, out)
        case_passthrough(binary, out)
        case_none(binary, out)
        case_durable(binary, out)
        case_list(binary, out)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
