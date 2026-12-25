#!/usr/bin/env python3
"""Acceptance for local manager messages over real executables.

    .raven/raven builds run -- python -B tests/manager_control/check.py \
        NOKO_DEBUG NOKO_SPEED DRIVER_DEBUG DRIVER_SPEED CONSUMER

One synthetic parked run is made by the real CLI with the offline scripted
fixture. Both executables, the loopback host and an importing consumer then
share that run and its ledger. Driver builds (MANAGER_DRIVER) add only the
injected delivery refusal and the interruption points. SQLite is opened from
Python only to observe or deliberately damage the synthetic ledger. Stdlib only.
"""
import ast
import hashlib
import json
import os
from pathlib import Path
import re
import select
import shutil
import socket
import sqlite3
import stat
import subprocess
import sys
import tempfile
from typing import NamedTuple

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
from noko_simulation import run_dir  # noqa: E402
sys.path.insert(0, str(ROOT / "odin" / "catalog"))
from fixture_fds import fixture_fds, fd_env  # noqa: E402
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402

if not os.environ.get("RAVEN_RUN_DIR"):
    sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
if len(sys.argv) != 6 or not all(os.path.isabs(a) for a in sys.argv[1:] if a) or not (sys.argv[1] and sys.argv[3] and sys.argv[5]):
    sys.exit("usage: check.py NOKO_DEBUG NOKO_SPEED DRIVER_DEBUG DRIVER_SPEED CONSUMER")
DEBUG, SPEED_BUILD, DRIVER_DEBUG, DRIVER_SPEED_BUILD, CONSUMER = sys.argv[1:]
# Without an optimized build its steps run on the checked binary.
SPEED, DRIVER_SPEED = SPEED_BUILD or DEBUG, DRIVER_SPEED_BUILD or DRIVER_DEBUG
RUN = Path(tempfile.mkdtemp(prefix="manager-control.", dir=run_dir(ROOT)))
(RUN / "no-home").mkdir()
ENV = {"PATH": "/usr/bin:/bin", "HOME": str(RUN / "no-home"), "TMPDIR": str(RUN), "TMP": str(RUN), "TEMP": str(RUN)}
FAILURES = []
CHECKED = [0]
PRIVATE_FILE_MODE = 0o600


def check(cond, what):
    CHECKED[0] += 1
    if not cond:
        FAILURES.append(what)
        print(f"FAIL {what}", flush=True)
    return cond


def run_cli(binary, args, env=None):
    p = subprocess.run([str(binary), *map(str, args)], stdin=subprocess.DEVNULL, capture_output=True,
                       env={**ENV, **(env or {})}, cwd=RUN, timeout=60)
    return p.returncode, p.stdout.decode("utf-8", "replace"), p.stderr.decode("utf-8", "replace")


def tree(root, skip=()):
    seen = {}
    for base, dirs, files in os.walk(root):
        dirs[:] = [d for d in dirs if d not in skip]
        for name in sorted(dirs + files):
            path = os.path.join(base, name)
            rel = os.path.relpath(path, root)
            if os.path.isdir(path):
                seen[rel] = ("dir", os.lstat(path).st_mode & 0o7777)
            else:
                seen[rel] = ("file", os.lstat(path).st_mode & 0o7777, hashlib.sha256(Path(path).read_bytes()).hexdigest())
    return seen


class World:
    """A private store and the offline fixture that parks runs in it."""

    def __init__(self, name):
        self.dir = Path(tempfile.mkdtemp(prefix=name + ".", dir=RUN))
        self.store = self.dir / "store"
        self.store.mkdir(mode=0o700)
        self.home = self.dir / "home"
        self.home.mkdir()
        self.wd = self.dir / "wd"
        self.wd.mkdir()
        self.claude = self.dir / "claude"
        self.claude.write_text(f"#!{sys.executable}\n" + (ROOT / "odin/flowrun/tests/claude_fixture.py").read_text())
        self.claude.chmod(0o755)
        rules = [{"prompt": p, "action": "reply", "text": f"{p}-out"} for p in ("left", "right", "true", "false")]
        (self.home / "script.json").write_text(json.dumps({"rules": rules}))
        fan = {"items": ["left", "right"], "concurrency": 1,
               "question": {"item": 1, "prompt": "Publish result?", "response": "boolean"}}
        wf = {"format": "noko-local-v1", "id": "t", "entryStepId": "start",
              "nodes": [{"id": "seed", "kind": "literal", "text": "go"}, {"id": "ag", "kind": "agent"},
                        {"id": "cp", "kind": "pass"}],
              "steps": [{"id": "start", "nodeId": "seed"}, {"id": "each", "nodeId": "ag"}, {"id": "end", "nodeId": "cp"}],
              "transitions": [{"fromStepId": "start", "target": {
                  "kind": "fanout", "targetStepId": "each", "joinStepId": "end", "fanoutDecl": fan}}]}
        self.file = self.dir / "wf.json"
        self.file.write_text(json.dumps(wf))
        self.runs = {}

    def park(self, rid):
        grant = ["--authorize-launch", "--claude", self.claude, "--workdir", self.wd, "--home", self.home]
        code, out, err = run_cli(DEBUG, ["workflow", "run", "--store", self.store, "--run-id", rid, *grant, self.file])
        check(code == 0, f"park run {rid}: exit {code} {err!r}")
        question = json.loads(out)["pending_question"]["id"]
        code, out, err = run_cli(DEBUG, ["session", "status", rid, "--store", self.store, "--output", "json"])
        check(code == 0, f"session status {rid}: exit {code} {err!r}")
        session = json.loads(out)["session"]
        self.runs[rid] = {"R": session["revision"], "W": session["definition"], "node": question[:208]}
        return self.runs[rid]

    def args(self, action, rid=7, manager="m", **options):
        out = ["workflow", "manager", action, "--store", self.store, "--run-id", rid, "--manager-session-id", manager]
        if action != "manager-session":
            info = self.runs[rid]
            options.setdefault("workflow", info["W"])
            options.setdefault("if_revision", info["R"])
        for key, value in options.items():
            out += ["--" + key.replace("_", "-"), value]
        return out

    def call(self, binary, action, env=None, **options):
        return run_cli(binary, self.args(action, **options), env)

    def ok(self, binary, action, **options):
        code, out, err = self.call(binary, action, **options)
        if not check(code == 0 and err == "", f"{action} {options}: exit {code} {err!r}"):
            return {}
        return json.loads(out)

    def refused(self, binary, action, want, env=None, **options):
        code, out, err = self.call(binary, action, env=env, **options)
        check(code == 1 and out == "" and err.startswith(f"noko workflow manager: error: {want}"),
              f"{action} {options}: want {want}, got exit {code} {out!r} {err!r}")
        check(str(self.store) not in err, f"{action}: the store path leaked")
        return err

    def db(self):
        return self.store / "noko-manager" / "ledger.db"

    def rows(self, sql):
        con = sqlite3.connect(f"file:{self.db()}?mode=ro", uri=True)
        try:
            return con.execute(sql).fetchall()
        finally:
            con.close()

    def counts(self):
        return tuple(self.rows(f"SELECT count(*) FROM {t}")[0][0] for t in ("publications", "receipts", "inbox"))

    def messages(self, binary, manager="m", rid=7):
        out, after = [], "0"
        for _ in range(64):
            page = self.ok(binary, "manager-session", manager=manager, rid=rid, after_order=after, limit="2")
            out += page.get("messages", [])
            after = page.get("nextOrder", after)
            if not page.get("hasMore"):
                break
        return out


class Host:
    def __init__(self, world, binary, allow, rid=7):
        self.token = hashlib.sha256(os.urandom(32)).hexdigest()
        tail = ["workflow", "serve", "--manager", rid, "--store", world.store, "--once", "--allow", allow]
        if allow != "read":
            tail += ["--if-revision", world.runs[rid]["R"]]
        self.proc = subprocess.Popen([str(binary), *map(str, tail)], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                     stderr=subprocess.PIPE, env=ENV, cwd=RUN)
        self.proc.stdin.write(self.token.encode() + b"\n")
        self.proc.stdin.close()
        ready = select.select([self.proc.stdout], [], [], 20)[0]
        line = self.proc.stdout.readline().decode() if ready else ""
        m = re.fullmatch(r"http://127\.0\.0\.1:([0-9]{1,5})/graphql\n", line)
        self.port = int(m.group(1)) if m else None

    def exchange(self, body, token=None, host=None):
        status, text = None, ""
        if check(self.port is not None, "the host did not announce a URL"):
            data = body.encode()
            head = ["POST /graphql HTTP/1.1", f"Host: {host or '127.0.0.1:%d' % self.port}",
                    "Content-Type: application/json", f"Content-Length: {len(data)}",
                    f"Authorization: Bearer {token or self.token}"]
            chunks = []
            with socket.create_connection(("127.0.0.1", self.port), timeout=60) as s:
                try:
                    s.sendall("\r\n".join(head).encode() + b"\r\n\r\n" + data)
                    while chunk := s.recv(65536):
                        chunks.append(chunk)
                except OSError:
                    pass
            header, _, payload = b"".join(chunks).partition(b"\r\n\r\n")
            found = re.match(rb"HTTP/1\.[01] (\d{3}) ", header)
            status, text = (int(found.group(1)) if found else None), payload.decode("utf-8", "replace")
        try:
            self.proc.wait(timeout=70)
        except subprocess.TimeoutExpired:
            self.proc.kill()
            self.proc.wait()
            check(False, "the one-shot host never exited")
        leaked = text + self.proc.stdout.read().decode() + self.proc.stderr.read().decode()
        self.proc.stdout.close()
        self.proc.stderr.close()
        check(self.token not in leaked, "a bearer token leaked")
        return status, text


def request(world, root, fields, rid=7, manager="m", **extra):
    info = world.runs[rid]
    value = {"workflowId": info["W"], "workflowExecutionId": str(rid), "managerSessionId": manager,
             "ifRevision": info["R"], **extra}
    kinds = {"sendManagerMessage": "SendManagerMessageInput", "replayCommunication": "ReplayCommunicationInput",
             "retryCommunicationDelivery": "RetryCommunicationDeliveryInput"}
    return json.dumps({"query": f"mutation($i: {kinds[root]}!) {{ r: {root}(input: $i) {{ {fields} }} }}",
                       "variables": {"i": value}})


def data(text):
    try:
        return json.loads(text).get("data", {}) or {}
    except ValueError:
        return {}


def main_flow():
    w = World("main")
    info = w.park(7)
    run_before = tree(w.store)

    # Nothing exists before the first admitted send, and refusals create nothing.
    w.refused(DEBUG, "manager-session", "SESSION_NOT_FOUND")
    w.refused(SPEED, "replay-communication", "MANAGER_SESSION_MISMATCH", idempotency_key="x", communication_id="comm-7-1")
    w.refused(DEBUG, "send-manager-message", "INVALID_INPUT", idempotency_key="x", message="hi", attachment_revision="999")
    w.refused(DEBUG, "send-manager-message", "IDEMPOTENCY_CONFLICT", idempotency_key="x", message="hi", if_revision="1")
    w.refused(DEBUG, "send-manager-message", "SESSION_NOT_FOUND", idempotency_key="x", message="hi", workflow="0" * 64)
    check(tree(w.store) == run_before, "a refused first request changed the store")
    for bad in (["--message-file", "x"], ["--action", "x"], ["--message", "a", "--message", "b"]):
        code, out, _ = run_cli(DEBUG, w.args("send-manager-message", idempotency_key="x") + bad)
        check(code == 2 and out == "", f"unsupported operand {bad} exit {code}")
    code, out, _ = run_cli(SPEED, ["workflow", "manager", "--help"])
    check(code == 0 and out.startswith("usage: noko workflow manager"), "help")

    first = w.ok(DEBUG, "send-manager-message", idempotency_key="k1", message='hello "one" \\ two')
    check(first.get("managerMessageId") == "comm-7-1" and first.get("order") == "1" and first.get("status") == "delivered"
          and first.get("duplicate") is False and first.get("createdCommunicationIds") == ["comm-7-1"], f"first send {first}")
    again = w.ok(SPEED, "send-manager-message", idempotency_key="k1", message='hello "one" \\ two')
    check(again.get("managerMessageId") == "comm-7-1" and again.get("duplicate") is True, f"duplicate send {again}")
    w.refused(DEBUG, "send-manager-message", "IDEMPOTENCY_CONFLICT", idempotency_key="k1", message="changed")
    w.refused(SPEED, "send-manager-message", "MANAGER_SESSION_MISMATCH", manager="other", idempotency_key="o", message="hi")
    node = info["node"]
    for bad in (node[:-1], node.upper() if node.upper() != node else node + "0", node[:-1] + ("0" if node[-1] != "0" else "1")):
        w.refused(DEBUG, "send-manager-message", "INVALID_INPUT", idempotency_key="n", message="hi", manager_node_exec_id=bad)
    check(w.counts() == (1, 1, 1), f"refusals published: {w.counts()}")
    check(tree(w.store, skip=("noko-manager",)) == run_before, "a send changed the run store")

    # Replay once through the host and again through the CLI with the same key.
    status, text = Host(w, SPEED, "replay").exchange(request(
        w, "replayCommunication", "replayedCommunicationId sourceCommunicationId status duplicate",
        idempotencyKey="r1", communicationId="comm-7-1"))
    check(status == 200 and data(text).get("r") == {"replayedCommunicationId": "comm-7-2", "sourceCommunicationId": "comm-7-1",
                                                     "status": "delivered", "duplicate": False}, f"host replay {text!r}")
    replay = w.ok(DEBUG, "replay-communication", idempotency_key="r1", communication_id="comm-7-1")
    check(replay.get("replayedCommunicationId") == "comm-7-2" and replay.get("duplicate") is True, f"replay hit {replay}")

    # A failed send, a failed retry twice and a successful retry of that child.
    refuse = {"NOKO_MANAGER_REFUSE": "1"}
    err = w.refused(DRIVER_DEBUG, "send-manager-message", "CONTINUATION_FAILED", env=refuse, idempotency_key="k2", message="two")
    check("comm-7-3" in err, f"failed send id {err!r}")
    w.refused(SPEED, "send-manager-message", "CONTINUATION_FAILED", idempotency_key="k2", message="two")
    for binary, env in ((DRIVER_SPEED, refuse), (DEBUG, None)):
        err = w.refused(binary, "retry-communication-delivery", "CONTINUATION_FAILED", env=env,
                        idempotency_key="t1", communication_id="comm-7-3", reason="again")
        check("comm-7-4" in err, f"failed retry id {err!r}")
    w.refused(DEBUG, "retry-communication", "IDEMPOTENCY_CONFLICT", idempotency_key="t1", communication_id="comm-7-3", reason="changed")
    w.refused(SPEED, "retry-communication", "SESSION_NOT_FOUND", idempotency_key="t2", communication_id="comm-7-3")
    w.refused(SPEED, "retry-communication", "SESSION_NOT_FOUND", idempotency_key="t2", communication_id="comm-7-1")
    w.refused(DEBUG, "replay-communication", "IDEMPOTENCY_CONFLICT", idempotency_key="r2", communication_id="comm-7-4")
    status, text = Host(w, DEBUG, "retry").exchange(request(
        w, "retryCommunicationDelivery", "communicationId activeDeliveryAttemptId status",
        idempotencyKey="t2", communicationId="comm-7-4"))
    check(data(text).get("r") == {"communicationId": "comm-7-4", "activeDeliveryAttemptId": "comm-7-5", "status": "delivered"},
          f"host retry {text!r}")
    hit = w.ok(SPEED, "retry-communication", idempotency_key="t2", communication_id="comm-7-4")
    check(hit.get("activeDeliveryAttemptId") == "comm-7-5" and hit.get("duplicate") is True, f"retry alias hit {hit}")

    listed = w.messages(DEBUG)
    check([m["communicationId"] for m in listed] == [f"comm-7-{i}" for i in range(1, 6)], f"five publications {listed}")
    check([m["status"] for m in listed] == ["delivered", "delivered", "failed", "failed", "delivered"], "statuses")
    check(listed == w.messages(SPEED), "debug and speed readers disagree")
    check(listed[2]["successorCommunicationId"] == "comm-7-4" and listed[3]["sourceCommunicationId"] == "comm-7-3", "links")
    check(w.counts() == (5, 5, 3), f"one inbox row per success: {w.counts()}")
    check([r[0] for r in w.rows("SELECT publication FROM inbox ORDER BY ord")] == ["comm-7-1", "comm-7-2", "comm-7-5"], "inbox")
    code, out, err = run_cli(CONSUMER, [w.store, 7, "m"])
    check(code == 0 and [line.split()[0] for line in out.splitlines()] == [f"comm-7-{i}" for i in range(1, 6)],
          f"direct consumer {code} {out!r} {err!r}")

    status, text = Host(w, SPEED, "read").exchange(json.dumps({"query":
        '{ s: managerSession(managerSessionId: "m", afterOrder: "2", limit: 2) '
        '{ rev: revision messages { id: communicationId communicationId status } hasMore nextOrder } }'}))
    page = data(text).get("s") or {}
    check([m.get("id") for m in page.get("messages", [])] == ["comm-7-3", "comm-7-4"] and page.get("hasMore") is True
          and page.get("nextOrder") == "4" and page.get("rev") == info["R"], f"host read {text!r}")
    status, text = Host(w, DEBUG, "read").exchange(json.dumps({"query":
        '{ managerSession(managerSessionId: "absent") { revision } }'}))
    check(data(text) == {"managerSession": None}, f"a miss is null: {text!r}")

    # The committed node key and the confirmed attachment are accepted and stored.
    status, text = Host(w, DEBUG, "send").exchange(request(
        w, "sendManagerMessage", "accepted managerMessageId binding { revision }",
        idempotencyKey="k3", message="linked", managerNodeExecId=node, attachmentRevision=info["R"]))
    check(data(text).get("r") == {"accepted": True, "managerMessageId": "comm-7-6", "binding": {"revision": info["R"]}},
          f"linked send {text!r}")
    linked = w.messages(SPEED)[-1]
    check(linked["managerNodeExecId"] == node and linked["attachmentRevision"] == info["R"], f"links {linked}")

    # Denials over the host change nothing.
    before = tree(w.store)
    good = request(w, "sendManagerMessage", "status", idempotencyKey="deny", message="no")
    root = "sendManagerMessage(input: $i) { status }"
    variables = json.loads(good)["variables"]
    twice = [f"{root} {root}", f"{root} x: {root}",
             f"{root} x: sendManagerMessage(input: $i) @skip(if: true) {{ status }}"]
    documents = twice + ["sendManagerMessage(input: $i) { nope }", "replayCommunication(input: $i) { status }"]
    bodies = [json.dumps({"query": f"mutation($i: SendManagerMessageInput!) {{ {d} }}", "variables": variables}) for d in documents]
    bodies += ["not json", request(w, "sendManagerMessage", "status", idempotencyKey="deny", message="no", extra="x")]
    for index, body in enumerate(bodies):
        _, text = Host(w, DEBUG, "send").exchange(body)
        check("errors" in text and "comm-7-" not in text, f"denied request answered {text!r}")
        if index < len(twice):
            check('"code":"RESOURCE_LIMIT","limit":"root_fields"' in text, f"second root occurrence {index}: {text!r}")
    _, text = Host(w, DEBUG, "read").exchange(good)
    check("errors" in text and "comm-7-" not in text, "the read grant accepted a mutation")
    status, text = Host(w, DEBUG, "send").exchange(good, token="f" * 64)
    check(status in (401, 403) and "comm-7-" not in text, f"bad bearer {status}")
    _, text = Host(w, DEBUG, "send").exchange(good, host="localhost")
    check("comm-7-" not in text, "bad Host")
    check(tree(w.store) == before, "a denied request changed the store")

    # Interruption before and after each commit. An exact repeat finishes once.
    expected = 6
    for stop, visible, state in (("before_publish", 0, None), ("after_publish", 1, "pending"),
                                 ("before_deliver", 1, "pending"), ("after_deliver", 1, "delivered")):
        options = dict(idempotency_key="stop-" + stop, message=stop)
        code, out, _ = w.call(DRIVER_DEBUG, "send-manager-message", env={"NOKO_MANAGER_STOP": stop}, **options)
        check(code == 70 and out == "", f"{stop}: the driver did not stop, exit {code}")
        seen = w.messages(SPEED)
        check(len(seen) == expected + visible, f"{stop}: visible publications {len(seen)}")
        if state:
            check(seen[-1]["status"] == state, f"{stop}: status {seen[-1]['status']}")
        done = w.ok(SPEED, "send-manager-message", **options)
        expected += 1
        check(done.get("order") == str(expected) and done.get("status") == "delivered"
              and done.get("duplicate") is bool(visible), f"{stop}: recovery {done}")
        check(w.counts()[0] == expected and w.counts()[2] == expected - 2, f"{stop}: rows {w.counts()}")

    # Competing writers: the owner admits one at a time and never duplicates.
    for keys in (["same"] * 6, [f"d{i}" for i in range(6)]):
        start = w.counts()[0]
        procs = [subprocess.Popen([DEBUG if i % 2 else SPEED, *map(str, w.args(
            "send-manager-message", idempotency_key=key, message="race"))], stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=ENV, cwd=RUN) for i, key in enumerate(keys)]
        won = set()
        for key, p in zip(keys, procs):
            out, err = p.communicate(timeout=60)
            if p.returncode == 0:
                won.add((key, json.loads(out)["managerMessageId"]))
            else:
                check(b"SESSION_CONTROL_UNAVAILABLE" in err, f"race loser {err!r}")
        check(len(won) >= 1 and len(won) == len({k for k, _ in won}) == len({i for _, i in won}), f"race identities {won}")
        check(w.counts()[0] == start + len(won), f"race rows {w.counts()} after {won}")

    # A second run in the same store cannot take the manager name or read it.
    w.park(8)
    w.refused(DEBUG, "send-manager-message", "MANAGER_SESSION_MISMATCH", rid=8, idempotency_key="k1", message="x")
    w.refused(SPEED, "manager-session", "SESSION_NOT_FOUND", rid=8)
    other = w.ok(DEBUG, "send-manager-message", rid=8, manager="m8", idempotency_key="k1", message="x")
    check(other.get("managerMessageId") == "comm-8-1", f"second run {other}")
    w.refused(DEBUG, "send-manager-message", "INVALID_INPUT", rid=8, manager="m8", idempotency_key="k9", message="x",
              manager_node_exec_id=node)
    w.refused(DEBUG, "replay-communication", "SESSION_NOT_FOUND", rid=8, manager="m8", idempotency_key="k9",
              communication_id="comm-7-1")

    # Busy ledger.
    holder = sqlite3.connect(w.db(), isolation_level=None)
    holder.execute("BEGIN EXCLUSIVE")
    w.refused(SPEED, "manager-session", "SESSION_CONTROL_UNAVAILABLE")
    holder.execute("ROLLBACK")
    holder.close()

    # A pending item of an ended run stays inspectable without dispatch.
    code, _, _ = w.call(DRIVER_SPEED, "send-manager-message", env={"NOKO_MANAGER_STOP": "after_publish"},
                        idempotency_key="late", message="late")
    check(code == 70, "late publication stop")
    total = w.counts()
    code, out, err = run_cli(DEBUG, ["workflow", "cancel", "--store", w.store, "--run-id", 7])
    check(code in (0, 1), f"cancel exit {code} {err!r}")
    code, out, _ = run_cli(DEBUG, ["session", "status", 7, "--store", w.store, "--output", "json"])
    ended = json.loads(out)["session"]
    check(ended["terminal"] is not None, "the run did not end")
    history = w.ok(SPEED, "send-manager-message", idempotency_key="late", message="late")
    check(history.get("status") == "pending" and history.get("duplicate") is True, f"terminal history {history}")
    old = w.ok(DEBUG, "send-manager-message", idempotency_key="k1", message='hello "one" \\ two')
    check(old.get("managerMessageId") == "comm-7-1", f"old receipt after head advance {old}")
    w.refused(DEBUG, "replay-communication", "SESSION_TERMINAL", idempotency_key="r1", communication_id="comm-7-1")
    w.refused(SPEED, "retry-communication", "SESSION_TERMINAL", idempotency_key="t2", communication_id="comm-7-4")
    w.refused(DEBUG, "send-manager-message", "SESSION_TERMINAL", idempotency_key="after", message="x")
    check(w.counts() == total, "a terminal request changed the ledger")
    check(w.messages(DEBUG)[0]["communicationId"] == "comm-7-1", "terminal inspection")


def damaged_flow():
    # Every damaged or foreign namespace fails closed and is never repaired.
    def seeded(name):
        w = World(name)
        w.park(7)
        w.ok(DEBUG, "send-manager-message", idempotency_key="k", message="x")
        return w

    def closed(w, what):
        before = tree(w.store)
        w.refused(DEBUG, "manager-session", "SESSION_CONTROL_UNAVAILABLE")
        w.refused(SPEED, "send-manager-message", "SESSION_CONTROL_UNAVAILABLE", idempotency_key="z", message="z")
        check(tree(w.store) == before, f"{what}: the namespace was repaired")

    def damage(w, sql):
        con = sqlite3.connect(w.db(), isolation_level=None)
        con.execute(sql)
        con.close()

    for name, sql in (("chain", "UPDATE publications SET chain=zeroblob(32)"),
                      ("binding", "UPDATE claims SET binding=zeroblob(length(binding))"),
                      ("inbox", "DELETE FROM inbox"),
                      ("schema", "CREATE TABLE extra (x INTEGER)")):
        w = seeded(name)
        damage(w, sql)
        closed(w, name)

    w = seeded("replaced")
    copy = w.dir / "copy.db"
    shutil.copy(w.db(), copy)
    os.chmod(copy, 0o600)
    os.replace(copy, w.db())
    closed(w, "replaced ledger")

    w = seeded("mode")
    os.chmod(w.db(), 0o644)
    closed(w, "public ledger")

    w = World("incomplete")
    w.park(7)
    (w.store / "noko-manager").mkdir(mode=0o700)
    closed(w, "incomplete namespace")

    w = World("nolock")
    w.park(7)
    (w.store / "owner.lock").unlink()
    w.refused(DEBUG, "send-manager-message", "SESSION_CONTROL_UNAVAILABLE", idempotency_key="k", message="x")
    check(not (w.store / "owner.lock").exists() and not (w.store / "noko-manager").exists(), "a missing lock was created")


def reply_limit_flow():
    # Aliased selections on both sides of the reply limit, and refusals that
    # never echo caller text.
    w = World("limit")
    w.park(7)
    body = "SYNTHETIC-BODY-SENTINEL".ljust(4096, "a")
    w.ok(DEBUG, "send-manager-message", idempotency_key="k", message=body)
    err = w.refused(SPEED, "send-manager-message", "IDEMPOTENCY_CONFLICT", idempotency_key="k",
                    message="SYNTHETIC-CHANGED-SENTINEL")
    check("SENTINEL" not in err, f"a refusal echoed the message: {err!r}")
    before = tree(w.store)
    for count, fits in ((2, True), (20, False)):
        aliases = " ".join(f"a{i}: message" for i in range(count))
        query = f'{{ managerSession(managerSessionId: "m") {{ messages {{ {aliases} }} }} }}'
        _, text = Host(w, SPEED, "read").exchange(json.dumps({"query": query}))
        if fits:
            got = ((data(text).get("managerSession") or {}).get("messages") or [{}])[0]
            check(got == {"a0": body, "a1": body}, f"aliased read under the limit: {len(text)} bytes")
        else:
            check('"code":"RESOURCE_LIMIT","limit":"response_bytes"' in text and "SENTINEL" not in text,
                  f"aliased read over the limit: {text[:200]!r}")
    check(tree(w.store) == before, "a read changed the store")


SERVE = "usage: noko workflow serve "
# The Odin constant that carries the exact usage diagnostic of each fixture owner.
USAGE_CONSTANT = {
    "--managed": "MANAGED_USAGE",
    "--session-directory": "DIRECTORY_SERVE_USAGE",
    "--catalog": "CATALOG_SERVE_USAGE",
    "--runtime": "RUNTIME_SERVE_USAGE",
    "--launch": "LAUNCH_SERVE_USAGE",
    "--execute-workflow": "EXECUTE_SERVE_USAGE",
    "--generation": "GEN_USAGE",
    "--session-diff": "DIFF_SERVE_USAGE",
    "--control": "CONTROL_SERVE_USAGE",
    "--rerun": "RERUN_SERVE_USAGE",
    "--rerun-session": "SESSION_RERUN_USAGE",
    "--session-views": "VIEWS_SERVE_USAGE",
    "--manager": "MANAGER_SERVE_USAGE",
    "file": "USAGE_LINE",
}
CONSTANT_FOLDERS = ("odin/cmd/noko", "odin/flowapi")
ODIN_TERM = re.compile(r'''\s*(`[^`]*`|"(?:\\.|[^"\\\n])*"|[A-Z][A-Z0-9_]*)''')
ODIN_PLUS = re.compile(r"[ \t]*\+")
ODIN_END = re.compile(r"[ \t]*(?://[^\n]*)?(?:\n|\Z)")


def odin_constant(name, seen=()):
    """The text of one Odin string constant built from literals and names joined by +."""
    if name in seen:
        sys.exit(f"constant {name}: cyclic definition")
    found = []
    for folder in CONSTANT_FOLDERS:
        for path in sorted((ROOT / folder).glob("*.odin")):
            text = path.read_text()
            found += [(text, m.end()) for m in re.finditer(rf"^{name} ::", text, re.M)]
    if len(found) != 1:
        sys.exit(f"constant {name}: {len(found)} declarations")
    text, at = found[0]
    value = ""
    while True:
        m = ODIN_TERM.match(text, at)
        if not m:
            sys.exit(f"constant {name}: unsupported expression")
        term, at = m.group(1), m.end()
        if term[0] == "`":
            value += term[1:-1]
        elif term[0] == '"':
            value += ast.literal_eval(term)
        else:
            value += odin_constant(term, (*seen, name))
        more = ODIN_PLUS.match(text, at)
        if not more:
            if not ODIN_END.match(text, at):
                sys.exit(f"constant {name}: unsupported expression")
            return value
        at = more.end()


SERVE_USAGE = {owner: odin_constant(name) for owner, name in USAGE_CONSTANT.items()}
SELECTORS = [s for s in SERVE_USAGE if s != "file"] + ["--lineage"]
# Owners that take a refusal when they lead, before catalog is looked for anywhere.
LEADING_OWNERS = ("--managed", "--session-directory", "--manager")


def usage_owner(tail):
    """The refusal order of docs/migration/noko-serve-selection.md, projected onto these fixtures."""
    first = tail[0]
    rerun = [a for a in tail if a in ("--rerun", "--lineage")]
    if rerun and (len(rerun) > 1 or first != rerun[0] or any(a in SELECTORS for a in tail[1:])):
        return "--rerun"
    if first in LEADING_OWNERS:
        return first
    if "--catalog" in tail:
        return "--catalog"
    if first == "--lineage":
        return "--rerun"
    return first if first in SELECTORS else "file"


class StaleCase(NamedTuple):
    """A refusal whose owner differs under the superseded anywhere-selector order."""
    mode: str
    extra: tuple
    expected: str
    stale: str


STALE_CASES = (
    StaleCase("--manager", ("--catalog", "--runtime"), "--manager", "--catalog"),
    StaleCase("--manager", ("--catalog", "--session-directory"), "--manager", "--session-directory"),
    StaleCase("--runtime", ("--catalog", "--session-directory"), "--catalog", "--session-directory"),
)


def refusal(owner):
    """Exit status, stdout and stderr of a refusal owned by `owner`."""
    return 2, b"", SERVE_USAGE[owner].encode()


def serve_bytes(binary, tail, cwd, data=b"bad\n"):
    p = subprocess.run([str(binary), "workflow", "serve", *map(str, tail)], input=data, capture_output=True,
                       env=ENV, cwd=cwd, timeout=60)
    return p.returncode, p.stdout.decode("utf-8", "replace"), p.stderr.decode("utf-8", "replace")


def rejected(binary, tail, cwd, seeded, owner=None):
    """Usage exit with a seekable input left unread and an open pipe never awaited.

    Returns the observed refusals so that a caller can compare them again.
    """
    tail = [str(a) for a in tail]
    argv = [str(binary), "workflow", "serve", *tail]
    want = refusal(owner or usage_owner(tail))
    with open(seeded, "rb", buffering=0) as source:
        p = subprocess.run(argv, stdin=source, capture_output=True, env=ENV, cwd=cwd, timeout=60)
        offset = os.lseek(source.fileno(), 0, os.SEEK_CUR)
    got = (p.returncode, p.stdout, p.stderr)
    check(got == want and offset == 0, f"mixed {tail}: want {want} got {got} offset {offset}")
    observed = [got]
    proc = subprocess.Popen(argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                            env=ENV, cwd=cwd)
    try:
        code = proc.wait(timeout=20)
        got = (code, proc.stdout.read(), proc.stderr.read())
        check(got == want, f"mixed {tail} with an open pipe: want {want} got {got}")
        observed.append(got)
    except subprocess.TimeoutExpired:
        check(False, f"mixed {tail} waited on its input")
    finally:
        if proc.poll() is None:
            proc.kill()
            proc.wait()
        proc.stdin.close()
        proc.stdout.close()
        proc.stderr.close()
    return observed


def dispatch_flow(binary, label):
    # Every path below contains selector text, which must remain data.
    w = World(f"own-{label}--manager--catalog")
    w.park(7)
    w.ok(binary, "send-manager-message", idempotency_key="--catalog", message="--manager")
    sent = w.messages(binary)
    check([(m["communicationId"], m["message"]) for m in sent] == [("comm-7-1", "--manager")], f"literal message {sent}")
    check(w.counts() == (1, 1, 1), f"one publication: {w.counts()}")

    w.park(8)
    listing = {}
    for verb in ("list", "latest"):
        code, out, err = run_cli(binary, ["session", verb, "--store", w.store])
        check(code == 0 and err == "", f"session {verb}: {code} {err!r}")
        listing[verb] = [row["sessionId"] for row in json.loads(out or "[]")]
    check(listing == {"list": ["8", "7"], "latest": ["8"]}, f"session order {listing}")

    literal = w.dir / "literal--runtime.json"
    literal.write_text(json.dumps({"format": "noko-local-v1", "id": "demo", "entryStepId": "s",
                                   "nodes": [{"id": "n", "kind": "literal", "text": "--catalog"}],
                                   "steps": [{"id": "s", "nodeId": "n"}], "transitions": []}))
    # Launch admits only a private file, so this one must stop at its operands.
    mode = stat.S_IMODE(literal.stat().st_mode)
    check(mode != PRIVATE_FILE_MODE, f"fixture {literal.name} is private: mode {mode:o}")
    seeded = w.dir / "stdin"
    seeded.write_bytes(b"0" * 64 + b"\n")
    store, keys = w.store, w.dir / "absent--keys"
    grant = ["--authorize-launch", "--claude", w.claude, "--workdir", w.wd, "--home", w.home]
    derive = ["--once", "--allow", "rerun", "--if-revision", "12", "--store", store, "--run-id", "9",
              "--from-run", "7", "--from-step", "start", *grant]
    managed = ["--keys", keys, "--instance", "000102030405060708090a0b0c0d0e0f", "--generation", "1", "--scope"]
    modes = {
        "--managed": ["--managed", "runtime", "7", "--store", store, *managed, "session.status"],
        "--session-directory": ["--session-directory", "--store", store, "--once"],
        "--catalog": ["--catalog", "--read", "--once"],
        "--runtime": ["--runtime", "7", "--store", store, "--once"],
        "--launch": ["--launch", "9", "--store", store, "--once", literal],
        "--execute-workflow": ["--execute-workflow", "9", "--workflow-name", "absent", "--workflow-id", "absent",
                               "--store", store, "--once", literal],
        "--generation": ["--generation", "1", "--runtime", "7", "--store", store],
        "--session-diff": ["--session-diff", "7", "8", "--store", store, "--once"],
        "--control": ["--control", "7", "--store", store, "--once", "--allow", "cancel", "--if-revision", "1"],
        "--rerun": ["--rerun", *derive],
        "--lineage": ["--lineage", "7", "--store", store, "--once"],
        "--rerun-session": ["--rerun-session", "--workflow-id", "absent", *derive],
        "--session-views": ["--session-views", "7", "--store", store, "--once", "--allow", "family"],
        "--manager": ["--manager", "7", "--store", store, "--once", "--allow", "read"],
        "file": [literal],
    }
    before = tree(w.dir)

    # Valid routes pass their parser and fail at their own setup step, before any announcement.
    valid = [(mode, tail) for mode, tail in modes.items()]
    valid += [("file", [*flags, literal]) for flags in
              (["--once"], ["--file"], ["--once", "--file"], ["--check-agent", "--file"], ["--once", "--check-agent", "--file"])]
    valid += [("--managed", ["--managed", "catalog", *managed, "catalog.read"]),
              ("--runtime", [*modes["--runtime"], "--events"]), ("--runtime", [*modes["--runtime"], "--models"]),
              ("--manager", ["--manager", "7", "--store", store, "--once", "--allow", "send", "--if-revision", "1"])]
    valid += [("--manager", ["--manager", "7", "--store", store, "--once", "--allow", grant, "--if-revision", "1"])
              for grant in ("replay", "retry")]
    setup = {"--managed": "unsafe path", "--launch": "operands", "--execute-workflow": "operands",
             "--rerun-session": "operands"}
    for mode, tail in valid:
        got = serve_bytes(binary, tail, w.dir)
        check(got == (1, "", f"noko: workflow serve: {setup.get(mode, 'secret')}\n"), f"valid {mode} {tail}: {got}")

    helps = [[mode, "--help"] for mode in SELECTORS if mode != "--session-directory"]
    helps += [["--managed", "catalog", "--help"], ["--managed", "runtime", "--help"], ["--help"]]
    for tail in helps:
        code, out, err = serve_bytes(binary, tail, w.dir, b"")
        head = SERVE + ("[--once] FILE" if tail == ["--help"] else
                        ("--rerun" if tail[0] == "--lineage" else tail[0]) + " ")
        check(code == 0 and err == "" and out.startswith(head), f"help {tail}: {code} {out[:120]!r} {err!r}")
    rejected(binary, ["--session-directory", "--help"], w.dir, seeded)

    # Every ordered pair and repeat: trailing, inserted and leading, plus help mixtures.
    for mode, tail in modes.items():
        for other in SELECTORS:
            for bad in ([*tail, other], [tail[0], other, *tail[1:]], [other, *tail], [*tail, other, "--help"]):
                rejected(binary, bad, w.dir, seeded)

    # Negative control. The superseded owner must fail the comparison the real CLI passes.
    for case in STALE_CASES:
        bad = [str(a) for a in (*modes[case.mode], *case.extra)]
        check(usage_owner(bad) == case.expected, f"owner of {bad}: want {case.expected} got {usage_owner(bad)}")
        observed = rejected(binary, bad, w.dir, seeded, case.expected)
        check(len(observed) == 2 and refusal(case.stale) not in observed,
              f"stale owner {case.stale} matches {bad}: {observed}")

    # Selector words in value slots, extra nested copies and missing operands.
    for word in SELECTORS:
        rejected(binary, [word], w.dir, seeded)
        rejected(binary, ["--catalog", "--read", "--allow-dependency", word], w.dir, seeded)
        rejected(binary, ["--launch", "9", "--store", store, "--once", "--authorize-launch", "--claude", word, literal],
                 w.dir, seeded)
        rejected(binary, ["--control", "7", "--store", store, "--once", "--allow", "resume", "--if-revision", "1",
                          "--authorize-launch", "--claude", word], w.dir, seeded)
        rejected(binary, ["--rerun-session", "--workflow-id", word, *derive], w.dir, seeded)
    rejected(binary, [*modes["--generation"], "--runtime", "7"], w.dir, seeded)
    rejected(binary, ["--generation", "--runtime", "1", "--store", store], w.dir, seeded)
    rejected(binary, [*modes["--managed"], "--generation", "2"], w.dir, seeded)
    # The nested selector moved away from its one legal position.
    rejected(binary, ["--generation", "1", "--store", store, "--runtime", "7"], w.dir, seeded)
    # A mixed request naming an absent root must not create it.
    rejected(binary, ["--manager", "7", "--store", w.dir / "absent-store", "--once", "--allow", "send",
                      "--if-revision", "1", "--catalog"], w.dir, seeded)

    # Malformed roots, zero, leading zeros and overflow of the manager operands.
    for root in ("relative", "", f"{store}/", f"{store}/.", f"{store}/..", f"/{store}"):
        rejected(binary, ["--manager", "7", "--store", root, "--once", "--allow", "read"], w.dir, seeded)
    for number in ("0", "07", "18446744073709551616"):
        rejected(binary, ["--manager", number, "--store", store, "--once", "--allow", "read"], w.dir, seeded)
        rejected(binary, ["--manager", "7", "--store", store, "--once", "--allow", "send", "--if-revision", number],
                 w.dir, seeded)

    check(tree(w.dir) == before and not keys.exists(), "a rejected or unstarted serve changed its files")


def catalog_admission_flow(binary):
    w = World("admission")
    job = w.dir / "catalog"
    job.mkdir(mode=0o700)
    for name in ("config", "store", "project", "cwd", "home"):
        (job / name).mkdir(mode=0o700)

    with fixture_fds(job) as fds:
        env = {**ENV, "HOME": str(job / "home"), "XDG_CONFIG_HOME": str(job / "home" / ".config")}
        fd_env(env, fds)

        def cli(*args):
            p = subprocess.run([str(binary), "workflow", *args], stdin=subprocess.DEVNULL, capture_output=True,
                               env=env, pass_fds=fds, cwd=job / "cwd", timeout=60)
            check(p.returncode == 0 and p.stderr == b"", f"workflow {args}: {p.returncode} {p.stderr!r}")
            return p.stdout

        def state():
            con = sqlite3.connect((job / "store" / "catalog.sqlite").resolve().as_uri() + "?mode=ro", uri=True)
            try:
                heads = sorted(con.execute("SELECT * FROM heads").fetchall(), key=repr)
                kept = [sorted(con.execute(f"SELECT * FROM {t}").fetchall(), key=repr)
                        for t in ("meta", "history", "content", "receipts", "receipt_items")]
            finally:
                con.close()
            return [(row[:6], kept) for row in heads], {row[0]: row[6] if len(row) == 7 else 1 for row in heads}

        cli("catalog", "init")
        for index, ident in enumerate(("demo", "other"), 1):
            source = job / "project" / f"{ident}.json"
            source.write_text(json.dumps({"format": "noko-local-v1", "id": ident, "entryStepId": "s",
                                          "nodes": [{"id": "n", "kind": "literal", "text": "--deactivate"}],
                                          "steps": [{"id": "s", "nodeId": "n"}], "transitions": []}))
            source.chmod(0o600)
            cli("catalog", "import", ident, f"{ident}.json", "--request", f"{index:032x}", "--reason", "seed")
        kept, bits = state()
        check(bits == {"demo": 1, "other": 1}, f"imported bits {bits}")
        for verb, want in (("deactivate", 0), ("activate", 1)):
            check(cli(verb, "demo").strip() == b"demo", f"{verb} identity")
            now_kept, now_bits = state()
            check(now_bits == {"demo": want, "other": 1}, f"{verb} bits {now_bits}")
            check(now_kept == kept, f"{verb} changed definitions")


main_flow()
reply_limit_flow()
damaged_flow()
for label, build in check_modes.given((("debug", DEBUG), ("speed", SPEED_BUILD))):
    dispatch_flow(build, label)
    catalog_admission_flow(build)
check(CHECKED[0] > 100, f"too few checks ran: {CHECKED[0]}")
if FAILURES:
    print(f"\n{len(FAILURES)} of {CHECKED[0]} checks failed", flush=True)
    sys.exit(1)
print(f"manager-control acceptance ok: {CHECKED[0]} checks")
