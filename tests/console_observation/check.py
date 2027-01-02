#!/usr/bin/env python3
"""Acceptance for `noko workflow serve --generation ... --console PROFILE`.

    .raven/raven builds run -- python -B tests/console_observation/check.py BINARY [BINARY ...]

Each BINARY is a fresh `noko`. The test is the trusted parent. It owns the
private control pipes, the inventory pipe on descriptor 3 and real ephemeral
loopback sockets over synthetic confirmed stores. No external service, account,
provider or desktop. Failing payloads are never printed.

Run stores here are terminal, so active step lists are empty. Nonempty active
steps are covered by the native tests with an injected receipt.
"""
import hashlib
import json
import os
from pathlib import Path
import re
import select
import socket
import struct
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
from noko_simulation import run_dir  # noqa: E402

# Hold the low descriptors so that 3 in a child is only ever the inventory pipe.
HELD = [os.open(os.devnull, os.O_RDONLY)]
while HELD[-1] < 16:
    HELD.append(os.open(os.devnull, os.O_RDONLY))

PROMPT_SENTINEL = "CANARY-PROMPT-SENTINEL-console"
USAGE = "usage: noko workflow serve --generation G --runtime N --store ROOT --console PROFILE\n"
WORKFLOW = {
    "format": "noko-local-v1", "id": "t", "entryStepId": "start",
    "nodes": [{"id": "seed", "kind": "literal", "text": PROMPT_SENTINEL}, {"id": "copy", "kind": "pass"}],
    "steps": [{"id": "start", "nodeId": "seed"}, {"id": "each", "nodeId": "copy"}, {"id": "end", "nodeId": "copy"}],
    "transitions": [{"fromStepId": "start", "target": {"kind": "fanout", "targetStepId": "each", "joinStepId": "end",
                                                       "fanoutDecl": {"items": ["left", "right"], "concurrency": 2}}}],
}
ITEM = ("id workflowId sourceId sourceKind isDefault enabledAtLaunch name status statusDetail active generation "
        "admissionOpen running queued environmentVariables { name isSet masked } requiredEnvironment { name present }")
LIST = "{ consoleInstances { profile revision items { %s } } }" % ITEM
OVERVIEW = ("{ opsOverview { profile revision instances { %s } workflows { sourceId name workflowId scope sourceKind "
            "entryStepId managerStepId stepsTruncated steps { id nodeId role transitions { toStepId label "
            "fanoutJoinStepId } } nodes { id kind role addon } } workflowsTruncated runs { instanceId sessionId "
            "workflowId status currentStepId activeStepIds updatedAt } runsTruncated } }") % ITEM

if not os.environ.get("RAVEN_RUN_DIR"):
    sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
RUN = Path(tempfile.mkdtemp(prefix="console-observation.", dir=run_dir(ROOT)))
(RUN / "no-home").mkdir()
ENV = {"PATH": "/usr/bin:/bin", "HOME": str(RUN / "no-home"), "TMPDIR": str(RUN), "TMP": str(RUN), "TEMP": str(RUN)}
FAILURES = []
CHECKED = [0]
STREAMS = []
SECRETS = {PROMPT_SENTINEL, "secret-value", "/private/path", str(RUN)}
HOSTS = []


def check(cond, what):
    CHECKED[0] += 1
    if not cond:
        FAILURES.append(what)
        print(f"FAIL {what}", flush=True)
    return cond


def token():
    value = hashlib.sha256(os.urandom(32)).hexdigest()
    SECRETS.add(value)
    return value


def tree(root):
    seen = {}
    for base, dirs, files in os.walk(root):
        for name in sorted(dirs + files):
            path = Path(base) / name
            mode = os.lstat(path).st_mode
            digest = hashlib.sha256(path.read_bytes()).hexdigest() if path.is_file() else ""
            seen[str(path.relative_to(root))] = (mode, digest)
    return seen


class Store:
    def __init__(self, binary, name):
        base = Path(tempfile.mkdtemp(prefix=f"{name}.", dir=RUN))
        self.root = base / "store"
        self.root.mkdir(mode=0o700)
        flow = base / "flow.json"
        flow.write_text(json.dumps(WORKFLOW))
        p = subprocess.run([binary, "workflow", "run", "--store", str(self.root), "--run-id", "7", str(flow)],
                           stdin=subprocess.DEVNULL, capture_output=True, env=ENV, cwd=RUN, timeout=60)
        check(p.returncode == 0, f"{name}: durable run failed")
        p = subprocess.run([binary, "session", "status", "7", "--store", str(self.root), "--output", "json"],
                           stdin=subprocess.DEVNULL, capture_output=True, env=ENV, cwd=RUN, timeout=60)
        check(p.returncode == 0, f"{name}: session status failed")
        self.cause = json.loads(p.stdout)["session"]["terminal"]["cause"]
        receipt = (self.root / ("h-%016x" % 7) / "receipt").read_bytes()
        self.revision = int.from_bytes(receipt[240:248], "little")
        self.chain = receipt[248:280].hex()
        SECRETS.add(self.chain)


def grant(bearer, inventory=True, profile="local", generation=3, run=7, extra=""):
    lines = ["noko-console-grant-v1", "scope\tconsole-read", f"profile\t{profile}", f"generation\t{generation}",
             f"run\t{run}", f"bearer\t{bearer}", f"inventory\t{int(inventory)}", "revision\t5",
             "instance\tone\tw\tsrc\tpackage\t1\t0\tOne", "env\tZED", "env\tTOKEN", "required\tTOKEN", "required\tOTHER"]
    return "\n".join(lines) + "\n" + extra


def frame(text):
    data = text.encode()
    return struct.pack(">I", len(data)) + data


class Host:
    def __init__(self, binary, store, generation=3, inventory=True, boot=None, pipe=True, fd3=None):
        self.generation = generation
        self.secret = token()
        self.lines, self.buf, self.port = [], b"", None
        read_end, self.inventory = os.pipe()
        source = fd3 if fd3 is not None else (read_end if inventory and pipe else None)
        options = {}
        if source is not None:
            options = {"pass_fds": (3,), "preexec_fn": lambda: os.dup2(source, 3)}
        self.proc = subprocess.Popen(
            [binary, "workflow", "serve", "--generation", str(generation), "--runtime", "7", "--store", str(store.root),
             "--console", "local"],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=ENV, cwd=RUN, **options)
        os.close(read_end)
        HOSTS.append(self.proc)
        payload = boot if boot is not None else frame(grant(self.secret, inventory, generation=generation))
        self.send_raw(payload)
        ready = self.line(20)
        m = re.fullmatch(rf"READY {generation} ([0-9]{{1,5}})", ready or "")
        if m:
            self.port = int(m.group(1))

    def send_raw(self, data):
        try:
            os.write(self.proc.stdin.fileno(), data)
        except OSError:
            pass

    def send(self, text):
        self.send_raw((text + "\n").encode())

    def reply(self, data):
        try:
            os.write(self.inventory, data)
        except OSError:
            pass

    def line(self, timeout=15):
        deadline = time.monotonic() + timeout
        while b"\n" not in self.buf:
            left = deadline - time.monotonic()
            if left <= 0 or not select.select([self.proc.stdout.fileno()], [], [], left)[0]:
                return None
            chunk = os.read(self.proc.stdout.fileno(), 4096)
            if not chunk:
                return None
            self.buf += chunk
        text, _, self.buf = self.buf.partition(b"\n")
        self.lines.append(text.decode("utf-8", "replace"))
        return self.lines[-1]

    def send_head(self, query, secret=None, generation=None, auth=True):
        body = json.dumps({"query": query}).encode()
        head = [b"POST /graphql HTTP/1.1", b"Host: 127.0.0.1:%d" % self.port, b"Content-Type: application/json",
                b"Content-Length: %d" % len(body), f"X-Noko-Generation: {generation or self.generation}".encode()]
        if auth:
            head.append(f"Authorization: Bearer {secret or self.secret}".encode())
        sock = socket.create_connection(("127.0.0.1", self.port), timeout=15)
        sock.sendall(b"\r\n".join(head) + b"\r\n\r\n")
        return sock, body

    @staticmethod
    def receive(sock):
        data = b""
        try:
            while chunk := sock.recv(65536):
                data += chunk
        except OSError:
            pass
        sock.close()
        STREAMS.append(data.decode("utf-8", "replace"))
        head, _, body = data.partition(b"\r\n\r\n")
        m = re.match(rb"HTTP/1\.[01] (\d{3}) ", head)
        try:
            parsed = json.loads(body)
        except ValueError:
            parsed = {}
        return (int(m.group(1)) if m else None), parsed

    def post(self, query, **kw):
        sock, body = self.send_head(query, **kw)
        try:
            sock.sendall(body)
        except OSError:
            pass
        return self.receive(sock)

    def begin_overview(self, label):
        """Send one overview and wait for its correlated request. Returns (socket, ordinal)."""
        sock, body = self.send_head(OVERVIEW)
        queued = self.line() or ""
        m = re.fullmatch(rf"QUEUED {self.generation} (\d+)", queued)
        if not check(m is not None, f"{label}: no QUEUED line"):
            sock.close()
            return None, 0
        sock.sendall(body)
        ordinal = int(m.group(1))
        check(self.line() == f"INVENTORY {self.generation} {ordinal}", f"{label}: no correlated request")
        return sock, ordinal

    def finish(self, label, want=0):
        if self.proc.stdin and not self.proc.stdin.closed:
            self.proc.stdin.close()
        try:
            code = self.proc.wait(timeout=20)
        except subprocess.TimeoutExpired:
            self.proc.kill()
            code = self.proc.wait()
        out = "".join(line + "\n" for line in self.lines) + (self.buf + self.proc.stdout.read()).decode("utf-8", "replace")
        err = self.proc.stderr.read().decode("utf-8", "replace")
        self.proc.stdout.close()
        self.proc.stderr.close()
        os.close(self.inventory)
        STREAMS.extend((out, err))
        check(code == want, f"{label}: exit {code}, wanted {want}")
        return out, err


def reply_text(store, ordinal, rows=True, generation=3, status=None, chain=None, updated="2026-12-01T00:00:00Z"):
    lines = ["noko-console-inventory-v1", f"request\tlocal\t5\t{generation}\t{ordinal}\t7", "binding\tone\tw\tsrc"]
    if rows:
        lines.append(f"receipt\t{store.revision}\t{chain or store.chain}\t{store.cause}")
    lines += [f"operations\t{'run' if rows else 'none'}", "workflow\tsrc\tFlow\tw\tlocal\tpackage\tstart\tstart\t0",
              "step\tstart\tseed\tworker", "step\tend\tseed\t", "transition\tstart\tend\tnext\tend",
              "node\tseed\tliteral\tsource\t"]
    if rows:
        lines.append(f"run\tone\tw\t{status or store.cause}\t\t{updated}")
    lines += ["runs_truncated\t0", "workflows_truncated\t1"]
    return "\n".join(lines) + "\n"


def item(generation=3, running=1):
    return {"id": "one", "workflowId": "w", "sourceId": "src", "sourceKind": "package", "isDefault": True,
            "enabledAtLaunch": False, "name": "One", "status": "running", "statusDetail": "admission open",
            "active": True, "generation": str(generation), "admissionOpen": True, "running": running, "queued": 0,
            "environmentVariables": [{"name": n, "isSet": True, "masked": "********"} for n in ("TOKEN", "ZED")],
            "requiredEnvironment": [{"name": "TOKEN", "present": True}, {"name": "OTHER", "present": None}]}


def refused(reply):
    status, body = reply
    return status is not None and not body.get("data") and (status != 200 or bool(body.get("errors")))


def resolver(reply):
    status, body = reply
    return (status == 200 and body.get("data") is None
            and body.get("errors", [{}])[0].get("extensions", {}).get("code") == "RESOLVER")


def cold(binary, store):
    for profile in ("", "a b", "a/b"):
        read_end, write_end = os.pipe()  # never written: reading it would time out
        p = subprocess.run([binary, "workflow", "serve", "--generation", "3", "--runtime", "7", "--store",
                            str(store.root), "--console", profile],
                           stdin=read_end, capture_output=True, env=ENV, cwd=RUN, timeout=15)
        os.close(read_end)
        os.close(write_end)
        check(p.returncode == 2 and p.stdout == b"" and p.stderr.decode() == USAGE, f"cold/profile {len(profile)}")
    good = token()
    cases = {
        "ordinary-token": (good + "\n").encode(),
        "wrong-profile": frame(grant(good, profile="other")),
        "wrong-generation": frame(grant(good, generation=4)),
        "wrong-run": frame(grant(good, run=8)),
        "raw-value": frame(grant(good, extra="env\tSECRET\tsecret-value\n")),
        "raw-path": frame(grant(good, extra="workingDirectory\t/private/path\n")),
        "oversize": struct.pack(">I", 16385),
    }
    for name, boot in cases.items():
        host = Host(binary, store, boot=boot)
        check(host.port is None, f"cold/{name}: announced READY")
        out, err = host.finish(f"cold/{name}", 1)
        check(out == "" and err == "noko: workflow serve: grant\n", f"cold/{name}: unexpected diagnostics")
    path = RUN / "not-a-pipe"
    path.write_text("x")
    with open(path, "rb") as plain:
        for name, kw in (("missing", {"pipe": False}), ("file", {"fd3": plain.fileno()})):
            host = Host(binary, store, **kw)
            check(host.port is None, f"cold/inventory-{name}: announced READY")
            host.finish(f"cold/inventory-{name}", 1)


def views_and_denial(binary, store):
    before = tree(store.root)
    host = Host(binary, store)
    if not check(host.port is not None, "views: no READY"):
        host.finish("views", 1)
        return
    status, body = host.post(LIST)
    check(status == 200 and body == {"data": {"consoleInstances": {"profile": "local", "revision": 5, "items": [item()]}}},
          "views: list differs")
    check(host.line() == "QUEUED 3 1", "views: list not queued")
    for identity, want in (("one", item()), ("/private/path", None), ("One", None)):
        status, body = host.post("{ consoleInstance(identity: %s) { profile revision item { %s } } }" % (json.dumps(identity), ITEM))
        check(status == 200 and body == {"data": {"consoleInstance": {"profile": "local", "revision": 5, "item": want}}},
              "views: lookup differs")
        host.line()
    for name, kw in (("ordinary-bearer", {"secret": token()}), ("generation", {"generation": 2}), ("no-bearer", {"auth": False})):
        status, body = host.post(LIST, **kw)
        check(status in (400, 401, 403) and not body.get("data"), f"denial/{name}: answered")
    for index, query in enumerate((
            "{ sessionStatus { sessionId } }", "mutation { consoleInstances { profile } }",
            "{ a: consoleInstances { profile } }", "{ consoleInstances { profile } opsOverview { profile } }",
            '{ opsOverview(snapshot: "secret-value") { profile } }',
            '{ opsOverview(path: "/private/path") { profile } }')):
        check(refused(host.post(query)), f"denial/document {index}: answered")
        check((host.line() or "").startswith("QUEUED 3 "), f"denial/document {index}: stream differs")
    out, _ = host.finish("views")
    check("INVENTORY" not in out, "denial: a request was sent")
    check(tree(store.root) == before, "views: the store changed")

    # The ordinary reader mounts none of the console queries.
    bearer = token()
    proc = subprocess.Popen([binary, "workflow", "serve", "--generation", "3", "--runtime", "7", "--store", str(store.root)],
                            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=ENV, cwd=RUN)
    HOSTS.append(proc)
    proc.stdin.write((bearer + "\n").encode())
    proc.stdin.flush()
    ready = proc.stdout.readline().decode().split()
    if check(len(ready) == 3, "ordinary: no READY"):
        plain = Host.__new__(Host)
        plain.port, plain.secret, plain.generation = int(ready[2]), bearer, 3
        check(refused(plain.post(LIST)), "ordinary: answered a console query")
    proc.stdin.close()
    proc.wait(timeout=20)
    STREAMS.extend((proc.stdout.read().decode(), proc.stderr.read().decode()))
    proc.stdout.close()
    proc.stderr.close()


def overview(binary, store):
    before = tree(store.root)
    host = Host(binary, store)
    if not check(host.port is not None, "overview: no READY"):
        host.finish("overview", 1)
        return
    ordinals = []
    for index, (rows, updated) in enumerate(((False, ""), (True, "2026-12-01T00:00:00Z"), (True, "2026-12-01T00:00:09Z"))):
        sock, ordinal = host.begin_overview(f"overview/{index}")
        if sock is None:
            break
        ordinals.append(ordinal)
        host.reply(frame(reply_text(store, ordinal, rows=rows, updated=updated)))
        status, body = host.receive(sock)
        run = {"instanceId": "one", "sessionId": "7", "workflowId": "w", "status": store.cause, "currentStepId": None,
               "activeStepIds": [], "updatedAt": updated}
        steps = [{"id": "start", "nodeId": "seed", "role": "worker",
                  "transitions": [{"toStepId": "end", "label": "next", "fanoutJoinStepId": "end"}]},
                 {"id": "end", "nodeId": "seed", "role": None, "transitions": []}]
        want = {"profile": "local", "revision": 5, "instances": [item()], "workflows": [{
            "sourceId": "src", "name": "Flow", "workflowId": "w", "scope": "local", "sourceKind": "package",
            "entryStepId": "start", "managerStepId": "start", "stepsTruncated": False, "steps": steps,
            "nodes": [{"id": "seed", "kind": "literal", "role": "source", "addon": None}]}],
            "workflowsTruncated": True, "runs": [run] if rows else [], "runsTruncated": False}
        check(status == 200 and body == {"data": {"opsOverview": want}}, f"overview/{index}: payload differs")
    check(len(set(ordinals)) == 3, "overview: ordinals were reused")

    # A reply for an earlier ordinal at the same revision is refused and fences the pipe.
    sock, _ = host.begin_overview("overview/replay")
    if sock is not None:
        host.reply(frame(reply_text(store, ordinals[-1])))
        check(resolver(host.receive(sock)), "overview/replay: accepted")
    check(resolver(host.post(OVERVIEW)), "overview/fenced: answered")
    check((host.line() or "").startswith("QUEUED 3 "), "overview/fenced: not queued")
    status, body = host.post(LIST)
    check(status == 200 and bool(body.get("data")), "overview/fenced: instance list is not independent")
    host.line()
    out, _ = host.finish("overview")
    check(out.count("INVENTORY ") == 4, "overview: a fenced pipe was asked again")
    check(tree(store.root) == before, "overview: the store changed")


def faults(binary, store):
    cases = {
        "chain": lambda k: frame(reply_text(store, k, chain="0" * 64)),
        "activity": lambda k: frame(reply_text(store, k, status="running")),
        "generation": lambda k: frame(reply_text(store, k, generation=4)),
        "malformed": lambda k: frame("noko-console-inventory-v1\nsecret-value\t/private/path\n"),
        "surplus": lambda k: frame(reply_text(store, k)) + b"x",
        "oversize": lambda k: struct.pack(">I", 16385),
        "partial": lambda k: frame(reply_text(store, k))[:20],
        "silent": lambda k: b"",
    }
    for name, make in cases.items():
        host = Host(binary, store)
        if not check(host.port is not None, f"fault/{name}: no READY"):
            host.finish(f"fault/{name}", 1)
            continue
        sock, ordinal = host.begin_overview(f"fault/{name}")
        if sock is not None:
            host.reply(make(ordinal))
            check(resolver(host.receive(sock)), f"fault/{name}: not a resolver failure")
        host.finish(f"fault/{name}")
    host = Host(binary, store, inventory=False)
    if check(host.port is not None, "absent: no READY"):
        check(resolver(host.post(OVERVIEW)), "absent: not a resolver failure")
    out, _ = host.finish("absent")
    check("INVENTORY" not in out, "absent: a request was sent")


def control_and_restart(binary, store):
    host = Host(binary, store)
    if not check(host.port is not None, "control: no READY"):
        host.finish("control", 1)
        return
    sock, body = host.send_head(LIST)
    check(host.line() == "QUEUED 3 1", "control: not queued")
    host.send("CLOSE 3 5")
    check(host.line() == "ACK 3 5 CLOSED 0 1", "control: queued count differs")
    sock.sendall(body)
    check(refused(host.receive(sock)), "control: a closed generation started a query")
    host.send("OPEN 3 6")
    check(host.line() == "ACK 3 6 OPEN 0 0", "control: no reopen")
    sock, ordinal = host.begin_overview("control/close-during-run")
    if sock is not None:
        host.send("CLOSE 3 7")
        check(host.line() == "ACK 3 7 CLOSED 1 0", "control: running count differs")
        host.reply(frame(reply_text(store, ordinal)))
        status, reply = host.receive(sock)
        # One result uses the one sample taken at the read grant.
        check(status == 200 and reply.get("data", {}).get("opsOverview", {}).get("instances") == [item()],
              "control: the sample changed after the grant")
    host.send("OPEN 3 8")
    check(host.line() == "ACK 3 8 OPEN 0 0", "control: no second reopen")
    sock, ordinal = host.begin_overview("control/retire")
    if sock is not None:
        host.send("RETIRE 3")
        check(refused(host.receive(sock)), "control: a retired generation released data")
    old = host.secret
    host.finish("control")

    successor = Host(binary, store, generation=4)
    if check(successor.port is not None, "restart: no READY"):
        for name, kw in (("old bearer", {"secret": old}), ("old generation", {"generation": 3})):
            status, reply = successor.post(LIST, **kw)
            check(status in (400, 401, 403) and not reply.get("data"), f"restart/{name}: accepted")
        status, reply = successor.post(LIST)
        check(status == 200 and reply == {"data": {"consoleInstances": {
            "profile": "local", "revision": 5, "items": [item(generation=4)]}}}, "restart: successor view differs")
    successor.finish("restart")


if len(sys.argv) < 2:
    sys.exit("usage: check.py BINARY [BINARY ...]")
try:
    for exe in sys.argv[1:]:
        if not os.access(exe, os.X_OK):
            sys.exit(f"missing executable {exe}")
        store = Store(exe, "store")
        for scenario in (cold, views_and_denial, overview, faults, control_and_restart):
            scenario(exe, store)
finally:
    for proc in HOSTS:
        if proc.poll() is None:
            proc.kill()
            proc.wait()

for text in STREAMS:
    check(not any(secret in text for secret in SECRETS), "a private value appeared in a response or a stream")
print(f"checked {CHECKED[0]} assertions", flush=True)
if FAILURES:
    print("FAILURES:", flush=True)
    for failure in FAILURES:
        print(" -", failure, flush=True)
    sys.exit(1)
print("console observation acceptance ok", flush=True)
