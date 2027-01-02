#!/usr/bin/env python3
"""Black box checks of traces (docs/migration/noko-otlp-traces.md section 11).

    check.py source                     source rules
    check.py process BINARY SCRATCH     real runs against loopback receivers:
                                        BINARY is the runhost driver or noko;
                                        the resume case needs the driver
    check.py noko NOKO SCRATCH          the run by name from a catalog
    check.py case NAME BINARY SCRATCH   one group, for mutations.py

Every directory is below SCRATCH, every child has its own HOME and only the
listed variables. The only network use is 127.0.0.1. Expected values are
written here from the design, never taken from the product."""
import json
import os
from pathlib import Path
import re
import selectors
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time
import traceback
from collections import namedtuple
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

ROOT = Path(__file__).resolve().parents[2]
sys.path.append(str(ROOT / "tests" / "command_steps"))
from children import run_jobs  # noqa: E402
TIMEOUT = 1800
SECRET = "canary-secret-value-6f1d0c9a"
CANARY = b"canary"

LOCK = threading.Lock()
checks = 0
failures = []


def expect(condition, what):
    global checks
    with LOCK:
        checks += 1
        if not condition:
            failures.append(what)
            print("FAIL " + what, flush=True)


def describe(done):
    return "rc=%s out=%s err=%s" % (done.returncode, done.stdout[-400:], done.stderr[-400:])


# ---------------------------------------------------------------- children

Drained = namedtuple("Drained", "out err first running stalled")


def drain(child, deadline):
    """Reads both pipes of `child` together until they close and the child ends,
    under one monotonic deadline that the caller sets at the launch. `first` is
    when the first whole line of stdout had arrived, or None, and `running`
    whether the child had not ended then. At the deadline only this child is
    killed and `stalled` is set. The child is reaped on every return."""
    got = {child.stdout: bytearray(), child.stderr: bytearray()}
    first, running, stalled = None, False, True
    try:
        with selectors.DefaultSelector() as ready:
            for pipe in got:
                ready.register(pipe.fileno(), selectors.EVENT_READ, pipe)
            while ready.get_map() and time.monotonic() < deadline:
                for key, _ in ready.select(max(0, deadline - time.monotonic())):
                    data = os.read(key.fd, 65536)
                    if not data:
                        ready.unregister(key.fd)
                        continue
                    got[key.data] += data
                    if first is None and key.data is child.stdout and b"\n" in data:
                        first, running = time.monotonic(), child.poll() is None
            if not ready.get_map():
                try:
                    child.wait(timeout=max(0, deadline - time.monotonic()))
                    stalled = False
                except subprocess.TimeoutExpired:
                    pass
    finally:
        if child.poll() is None:
            child.kill()
        child.wait(timeout=30)
        for pipe in got:
            pipe.close()
    out, err = (bytes(got[pipe]).decode("utf-8", "replace") for pipe in got)
    return Drained(out, err, first, running, stalled)


def drain_controls():
    """The reader of the collector fault case against children that misbehave."""
    def run(program, limit):
        started = time.monotonic()
        child = subprocess.Popen([sys.executable, "-B", "-c", program], stdin=subprocess.DEVNULL,
                                 stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        got = drain(child, started + limit)
        ended = time.monotonic()
        expect(child.returncode is not None, "drain control leaves no child")
        return got, child.returncode, ended - started, (ended - got.first if got.first else None)

    for what, program in (("a partial line", "import sys, time; sys.stdout.write('half'); sys.stdout.flush(); "
                                             "time.sleep(100)"),
                          ("silence", "import time; time.sleep(100)")):
        got, code, spent, _ = run(program, 3)
        expect(got.stalled and got.first is None and code == -signal.SIGKILL and spent < 20,
               "drain control: %s is a bounded failure %r %r %.1f" % (what, got.stalled, code, spent))
    size = 4 * 1024 * 1024
    got, code, _, _ = run("import sys; sys.stderr.write('e' * %d); sys.stderr.flush(); print('line')" % size, 300)
    expect(not got.stalled and code == 0 and got.out == "line\n" and len(got.err) == size,
           "drain control: a full stderr does not hold stdout back %r %r" % (got.stalled, len(got.err)))
    got, code, _, after = run("import time; print('line', flush=True); time.sleep(3)", 300)
    expect(not got.stalled and code == 0 and got.out == "line\n" and got.running and after is not None and after >= 2,
           "drain control: the first line is timed before the exit %r %r" % (got.running, after))


# ---------------------------------------------------------------- receiver

class Receiver:
    """A collector on 127.0.0.1. mode: ok, 503, redirect, big or never."""

    def __init__(self, mode="ok", location=""):
        self.requests = []
        self.connections = 0
        self.mode = mode
        self.location = location
        self.release = threading.Event()
        owner = self

        class Handler(BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, *args):
                pass

            def do_POST(self):
                length = int(self.headers.get("Content-Length", "0"))
                body = self.rfile.read(length)
                owner.requests.append((self.requestline, list(self.headers.items()), body))
                if owner.mode == "never":
                    owner.release.wait(120)
                    return
                status, extra, answer = 200, [], b"{}"
                if owner.mode == "503":
                    status = 503
                elif owner.mode == "redirect":
                    status, extra = 302, [("Location", owner.location)]
                elif owner.mode == "big":
                    answer = b"x" * (65 * 1024)
                try:
                    self.send_response(status)
                    for name, value in extra:
                        self.send_header(name, value)
                    self.send_header("Content-Length", str(len(answer)))
                    self.send_header("Connection", "close")
                    self.end_headers()
                    self.wfile.write(answer)
                except (BrokenPipeError, ConnectionResetError):
                    pass
                self.close_connection = True

        class Server(ThreadingHTTPServer):
            daemon_threads = True

            def get_request(self):
                pair = super().get_request()
                owner.connections += 1
                return pair

            def handle_error(self, request, client_address):
                pass

        self.server = Server(("127.0.0.1", 0), Handler)
        self.port = self.server.server_address[1]
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()

    def url(self, path="/collector"):
        return "http://127.0.0.1:%d%s" % (self.port, path)

    def close(self):
        self.release.set()
        self.server.shutdown()
        self.server.server_close()
        self.thread.join(30)
        for line, headers, body in self.requests:
            seen = (line + repr(headers)).encode() + body
            expect(CANARY not in seen.lower(), "a canary reached the collector: %r" % seen[:600])


def closed_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


# ---------------------------------------------------------------- homes

class Home:
    """One private HOME, store and command directory, and one binary."""

    def __init__(self, binary, scratch, name):
        self.binary = str(Path(binary).resolve())
        self.prefix = ["workflow"] if Path(self.binary).name == "noko" else []
        self.root = Path(tempfile.mkdtemp(prefix="canary-" + name + ".", dir=scratch)).resolve()
        for part in ("home", "store", "work", "tmp"):
            (self.root / part).mkdir(mode=0o700)
        self.store, self.work = self.root / "store", self.root / "work"

    def env(self, extra):
        env = {"PATH": "/usr/bin:/bin", "HOME": str(self.root / "home"), "TMPDIR": str(self.root / "tmp"),
               "OTEL_EXPORTER_OTLP_HEADERS": "authorization=canary-header"}
        env.update(extra or {})
        return env

    def argv(self, verb, args):
        return [self.binary, *self.prefix, verb, "--store", str(self.store), "--run-id", "7", *args]

    def call(self, verb, *args, env=None):
        return subprocess.run(self.argv(verb, args), env=self.env(env), capture_output=True, text=True,
                              timeout=TIMEOUT, stdin=subprocess.DEVNULL, cwd=self.root)

    def grant(self):
        return ["--commands", str(self.work), "--authorize-launch"]

    def run(self, plan, env=None, grant=None):
        return self.call("run", *(self.grant() if grant is None else grant), plan, env=env)

    def write(self, document):
        path = self.root / "plan.json"
        path.write_text(json.dumps(document))
        return str(path)

    def plan(self, *commands, ids=None):
        """A literal step "start" followed by command steps in a chain."""
        ids = ids or (["start"] + ["make%s" % (i or "") for i in range(len(commands))])
        nodes = [{"id": "n0", "kind": "literal", "text": "canary-literal"}]
        for i, command in enumerate(commands):
            nodes.append({"id": "n%d" % (i + 1), "kind": "command", "command": command})
        return self.write({"format": "noko-plan-2", "id": "t", "entryStepId": ids[0], "nodes": nodes,
                           "steps": [{"id": step, "nodeId": node["id"]} for step, node in zip(ids, nodes)],
                           "transitions": [{"fromStepId": a, "target": {"kind": "local", "toStepId": b}}
                                           for a, b in zip(ids, ids[1:])]})


def shell(script, *args, output="status", **more):
    return {"argv": ["/bin/sh", "-c", script, *args], "output": output, **more}


def canary_command():
    return shell("echo canary-stdout; echo canary-stderr >&2", "canary-argument",
                 env=[{"name": "TOKEN", "secret": "CANARY_SECRET_NAME"}], output="stdout")


def endpoint(receiver, **more):
    return {"NOKO_OTEL_ENDPOINT": receiver.url(), "CANARY_SECRET_NAME": SECRET, **more}


def view(done):
    try:
        return json.loads(done.stdout)
    except ValueError:
        return {}


def cause(done):
    return (view(done).get("terminal") or {}).get("cause")


def spans(receiver):
    out = []
    for _, _, body in receiver.requests:
        for resource in json.loads(body)["resourceSpans"]:
            for scope in resource["scopeSpans"]:
                out.extend(scope["spans"])
    return out


def attributes(span):
    return [(a["key"], a["value"]["stringValue"]) for a in span["attributes"]]


def value_of(span, key):
    return dict(attributes(span)).get(key)


def named(receiver, name):
    return [s for s in spans(receiver) if s["name"] == name]


LOSS = "noko: traces: %d of %d spans were not delivered: %s\n"


# ---------------------------------------------------------------- cases

def case_trace(binary, scratch):
    h, r = Home(binary, scratch, "trace"), Receiver()
    try:
        plan = h.plan(canary_command())
        before = time.time_ns()
        done = h.run(plan, env=endpoint(r))
        after = time.time_ns()
        expect(done.returncode == 0 and cause(done) == "succeeded", "trace run " + describe(done))
        expect(done.stderr == "", "trace prints nothing on stderr " + describe(done))
        expect(len(r.requests) == 1, "trace sends one request, got %d" % len(r.requests))
        if len(r.requests) != 1:
            return
        line, headers, body = r.requests[0]
        expect(line == "POST /collector/v1/traces HTTP/1.1", "request line " + line)
        expect(headers == [("Host", "127.0.0.1:%d" % r.port), ("Content-Type", "application/json"),
                           ("Content-Length", str(len(body))), ("Connection", "close")], "headers %r" % headers)
        all_spans = spans(r)
        expect([s["name"] for s in all_spans] == ["step start", "step make", "noko workflow run"],
               "span names %r" % [s["name"] for s in all_spans])
        if len(all_spans) != 3:
            return
        start, make, root = all_spans
        expect(len({s["traceId"] for s in all_spans}) == 1 and len({s["spanId"] for s in all_spans}) == 3, "identifiers")
        expect("parentSpanId" not in root and start["parentSpanId"] == root["spanId"] == make["parentSpanId"], "parents")
        times = [int(root["startTimeUnixNano"]), int(start["startTimeUnixNano"]), int(start["endTimeUnixNano"]),
                 int(make["startTimeUnixNano"]), int(make["endTimeUnixNano"]), int(root["endTimeUnixNano"])]
        expect(times == sorted(times) and before <= times[0] and times[-1] <= after, "times %r" % times)

        def wanted(span, operation, component, count, status):
            ms = str((int(span["endTimeUnixNano"]) - int(span["startTimeUnixNano"])) // 1_000_000)
            want = [("operation", operation), ("component", component), ("count", count), ("duration_ms", ms),
                    ("status", status)]
            expect(attributes(span) == want, "attributes of %s %r" % (span["name"], attributes(span)))
            expect(span["status"] == {"code": 0} and span["kind"] == 1 and span["flags"] == 257, "status of " + span["name"])

        wanted(start, "step", "literal", "1", "success")
        wanted(make, "step", "command", "2", "success")
        wanted(root, "run 7", "workflow", "2", "succeeded")
    finally:
        r.close()


def case_failed_step(binary, scratch):
    h, r = Home(binary, scratch, "failed"), Receiver()
    try:
        done = h.run(h.plan(shell("exit 3")), env=endpoint(r))
        bare = Home(binary, scratch, "failed_bare")
        same = bare.run(bare.plan(shell("exit 3")))
        expect(done.returncode == 1 and same.returncode == 1 and cause(done) == "failed", "failed run " + describe(done))
        step = named(r, "step make")
        root = named(r, "noko workflow run")
        expect(len(step) == 1 and value_of(step[0], "status") == "failed" and value_of(step[0], "error.type") == "failed"
               and step[0]["status"] == {"code": 2}, "step status of a failed command %r" % step)
        expect(len(root) == 1 and value_of(root[0], "status") == "failed" and value_of(root[0], "error.type") == "failed"
               and root[0]["status"] == {"code": 2}, "root status of a failed run %r" % root)
    finally:
        r.close()


def case_off(binary, scratch):
    r = Receiver()
    try:
        rows = (("unset", {}), ("disabled", {"NOKO_OTEL_ENDPOINT": r.url(), "OTEL_SDK_DISABLED": "true"}),
                ("empty", {"NOKO_OTEL_ENDPOINT": "", "OTEL_EXPORTER_OTLP_ENDPOINT": r.url()}))
        for name, env in rows:
            h = Home(binary, scratch, "off_" + name)
            done = h.run(h.plan(shell("exit 0")), env=env)
            expect(done.returncode == 0 and done.stderr == "", "off " + name + " " + describe(done))
        expect(r.connections == 0, "off opened %d connections" % r.connections)
    finally:
        r.close()


def shape(home):
    """File names with long hex runs masked, modes and sizes of the store."""
    out = []
    for path in sorted(home.store.rglob("*")):
        if path.name == "owner.lock":
            continue
        info = path.lstat()
        name = re.sub(r"[0-9a-f]{16,}", "X", str(path.relative_to(home.store)))
        out.append((name, info.st_mode, info.st_size if path.is_file() else 0))
    return sorted(out)


def case_same_run(binary, scratch):
    r = Receiver()
    try:
        traced, bare = Home(binary, scratch, "same_a"), Home(binary, scratch, "same_b")
        one = traced.run(traced.plan(canary_command()), env=endpoint(r))
        two = bare.run(bare.plan(canary_command()), env={"CANARY_SECRET_NAME": SECRET})
        mask = lambda text: re.sub(r"[0-9a-f]{64}", "X", text)
        expect(one.returncode == two.returncode == 0, "same run exit codes " + describe(one) + describe(two))
        expect(mask(one.stdout) == mask(two.stdout), "same run stdout " + describe(one) + describe(two))
        expect(shape(traced) == shape(bare), "same run store %r %r" % (shape(traced), shape(bare)))
        expect(len(r.requests) == 1, "the traced run sent")
    finally:
        r.close()


def case_bad_configuration(binary, scratch):
    r = Receiver()
    try:
        here = "127.0.0.1:%d" % r.port
        unusable = "noko: traces: NOKO_OTEL_ENDPOINT is not a usable address; continuing without traces\n"
        plain = ("noko: traces: NOKO_OTEL_ENDPOINT uses plain http to another machine; use https. "
                 "Continuing without traces\n")
        capacity = ("noko: traces: NOKO_OTEL_MAX_BUFFER_RECORDS is not a number from 1 to 2147483647; "
                    "continuing without traces\n")
        rows = [({"NOKO_OTEL_ENDPOINT": address}, unusable) for address in
                ("not a url", "ftp://" + here, "https://user@" + here, "http://127.0.0.1:0", "http://" + here + "?x")]
        rows.append(({"NOKO_OTEL_ENDPOINT": "http://example.test"}, plain))
        rows += [({"NOKO_OTEL_ENDPOINT": r.url(), "NOKO_OTEL_MAX_BUFFER_RECORDS": n}, capacity) for n in ("0", "x")]
        for index, (env, line) in enumerate(rows):
            h = Home(binary, scratch, "bad%d" % index)
            done = h.run(h.plan(shell("exit 0")), env=env)
            expect(done.returncode == 0 and cause(done) == "succeeded" and done.stderr == line,
                   "bad configuration %r %s" % (env, describe(done)))
        expect(r.connections == 0, "bad configuration opened %d connections" % r.connections)
    finally:
        r.close()


def case_collector_faults(binary, scratch):
    second = Receiver()
    try:
        rows = (("closed", None, "connection failed"), ("503", "503", "HTTP 503"),
                ("redirect", "redirect", "HTTP 302"), ("big", "big", "too large"), ("never", "never", "timeout"))
        for name, mode, reason in rows:
            r = Receiver(mode or "ok", second.url("/elsewhere"))
            try:
                h = Home(binary, scratch, "fault_" + name)
                url = r.url() if mode else "http://127.0.0.1:%d" % closed_port()
                argv = h.argv("run", [*h.grant(), h.plan(shell("exit 0"))])
                started = time.monotonic()
                child = subprocess.Popen(argv, env=h.env({"NOKO_OTEL_ENDPOINT": url}), cwd=h.root,
                                         stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
                got = drain(child, started + TIMEOUT)
                ended = time.monotonic()
                expect(not got.stalled and got.first is not None, "fault %s ends with a result" % name)
                # The result is complete before anything waits for the collector.
                running = got.running
                waited = ended - got.first if got.first else 0
                err = got.err
                done = subprocess.CompletedProcess(argv, child.returncode, got.out, err)
                expect(done.returncode == 0 and cause(done) == "succeeded", "fault %s run %s" % (name, describe(done)))
                expect(err == LOSS % (3, 3, reason), "fault %s line %r" % (name, err))
                if name == "never":
                    expect(running and 4 <= waited <= 9, "no answer ended after %.1f s" % waited)
            finally:
                r.close()
        expect(second.connections == 0, "a redirect was followed")
    finally:
        second.close()


def case_fan_out(binary, scratch):
    h, r = Home(binary, scratch, "fanout"), Receiver()
    try:
        sync = h.root / "sync"
        sync.mkdir()
        # Each worker waits for the other one's file, so both run at once.
        script = ('x=$(/bin/cat); : > "$0/$x"; other=a; [ "$x" = a ] && other=b; '
                  'while [ ! -f "$0/$other" ]; do /bin/sleep 0.05; done; echo "$x"')
        nodes = [{"id": "s", "kind": "literal", "text": "items"},
                 {"id": "w", "kind": "command", "command": shell(script, str(sync), output="stdout")},
                 {"id": "j", "kind": "command", "command": {"argv": ["/bin/cat"], "output": "report"}}]
        plan = h.write({"format": "noko-plan-2", "id": "t", "entryStepId": "s", "nodes": nodes,
                        "steps": [{"id": n["id"], "nodeId": n["id"]} for n in nodes],
                        "transitions": [{"fromStepId": "s", "target": {"kind": "fanout", "targetStepId": "w",
                                        "joinStepId": "j", "fanoutDecl": {"items": ["a", "b"], "concurrency": 2}}}]})
        done = h.run(plan, env=endpoint(r))
        expect(done.returncode == 0 and cause(done) == "succeeded", "fan out run " + describe(done))
        workers = named(r, "step w")
        expect(len(workers) == 2, "two worker spans %d" % len(workers))
        if len(workers) == 2:
            one, two = workers
            expect(int(one["startTimeUnixNano"]) < int(two["endTimeUnixNano"])
                   and int(two["startTimeUnixNano"]) < int(one["endTimeUnixNano"]), "worker spans overlap")
    finally:
        r.close()


def case_small_buffer(binary, scratch):
    h, r = Home(binary, scratch, "small"), Receiver()
    try:
        plan = h.plan(shell("exit 0"), shell("exit 0"), shell("exit 0"))
        done = h.run(plan, env=endpoint(r, NOKO_OTEL_MAX_BUFFER_RECORDS="2"))
        expect(done.returncode == 0 and done.stderr == LOSS % (3, 5, "buffer full"), "small buffer " + describe(done))
        expect([s["name"] for s in spans(r)] == ["step make2", "noko workflow run"],
               "the newest arrive %r" % [s["name"] for s in spans(r)])
    finally:
        r.close()


def case_redacted_step(binary, scratch):
    h, r = Home(binary, scratch, "redacted"), Receiver()
    try:
        done = h.run(h.plan(shell("exit 0"), ids=["start", "session-notes"]), env=endpoint(r))
        expect(done.returncode == 0, "redacted run " + describe(done))
        expect(len(named(r, "step [REDACTED]")) == 1, "the step id is redacted")
        expect(all(b"session-notes" not in body for _, _, body in r.requests), "the id is nowhere in the body")
    finally:
        r.close()


def case_resume(binary, scratch):
    h, r = Home(binary, scratch, "resume"), Receiver()
    try:
        plan = h.plan(shell("exit 0", repeatable=True))
        cut = h.run(plan, env=endpoint(r, RH_CRASH_POINT="after_dispatch:2"))
        expect(cut.returncode == 42 and r.connections == 0, "a cut run sends nothing " + describe(cut))
        done = h.call("resume", *h.grant(), env=endpoint(r))
        expect(done.returncode == 0 and cause(done) == "succeeded", "resume " + describe(done))
        names = [s["name"] for s in spans(r)]
        expect(names == ["step make", "noko workflow resume"], "resume sends only its own steps %r" % names)
        if names == ["step make", "noko workflow resume"]:
            step, root = spans(r)
            expect(value_of(step, "count") == "3", "the attempt number is run wide %r" % attributes(step))
            expect(value_of(root, "operation") == "resume 7" and value_of(root, "count") == "1",
                   "resume root %r" % attributes(root))
    finally:
        r.close()


def case_refusals(binary, scratch):
    h, r = Home(binary, scratch, "refusals"), Receiver()
    try:
        plan = h.plan(shell("exit 0"))
        done = h.run(plan, env=endpoint(r), grant=[])
        expect(done.returncode == 1 and "denied" in done.stderr, "a run without its grant " + describe(done))
        got = spans(r)
        expect([s["name"] for s in got] == ["noko workflow run"] and value_of(got[0], "status") == "error"
               and value_of(got[0], "error.type") == "denied" and got[0]["status"] == {"code": 2},
               "a refusal sends only the root %r" % got)
        seen = r.connections
        usage = h.run(plan, env=endpoint(r), grant=["--commands", str(h.work)])
        expect(usage.returncode == 2 and r.connections == seen, "a usage error sends nothing " + describe(usage))
        h.run(plan)
        for verb in ("status", "cancel"):
            h.call(verb, env=endpoint(r))
        expect(r.connections == seen, "status and cancel send nothing")
    finally:
        r.close()


def case_cancelled(binary, scratch):
    h, r = Home(binary, scratch, "cancelled"), Receiver()
    try:
        marker = h.root / "started"
        argv = h.argv("run", [*h.grant(), h.plan(shell(': > "$0"; exec /bin/sleep 60', str(marker)))])
        child = subprocess.Popen(argv, env=h.env(endpoint(r)), cwd=h.root, text=True,
                                 stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        try:
            limit = time.monotonic() + TIMEOUT
            while not marker.exists() and child.poll() is None and time.monotonic() < limit:
                time.sleep(0.02)
            child.send_signal(signal.SIGINT)
            out, err = child.communicate(timeout=TIMEOUT)
        finally:
            if child.poll() is None:
                child.kill()
                child.wait()
        done = subprocess.CompletedProcess(argv, child.returncode, out, err)
        expect(done.returncode == 130 and cause(done) == "cancelled", "cancelled run " + describe(done))
        step, root = named(r, "step make"), named(r, "noko workflow run")
        expect(len(step) == 1 and value_of(step[0], "status") in ("cancelled", "stopped"), "cancelled step %r" % step)
        expect(len(root) == 1 and value_of(root[0], "status") == "cancelled", "cancelled root %r" % root)
    finally:
        r.close()


def case_window(binary, scratch):
    h, r = Home(binary, scratch, "window"), Receiver()
    try:
        plan = h.write({"format": "noko-plan-1", "id": "demo", "entryStepId": "start",
                        "nodes": [{"id": "seed", "kind": "literal", "text": "go"}, {"id": "w", "kind": "pass"},
                                  {"id": "j", "kind": "pass"}],
                        "steps": [{"id": "start", "nodeId": "seed"}, {"id": "each", "nodeId": "w"},
                                  {"id": "end", "nodeId": "j"}],
                        "transitions": [{"fromStepId": "start", "target": {
                            "kind": "fanout", "targetStepId": "each", "joinStepId": "end",
                            "fanoutDecl": {"items": ["left", "right"], "concurrency": 2, "window": True}}}]})
        done = h.call("run", "--durable-window", plan, env=endpoint(r))
        expect(done.returncode == 0 and cause(done) == "succeeded", "window run " + describe(done))
        names = sorted(s["name"] for s in spans(r))
        expect(names == ["noko workflow run", "step each", "step each", "step end", "step start"],
               "window spans %r" % names)
        expect(all(value_of(s, "status") == "success" for s in spans(r) if s["name"] != "noko workflow run"),
               "window steps succeed")
    finally:
        r.close()


def case_by_name(noko, scratch):
    """noko run ID from a default catalog."""
    base = Path(tempfile.mkdtemp(prefix="canary-by_name.", dir=scratch)).resolve()
    for part in ("home", "cwd", "tmp"):
        (base / part).mkdir(mode=0o700)
    document = base / "cwd" / "daily.json"
    document.write_text(json.dumps({"format": "noko-plan-1", "id": "daily", "entryStepId": "a",
                                    "nodes": [{"id": "seed", "kind": "literal", "text": "canary-literal"}],
                                    "steps": [{"id": "a", "nodeId": "seed"}], "transitions": []}))
    document.chmod(0o600)
    r = Receiver()
    try:
        env = {"PATH": "/usr/bin:/bin", "HOME": str(base / "home"), "TMPDIR": str(base / "tmp")}

        def call(args, extra):
            return subprocess.run([str(Path(noko).resolve()), *args], env={**env, **extra}, cwd=base / "cwd",
                                  capture_output=True, text=True, timeout=TIMEOUT, stdin=subprocess.DEVNULL)

        registered = call(["workflow", "register", "daily.json"], {"NOKO_OTEL_ENDPOINT": r.url()})
        expect(registered.returncode == 0 and r.connections == 0, "register " + describe(registered))
        done = call(["run", "daily"], {"NOKO_OTEL_ENDPOINT": r.url()})
        expect(done.returncode == 0, "run by name " + describe(done))
        names = [s["name"] for s in spans(r)]
        expect(len(r.requests) == 1 and names == ["step a", "noko workflow run"], "run by name sends one trace %r" % names)
    finally:
        r.close()


# ---------------------------------------------------------------- source

def source():
    drain_controls()
    hooked = {}
    variables = {}
    for path in sorted((ROOT / "odin").rglob("*.odin")):
        text = path.read_text()
        name = str(path.relative_to(ROOT / "odin"))
        count = text.count("trace_record(")
        if count:
            hooked[name] = count
        for variable in ("OTEL_SDK_DISABLED", "NOKO_OTEL_SERVICE_NAME", "NOKO_OTEL_MAX_BUFFER_RECORDS",
                         "NOKO_OTEL_ENDPOINT", "OTEL_EXPORTER_OTLP_ENDPOINT"):
            if variable in text and not path.name.endswith("_test.odin"):
                variables.setdefault(variable, set()).add(name)
        if name.startswith("telemetry/"):
            for banned in ('"core:os', '"core:net"', "getenv", "lookup_env"):
                expect(banned not in text, "%s names %s" % (name, banned))
    for name in ("runhost/coordinator.odin", "runhost/prompt_drive_darwin.odin", "runhost/window_journal.odin"):
        expect(hooked.pop(name, 0) == 1, "one hook in " + name)
    expect(set(hooked) == {"runhost/trace_test.odin"}, "no other caller of the hook %r" % sorted(hooked))
    reader = "runhost/trace_darwin.odin"
    for variable, files in variables.items():
        # config.odin names the two address variables as the source of a warning.
        allowed = {reader, "telemetry/config.odin"} if variable.endswith("ENDPOINT") else {reader}
        expect(files <= allowed, "%s is named in %r" % (variable, sorted(files)))
    expect(len(variables) == 5, "all five variables are read %r" % sorted(variables))


# ---------------------------------------------------------------- main

CASES = {
    "trace": case_trace, "failed_step": case_failed_step, "off": case_off, "same_run": case_same_run,
    "bad_configuration": case_bad_configuration, "collector_faults": case_collector_faults,
    "fan_out": case_fan_out, "small_buffer": case_small_buffer, "redacted_step": case_redacted_step,
    "resume": case_resume, "refusals": case_refusals, "cancelled": case_cancelled, "window": case_window,
}


def run_cases(binary, scratch, names):
    def one(name):
        try:
            CASES[name](binary, scratch)
        except Exception:
            expect(False, "case %s raised %s" % (name, traceback.format_exc()[-800:]))

    run_jobs(one, names)


def main():
    mode, rest = (sys.argv[1] if len(sys.argv) > 1 else ""), sys.argv[2:]
    if mode == "source" and not rest:
        source()
    elif mode == "process" and len(rest) == 2:
        driver = Path(rest[0]).name != "noko"
        run_cases(rest[0], rest[1], [n for n in CASES if driver or n != "resume"])
    elif mode == "noko" and len(rest) == 2:
        case_by_name(rest[0], rest[1])
    elif mode == "case" and len(rest) == 3 and rest[0] in CASES:
        run_cases(rest[1], rest[2], [rest[0]])
    else:
        sys.exit(__doc__)
    # mutations.py judges a case by a summary that names it.
    label = mode + " " + rest[0] if mode == "case" else mode
    print("otlp_traces %s: %d checks, %d failures" % (label, checks, len(failures)))
    sys.exit(1 if failures else 0)


if __name__ == "__main__":
    main()
