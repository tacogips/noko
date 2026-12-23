#!/usr/bin/env python3
"""Acceptance of the loopback instance writes with real executables.

Usage: http.py WORK ORACLE NOKO... Every HOME, store, definition and run root is
synthetic and lives below WORK. Only loopback is used. Durable outcomes are read
by the ORACLE program from the run directory, never from HTTP responses.
"""
import hashlib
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
import time

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "local_web"))
from owner import Owner  # noqa: E402

CANARY = "CANARY-actions-51c9"
API_404 = b'{"error":{"code":"not_found","message":"Unknown API route"},"revision":2}'
CAP = 2 * 1024 * 1024
ROOT_PATH = "/api/v1/instances"


def check(condition, what):
    if not condition:
        raise AssertionError(what)


def plan(text="synthetic-first", workflow="report", kind="literal"):
    node = {"id": "n", "kind": kind}
    if kind == "literal":
        node["text"] = text
    return json.dumps({"format": "noko-plan-1", "id": workflow, "entryStepId": "s", "nodes": [node],
                       "steps": [{"id": "s", "nodeId": "n"}], "transitions": []})


class World:
    def __init__(self, work, binary, oracle, name):
        self.binary, self.oracle = str(binary), str(oracle)
        self.base = Path(tempfile.mkdtemp(prefix=name + ".", dir=work))
        self.home, self.store, self.runs, self.defs = (self.base / n for n in ("home", "store", "runs", "defs"))
        for path in (self.home, self.store, self.runs, self.defs):
            path.mkdir(mode=0o700)
            path.chmod(0o700)
        self.definition = self.defs / "plan.json"
        self.define(plan())
        self.sentinel = self.base / "sentinel"
        self.sentinel.write_text(CANARY)
        self.env = {"HOME": str(self.home), "PATH": "/usr/bin:/bin", "TMPDIR": str(self.base),
                    "TMP": str(self.base), "TEMP": str(self.base), "XDG_CONFIG_HOME": str(self.base / "config"),
                    "XDG_DATA_HOME": str(self.base / "data"), "XDG_STATE_HOME": str(self.base / "state"),
                    "XDG_CACHE_HOME": str(self.base / "cache")}
        self.record = self.home / ".noko" / "serve-web.json"

    def write_env(self):
        return {**self.env, "NOKO_WEB_INSTANCE_WRITES": "1",
                "NOKO_WEB_INSTANCE_DEFINITION": str(self.definition), "NOKO_WEB_INSTANCE_RUNS": str(self.runs)}

    def define(self, text):
        self.definition.write_text(text)
        self.definition.chmod(0o600)

    def instance(self, verb, identity, *rest, profile="default"):
        result = subprocess.run([self.binary, "instance", verb, "--store", str(self.store), "--profile", profile,
                                 "--scope", "user", "--identity", identity, *map(str, rest)],
                                env=self.env, cwd=self.base, stdin=subprocess.DEVNULL, capture_output=True,
                                timeout=30)
        check(result.returncode == 0, f"instance {verb}: {result.returncode} {result.stderr!r}")
        return result.stdout

    def image(self):
        path = self.store / "instances.img"
        return path.read_bytes() if path.exists() else None

    def child(self, identity, profile="default"):
        digest = hashlib.sha256()
        for part in ("user", profile, identity):
            digest.update(len(part).to_bytes(4, "big") + part.encode())
        return self.runs / ("i-" + digest.hexdigest())

    def run_count(self, identity):
        path = self.child(identity)
        return len([p for p in path.iterdir() if p.is_dir()]) if path.exists() else 0

    def outcome(self, identity, session):
        result = subprocess.run([self.oracle, "read", str(self.child(identity)), session, str(self.definition)],
                                env=self.env, cwd=self.base, stdin=subprocess.DEVNULL, capture_output=True,
                                timeout=30)
        check(result.returncode == 0, f"oracle: {result.stderr!r}")
        lines = result.stdout.decode().splitlines()
        return dict(line.split("=", 1) if "=" in line else (line, "") for line in lines)

    def succeeded(self, identity, session, text):
        got = self.outcome(identity, session)
        check(got == {"cause": "Succeeded", "sink_size": str(len(text)),
                      "sink": hashlib.sha256(text.encode()).hexdigest(), "definition_matches": "true",
                      "policy_matches": "true"}, f"durable outcome {got}")


class Hold:
    """The test owns the run directory's runstore lock."""

    def __init__(self, world, identity):
        path = world.child(identity)
        path.mkdir(mode=0o700, exist_ok=True)
        path.chmod(0o700)
        self.process = subprocess.Popen([world.oracle, "hold", str(path)], env=world.env, cwd=world.base,
                                        stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        ready = select.select([self.process.stdout], [], [], 20)[0]
        if not ready or self.process.stdout.readline() != b"held\n":
            self.release()
            raise AssertionError("the lock was not held")

    def release(self):
        if self.process.poll() is None:
            try:
                self.process.communicate(timeout=10)
            except subprocess.TimeoutExpired:
                self.process.kill()
                self.process.communicate()

    def __enter__(self):
        return self

    def __exit__(self, *_):
        self.release()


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


class Server:
    def __init__(self, world, profile="default", env=None, extra=()):
        argv = [world.binary, "serve", "--port", "0", "--profile", profile, "--store", str(world.store),
                "--scope", "user", *extra]
        self.profile = profile
        self.process = subprocess.Popen(argv, env=env or world.write_env(), cwd=world.base,
                                        stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        try:
            check(select.select([self.process.stdout], [], [], 30)[0], "no readiness line")
            match = re.fullmatch(rb"http://127\.0\.0\.1:([1-9][0-9]*)\n", os.read(self.process.stdout.fileno(), 256))
            check(match, "readiness line shape")
            self.port = int(match.group(1))
            self.token = json.loads(self.raw("GET", "/api/v1/bootstrap")[1])["csrfToken"]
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

    def finish(self):
        out, err = self.process.communicate(timeout=30)
        check(self.process.returncode == 0 and out == b"" and err == b"",
              f"host exit {self.process.returncode} {err!r}")

    def stop(self, signum=signal.SIGINT):
        self.process.send_signal(signum)
        self.finish()

    def exchange(self, data, finish=False):
        with socket.create_connection(("127.0.0.1", self.port), timeout=30) as sock:
            try:
                sock.sendall(data)
                if finish:
                    sock.shutdown(socket.SHUT_WR)
            except (BrokenPipeError, ConnectionResetError):
                pass
            reply = read_all(sock)
        head, separator, body = reply.partition(b"\r\n\r\n")
        check(separator, "incomplete response")
        check(b"Cache-Control: no-store" in head or b" 404 " in head.split(b"\r\n")[0], "cacheable response")
        return int(head.split(b" ")[1]), body

    def raw(self, method, path, headers=(), body=b""):
        lines = [f"{method} {path} HTTP/1.1", f"Host: 127.0.0.1:{self.port}", *headers]
        if method == "POST":
            lines.append(f"Content-Length: {len(body)}")
        return self.exchange(("\r\n".join(lines) + "\r\n\r\n").encode() + body)

    def headers(self, **changed):
        values = {"Origin": f"http://127.0.0.1:{self.port}", "X-Noko-CSRF": self.token,
                  "X-Noko-Profile": self.profile, "Content-Type": "application/json"}
        for key, value in changed.items():
            values[key.replace("_", "-")] = value
        return [f"{key}: {value}" for key, value in values.items() if value is not None]

    def post(self, suffix, body, chunked=False, **changed):
        data = body if isinstance(body, bytes) else json.dumps(body).encode()
        if not chunked:
            return self.raw("POST", ROOT_PATH + suffix, self.headers(**changed), data)
        lines = [f"POST {ROOT_PATH + suffix} HTTP/1.1", f"Host: 127.0.0.1:{self.port}", *self.headers(**changed),
                 "Transfer-Encoding: chunked"]
        parts = b"".join(b"%x\r\n%s\r\n" % (len(data[i:i + 7]), data[i:i + 7]) for i in range(0, len(data), 7))
        return self.exchange(("\r\n".join(lines) + "\r\n\r\n").encode() + parts + b"0\r\n\r\n")

    def create(self, identity, workflow="report", **kw):
        return self.post("", {"identity": identity, "workflow": workflow}, **kw)

    def act(self, identity, operation, generation, **kw):
        if operation in ("start", "stop"):
            return self.post(f"/{identity}/actions", {"generation": str(generation), "action": operation}, **kw)
        return self.post(f"/{identity}/{operation}", {"generation": str(generation)}, **kw)

    def cancel_session(self, identity, session, generation, **kw):
        return self.post(f"/{identity}/executions/{session}/cancel", {"generation": str(generation)}, **kw)

    def settle(self, identity, generation, limit=25):
        deadline = time.monotonic() + limit
        while True:
            status, body = self.create(identity)
            check(status == 200, f"poll {status} {body!r}")
            got = json.loads(body)
            if got["state"] == "open":
                check(got == state(identity, generation, "open"), f"settled {got}")
                return
            check(time.monotonic() < deadline, "session never settled")
            time.sleep(0.05)


def state(identity, generation, name, session=None):
    value = {"identity": identity, "generation": str(generation), "state": name}
    if session is not None:
        value["sessionId"] = session
    return value


def ok(response, status, identity, generation, name, session=None):
    got_status, body = response
    check(got_status == status, f"status {got_status} {body!r} wanted {status}")
    check(json.loads(body) == state(identity, generation, name, session), f"state {body!r}")


def refused(response, status, code):
    check(response == (status, b'{"error":"' + code.encode() + b'"}'), f"{response} wanted {status} {code}")


def launched(response, identity, generation):
    status, body = response
    check(status == 202, f"run {status} {body!r}")
    session = json.loads(body)["sessionId"]
    check(re.fullmatch(r"[1-9][0-9]{0,19}", session), "session shape")
    check(json.loads(body) == state(identity, generation, "running", session), f"receipt {body!r}")
    return session


def opened(server, identity):
    ok(server.create(identity), 201, identity, 1, "stopped")
    ok(server.act(identity, "start", 1), 200, identity, 2, "open")


def startup(work, binary, oracle):
    w = World(work, binary, oracle, "startup")
    good = w.write_env()
    inside = w.store / "runs"
    inside.mkdir(mode=0o700)
    loose = w.base / "loose"
    loose.mkdir()
    loose.chmod(0o755)
    link = w.base / "link"
    link.symlink_to(w.runs)
    in_runs = w.runs / "plan.json"
    in_runs.write_text(plan())
    in_runs.chmod(0o600)
    public = w.defs / "public.json"
    public.write_text(plan())
    public.chmod(0o644)
    cases = [{"NOKO_WEB_INSTANCE_WRITES": "yes"}, {"NOKO_WEB_INSTANCE_RUNS": ""},
             {"NOKO_WEB_INSTANCE_DEFINITION": ""}, {"NOKO_WEB_INSTANCE_RUNS": str(inside)},
             {"NOKO_WEB_INSTANCE_RUNS": str(w.base)}, {"NOKO_WEB_INSTANCE_RUNS": str(loose)},
             {"NOKO_WEB_INSTANCE_RUNS": str(link)}, {"NOKO_WEB_INSTANCE_DEFINITION": str(in_runs)},
             {"NOKO_WEB_INSTANCE_DEFINITION": str(public)},
             {"NOKO_WEB_INSTANCE_DEFINITION": str(w.defs / "absent")}]
    for change in cases:
        result = subprocess.run([w.binary, "serve", "--port", "0", "--store", str(w.store), "--scope", "user"],
                                env={**good, **change}, cwd=w.base, stdin=subprocess.DEVNULL,
                                capture_output=True, timeout=30)
        check(result.returncode == 1 and not result.stdout, f"unsafe startup accepted {change}")
        check(result.stderr == b"noko serve: error: instance write authority is unavailable or ambiguous\n",
              f"diagnostic {result.stderr!r}")
        check(not w.record.exists(), "refused startup published")


def disabled(work, binary, oracle):
    w = World(work, binary, oracle, "disabled")
    with Server(w, env=w.env) as s:
        refused(s.create("a"), 403, "writes_disabled")
        refused(s.act("a", "runs", 1), 403, "writes_disabled")
        refused(s.create("a", Origin=None), 403, "invalid_origin")
        check(s.raw("GET", ROOT_PATH) == (404, API_404), "read dispatch changed")
        check(s.raw("POST", "/api/v1/other", s.headers(), b"{}") == (404, API_404), "other dispatch changed")
        s.stop()
    check(w.image() is None and not list(w.runs.iterdir()), "disabled writes had effects")


def capabilities(server):
    return json.loads(server.raw("GET", "/api/v1/bootstrap")[1])["capabilities"]


def granted(work, binary, oracle):
    """A configuration grant keeps the instance action authority of each mode."""
    w = World(work, binary, oracle, "granted")
    owner = Owner(w.binary, w.base, w.env)
    owner.adopt()
    grant = ("--profile-dir", str(owner.root))
    with Server(w, env=w.env, extra=grant) as s:
        check(capabilities(s) == ["workflows"], "disabled writes advertised")
        refused(s.create("a"), 403, "writes_disabled")
        s.stop()
    check(w.image() is None and not list(w.runs.iterdir()), "disabled writes had effects")
    with Server(w, extra=grant) as s:
        check(capabilities(s) == ["workflows", "instance-actions"], "instance actions not advertised")
        opened(s, "a")
        s.stop()


def gates(work, binary, oracle):
    w = World(work, binary, oracle, "gates")
    body = {"identity": "a", "workflow": "report"}
    with Server(w) as s:
        refused(s.post("", body, Origin=None), 403, "invalid_origin")
        refused(s.post("", body, Origin="http://example.test"), 403, "invalid_origin")
        refused(s.post("", body, X_Noko_CSRF=None), 403, "invalid_csrf")
        refused(s.post("", body, X_Noko_CSRF="0" * 64), 403, "invalid_csrf")
        refused(s.post("", body, X_Noko_Profile=None), 403, "invalid_profile")
        refused(s.post("", body, X_Noko_Profile="other"), 403, "invalid_profile")
        refused(s.post("", body, X_Riela_Profile="default"), 403, "invalid_profile")
        refused(s.post("", body, X_Riela_CSRF=s.token), 403, "invalid_csrf")
        refused(s.post("", body, Content_Type="text/plain"), 415, "json_content_type_required")
        refused(s.post("", body, Content_Type=None), 415, "json_content_type_required")
        bearer = s.post("", body, X_Noko_CSRF=None, Authorization="Bearer " + CANARY)
        refused(bearer, 403, "invalid_csrf")
        refused(s.post("?x=1", body), 400, "invalid_path")
        refused(s.post("/%61/runs", {"generation": "1"}), 400, "invalid_path")
        check(s.raw("GET", ROOT_PATH + "/a/runs") == (404, API_404), "wrong method changed")
        check(s.raw("PUT", ROOT_PATH, s.headers()) == (404, API_404), "wrong method changed")
        for bad in (b"", b"[]", b"{", b'{"identity":"a","identity":"a","workflow":"report"}',
                    b'{"identity":"a","workflow":"report","x":"' + CANARY.encode() + b'"}',
                    b'{"identity":"a","workflow":"report"}{}', b'{"identity":"a","workflow":7}',
                    b'{"identity":"\xff","workflow":"report"}'):
            refused(s.post("", bad), 400, "invalid_request_body")
            refused(s.post("", bad, chunked=True), 400, "invalid_request_body")
        refused(s.create(".."), 400, "invalid_id")
        refused(s.create("f" * 64), 400, "invalid_id")
        refused(s.act("a", "runs", "01"), 400, "invalid_id")
        refused(s.cancel_session("a", "0", 1), 400, "invalid_id")
        refused(s.act("a", "runs", 1), 404, "unknown_instance")
        head = "\r\n".join([f"POST {ROOT_PATH} HTTP/1.1", f"Host: 127.0.0.1:{s.port}", *s.headers()]) + "\r\n"
        check(s.exchange((head + "Content-Length: 64\r\n\r\n{").encode(), finish=True) ==
              (400, b'{"error":"invalid_request_body"}'), "short body")
        chunked = head + "Transfer-Encoding: chunked\r\n\r\n"
        check(s.exchange((chunked + "5\r\n{\"ide").encode(), finish=True) ==
              (400, b'{"error":"invalid_request_body"}'), "short chunked body")
        check(s.exchange((chunked + "zz\r\n").encode()) == (400, b'{"error":"invalid_request_body"}'), "bad chunk")
        check(s.exchange((chunked + "200001\r\n").encode()) == (413, b'{"error":"body_too_large"}'), "chunk cap")
        check(s.exchange((head + f"Content-Length: {CAP + 1}\r\n\r\n").encode()) ==
              (413, b'{"error":"body_too_large"}'), "announced cap")
        check(w.image() is None and not list(w.runs.iterdir()), "a refused request had effects")
        exact = json.dumps(body).encode()
        ok(s.post("", exact + b" " * (CAP - len(exact))), 201, "a", 1, "stopped")
        ok(s.create("b", chunked=True), 201, "b", 1, "stopped")
        s.stop()


def lifecycle(work, binary, oracle):
    w = World(work, binary, oracle, "lifecycle")
    with Server(w) as s:
        ok(s.create("a"), 201, "a", 1, "stopped")
        row = w.instance("show", "a")
        image = w.image()
        ok(s.create("a"), 200, "a", 1, "stopped")
        refused(s.create("a", "other"), 409, "workflow_conflict")
        refused(s.create("z", "other"), 422, "workflow_mismatch")
        refused(s.act("a", "runs", 1), 409, "instance_stopped")
        ok(s.act("a", "stop", 1), 200, "a", 1, "stopped")
        check(not list(w.runs.iterdir()), "create or stop launched work")
        ok(s.act("a", "start", 1), 200, "a", 2, "open")
        ok(s.act("a", "start", 1), 200, "a", 2, "open")
        ok(s.act("a", "start", 2), 200, "a", 2, "open")
        refused(s.act("a", "cancel", 2), 409, "not_running")
        ok(s.act("a", "stop", 2), 200, "a", 3, "stopped")
        refused(s.act("a", "stop", 2 + 7), 409, "stale_generation")
        ok(s.act("a", "start", 3, chunked=True), 200, "a", 4, "open")
        first = s.act("a", "runs", 4)
        session = launched(first, "a", 5)
        s.settle("a", 5)
        w.succeeded("a", session, "synthetic-first")
        check(s.act("a", "runs", 4) == first and w.run_count("a") == 1, "a repeat dispatched again")
        refused(s.act("a", "runs", 3), 409, "stale_generation")
        second = launched(s.act("a", "runs", 5, chunked=True), "a", 6)
        check(second != session, "session identity repeated")
        s.settle("a", 6)
        check(w.run_count("a") == 2 and w.image() == image and w.instance("show", "a") == row,
              "execution rewrote the birth record")

        # Deterministic active state: the test owns the run directory.
        opened(s, "b")
        with Hold(w, "b") as hold:
            first = s.act("b", "runs", 2)
            active = launched(first, "b", 3)
            check(s.act("b", "runs", 2) == first, "repeat while active")
            refused(s.act("b", "runs", 1), 409, "stale_generation")
            refused(s.act("b", "runs", 3), 409, "instance_busy")
            refused(s.act("b", "stop", 3), 409, "instance_busy")
            refused(s.act("b", "reload", 3), 409, "instance_busy")
            ok(s.create("b"), 200, "b", 3, "running", active)
            refused(s.cancel_session("b", session, 3), 404, "unknown_execution")
            refused(s.cancel_session("a", active, 6), 404, "unknown_execution")
            # An unrelated instance runs while this one is held.
            other = launched(s.act("a", "runs", 6), "a", 7)
            s.settle("a", 7)
            w.succeeded("a", other, "synthetic-first")
            latched = s.act("b", "cancel", 3, chunked=True)
            ok(latched, 202, "b", 3, "cancelling", active)
            check(s.act("b", "cancel", 3) == latched, "repeat cancel")
            ok(s.cancel_session("b", active, 3), 200, "b", 3, "cancelling", active)
            hold.release()
            s.settle("b", 3)
        check(w.outcome("b", active)["cause"] == "Cancelled" and w.run_count("b") == 1, "durable cancellation")
        check(s.act("b", "cancel", 3) == latched, "receipt after settlement")
        refused(s.cancel_session("b", active, 3), 409, "not_running")

        with Hold(w, "b") as hold:
            active = launched(s.act("b", "runs", 3), "b", 4)
            ok(s.cancel_session("b", active, 4, chunked=True), 202, "b", 4, "cancelling", active)
            hold.release()
            s.settle("b", 4)
        check(w.outcome("b", active)["cause"] == "Cancelled", "cancel by session")

        # Held past the wait limit: the session ends without a durable run.
        opened(s, "c")
        with Hold(w, "c"):
            launched(s.act("c", "runs", 2), "c", 3)
            s.settle("c", 3)
            check(w.run_count("c") == 0, "a run appeared without ownership")

        # A concurrent cancel and run never leaves a signal on a later session.
        refused(s.act("c", "cancel", 3), 409, "not_running")
        after = launched(s.act("c", "runs", 3), "c", 4)
        s.settle("c", 4)
        w.succeeded("c", after, "synthetic-first")
        s.stop(signal.SIGTERM)
    check(not w.record.exists(), "record left after SIGTERM")
    check(w.sentinel.read_text() == CANARY, "unrelated file changed")

    with Server(w) as s:
        refused(s.act("a", "runs", 7), 404, "unknown_instance")
        ok(s.create("a"), 200, "a", 1, "stopped")
        check(w.instance("show", "a") == row and w.run_count("a") == 3, "restart changed durable state")
        s.stop()


def shutdown(work, binary, oracle):
    w = World(work, binary, oracle, "shutdown")
    with Server(w) as s:
        opened(s, "a")
        with Hold(w, "a") as hold:
            active = launched(s.act("a", "runs", 2), "a", 3)
            s.process.send_signal(signal.SIGTERM)
            time.sleep(0.5)
            check(s.process.poll() is None, "the host left an owned session behind")
            hold.release()
            s.finish()
    check(not w.record.exists(), "record left after shutdown")
    check(w.outcome("a", active)["cause"] == "Cancelled", "shutdown did not cancel durably")


def reload(work, binary, oracle):
    w = World(work, binary, oracle, "reload")
    with Server(w) as s:
        ok(s.create("a"), 201, "a", 1, "stopped")
        row = w.instance("show", "a")
        ok(s.act("a", "reload", 1), 200, "a", 1, "stopped")
        w.define(plan("synthetic-second"))
        changed = s.act("a", "reload", 1, chunked=True)
        ok(changed, 200, "a", 2, "stopped")
        check(s.act("a", "reload", 1) == changed, "repeat reload")
        ok(s.act("a", "start", 2), 200, "a", 3, "open")
        session = launched(s.act("a", "runs", 3), "a", 4)
        s.settle("a", 4)
        w.succeeded("a", session, "synthetic-second")
        check(w.instance("show", "a") == row, "reload rewrote the row")
        agent = json.dumps({"format": "noko-plan-1", "id": "report", "entryStepId": "s",
                            "nodes": [{"id": "n", "kind": "agent"}], "steps": [{"id": "s", "nodeId": "n"}],
                            "transitions": []})
        for bad, status, code in (("{", 422, "plan_rejected"), (agent, 422, "plan_rejected"),
                                  (plan(workflow="other"), 409, "row_conflict")):
            w.define(bad)
            refused(s.act("a", "reload", 4), status, code)
        w.definition.unlink()
        refused(s.act("a", "reload", 4), 500, "definition_unavailable")
        # The old plan still runs after every failed reload.
        session = launched(s.act("a", "runs", 4), "a", 5)
        s.settle("a", 5)
        w.define(plan("synthetic-second"))
        w.succeeded("a", session, "synthetic-second")

        w.define(agent)
        refused(s.create("z"), 422, "plan_rejected")
        w.define(plan(kind="fail"))
        opened(s, "f")
        session = launched(s.act("f", "runs", 2), "f", 3)
        s.settle("f", 3)
        check(w.outcome("f", session)["cause"] == "Failed", "application failure")
        s.stop()


def faults(work, binary, oracle):
    w = World(work, binary, oracle, "faults")
    with Server(w) as s:
        w.store.chmod(0o500)
        refused(s.create("a"), 500, "storage")
        w.store.chmod(0o700)
        check(w.image() is None, "a failed create wrote")
        opened(s, "a")
        w.runs.chmod(0o500)
        refused(s.act("a", "runs", 2), 500, "storage")
        w.runs.chmod(0o700)
        check(not list(w.runs.iterdir()), "a refused run created a directory")
        ok(s.create("a"), 200, "a", 2, "open")
        session = launched(s.act("a", "runs", 2), "a", 3)
        s.settle("a", 3)
        w.succeeded("a", session, "synthetic-first")
        w.child("a").chmod(0o500)
        refused(s.act("a", "runs", 3), 500, "storage")
        w.child("a").chmod(0o700)
        check(w.run_count("a") == 1, "a refused run left a run")

        w.instance("remove", "a", "--if-revision", 1)
        refused(s.act("a", "runs", 3), 409, "row_removed")
        refused(s.create("a"), 409, "row_removed")
        w.instance("create", "a", "--workflow", "report", "--definition", w.definition, "--display-name",
                   "Synthetic", "--if-revision", 2)
        refused(s.act("a", "runs", 3), 409, "row_conflict")
        check(w.run_count("a") == 1, "a conflicting row ran")

        for at in range(31):
            ok(s.create(f"n{at}"), 201, f"n{at}", 1, "stopped")
        refused(s.create("over"), 503, "capacity")

        record = w.record.read_bytes()
        w.record.write_bytes(record.replace(b'"port"', b'"prot"'))
        refused(s.act("n0", "start", 1), 503, "unavailable")
        w.record.write_bytes(record)
        ok(s.act("n0", "start", 1), 200, "n0", 2, "open")
        s.stop()

    with Server(w, profile="team") as s:
        refused(s.act("n0", "runs", 2), 404, "unknown_instance")
        refused(s.post("", {"identity": "n0", "workflow": "report"}, X_Noko_Profile="default"), 403,
                "invalid_profile")
        ok(s.create("n0"), 201, "n0", 1, "stopped")
        s.stop()


def main(argv):
    if len(argv) < 4:
        sys.exit("usage: http.py WORK ORACLE NOKO...")
    work = Path(argv[1]).resolve(strict=True)
    oracle = Path(argv[2]).resolve(strict=True)
    for binary in argv[3:]:
        binary = Path(binary).resolve(strict=True)
        for case in (startup, disabled, granted, gates, lifecycle, shutdown, reload, faults):
            case(work, binary, oracle)
            print(f"ok {binary.parent.name} {case.__name__}", flush=True)


if __name__ == "__main__":
    main(sys.argv)
