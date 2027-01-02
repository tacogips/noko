#!/usr/bin/env python3
"""Acceptance of the console reads of `noko serve` with real executables.

Usage: cli.py WORK NOKO... Every HOME, workflow, instance store, run store and
socket is synthetic and lives below WORK. Instances are written by the real
`noko instance` command and journals by the real `noko workflow run`. Only
loopback is used. Each child is owned, bounded and reaped.
"""
import hashlib
import json
import os
from pathlib import Path
import re
import select
import shutil
import signal
import socket
import subprocess
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "local_web"))
from owner import Owner  # noqa: E402

CANARY = "CANARY-console-91ab"
MARKER = "SYNTHETIC-CONSOLE-MARKER"
HEADERS = ["Content-Type: application/json", "Content-Length", "Connection: close",
           "X-Content-Type-Options: nosniff", "X-Frame-Options: DENY", "Referrer-Policy: no-referrer",
           "Cache-Control: no-store"]
CONFLICT = b'{"error":{"code":"profile_or_instance_conflict","message":"Select the current profile and instance."}}'
NO_SOURCE = b'{"error":{"code":"workflow_source_not_found","message":"Workflow source was not found"},"revision":2}'
NO_INSTANCE = b'{"error":{"code":"instance_not_found","message":"Workflow instance was not found"},"revision":2}'
NO_SESSION = b'{"error":{"code":"session_not_found","message":"Workflow session was not found"},"revision":2}'
API_404 = b'{"error":{"code":"not_found","message":"Unknown API route"},"revision":2}'
BAD = b'{"error":"invalid_request"}'
DOWN = b'{"error":"unavailable"}'
UPDATE = "mutation($input: JSON!) { updateWorkflowInstance(input: $input) }"
REFUSED = b"noko serve: error: cannot validate the console grants\n"
SEEN = []


def check(condition, what):
    if not condition:
        raise AssertionError(what)


def body(value):
    return json.dumps(value, separators=(",", ":"), sort_keys=True).encode()


def private_dir(path):
    path.mkdir(mode=0o700, exist_ok=True)
    path.chmod(0o700)
    return path


def private_file(path, data, mode=0o600):
    path.write_bytes(data if isinstance(data, bytes) else data.encode())
    path.chmod(mode)
    return path


def plan(workflow, text, copy=False, node=None):
    nodes = [node or {"id": "n", "kind": "literal", "text": text}]
    steps = [{"id": "s", "nodeId": "n"}]
    transitions = []
    if copy:
        nodes.append({"id": "c", "kind": "pass"})
        steps.append({"id": "t", "nodeId": "c"})
        transitions.append({"fromStepId": "s", "target": {"kind": "local", "toStepId": "t"}})
    return json.dumps({"format": "noko-local-v1", "id": workflow, "entryStepId": "s", "nodes": nodes,
                       "steps": steps, "transitions": transitions})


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
        self.record = self.home / ".noko" / "serve-web.json"

    def directory(self, name):
        return private_dir(self.base / name)

    def run(self, *args, timeout=60):
        return subprocess.run([self.binary, *map(str, args)], env=self.env, cwd=self.base,
                              stdin=subprocess.DEVNULL, capture_output=True, timeout=timeout)

    def instance(self, store, verb, *rest, profile="default", scope="user"):
        done = self.run("instance", verb, "--store", store, "--profile", profile, "--scope", scope, *rest)
        check(done.returncode == 0, f"instance {verb}: exit {done.returncode} {done.stderr!r}")
        return json.loads(done.stdout)

    def create(self, store, identity, definition, workflow="report", **where):
        self.instance(store, "create", "--identity", identity, "--workflow", workflow, "--definition", definition,
                      "--display-name", "Synthetic", "--if-revision", 0, **where)

    def revision(self, store, identity, **where):
        return str(self.instance(store, "show", "--identity", identity, **where)["revision"])

    def journal(self, root, number, definition):
        done = self.run("workflow", "run", "--store", root, "--run-id", number, definition)
        check(done.returncode == 0, f"workflow run {number}: exit {done.returncode} {done.stderr!r}")
        return self.session_revision(root, number)

    def stopped_journal(self, root, number, definition):
        """A run of a two-step plan that ends on its step limit."""
        done = self.run("workflow", "run", "--store", root, "--run-id", number, "--max-steps", 1, definition)
        check(done.returncode not in (0, 2), f"stopped run {number}: exit {done.returncode} {done.stderr!r}")
        return self.session_revision(root, number)

    def session_revision(self, root, number):
        size = (root / f"{number:016x}" / "journal").stat().st_size
        check(size >= 224 and (size - 224) % 1088 == 0, "journal framing")
        return str((size - 224) // 1088 + 1)

    def patch(self, store, identity, names, profile="default", scope="user"):
        """Set environment names through the historical input of a one-shot host."""
        where = {"profile": profile, "scope": scope}
        old_revision = self.revision(store, identity, **where)
        reply = self.send_patch(store, identity, names, int(old_revision), **where)
        check(b'"errors"' in reply, "the numeric revision was accepted")
        check(self.revision(store, identity, **where) == old_revision, "numeric revision changed the store")

        reply = self.send_patch(store, identity, names, old_revision, **where)
        check(b'"errors"' not in reply and b'"data"' in reply, "the patch was refused")
        new_revision = self.revision(store, identity, **where)
        check(int(new_revision) == int(old_revision) + 1, "the patch did not advance the revision once")

        reply = self.send_patch(store, identity, names, old_revision, **where)
        check(b'"errors"' in reply, "the stale revision was accepted")
        check(self.revision(store, identity, **where) == new_revision, "stale revision changed the store")

    def send_patch(self, store, identity, names, revision, profile, scope):
        token = hashlib.sha256(os.urandom(32)).hexdigest()
        variables = {"input": {"identity": identity,
                               "ifRevision": revision,
                               "configuration": {"environmentVariables": {
                                   name: f"{CANARY}-{at}" for at, name in enumerate(names)}}}}
        process = subprocess.Popen(
            [self.binary, "instance", "serve", "--store", str(store), "--profile", profile, "--scope", scope,
             "--once", "--allow", "write", "--historical"],
            env=self.env, cwd=self.base, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        try:
            process.stdin.write(token.encode() + b"\n")
            process.stdin.close()
            check(select.select([process.stdout], [], [], 20)[0], "no announced URL")
            match = re.fullmatch(rb"http://127\.0\.0\.1:([0-9]{1,5})/graphql\n", process.stdout.readline())
            check(match, "announced URL shape")
            port = int(match.group(1))
            payload = json.dumps({"query": UPDATE, "variables": variables}).encode()
            head = (f"POST /graphql HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nContent-Type: application/json\r\n"
                    f"Content-Length: {len(payload)}\r\nAuthorization: Bearer {token}\r\n\r\n").encode()
            with socket.create_connection(("127.0.0.1", port), timeout=15) as sock:
                sock.sendall(head + payload)
                reply = read_all(sock)
            process.wait(timeout=30)
        finally:
            if process.poll() is None:
                process.kill()
                process.wait()
            process.stdout.close()
            process.stderr.close()
        return reply


def read_all(sock):
    data = b""
    while True:
        try:
            chunk = sock.recv(65536)
        except ConnectionResetError:
            return data
        if not chunk:
            return data
        data += chunk


def parse(data):
    SEEN.append(data)
    head, separator, payload = data.partition(b"\r\n\r\n")
    check(separator, "incomplete response")
    lines = head.decode("ascii").split("\r\n")
    return int(lines[0].split(" ")[1]), lines[1:], payload


class Server:
    def __init__(self, world, *args):
        self.process = subprocess.Popen([world.binary, "serve", "--port", "0", *map(str, args)], env=world.env,
                                        cwd=world.base, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                        stderr=subprocess.PIPE)
        try:
            check(select.select([self.process.stdout], [], [], 30)[0], "no readiness line")
            line = os.read(self.process.stdout.fileno(), 256)
            match = re.fullmatch(rb"http://127\.0\.0\.1:([1-9][0-9]*)\n", line)
            check(match, f"readiness line {line!r}")
            self.port = int(match.group(1))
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
        check(self.process.returncode == 0 and out == b"" and err == b"", f"host exit {err!r}")

    def request(self, path, headers=(), method="GET", payload=b""):
        lines = [f"{method} {path} HTTP/1.1", f"Host: 127.0.0.1:{self.port}", *headers]
        if payload:
            lines.append(f"Content-Length: {len(payload)}")
        return ("\r\n".join(lines) + "\r\n\r\n").encode() + payload

    def raw(self, data):
        with socket.create_connection(("127.0.0.1", self.port), timeout=30) as sock:
            sock.sendall(data)
            return parse(read_all(sock))

    def get(self, path, headers=(), method="GET", payload=b""):
        return self.raw(self.request(path, headers, method, payload))


def expect(response, status, payload, head=False, what=""):
    got_status, headers, got = response
    check(got_status == status, f"{what}: status {got_status} wanted {status}: {got!r}")
    check(got == (b"" if head else payload), f"{what}: body {got!r} wanted {payload!r}")
    wanted = list(HEADERS)
    wanted[1] = f"Content-Length: {len(payload)}"
    check(headers == wanted, f"{what}: headers {headers}")


def reads(server, path, status, payload):
    expect(server.get("/api/v1/" + path), status, payload, what=path)


def snapshot(*roots):
    seen = {}
    for root in roots:
        for base, dirs, files in os.walk(root):
            for name in dirs + files:
                path = Path(base) / name
                info = os.lstat(path)
                digest = hashlib.sha256(path.read_bytes()).hexdigest() if name in files else ""
                seen[str(path)] = (info.st_mode, info.st_size if name in files else 0, info.st_mtime_ns, digest)
    return seen


def sources_body(profile, names):
    return body({"directories": [], "discovered": [{"sourceId": n, "workflowId": n} for n in sorted(names)],
                 "profile": profile, "projectDirectories": [], "repositories": [], "revision": 2})


def definition_body(profile, name, nodes, steps, edges):
    return body({"edges": edges, "nodes": nodes, "profile": profile, "revision": 2, "sourceId": name,
                 "steps": steps, "workflowId": name})


def entry(number, revision, status="succeeded"):
    return {"sessionId": str(number), "sessionRevision": revision, "status": status}


def list_body(profile, identity, entries):
    return body({"executions": entries, "identity": identity, "profile": profile, "revision": 2})


def detail_body(profile, identity, workflow, number, revision, status="succeeded"):
    return body({"identity": identity, "profile": profile, "revision": 2, "workflowId": workflow,
                 **entry(number, revision, status)})


def environment_body(profile, identity, revision, names):
    return body({"environmentVariables": [{"isSet": True, "masked": "********", "name": n} for n in names],
                 "identity": identity, "instanceRevision": revision, "profile": profile, "revision": 2})


def defaults(server):
    reads(server, "workflows/sources", 200, sources_body("default", []))
    reads(server, "workflows/sources/nonexistent-source/definition", 404, NO_SOURCE)
    reads(server, "instances/nonexistent-instance/executions", 404, NO_INSTANCE)
    reads(server, "instances/nonexistent-instance/executions/nonexistent-session", 404, NO_INSTANCE)
    reads(server, "executions/nonexistent-session", 404, NO_SESSION)
    reads(server, "instances/nonexistent-instance/environment", 409, CONFLICT)


class Stores:
    """Two instance stores and run stores that share identities and run numbers."""

    def __init__(self, world):
        self.world = world
        self.docs = world.directory("docs")
        self.other_docs = world.directory("other-docs")
        self.a, self.b = world.directory("store-a"), world.directory("store-b")
        self.runs_a, self.runs_b = world.directory("runs-a"), world.directory("runs-b")
        self.report = private_file(self.docs / "report.json", plan("report", MARKER + "-a"))
        self.audit = private_file(self.docs / "audit.json", plan("audit", MARKER + "-audit"))
        self.report_b = private_file(self.other_docs / "report.json", plan("report", MARKER + "-b", copy=True))
        for identity in ("alpha", "beta", "gamma"):
            world.create(self.a, identity, self.report)
        world.create(self.a, "delta", self.audit, workflow="audit")
        world.create(self.a, "alpha", self.report, profile="team")
        world.create(self.a, "omega", self.report, scope="project")
        world.create(self.b, "alpha", self.report_b, profile="team", scope="project")
        world.patch(self.a, "alpha", ["ZED", "ALPHA_TOKEN"])
        world.patch(self.b, "alpha", ["OTHER_KEY"], profile="team", scope="project")
        self.seven = world.journal(self.runs_a, 7, self.report)
        self.nine = world.journal(self.runs_a, 9, self.report)
        self.seven_b = world.journal(self.runs_b, 7, self.report_b)
        self.eleven_b = world.stopped_journal(self.runs_b, 11, self.report_b)

    def args_a(self, *runs):
        args = ["--store", self.a, "--scope", "user", "--console-source", self.report,
                "--console-source", self.audit]
        if runs:
            args += ["--console-runs", self.runs_a]
        for number, identity in runs:
            args += ["--console-run", number, identity]
        return args

    def args_b(self):
        return ["--profile", "team", "--store", self.b, "--scope", "project", "--console-source", self.report_b,
                "--console-runs", self.runs_b, "--console-run", 11, "alpha", "--console-run", 7, "alpha"]

    def trees(self):
        return snapshot(self.docs, self.other_docs, self.a, self.b, self.runs_a, self.runs_b)


def isolation(s):
    w = s.world
    alpha = w.revision(s.a, "alpha")
    with Server(w, *s.args_a((7, "alpha"), (9, "beta"))) as server:
        before = s.trees()
        reads(server, "workflows/sources", 200, sources_body("default", ["audit", "report"]))
        reads(server, "workflows/sources/report/definition", 200, definition_body("default", "report", 1, 1, 0))
        reads(server, "workflows/sources/audit/definition", 200, definition_body("default", "audit", 1, 1, 0))
        reads(server, "workflows/sources/nonexistent-source/definition", 404, NO_SOURCE)
        reads(server, "instances/alpha/executions", 200, list_body("default", "alpha", [entry(7, s.seven)]))
        reads(server, "instances/beta/executions", 200, list_body("default", "beta", [entry(9, s.nine)]))
        reads(server, "instances/gamma/executions", 200, list_body("default", "gamma", []))
        reads(server, "instances/omega/executions", 404, NO_INSTANCE)
        reads(server, "instances/nonexistent-instance/executions", 404, NO_INSTANCE)
        reads(server, "instances/alpha/executions/7", 200, detail_body("default", "alpha", "report", 7, s.seven))
        reads(server, "instances/alpha/executions/9", 404, NO_SESSION)
        reads(server, "instances/alpha/executions/nonexistent-session", 404, NO_SESSION)
        reads(server, "instances/nonexistent-instance/executions/7", 404, NO_INSTANCE)
        reads(server, "executions/7", 200, detail_body("default", "alpha", "report", 7, s.seven))
        reads(server, "executions/9", 200, detail_body("default", "beta", "report", 9, s.nine))
        reads(server, "executions/007", 404, NO_SESSION)
        reads(server, "executions/nonexistent-session", 404, NO_SESSION)
        reads(server, "instances/alpha/environment", 200,
              environment_body("default", "alpha", alpha, ["ALPHA_TOKEN", "ZED"]))
        reads(server, "instances/gamma/environment", 200,
              environment_body("default", "gamma", w.revision(s.a, "gamma"), []))
        reads(server, "instances/nonexistent-instance/environment", 409, CONFLICT)
        check(s.trees() == before, "a read changed published state")
        refusals(server)
        simultaneous(server, s)
        check(s.trees() == before, "a refusal changed published state")
        server.stop()

    with Server(w, *s.args_b()) as server:
        before = s.trees()
        reads(server, "workflows/sources", 200, sources_body("team", ["report"]))
        reads(server, "workflows/sources/report/definition", 200, definition_body("team", "report", 2, 2, 1))
        reads(server, "workflows/sources/audit/definition", 404, NO_SOURCE)
        reads(server, "instances/alpha/executions", 200,
              list_body("team", "alpha", [entry(7, s.seven_b), entry(11, s.eleven_b, "failed")]))
        failed = detail_body("team", "alpha", "report", 11, s.eleven_b, "failed")
        reads(server, "instances/alpha/executions/11", 200, failed)
        reads(server, "executions/11", 200, failed)
        reads(server, "executions/7", 200, detail_body("team", "alpha", "report", 7, s.seven_b))
        reads(server, "executions/9", 404, NO_SESSION)
        reads(server, "instances/beta/executions", 404, NO_INSTANCE)
        reads(server, "instances/alpha/environment", 200, environment_body(
            "team", "alpha", w.revision(s.b, "alpha", profile="team", scope="project"), ["OTHER_KEY"]))
        for name in ("X-Noko-Profile", "X-Riela-Profile"):
            expect(server.get("/api/v1/executions/7", [f"{name}: team"]), 200,
                   detail_body("team", "alpha", "report", 7, s.seven_b))
            expect(server.get("/api/v1/executions/7", [f"{name}: default"]), 409, CONFLICT)
        check(s.trees() == before, "a read changed published state")
        server.stop()


def refusals(server):
    sources = "/api/v1/workflows/sources"
    for path in (sources + "?x=1", sources + "?", "/api/v1/%77orkflows/sources",
                 "/api/v1/instances/a%20b/executions", "/api/v1/instances/alpha/environment?profile=default"):
        expect(server.get(path), 400, BAD, what=path)
    expect(server.get(sources, payload=b"x"), 400, BAD)
    head = f"GET {sources} HTTP/1.1\r\nHost: 127.0.0.1:{server.port}\r\nTransfer-Encoding: chunked\r\n\r\n".encode()
    expect(server.raw(head + b"1\r\na\r\n0\r\n\r\n"), 400, BAD)
    check(server.raw(head + b"0\r\n\r\n")[0] == 200, "an empty chunked body")
    for name in ("X-Noko-Profile", "X-Riela-Profile"):
        expect(server.get("/api/v1/instances/alpha/executions", [f"{name}: other"]), 409, CONFLICT)
    for method in ("POST", "PUT", "DELETE", "PATCH"):
        expect(server.get("/api/v1/instances/alpha/environment", method=method), 404, API_404, what=method)
    expect(server.get(sources, method="HEAD"), 404, API_404, head=True)
    for path in ("/api/v1/workflows", "/api/v1/instances/alpha", "/api/v1/executions/7/evidence",
                 "/api/v1/workflow-editor/definition", "/api/v1/workflow-editor/launches/1",
                 "/api/v1/workflow-editor/editable-copy"):
        expect(server.get(path), 404, API_404, what=path)
        expect(server.get(path, method="POST", payload=b"{}"), 404, API_404, what=path)
    own = f"127.0.0.1:{server.port}"
    status, _, bootstrap = server.get("/api/v1/bootstrap")
    check(status == 200, "bootstrap refused")
    token = json.loads(bootstrap).get("csrfToken", "")
    check(re.fullmatch(r"[0-9a-f]{64}", token), "invalid bootstrap token")
    admitted = [f"Origin: http://{own}", f"X-Noko-CSRF: {token}",
                "X-Noko-Profile: default", "Content-Type: application/json"]
    for path in ("/api/v1/instances", "/api/v1/instances/alpha/reload",
                 "/api/v1/instances/alpha/executions/7/cancel"):
        expect(server.get(path), 404, API_404, what=path)
        expect(server.get(path, method="POST", payload=b"{}"), 403, b'{"error":"invalid_origin"}', what=path)
        expect(server.get(path, admitted, method="POST", payload=b"{}"),
               403, b'{"error":"writes_disabled"}', what=path)
    for headers, status, code in (
            (["Origin: http://example.test", "Content-Type: application/json"], 403, b'{"error":"invalid_origin"}'),
            ([f"Origin: http://{own}", "X-Noko-CSRF: " + "0" * 64, "Content-Type: application/json"], 403,
             b'{"error":"invalid_csrf"}')):
        expect(server.get("/api/v1/executions/7", headers, method="POST", payload=b"{}"), status, code)
    expect(server.get(sources, ["X-Noko-Profile: default", "X-Noko-Profile: default"]), 403,
           b'{"error":"invalid_profile"}')
    expect(server.raw(f"GET {sources} HTTP/1.1\r\nHost: example.test\r\n\r\n".encode()), 403,
           b'{"error":"invalid_host"}')


def simultaneous(server, s):
    first = server.request("/api/v1/instances/alpha/executions")
    second = server.request("/api/v1/instances/beta/executions")
    with socket.create_connection(("127.0.0.1", server.port), timeout=30) as one, \
            socket.create_connection(("127.0.0.1", server.port), timeout=30) as two:
        one.sendall(first[:11])
        two.sendall(second[:17])
        one.sendall(first[11:-2])
        two.sendall(second[17:])
        expect(parse(read_all(two)), 200, list_body("default", "beta", [entry(9, s.nine)]))
        one.sendall(first[-2:])
        expect(parse(read_all(one)), 200, list_body("default", "alpha", [entry(7, s.seven)]))
    # A body that arrives after the head is refused only once it is complete.
    head = server.request("/api/v1/executions/7", ["Content-Length: 1"])
    with socket.create_connection(("127.0.0.1", server.port), timeout=30) as slow:
        slow.sendall(head)
        check(server.get("/healthz")[0] == 200, "another client was blocked")
        check(not select.select([slow], [], [], 0.2)[0], "answered before the body")
        slow.sendall(b"x")
        expect(parse(read_all(slow)), 400, BAD)
    with socket.create_connection(("127.0.0.1", server.port), timeout=30) as gone:
        gone.sendall(head)
    reads(server, "executions/9", 200, detail_body("default", "beta", "report", 9, s.nine))


def stale(s):
    """Changes after launch, then a restart that pins the new rows."""
    w = s.world
    args = s.args_a((7, "alpha"), (9, "beta"))
    with Server(w, *args) as server:
        cache = ["environment", "reload", "--instance", "alpha", "--output", "json"]
        status = ["environment", "status", "--instance", "alpha", "--output", "json"]
        loaded = w.run(*cache)
        check(loaded.returncode == 0, f"reload {loaded.stderr!r}")
        w.patch(s.a, "alpha", ["NEW_NAME"])
        alpha = w.revision(s.a, "alpha")
        reads(server, "instances/alpha/executions", 409, CONFLICT)
        reads(server, "instances/alpha/executions/7", 409, CONFLICT)
        reads(server, "executions/7", 409, CONFLICT)
        reads(server, "instances/alpha/executions/9", 404, NO_SESSION)
        reads(server, "executions/9", 200, detail_body("default", "beta", "report", 9, s.nine))
        reads(server, "instances/alpha/environment", 200,
              environment_body("default", "alpha", alpha, ["ALPHA_TOKEN", "NEW_NAME", "ZED"]))
        # The console read did not publish the new names into the live cache.
        kept = w.run(*status)
        check(kept.returncode == 0 and kept.stdout == loaded.stdout, f"cache changed {kept.stdout!r}")
        server.stop()

    with Server(w, *args) as server:
        reads(server, "executions/7", 200, detail_body("default", "alpha", "report", 7, s.seven))
        image = s.a / "instances.img"
        saved = image.read_bytes()
        image.write_bytes(b"not a database" * 64)
        for path in ("instances/alpha/executions", "instances/alpha/environment", "executions/7"):
            reads(server, path, 503, DOWN)
        reads(server, "workflows/sources", 200, sources_body("default", ["audit", "report"]))
        image.write_bytes(saved)
        s.a.chmod(0o755)
        reads(server, "executions/7", 503, DOWN)
        s.a.chmod(0o700)
        reads(server, "executions/7", 200, detail_body("default", "alpha", "report", 7, s.seven))
        w.instance(s.a, "remove", "--identity", "beta", "--if-revision", w.revision(s.a, "beta"))
        reads(server, "instances/beta/executions", 404, NO_INSTANCE)
        reads(server, "instances/beta/executions/9", 404, NO_INSTANCE)
        reads(server, "executions/9", 404, NO_SESSION)
        reads(server, "instances/beta/environment", 409, CONFLICT)
        server.stop()
    refused_start(w, args, "a removed instance")


def refused_start(world, args, what):
    done = world.run("serve", "--port", "0", *args, timeout=30)
    check(done.returncode == 1 and not done.stdout, f"{what}: exit {done.returncode}")
    check(done.stderr == REFUSED, f"{what}: {done.stderr!r}")
    check(not world.record.exists(), f"{what}: published")


def startup(s):
    w = s.world
    bad = w.directory("bad")
    good = plan("report", "x")
    cases = {
        "loose file": private_file(bad / "loose.json", good, 0o644),
        "missing file": bad / "absent.json",
        "invalid text": private_file(bad / "invalid.json", "{"),
        "agent plan": private_file(bad / "agent.json", plan("report", "", node={"id": "n", "kind": "agent"})),
        "oversized": private_file(bad / "large.json", b" " * (1024 * 1024 + 1)),
    }
    target = private_file(bad / "target.json", good)
    os.symlink(target, bad / "link.json")
    cases["symlink"] = bad / "link.json"
    linked = private_file(bad / "once.json", good)
    os.link(linked, bad / "twice.json")
    cases["hard link"] = linked
    loose = w.directory("loose-docs")
    cases["loose directory"] = private_file(loose / "report.json", good)
    loose.chmod(0o755)
    for what, path in cases.items():
        refused_start(w, ["--console-source", path], what)
    refused_start(w, ["--console-source", s.report, "--console-source", s.report_b], "duplicate workflow")

    base = ["--store", s.a, "--scope", "user", "--console-source", s.report, "--console-source", s.audit]
    runs = ["--console-runs", s.runs_a]
    refused_start(w, base + runs + ["--console-run", 7, "nobody"], "unknown instance")
    refused_start(w, base + runs + ["--console-run", 99, "alpha"], "unknown run")
    refused_start(w, base + runs + ["--console-run", 7, "delta"], "another workflow")
    refused_start(w, base + ["--console-runs", s.runs_b, "--console-run", 7, "alpha"], "another plan")
    refused_start(w, ["--store", s.a, "--scope", "user", "--console-source", s.report_b, *runs,
                      "--console-run", 7, "alpha"], "another source revision")
    corrupt = w.base / "runs-corrupt"
    shutil.copytree(s.runs_a, corrupt)
    journal = corrupt / f"{7:016x}" / "journal"
    data = bytearray(journal.read_bytes())
    data[len(data) // 2] ^= 1
    journal.write_bytes(bytes(data))
    refused_start(w, base + ["--console-runs", corrupt, "--console-run", 7, "alpha"], "corrupt journal")
    s.runs_a.chmod(0o755)
    refused_start(w, base + runs + ["--console-run", 7, "alpha"], "loose run root")
    s.runs_a.chmod(0o700)
    for args in (["--console-source", "relative.json"], [*base, *runs],
                 [*base, *runs, "--console-run", "07", "alpha"],
                 [*base, *runs, "--console-run", 7, "alpha", "--console-run", 7, "beta"],
                 ["--console-source", s.report, *runs, "--console-run", 7, "alpha"]):
        done = w.run("serve", "--port", "0", *args, timeout=30)
        check(done.returncode == 2 and not done.stdout, f"usage {args}: exit {done.returncode}")
        check(str(w.base).encode() not in done.stderr, "argument echoed")


def legacy(world, s):
    with Server(world) as server:
        defaults(server)
        server.stop()
    # A store without console grants is never read by these routes.
    with Server(world, "--store", s.a, "--scope", "user") as server:
        image = s.a / "instances.img"
        saved = image.read_bytes()
        image.write_bytes(b"not a database" * 64)
        defaults(server)
        image.write_bytes(saved)
        server.stop()


def granted(world, s):
    """A configuration grant changes bootstrap facts and no console read."""
    owner = Owner(world.binary, world.directory("config-home"), world.env)
    owner.adopt()
    mount = ["--profile-dir", str(owner.root)]
    with Server(world, *mount) as server:
        defaults(server)
        server.stop()
    with Server(world, *s.args_a((7, "alpha"), (9, "beta")), *mount) as server:
        reads(server, "workflows/sources", 200, sources_body("default", ["audit", "report"]))
        reads(server, "workflows/sources/report/definition", 200, definition_body("default", "report", 1, 1, 0))
        reads(server, "instances/alpha/executions", 200, list_body("default", "alpha", [entry(7, s.seven)]))
        reads(server, "instances/alpha/executions/7", 200,
              detail_body("default", "alpha", "report", 7, s.seven))
        reads(server, "executions/9", 200, detail_body("default", "beta", "report", 9, s.nine))
        reads(server, "instances/alpha/environment", 200,
              environment_body("default", "alpha", s.world.revision(s.a, "alpha"), ["ALPHA_TOKEN", "ZED"]))
        server.stop()


def large(world):
    """A reply far beyond the small frame, with a reader that waits."""
    docs = world.directory("wide")
    names = [f"{at:02d}" + "w" * 126 for at in range(16)]
    args = []
    for name in names:
        args += ["--console-source", private_file(docs / f"{name[:2]}.json", plan(name, "x"))]
    with Server(world, *args) as server:
        expected = sources_body("default", names)
        check(len(expected) > 4096, "the reply is not large")
        with socket.socket() as slow:
            slow.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 1024)
            slow.settimeout(30)
            slow.connect(("127.0.0.1", server.port))
            slow.sendall(server.request("/api/v1/workflows/sources"))
            reads(server, "workflows/sources", 200, expected)
            expect(parse(read_all(slow)), 200, expected)
        reads(server, f"workflows/sources/{names[15]}/definition", 200,
              definition_body("default", names[15], 1, 1, 0))
        server.stop()


def main(argv):
    if len(argv) < 3:
        sys.exit("usage: cli.py WORK NOKO...")
    work = Path(argv[1]).resolve(strict=True)
    for binary in argv[2:]:
        binary = Path(binary).resolve(strict=True)
        mode = binary.parent.name
        world = World(work, binary, mode)
        s = Stores(world)
        for name, case in (("legacy", lambda: legacy(world, s)), ("granted", lambda: granted(world, s)),
                           ("isolation", lambda: isolation(s)),
                           ("startup", lambda: startup(s)), ("large", lambda: large(world)),
                           ("stale", lambda: stale(s))):
            case()
            check(not world.record.exists(), f"{name}: record left behind")
            print(f"ok {mode} {name}", flush=True)
    for data in SEEN:
        for secret in (CANARY, MARKER, str(work)):
            check(secret.encode() not in data, "a private value was observed")


if __name__ == "__main__":
    main(sys.argv)
