"""Process acceptance of POST /graphql on `noko serve` and of `noko serve graphql`.

Every case uses a private HOME below the work directory, synthetic instances
written through the real `noko instance` CLI and IPv4 loopback only. Every
child is owned by a context manager and reaped on failure.
"""
import contextlib
import json
import os
from pathlib import Path
import re
import select
import signal
import socket
import subprocess
import sys
import tempfile
import threading

PROBE_QUERY = "{ webProbe { port instanceStore instances { identity revision } } }"
PROBE_REQUEST = json.dumps({"query": PROBE_QUERY}, separators=(",", ":")).encode()
# The engine body limit of the instance queries, smaller than the route limit.
BODY_CAP = 32768
ROUTE_CAP = 5 * 1024 * 1024
HEALTH = b'{"serviceName":"noko"}'
USAGE = b"Usage: noko serve graphql\n\nQuery the running server's GraphQL endpoint.\n"
TOKEN = "5" * 64
MISSING_STATE = b"noko serve: error: server state is missing or invalid\n"


def check(condition, what):
    if not condition:
        raise AssertionError(what)


def private_dir(path):
    path.mkdir(mode=0o700, exist_ok=True)
    path.chmod(0o700)
    return path


def private_file(path, data, mode=0o600):
    path.write_bytes(data if isinstance(data, bytes) else data.encode())
    path.chmod(mode)
    return path


def sample(port, rows):
    """The exact probe reply. rows is None without a store grant."""
    listed = None if rows is None else [{"identity": i, "revision": r} for i, r in rows]
    value = {"data": {"webProbe": {"port": port, "instanceStore": rows is not None, "instances": listed}}}
    return json.dumps(value, separators=(",", ":")).encode()


class World:
    def __init__(self, work, binary, name):
        self.binary = str(binary)
        self.base = Path(tempfile.mkdtemp(prefix=name + ".", dir=work))
        self.home = private_dir(self.base / "home")
        self.tmp = private_dir(self.base / "tmp")
        self.env = {"HOME": str(self.home), "PATH": "/usr/bin:/bin", "TMPDIR": str(self.tmp), "TMP": str(self.tmp),
                    "TEMP": str(self.tmp), "XDG_CONFIG_HOME": str(self.base / "config"),
                    "XDG_DATA_HOME": str(self.base / "data"), "XDG_STATE_HOME": str(self.base / "state"),
                    "XDG_CACHE_HOME": str(self.base / "cache")}
        self.state = self.home / ".noko"
        self.record = self.state / "serve-web.json"

    def run(self, *args, timeout=60):
        return subprocess.run([self.binary, *map(str, args)], env=self.env, cwd=self.base,
                              stdin=subprocess.DEVNULL, capture_output=True, timeout=timeout)

    def instance(self, store, verb, *rest, profile="default", scope="user"):
        done = self.run("instance", verb, "--store", store, "--profile", profile, "--scope", scope, *rest)
        check(done.returncode == 0, f"instance {verb}: exit {done.returncode} {done.stderr!r}")
        return json.loads(done.stdout)

    def create(self, store, identity, definition, **where):
        self.instance(store, "create", "--identity", identity, "--workflow", "report", "--definition", definition,
                      "--display-name", "Synthetic", "--if-revision", 0, **where)

    def probe(self, expected):
        done = self.run("serve", "graphql")
        check(done.returncode == 0 and not done.stderr, f"probe: exit {done.returncode} {done.stderr!r}")
        check(done.stdout == expected + b"\n", f"probe body {done.stdout!r} wanted {expected!r}")

    def probe_fails(self, diagnostic=None, secret=TOKEN):
        done = self.run("serve", "graphql")
        check(done.returncode == 1 and not done.stdout, f"probe must fail: {done.returncode} {done.stdout!r}")
        check(done.stderr.startswith(b"noko serve: error: ") and len(done.stderr) < 200, f"text {done.stderr!r}")
        check(secret.encode() not in done.stderr, "token echoed")
        if diagnostic is not None:
            check(done.stderr == diagnostic, f"diagnostic {done.stderr!r} wanted {diagnostic!r}")


class Server:
    def __init__(self, world, *args):
        self.process = subprocess.Popen([world.binary, "serve", "--port", "0", *map(str, args)], env=world.env,
                                        cwd=world.base, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                        stderr=subprocess.PIPE)
        try:
            ready, _, _ = select.select([self.process.stdout], [], [], 30)
            check(ready, "no readiness line")
            line = os.read(self.process.stdout.fileno(), 256)
            match = re.fullmatch(rb"http://127\.0\.0\.1:([1-9][0-9]*)\n", line)
            check(match, f"readiness line {line!r}")
            self.port = int(match.group(1))
            self.token = json.loads(world.record.read_bytes())["probe_token"]
        except BaseException:
            self.kill()
            raise

    def __enter__(self):
        return self

    def __exit__(self, *_):
        self.kill()

    def kill(self):
        if self.process.poll() is None:
            self.process.kill()
        self.process.wait(timeout=10)
        for stream in (self.process.stdout, self.process.stderr):
            if not stream.closed:
                stream.close()

    def stop(self):
        self.process.send_signal(signal.SIGINT)
        out, err = self.process.communicate(timeout=10)
        check(self.process.returncode == 0 and out == b"" and err == b"", f"host exit {self.process.returncode} {err!r}")

    def headers(self, bearer=True, media="application/json"):
        lines = [f"Host: 127.0.0.1:{self.port}"]
        if media:
            lines.append(f"Content-Type: {media}")
        if bearer:
            lines.append(f"Authorization: Bearer {self.token}")
        return lines

    def raw(self, lines, body=b"", target="/graphql", method="POST", finish=False):
        head = "\r\n".join([f"{method} {target} HTTP/1.1", *lines]) + "\r\n\r\n"
        with socket.create_connection(("127.0.0.1", self.port), timeout=40) as sock:
            sock.sendall(head.encode() + body)
            if finish:
                sock.shutdown(socket.SHUT_WR)
            data = b""
            while True:
                chunk = sock.recv(65536)
                if not chunk:
                    break
                data += chunk
        first, separator, payload = data.partition(b"\r\n\r\n")
        check(separator, f"incomplete response {data!r}")
        parts = first.decode("ascii").split("\r\n")
        return int(parts[0].split(" ")[1]), parts[1:], payload

    def post(self, body, lines=None, **options):
        lines = self.headers() if lines is None else lines
        return self.raw([*lines, f"Content-Length: {len(body)}"], body, **options)

    def query(self, document, variables=None):
        value = {"query": document}
        if variables is not None:
            value["variables"] = variables
        status, _, body = self.post(json.dumps(value, separators=(",", ":")).encode())
        check(status == 200, f"status {status} for {document}")
        return json.loads(body)


def answers(server, expected):
    status, headers, body = server.post(PROBE_REQUEST)
    check(status == 200 and body == expected, f"probe POST {status} {body!r}")
    check(headers == ["Content-Type: application/json", f"Content-Length: {len(expected)}", "Connection: close",
                      "X-Content-Type-Options: nosniff", "X-Frame-Options: DENY", "Referrer-Policy: no-referrer",
                      "Cache-Control: no-store"], f"headers {headers}")


def no_data(reply):
    check(reply.get("errors") and not reply.get("data"), f"expected errors without data: {reply}")


def refused(response, status, code=None):
    got, _, body = response
    check(got == status, f"status {got} wanted {status}: {body!r}")
    check(b'"data"' not in body, "refusal carries data")
    if code is not None:
        check(body == b'{"error":"' + code.encode() + b'"}', f"body {body!r} wanted {code}")


def usage(work, binary):
    world = World(work, binary, "usage")
    for flag in ("--help", "-h"):
        done = world.run("serve", "graphql", flag)
        check(done.returncode == 0 and done.stdout == USAGE and not done.stderr, "graphql help")
    for args in (["graphql", "extra"], ["graphql", "--port", "0"], ["--port", "0", "graphql"],
                 ["graphql", "--help", "extra"]):
        done = world.run("serve", *args)
        check(done.returncode == 2 and not done.stdout and done.stderr, f"usage exit {args}")
    world.probe_fails(MISSING_STATE)
    check(not world.state.exists(), "help, usage or probe created state")


def default_host(work, binary):
    world = World(work, binary, "default")
    with Server(world) as server:
        record = world.record.read_bytes()
        expected = sample(server.port, None)
        world.probe(expected)
        answers(server, expected)
        no_data(server.query("{ workflowInstances { hasMore } }"))
        no_data(server.query('{ workflowInstance(identity: "a-alpha") { identity } }'))
        check(world.record.read_bytes() == record, "requests changed discovery")
        server.stop()
    check(not world.record.exists(), "record left behind")
    world.probe_fails(MISSING_STATE)


def persisted(work, binary):
    world = World(work, binary, "store")
    store = private_dir(world.base / "instances")
    definition = private_file(world.base / "report.json", json.dumps(
        {"format": "noko-local-v1", "id": "report", "entryStepId": "s",
         "nodes": [{"id": "n", "kind": "literal", "text": "synthetic"}],
         "steps": [{"id": "s", "nodeId": "n"}], "transitions": []}))
    world.create(store, "b-beta", definition)
    world.create(store, "a-alpha", definition)
    world.create(store, "a-0-other", definition, profile="other")
    grant = ["--store", store, "--scope", "user"]
    listing = "{ workflowInstances { instances { identity revision displayName workflowId } hasMore } }"
    detail = "query($i: String!) { workflowInstance(identity: $i) { identity revision displayName workflowId } }"

    def compare(server, revision):
        expected = sample(server.port, [("a-alpha", revision)])
        world.probe(expected)
        answers(server, expected)
        cli = world.instance(store, "list")
        keys = ("identity", "revision", "displayName", "workflowId")
        rows = [{k: row[k] for k in keys} for row in cli["instances"]]
        check(server.query(listing) == {"data": {"workflowInstances": {"instances": rows, "hasMore": False}}},
              "list differs from the CLI")
        shown = world.instance(store, "show", "--identity", "b-beta")
        check(server.query(detail, {"i": "b-beta"}) == {"data": {"workflowInstance": {k: shown[k] for k in keys}}},
              "detail differs from the CLI")
        no_data(server.query(detail, {"i": "a-0-other"}))

    with Server(world, *grant) as server:
        compare(server, "1")
        world.instance(store, "update", "--identity", "a-alpha", "--display-name", "Renamed", "--if-revision", 1)
        compare(server, "2")
        server.stop()
    with Server(world, *grant) as server:
        compare(server, "2")
        # An unreadable store fails the query and never looks empty.
        store.chmod(0o755)
        try:
            reply = server.query(PROBE_QUERY)
            no_data(reply)
            world.probe_fails(secret=server.token)
        finally:
            store.chmod(0o700)
        compare(server, "2")
        server.stop()

    # The served profile, not the default one, selects the rows.
    with Server(world, "--profile", "other", *grant) as server:
        world.probe(sample(server.port, [("a-0-other", "1")]))
        no_data(server.query(detail, {"i": "a-alpha"}))
        server.stop()

    # A project grant reads the project partition.
    project = private_dir(world.base / "project")
    world.create(project, "p-project", definition, scope="project")
    with Server(world, "--store", project, "--scope", "project") as server:
        world.probe(sample(server.port, [("p-project", "1")]))
        server.stop()

    empty = private_dir(world.base / "emptied")
    world.create(empty, "gone", definition)
    world.instance(empty, "remove", "--identity", "gone", "--if-revision", 1)
    with Server(world, "--store", empty, "--scope", "user") as server:
        world.probe(sample(server.port, []))
        server.stop()


def refusals(work, binary):
    world = World(work, binary, "refusals")
    with Server(world) as server:
        record = world.record.read_bytes()
        healthy = sample(server.port, None)
        own = f"Origin: http://127.0.0.1:{server.port}"
        status, _, page = server.raw([f"Host: 127.0.0.1:{server.port}"], method="GET", target="/api/v1/bootstrap")
        check(status == 200, "bootstrap")
        csrf = "X-Noko-CSRF: " + json.loads(page)["csrfToken"]
        base = server.headers()
        bare = server.headers(bearer=False)

        def post(lines, **options):
            return server.post(PROBE_REQUEST, lines, **options)

        refused(post(base, method="GET"), 405, "method_not_allowed")
        refused(post(base, method="PUT"), 405, "method_not_allowed")
        for target in ("/graphql?x=1", "/%67raphql"):
            refused(post(base, target=target), 400, "invalid_path")
        refused(post(base, target="/graphql/x"), 404)
        for host in ("Host: example.test", f"Host: 127.0.0.1:{server.port + 1}"):
            refused(post([host, *base[1:]]), 403, "invalid_host")
        refused(post([*base, base[0]]), 403, "invalid_host")
        refused(post([*base, "Origin: http://example.test", csrf]), 403, "invalid_origin")
        refused(post([*base, csrf]), 403, "invalid_origin")
        refused(post([*base, own]), 403, "invalid_csrf")
        refused(post([*base, own, "X-Noko-CSRF: " + "0" * 64]), 403, "invalid_csrf")
        refused(post([*base, own, csrf, "X-Noko-Profile: other"]), 403, "invalid_profile")
        refused(post([*base, "X-Noko-Profile: default"]), 403, "invalid_origin")
        # A live CSRF token alone grants nothing.
        refused(post([*bare, own, csrf]), 401, "invalid_bearer")
        refused(post(bare), 401, "invalid_bearer")
        for value in ("Bearer " + "0" * 64, "Bearer " + server.token + "0", "Basic " + server.token):
            refused(post([*bare, "Authorization: " + value]), 401, "invalid_bearer")
        refused(post([*base, base[-1]]), 401, "invalid_bearer")
        for media in (None, "text/plain"):
            refused(post(server.headers(media=media)), 415, "json_content_type_required")
        refused(post([*base, "Content-Type: application/json"]), 415, "json_content_type_required")
        status, _, body = post([*base, own, csrf, "X-Noko-Profile: default"])
        check(status == 200 and body == healthy, "same-origin browser request")

        padded = PROBE_REQUEST[:-1] + b" " * (BODY_CAP - len(PROBE_REQUEST)) + b"}"
        check(len(padded) == BODY_CAP, "padding")
        status, _, body = server.post(padded)
        check(status == 200 and body == healthy, "body at the cap")
        for length in (BODY_CAP + 1, ROUTE_CAP + 1, 2 ** 70):
            refused(server.raw([*base, "Expect: 100-continue", f"Content-Length: {length}"]), 413, "body_too_large")
        chunked = [*base, "Transfer-Encoding: chunked"]
        frame = lambda data: f"{len(data):x}\r\n".encode() + data + b"\r\n"
        status, _, body = server.raw(chunked, frame(PROBE_REQUEST[:5]) + frame(PROBE_REQUEST[5:]) + b"0\r\n\r\n")
        check(status == 200 and body == healthy, "chunked request")
        refused(server.raw(chunked, frame(padded) + frame(b" ") + b"0\r\n\r\n"), 413, "body_too_large")
        refused(server.raw(chunked, b"zz\r\n"), 400, "invalid_request_body")
        refused(server.raw(chunked, frame(PROBE_REQUEST) + b"0\r\n\r\nx"), 400, "invalid_request_body")
        refused(server.raw([*chunked, "Content-Length: 1"]), 400, "invalid_request")
        length = f"Content-Length: {len(PROBE_REQUEST)}"
        refused(server.raw([*base, length], PROBE_REQUEST + b"x"), 400, "invalid_request_body")
        refused(server.raw([*base, length], PROBE_REQUEST[:4], finish=True), 400, "invalid_request_body")
        refused(server.raw([*base, length], PROBE_REQUEST[:4]), 408, "read_timeout")

        for body in (b"", b"{", b"[]", b'{"query":1}', b'{"query":"{","variables":{}}',
                     json.dumps({"query": PROBE_QUERY, "variables": 1}).encode()):
            status, _, reply = server.post(body)
            check(status == 200, f"engine status {status} for {body!r}")
            no_data(json.loads(reply))
        for document in ("{ __typename }", "{ webProbe { port } a: webProbe { port } }",
                         "mutation { deleteWorkflowInstance(identity: \"a\", ifRevision: \"1\") { removed } }",
                         "{ webProbe { missing } }", "{ workflowSessions { id } }",
                         "{ webProbe { port } }" + " " * 9000):
            no_data(server.query(document))
        answers(server, healthy)
        check(server.raw([f"Host: 127.0.0.1:{server.port}"], method="GET", target="/healthz")[2] == HEALTH, "health")
        check(world.record.read_bytes() == record, "refusals changed discovery")

        # A replaced publication stops dispatch and survives this host's exit.
        successor = record.replace(server.token.encode(), TOKEN.encode())
        private_file(world.record, successor)
        refused(server.post(PROBE_REQUEST), 503, "unavailable")
        server.stop()
    check(world.record.read_bytes() == successor, "successor record removed")

    # A lost publication also stops dispatch and is never recreated.
    world.record.unlink()
    with Server(world) as server:
        world.record.unlink()
        refused(server.post(PROBE_REQUEST), 503, "unavailable")
        server.stop()
    check(not world.record.exists(), "lost record recreated")


class Responder:
    """One owned loopback listener that records each request and replies once."""

    def __init__(self, reply):
        self.listener = socket.socket()
        self.listener.bind(("127.0.0.1", 0))
        self.listener.listen(4)
        self.listener.settimeout(0.05)
        self.port = self.listener.getsockname()[1]
        self.reply = reply
        self.requests = []
        self.done = threading.Event()
        self.thread = threading.Thread(target=self.serve)
        self.thread.start()

    def serve(self):
        held = []
        while not self.done.is_set():
            try:
                client, _ = self.listener.accept()
            except TimeoutError:
                continue
            client.settimeout(10)
            data = b""
            with contextlib.suppress(OSError):
                while True:
                    head, separator, body = data.partition(b"\r\n\r\n")
                    length = re.search(rb"Content-Length: (\d+)", head)
                    if separator and len(body) >= (int(length.group(1)) if length else 0):
                        break
                    chunk = client.recv(4096)
                    if not chunk:
                        break
                    data += chunk
                self.requests.append(data)
                if self.reply is None:
                    held.append(client)
                    continue
                client.sendall(self.reply(self.port))
            client.close()
        for client in held:
            client.close()

    def __enter__(self):
        return self

    def __exit__(self, *_):
        self.done.set()
        self.thread.join(timeout=15)
        self.listener.close()


def reply(body, status="200 OK", media="application/json", length=None, extra=()):
    lines = [f"HTTP/1.1 {status}", f"Content-Type: {media}", *extra]
    if length is not False:
        lines.append(f"Content-Length: {len(body) if length is None else length}")
    return ("\r\n".join(lines) + "\r\nConnection: close\r\n\r\n").encode() + body


def record_for(port, host="127.0.0.1", token=TOKEN):
    return json.dumps({"host": host, "pid": 1, "port": port, "probe_token": token}, separators=(",", ":")).encode()


def responders(work, binary):
    world = World(work, binary, "responder")
    private_dir(world.state)

    def publish(data, mode=0o600):
        world.record.unlink(missing_ok=True)
        private_file(world.record, data, mode)

    with Responder(lambda port: reply(sample(port, None))) as peer:
        publish(record_for(peer.port))
        world.probe(sample(peer.port, None))
        expected = (f"POST /graphql HTTP/1.1\r\nHost: 127.0.0.1:{peer.port}\r\nAuthorization: Bearer {TOKEN}\r\n"
                    f"Content-Type: application/json\r\nContent-Length: {len(PROBE_REQUEST)}\r\n"
                    "Connection: close\r\n\r\n").encode() + PROBE_REQUEST
        check(peer.requests == [expected], f"request {peer.requests}")

        unsafe = [record_for(peer.port, host="0.0.0.0"), record_for(peer.port, host="localhost"),
                  record_for(peer.port, host="192.0.2.1"), record_for(0), record_for(peer.port, token="short"),
                  record_for(peer.port)[:-1] + b',"port":1}', record_for(peer.port) + b" x",
                  b" " * (16 * 1024) + record_for(peer.port)]
        for data in unsafe:
            publish(data)
            world.probe_fails(MISSING_STATE)
        publish(record_for(peer.port), 0o644)
        world.probe_fails(MISSING_STATE)
        target = private_file(world.base / "elsewhere.json", record_for(peer.port))
        world.record.unlink()
        world.record.symlink_to(target)
        world.probe_fails(MISSING_STATE)
        world.record.unlink()
        os.link(target, world.record)
        world.probe_fails(MISSING_STATE)
        check(len(peer.requests) == 1, "an unsafe record was dialled")

    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        unused = sock.getsockname()[1]
    publish(record_for(unused))
    world.probe_fails(b"noko serve: error: connection to the server failed\n")

    invalid = b"noko serve: error: invalid probe response\n"
    good = lambda port: sample(port, None)
    cases = {
        "redirect": (lambda p: reply(b"", "302 Found", extra=["Location: http://example.test/graphql"]),
                     b"noko serve: error: HTTP 302\n"),
        "server error": (lambda p: reply(b'{"error":"x"}', "500 Internal Server Error"),
                         b"noko serve: error: HTTP 500\n"),
        "created": (lambda p: reply(good(p), "201 Created"), invalid),
        "html": (lambda p: reply(b"<html></html>", media="text/html"), invalid),
        "media": (lambda p: reply(good(p), media="text/plain"), invalid),
        "wrong port": (lambda p: reply(sample(p + 1 if p < 65535 else 1, None)), invalid),
        "wrong shape": (lambda p: reply(HEALTH), invalid),
        "errors": (lambda p: reply(good(p)[:-1] + b',"errors":[]}'), invalid),
        "reflected": (lambda p: reply(json.dumps({"token": TOKEN}).encode()), invalid),
        "truncated": (lambda p: reply(good(p), length=len(good(p)) + 1), invalid),
        "oversize": (lambda p: reply(good(p), length=2 * 1024 * 1024), invalid),
        "surplus": (lambda p: reply(good(p) + b"x", length=len(good(p))), invalid),
        "unframed": (lambda p: reply(good(p), length=False), invalid),
        "timeout": (None, b"noko serve: error: probe response timed out\n"),
    }
    for name, (answer, diagnostic) in cases.items():
        with Responder(answer) as peer:
            publish(record_for(peer.port))
            try:
                world.probe_fails(diagnostic)
            except AssertionError as error:
                raise AssertionError(f"{name}: {error}") from error
            check(len(peer.requests) == 1, f"{name}: retried or followed")

    with Responder(lambda port: reply(HEALTH)) as peer:
        publish(record_for(peer.port))
        done = world.run("serve", "health")
        check(done.returncode == 0 and b"Authorization" not in peer.requests[0], "a GET probe sent the token")


def main():
    work = Path(sys.argv[1]).resolve(strict=True)
    for binary in sys.argv[2:]:
        for case in (usage, default_host, persisted, refusals, responders):
            case(work, binary)
            print("ok", case.__name__, Path(binary).parent.name)


if __name__ == "__main__":
    main()
