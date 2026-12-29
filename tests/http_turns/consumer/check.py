#!/usr/bin/env python3
"""usage: check.py CONSUMER_BINARY. Denied turns reach no clock, poll or dial."""
import json
import os
import secrets
import select
import socket
import subprocess
import sys
import tempfile
import threading
import time
from contextlib import contextmanager
from http.server import HTTPServer
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from check import TOKEN, request_handler  # noqa: E402

OBSERVER_TIMEOUT = 5


class IntervalServer(HTTPServer):
    def __init__(self, handler):
        self.requests, self.connections = [], 0

        class Handler(request_handler(self, handler, count_in_setup=False)):
            def log_error(self, message, *args):
                # BaseHTTPRequestHandler catches and logs a socket timeout.
                if args and isinstance(args[0], TimeoutError):
                    raise args[0]
                super().log_error(message, *args)

        super().__init__(("127.0.0.1", 0), Handler)
        self.port = self.server_address[1]
        self.socket.setblocking(False)

    def get_request(self):
        connection, address = super().get_request()
        self.connections += 1
        return connection, address

    def serve_interval(self, stop):
        drain_deadline = None
        while True:
            draining = stop.is_set()
            try:
                if draining:
                    if drain_deadline is None:
                        drain_deadline = time.monotonic() + OBSERVER_TIMEOUT
                    if time.monotonic() >= drain_deadline:
                        raise TimeoutError("listener did not drain its queued connections")
                elif not select.select([self.socket], [], [], 0.05)[0]:
                    continue
                connection, address = self.get_request()
            except InterruptedError:
                continue
            except BlockingIOError:
                if draining:
                    return
                continue
            try:
                connection.settimeout(OBSERVER_TIMEOUT)
                self.finish_request(connection, address)
            finally:
                self.shutdown_request(connection)

    @contextmanager
    def interval(self):
        stop = threading.Event()
        errors = []

        def observe():
            try:
                self.serve_interval(stop)
            except Exception as error:
                errors.append(error)

        observer = threading.Thread(target=observe, daemon=False)
        observer.start()
        try:
            yield
        finally:
            # The only client has exited. Even connections still queued now
            # belong to this interval, and the join publishes both counters.
            stop.set()
            observer.join(3 * OBSERVER_TIMEOUT)
            if observer.is_alive():
                # Closing the listener stops further accepts. The active
                # handler can only finish reading the exited client's data
                # or hit its socket timeout. Control gates also time out.
                self.server_close()
                observer.join()
                raise TimeoutError("listener did not finish its serving interval")
            if errors:
                raise errors[0]


def check_observation_intervals():
    class QueuedServer(IntervalServer):
        def serve_interval(self, stop):
            if not stop.wait(OBSERVER_TIMEOUT):
                raise TimeoutError("queued client did not finish")
            super().serve_interval(stop)

    with QueuedServer(lambda h, s: None) as listener:
        for connects in (1, 0, 2):
            before = listener.connections
            with listener.interval():
                for _ in range(connects):
                    with socket.create_connection(listener.server_address, timeout=OBSERVER_TIMEOUT):
                        pass
            delta = listener.connections - before
            assert delta == connects and len(listener.requests) == 0
            if connects == 2:
                assert not (delta == connects <= 1)

    recording = threading.Event()
    sender_closed = threading.Event()

    class GatedRequests(list):
        def append(self, request):
            recording.set()
            if not sender_closed.wait(OBSERVER_TIMEOUT):
                raise TimeoutError("POST sender did not close")
            super().append(request)

    body = "exact 東京 bytes".encode()
    headers = {"connection": "close", "content-length": str(len(body))}
    with IntervalServer(lambda h, s: None) as listener:
        listener.requests = GatedRequests()
        with listener.interval():
            try:
                with socket.create_connection(listener.server_address, timeout=OBSERVER_TIMEOUT) as client:
                    client.sendall(b"POST /interval HTTP/1.1\r\nConnection: close\r\nContent-Length: "
                                   + str(len(body)).encode() + b"\r\n\r\n" + body)
                    assert recording.wait(OBSERVER_TIMEOUT), "listener did not read the POST"
            finally:
                sender_closed.set()
        assert listener.connections == 1 and listener.requests == [("/interval", headers, body)]


def private_env(home):
    env = dict.fromkeys(("HOME", "TMPDIR", "TMP", "TEMP"), home)
    env.update({key: os.environ[key] for key in ("PATH", "ASAN_OPTIONS", "TSAN_OPTIONS") if key in os.environ})
    return env


with tempfile.TemporaryDirectory(dir=os.environ["TMPDIR"], prefix="http-consumer-") as home:
    env = private_env(home)
    result = subprocess.run([sys.argv[1]], capture_output=True, text=True, timeout=30, cwd=home, env=env)
lines = result.stdout.splitlines()
bad = []
if result.returncode or result.stderr or len(lines) != 25:
    bad.append(f"exit {result.returncode} lines {len(lines)} {result.stderr[:200]}")
for line in lines:
    if line.split()[-2:] != ["0", "0"]:
        bad.append(f"effect before denial: {line}")
    if " public " in line:
        if "Capability_Blocked" not in line:
            bad.append(f"public turn not blocked: {line}")
    elif "Authorization_Mismatch" not in line and "Invalid_Driver" not in line:
        bad.append(f"unexpected reason: {line}")
if bad:
    print("\n".join(bad), file=sys.stderr)
    sys.exit(1)
print("http turns consumer ok")
check_observation_intervals()

model = secrets.token_hex(10)
decision_request = {"model": model, "state": "consumer",
                    "questions": {"answer": {"type": "noul", "instructions": "classify"}}}
extraction_request = {"model": model, "state": "a東京😀!abcdef",
                      "fields": {"answer": {"type": "text", "instructions": 'locate "place"'},
                                 "items": {"type": "list", "items": "text"}}}
usage = {"input_tokens": 3, "output_tokens": 1, "cost": 0, "is_byok": False}
decision_response = {"model": model, "answers": {"answer": {"type": "noul", "noul": 0.7}}, "usage": usage}
extraction_response = {"model": model, "answers": {"answer": {"type": "text", "value": "東京", "span": [1, 3]},
                       "items": {"type": "list", "value": ["😀", "elsewhere"], "spans": [[3, 4], None]}}, "usage": usage}


def run_consumer(home, route, port, path, proposal, mode, fail_at=0):
    env = private_env(home)
    command = [sys.argv[1], model, f"http://127.0.0.1:{port}{path}", json.dumps(proposal, ensure_ascii=False),
               mode, route, str(fail_at)]
    child = subprocess.run(command, cwd=home, env=env, capture_output=True, text=True, timeout=10)
    assert child.returncode == 0 and not child.stderr, (
        route, mode, fail_at, child.returncode, child.stderr.replace(TOKEN, "<redacted>"))
    assert child.stdout.count("\n") == 1 and TOKEN not in child.stdout
    return child.stdout


for route, base, suffix, proposal, response in (
    ("decisions", "/api", "/alpha/decisions", decision_request, decision_response),
    ("systemone", "/v1", "/systemone", decision_request, decision_response),
    ("extractions", "/api", "/alpha/extractions", extraction_request, extraction_response),
):
    modes = ("success", "cleanup", "cancel", "expire", "backwards", "revoke", "refused", "truncated", "status")
    if route != "decisions":
        modes += ("transient-clock", "transient-revoke", "send-expiry")
    for mode in modes:
        refused = {**response, "answers": {**response["answers"], "answer": {"type": "refusal"}}}
        payload = json.dumps(refused if mode == "refused" else response, ensure_ascii=False).encode()

        def deliver(h, _):
            status = b"201 Created" if mode == "status" else b"200 OK"
            head = (b"HTTP/1.1 " + status + b"\r\nContent-Type: application/json\r\nConnection: close"
                    + b"\r\nContent-Length: " + str(len(payload)).encode() + b"\r\n\r\n")
            h.connection.sendall(head + (payload[:30] if mode == "truncated" else payload))
            h.close_connection = True

        listener = IntervalServer(deliver)
        try:
            with tempfile.TemporaryDirectory(dir=os.environ["TMPDIR"], prefix="typed-consumer-") as home:
                with listener.interval():
                    stdout = run_consumer(home, route, listener.port, base, proposal, mode)
                posts = int(mode not in ("transient-clock", "transient-revoke", "send-expiry"))
                assert listener.connections == posts and len(listener.requests) == posts
                if mode == "success":
                    assert json.loads(stdout) == response
                else:
                    label, count = stdout.split()
                    assert label == mode and int(count) > 0

                if route != "decisions" and mode in ("success", "refused", "cancel"):
                    if mode == "success":
                        with listener.interval():
                            count = run_consumer(home, route, listener.port, base, proposal, "measure-success").strip()
                        assert listener.connections == 2 and len(listener.requests) == 2
                    for step in range(1, int(count) + 1):
                        dials_before = listener.connections
                        sends_before = len(listener.requests)
                        with listener.interval():
                            observed = run_consumer(home, route, listener.port, base, proposal, mode, step)
                        _, sends, dials = map(int, observed.split())
                        assert listener.connections - dials_before == dials <= 1
                        assert len(listener.requests) - sends_before <= sends <= 1
        finally:
            listener.server_close()
        for target, headers, body in listener.requests:
            assert target == base + suffix and headers["authorization"] == "Bearer " + TOKEN
            assert "typesafe-danger-zone-images" not in headers
            expected_wire = {**proposal, "assets": {}} if route == "systemone" else proposal
            assert json.loads(body) == expected_wire
print("typed decision consumer checked all three routes, single receipts, denial, refusal, truncation, cleanup, stops and allocation failures")
