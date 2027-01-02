"""Owned loopback peers for the submit consumer."""
import contextlib
import ctypes as C
import http.client
import json
import os
import secrets
import signal
import socketserver
import subprocess
import threading

BOUND = 20
RUN = "7"
QUERY = ("mutation Run($input: ExecuteWorkflowInput!, $options: ExecuteWorkflowOptionsInput) "
         "{ executeWorkflow(input: $input, options: $options) { sessionId status exitCode } }")


class BSDInfo(C.Structure):
    _fields_ = [("prefix", C.c_uint32 * 12), ("comm", C.c_char * 16), ("name", C.c_char * 32),
                ("suffix", C.c_uint32 * 6), ("sec", C.c_uint64), ("usec", C.c_uint64)]


def start_time(pid):
    proc_pidinfo = C.CDLL("/usr/lib/libSystem.B.dylib").proc_pidinfo
    proc_pidinfo.argtypes = [C.c_int, C.c_int, C.c_uint64, C.c_void_p, C.c_int]
    info = BSDInfo()
    assert proc_pidinfo(pid, 3, 0, C.byref(info), C.sizeof(info)) == C.sizeof(info), "read process identity"
    assert info.sec and info.usec < 1_000_000 and info.prefix[3] == pid, "Darwin identity layout"
    return info.sec, info.usec


def launch_frame(url, token, pid=None, run=RUN, name="demo", saved=None, start=None):
    pid = pid or os.getpid()
    sec, usec = start or start_time(pid)
    binding = "direct"
    if saved is not None:
        row = saved["entry"]
        binding = " ".join(("saved", row["name"], saved["viewRevision"], row["endpoint"],
                            row["instance"], row["generation"], row["runId"]))
    return f"execute-v1 {name} {url} {pid} {sec} {usec} {run}\n{binding}\n{token}\n".encode()


def payload(run=RUN, status="completed", code=0):
    return {"sessionId": run, "status": status, "exitCode": code}


def json_line(data):
    return (json.dumps(data, separators=(",", ":")) + "\n").encode()


def http_reply(body, status=200, extra=b"", length=None):
    n = len(body) if length is None else length
    return (f"HTTP/1.1 {status} Fixture\r\nContent-Type: application/json\r\n"
            f"Content-Length: {n}\r\nConnection: close\r\n".encode() + extra + b"\r\n" + body)


def result_body(data=None):
    return json_line({"data": {"executeWorkflow": payload() if data is None else data}})


class Peer:
    def __init__(self, respond):
        self.respond = respond
        self.requests = []
        self.connections = 0
        self.errors = []
        owner = self

        class Handler(socketserver.StreamRequestHandler):
            def handle(self):
                owner.connections += 1
                self.request.settimeout(BOUND)
                try:
                    first = self.rfile.readline(4097)
                    if not first:
                        return
                    headers = {}
                    size = len(first)
                    while True:
                        line = self.rfile.readline(4097)
                        size += len(line)
                        assert size <= 4096 and line.endswith(b"\r\n")
                        if line == b"\r\n":
                            break
                        name, sep, value = line[:-2].partition(b": ")
                        assert sep and name.lower() not in headers
                        headers[name.lower()] = value
                    length = int(headers.get(b"content-length", b"0"))
                    assert 0 <= length <= 32768
                    body = self.rfile.read(length)
                    assert len(body) == length
                    owner.requests.append((first, headers, body))
                    reply = owner.respond(first, headers, body)
                    if reply:
                        self.request.sendall(reply)
                except (BrokenPipeError, ConnectionResetError):
                    pass
                except Exception as exc:
                    owner.errors.append(type(exc).__name__)

        self.server = socketserver.TCPServer(("127.0.0.1", 0), Handler)
        self.port = self.server.server_address[1]
        self.url = f"http://127.0.0.1:{self.port}/graphql"
        self.thread = threading.Thread(target=self.server.serve_forever, kwargs={"poll_interval": 0.02})

    def __enter__(self):
        self.thread.start()
        return self

    def __exit__(self, *_):
        self.server.shutdown()
        self.thread.join(BOUND)
        self.server.server_close()
        assert not self.thread.is_alive() and not self.errors, ("loopback peer", self.errors)


def forward(first, headers, body, port):
    method, route, _ = first.decode().split()
    copy = {k.decode(): v.decode() for k, v in headers.items() if k != b"host"}
    with contextlib.closing(http.client.HTTPConnection("127.0.0.1", port, timeout=BOUND)) as conn:
        conn.request(method, route, body or None, copy)
        response = conn.getresponse()
        return response.status, response.read()


class Barrier:
    def __init__(self):
        self.arrived = threading.Event()
        self.release = threading.Event()

    def hold(self):
        self.arrived.set()
        assert self.release.wait(BOUND), "unreleased test barrier"

    def wait(self):
        assert self.arrived.wait(BOUND), "submit missed its intended barrier"


def argv(target, extra=(), name="demo"):
    return ["run", name, *target, "--submit-stdin", *extra]


@contextlib.contextmanager
def child(fixture, args):
    proc = subprocess.Popen([str(fixture.binary), *map(str, args)], cwd=fixture.root, env=fixture.env,
                            pass_fds=getattr(fixture, "fds", ()), stdin=subprocess.PIPE,
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    try:
        yield proc
    finally:
        if proc.poll() is None:
            proc.kill()
        proc.communicate(timeout=BOUND)


def finish(proc, frame=None, token=None):
    out, err = proc.communicate(frame, timeout=BOUND)
    if token:
        assert token.encode() not in (out or b"") and token.encode() not in err, "launch token escaped"
    return proc.returncode, out, err


def run_client(fixture, args, frame=b"", token=None):
    with child(fixture, args) as proc:
        return finish(proc, frame, token)


def give_frame(proc, frame):
    proc.stdin.write(frame)
    proc.stdin.close()
    proc.stdin = None


def request_contract(peer, request, token, variables):
    first, headers, body = request
    want = {b"host": f"127.0.0.1:{peer.port}".encode(), b"content-type": b"application/json",
            b"content-length": str(len(body)).encode(), b"connection": b"close",
            b"authorization": b"Bearer " + token.encode()}
    assert first == b"POST /graphql HTTP/1.1\r\n" and headers == want, "launch framing or credential separation"
    assert json.loads(body) == {"query": QUERY, "variables": variables}, "fixed typed launch request"


def wire_cases(fixture):
    import launch_values.cases as values
    token = secrets.token_hex(32)
    raw = http_reply(result_body())
    with Peer(lambda *_: raw) as peer:
        direct = ["--endpoint", peer.url]
        frame = launch_frame(peer.url, token)
        file = fixture.job / "project" / "submit-vars.json"
        file.write_text('{"p":2,"fromFile":null}')
        file.chmod(0o600)
        opts = ("--output", "json", "--variables", '{"p":1,"nested":[null,{"k":"雪\\n\\"" }]}',
                "--variables-file", file.name, "--var", "p=false", "--var", "fromVar=two words",
                "--entry-step", 'x"\\', "--node-patch", '{"node":{"agentSandbox":"read-only"}}',
                "--max-steps", "+8", "--max-concurrency", "2", "--max-loop-iterations", "3",
                "--disable-default-loop-guard=false", "--default-timeout-ms", "42", "--timeout-ms", "8000")
        got = run_client(fixture, argv(direct, opts), frame, token)
        assert got == (0, json_line(payload()), b""), ("wire success", got)
        assert peer.connections == len(peer.requests) == 1, "one socket and one POST"
        request_contract(peer, peer.requests[0], token, {
            "input": {"workflowName": "demo", "runtimeVariables": {
                "p": False, "nested": [None, {"k": '雪\n"'}], "fromFile": None, "fromVar": "two words"},
                "maxSteps": 8, "maxConcurrency": 2, "maxLoopIterations": 3,
                "nodePatch": {"node": {"agentSandbox": "read-only"}},
                "disableDefaultLoopGuard": False, "defaultTimeoutMs": 42},
            "options": {"entryStep": 'x"\\'},
        })
        before = values.tree(fixture.home)
        with Peer(lambda *_: raw) as other:
            sec, usec = start_time(os.getpid())
            wrong = [
                (argv(direct), frame + b"\n"),
                (argv(direct), b"x" * 4097),
                (argv(direct), (token + "\n").encode()),
                (argv(direct), b"A" * 43 + b"\n" + b"B" * 43 + b"\n"),
                (argv(direct), frame.replace(b"execute-v1", b"status-v1")),
                (argv(direct), frame.replace(b"\ndirect\n", b"\ndirect \n")),
                (argv(direct), launch_frame(peer.url, token, start=(sec + 1, usec))),
                (argv(direct), launch_frame(peer.url, token, pid=1, start=(sec, usec))),
                (argv(direct), launch_frame(other.url, token)),
                (argv(["--endpoint", peer.url.replace("127.0.0.1", "localhost")]), frame),
            ]
            for args, grant in wrong:
                code, out, _ = run_client(fixture, args, grant, token)
                assert code in (1, 2) and out == b"", "invalid launch authority"
            assert other.connections == 0 and peer.connections == 1, "wrong grant opened a socket"
        for args in [
            argv(direct, extra) for extra in (
                ["--store", "/store"], ["--run-id", "3"], ["--catalog-snapshot", "a/b/1"],
                ["--allow-dependency", "d"], ["--workdir", "/path"], ["--scope", "x"], ["--claude", "/path"],
                ["--authorize-launch"], ["--deadline-ms", "1000"], ["--max-steps", "257"],
                ["--max-concurrency", "257"], ["--disable-default-loop-guard", "--max-steps", "1"],
                ["--topic", "x"], ["--stall-timeout-ms", "1"], ["--agent-silence-warning-ms", "1"],
                ["--instance", "thing"], ["--save-instance", "thing"], ["--attach"], ["--resume-session-id", "1"],
                ["--mock-scenario", "m"], ["--allow-git-commit"], ["--output", "jsonl"],
                ["--auth-token", "secret"], ["--auth-token-env", "TEST"], ["--submit-stdin"],
                ["--node-patch", '{"x":{"bad":true}}'], ["--variables", "[]"],
                ["--variables", '{"dup":false,"dup":true}'],
                ["--variables", json.dumps({"large": "x" * 32768})],
            )
        ] + [argv(["--selected"]), argv(["--profile-dir", "relative", "--selected"]),
             argv(["--remote", "a", "--selected", "--profile-dir", "/a"]),
             argv(["--endpoint"]), argv(direct, name="demo.json"),
             ["run", "demo", "--variables=--submit-stdin", "--endpoint", peer.url]]:
            with child(fixture, args) as proc:
                # Leave stdin open. Route and input refusals must precede its use.
                assert proc.wait(timeout=5) == 2, "invalid submit arguments waited or were admitted"
                assert proc.stdout.read() == b"", "invalid submit arguments printed a result"
        assert peer.connections == 1 and len(peer.requests) == 1 and values.tree(fixture.home) == before


def reply_cases(fixture):
    token = secrets.token_hex(32)
    good = result_body()
    with Peer(lambda *_: b"") as trap:
        bad = [
            http_reply(b"", 302, f"Location: {trap.url}\r\n".encode()),
            http_reply(good, extra=b"Content-Length: 99\r\n"),
            http_reply(good, extra=b"Transfer-Encoding: chunked\r\n"),
            http_reply(good, extra=b"Content-Encoding: gzip\r\n"),
            http_reply(good, extra=b"X-Large: " + b"x" * 4096 + b"\r\n"),
            http_reply(good, length=len(good) + 1),
            http_reply(good + b" ", length=len(good)),
            http_reply(b"z" * 65537),
            http_reply(good + b"\xff"),
            http_reply(good + b"{}"),
            http_reply(good.replace(b'"sessionId":"7"', b'"sessionId":"7","sessionId":"7"')),
            http_reply(good.replace(b'"sessionId":"7"', b'"session\\u0049d":"7","sessionId":"7"')),
            http_reply(good.replace(b'"data":', b'"errors":[],"data":')),
            http_reply(result_body(payload(run="07"))), http_reply(result_body(payload(run="8"))),
            http_reply(result_body(payload(run=7))), http_reply(result_body(payload(code=False))),
            http_reply(result_body(payload(code=130))), http_reply(result_body(payload(status="cancelled"))),
            http_reply(result_body(dict(payload(), extra=True))),
            b"",
        ]
        for index, reply in enumerate(bad):
            with Peer(lambda *_: reply) as peer:
                args = argv(["--endpoint", peer.url], ["--output", "json"])
                code, out, err = run_client(fixture, args, launch_frame(peer.url, token), token)
                assert (code, out) == (1, b"") and b"remote work may continue" in err, ("bad reply", index)
                assert len(peer.requests) == 1 and peer.connections == 1, ("retried bad reply", index)
        assert trap.connections == 0, "followed a redirect"
    for reason, code, message in [
        ("UNSUPPORTED_OVERRIDE", 2, b"UNSUPPORTED_OVERRIDE"),
        ("AUTONOMY_NOT_AVAILABLE", 1, b"AUTONOMY_NOT_AVAILABLE"),
        ("TOPIC_POOL_NOT_ENABLED", 1, b"TOPIC_POOL_NOT_ENABLED"),
        ("UNSUPPORTED", 1, b"GraphQL request failed"),
    ]:
        reply = http_reply(json_line({"errors": [{"message": "private reply", "extensions": {"code": reason}}],
                                      "data": None}))
        with Peer(lambda *_: reply) as peer:
            got, out, err = run_client(fixture, argv(["--endpoint", peer.url]), launch_frame(peer.url, token), token)
            assert (got, out) == (code, b"") and message in err and b"private reply" not in err
            assert len(peer.requests) == 1
    cancelled = payload(status="cancelled", code=130)
    with Peer(lambda *_: http_reply(result_body(cancelled))) as peer:
        got = run_client(fixture, argv(["--endpoint", peer.url], ["--output", "json"]),
                         launch_frame(peer.url, token), token)
        assert got == (1, json_line(cancelled), b"") and len(peer.requests) == 1

    with Peer(lambda *_: http_reply(good)) as peer:
        with child(fixture, argv(["--endpoint", peer.url], ["--output", "json"])) as proc:
            proc.stdout.close()
            proc.stdout = None
            code, _, err = finish(proc, launch_frame(peer.url, token), token)
            assert code == 1 and b"remote result write failed" in err, "closed result stream"
        assert len(peer.requests) == peer.connections == 1

    for signum in (None, signal.SIGINT, signal.SIGTERM):
        barrier = Barrier()
        with Peer(lambda *_: barrier.hold()) as peer:
            try:
                args = argv(["--endpoint", peer.url], ["--output", "json", "--timeout-ms", "2000"])
                with child(fixture, args) as proc:
                    give_frame(proc, launch_frame(peer.url, token))
                    barrier.wait()
                    if signum:
                        proc.send_signal(signum)
                    code, out, err = finish(proc, token=token)
                    expected = b"" if signum else json_line(payload(None, "timed_out", 1))
                    assert (code, out) == (128 + signum if signum else 1, expected), ("timeout or signal", code, out)
                    assert b"remote work may continue" in err
                assert len(peer.requests) == 1 and peer.connections == 1
            finally:
                barrier.release.set()
