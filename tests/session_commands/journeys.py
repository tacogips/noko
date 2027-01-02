"""Multi step recovery journeys over private synthetic stores.

Every call is a fresh process of the normal CLI. The registered workflows use the
offline plugin nodes only, so no agent, provider or network is involved.
"""
import fcntl
import json
import os
from pathlib import Path
import sqlite3
import subprocess
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parent))
from check import SCHEMA, add, canonical, digest, execution

BINARY = str(Path(sys.argv[1]).resolve())
EXTRA_SCHEMA = """
CREATE TABLE workflows (id TEXT PRIMARY KEY, definition_json TEXT NOT NULL, payloads_json TEXT NOT NULL,
  digest TEXT NOT NULL, source_kind TEXT NOT NULL, source_scope TEXT, active INTEGER NOT NULL, revision INTEGER NOT NULL);
PRAGMA user_version=13;
"""
CLAIM_SCHEMA = """
CREATE TABLE workflow_claim_protocol (session_id TEXT PRIMARY KEY, version INTEGER NOT NULL);
CREATE TABLE workflow_session_claims (session_id TEXT NOT NULL, generation TEXT NOT NULL, owner TEXT NOT NULL,
  phase TEXT NOT NULL, execution_id TEXT, PRIMARY KEY(session_id,generation));
"""
ANSWER = {"answer": True}


def compose(node, payload):
    return {"id": node, "kind": "plugin", "pluginId": "noko/json-compose", "version": "1",
            "config": {"payload": payload}}


def linear(name, nodes):
    steps = [{"id": step, "nodeId": node["id"],
              **({"transitions": [{"toStepId": nodes[index + 1][0]}]} if index + 1 < len(nodes) else {})}
             for index, (step, node) in enumerate(nodes)]
    return {"id": name, "nodes": [node for _, node in nodes], "steps": steps}


QUESTION = {"id": "ask-node", "kind": "plugin", "pluginId": "noko/handover-request", "version": "1",
            "config": {"reason": "userInputRequired", "question": {"id": "q", "text": "go"}}}
WORKFLOWS = [
    linear("flow", [("start", compose("a", {"first": "done"})), ("ask", QUESTION),
                    ("end", compose("b", {"second": "{{first}}"}))]),
    linear("chain", [("one", compose("a", {"a": 1})), ("two", compose("b", {"b": "{{a}}"})),
                     ("three", compose("c", {"c": "{{b}}"}))]),
    linear("needs", [("one", compose("a", {"a": 1})), ("two", compose("b", {"v": "{{absent}}"}))]),
    linear("agent", [("work", {"id": "a", "kind": "agent"})]),
]


class Home:
    def __init__(self, root, name):
        self.home = root / name
        self.home.mkdir(mode=0o700)
        directory = self.home
        for part in (".noko", "nokoapp", "sessions"):
            directory = directory / part
            directory.mkdir(mode=0o700)
        self.directory = directory
        self.database = directory / "runtime-message-log.sqlite"
        with sqlite3.connect(self.database) as db:
            db.executescript(SCHEMA + EXTRA_SCHEMA)
            for definition in WORKFLOWS:
                db.execute("INSERT INTO workflows VALUES(?,?,'{}','digest','user',NULL,1,1)",
                           (definition["id"], json.dumps(definition)))
        self.database.chmod(0o600)

    def session(self, sid, status, workflow="flow", step=None, rows=(), failure=None):
        with sqlite3.connect(self.database) as db:
            add(db, sid, status, list(rows))
            db.execute("UPDATE workflow_runtime_snapshots SET header_json=json_set(header_json,"
                       "'$.workflowId',?,'$.currentStepId',?,'$.failureKind',?) WHERE session_id=?",
                       (workflow, step, failure, sid))

    def run(self, *args):
        result = subprocess.run([BINARY, "session", *args], cwd=self.home, capture_output=True, timeout=60,
                                env={"HOME": str(self.home), "PATH": "/usr/bin:/bin"})
        return result.returncode, result.stdout, result.stderr

    def expect(self, args, code, stdout=None, stderr=None):
        got = self.run(*args)
        assert got[0] == code, (args, got)
        assert stdout is None or got[1] == stdout, (args, got)
        assert stderr is None or stderr in got[2], (args, got)
        return got

    def refused(self, args, stderr, code=1):
        before = self.database.read_bytes()
        self.expect(args, code, b"", stderr)
        assert self.database.read_bytes() == before, (args, "a refusal changed the store")

    def header(self, sid):
        with sqlite3.connect(self.database) as db:
            row = db.execute("SELECT header_json FROM workflow_runtime_snapshots WHERE session_id=?", (sid,)).fetchone()
        return json.loads(row[0])

    def executions(self, sid):
        with sqlite3.connect(self.database) as db:
            rows = db.execute("SELECT p.payload FROM workflow_runtime_executions e JOIN workflow_runtime_payloads p "
                              "ON p.root_session_id=e.root_session_id AND p.sha256=e.payload_sha256 "
                              "WHERE e.session_id=? ORDER BY e.ordinal", (sid,)).fetchall()
        return [json.loads(row[0]) for row in rows]

    def deliver(self, sid, payload, anchor):
        identity = b"[" + b",".join(canonical(item) for item in (sid, "ask", anchor)) + b"," + canonical(payload) + b"]"
        message = {"communicationId": "continuation-" + digest(identity)[:32], "toStepId": "ask",
                   "sourceStepExecutionId": anchor, "deliveryKind": "direct", "lifecycleStatus": "delivered",
                   "createdOrder": 1, "payload": {"continuation": payload}}
        with sqlite3.connect(self.database) as db:
            db.execute("UPDATE workflow_runtime_snapshots SET header_json=json_set(header_json,'$.messages',"
                       "json(?)) WHERE session_id=?", (json.dumps([message]), sid))

    def suspend(self, sid):
        self.session(sid, "failed")
        self.expect(["resume", sid], 5, f"session {sid} is suspended\n".encode())


def resume_continue_and_rerun(home):
    home.suspend("r1")
    assert [item["stepId"] for item in home.executions("r1")] == ["start"]
    assert home.header("r1")["currentStepId"] == "ask"
    reply = b'{"accepted":true,"diagnostics":[],"status":"completed"}\n'
    home.expect(["continue", "r1", "--message-json", json.dumps(ANSWER)], 0, reply)
    rows = home.executions("r1")
    assert [item["stepId"] for item in rows] == ["start", "ask", "end"], rows
    assert rows[1]["acceptedOutput"] == {"continuation": ANSWER} and rows[2]["acceptedOutput"] == {"second": "done"}
    assert [m["lifecycleStatus"] for m in home.header("r1")["messages"]] == ["consumed"]
    home.expect(["resume", "r1"], 0, b"session r1 is already completed\n")
    assert len(json.loads(home.run("step-runs", "r1")[1])["stepRuns"]) == 3

    source = (home.header("r1"), home.executions("r1"))
    fresh = json.loads(home.expect(["rerun", "r1", "start"], 0)[1])
    assert fresh["accepted"] and fresh["status"] == "suspended" and fresh["sessionId"] != "r1", fresh
    assert home.header(fresh["sessionId"])["parentSessionId"] is None
    assert home.header(fresh["sessionId"])["rootSessionId"] == fresh["sessionId"]
    kept = json.loads(home.expect(["rerun", "r1", "end", "--preserve-history"], 0)[1])
    child = home.header(kept["sessionId"])
    assert kept["status"] == "completed" and child["parentSessionId"] == "r1" and child["rootSessionId"] == "r1", kept
    assert child["recoveryLineage"]["targetStepId"] == "end" and child["recoveryLineage"]["sourceSessionId"] == "r1"
    imported = home.executions(kept["sessionId"])
    assert [item["metadata"].get("importedFrom", {}).get("sessionId") for item in imported] == ["r1", "r1", None]
    assert (home.header("r1"), home.executions("r1")) == source, "rerun changed its source"
    home.refused(["rerun", "r1", "nowhere"], b"step is not reachable")
    home.refused(["rerun", "r1", "end", "--scope", "bogus"], b"invalid scope")
    home.refused(["rerun", "r1", "end", "--scope", "project"], b"workflow definition not found")


def continuation_fences(home):
    anchor = "d1:start.1"
    home.suspend("d1")
    home.deliver("d1", ANSWER, anchor)
    home.expect(["continue", "d1", "--message-json", json.dumps(ANSWER)], 0)
    assert len(home.header("d1")["messages"]) == 1 and len(home.executions("d1")) == 3

    home.suspend("c1")
    home.deliver("c1", {"answer": False}, "c1:start.1")
    home.refused(["continue", "c1", "--message-json", json.dumps(ANSWER)], b"CONTINUATION_PENDING")

    home.suspend("p1")
    (home.home / "padded.json").write_text('{"a":1}' + " " * (2 * 1024 * 1024))
    home.expect(["continue", "p1", "--message-file", "padded.json"], 0)
    assert home.executions("p1")[1]["acceptedOutput"] == {"continuation": {"a": 1}}
    home.suspend("p2")
    (home.home / "large.json").write_text(json.dumps({"a": "x" * (1024 * 1024)}))
    home.refused(["continue", "p2", "--message-file", "large.json"], b"at most 1 MiB")


def budgets_and_interruptions(home):
    home.session("m1", "failed", "chain", failure="maxStepsExceeded")
    home.expect(["resume", "m1", "--max-steps", "1"], 1, b"session m1 is failed\n")
    assert home.header("m1")["failureKind"] == "maxStepsExceeded" and len(home.executions("m1")) == 1
    home.expect(["resume", "m1", "--max-steps", "5"], 0, b"session m1 is completed\n")
    assert [item["stepId"] for item in home.executions("m1")] == ["one", "two", "three"]
    home.refused(["resume", "m1", "--max-steps", "0"], b"invalid max steps")

    home.session("f1", "failed", "needs")
    before = (home.header("f1"), home.executions("f1"))
    code, stdout, stderr = home.run("resume", "f1", "--retry-failed-step")
    assert code == 1 and b"resumed as session session-" in stderr, (code, stdout, stderr)
    child = stderr.decode().split()[-1]
    assert stdout == f"session {child} is failed\n".encode() and home.header(child)["parentSessionId"] == "f1"
    assert (home.header("f1"), home.executions("f1")) == before

    interrupted = dict(execution(1, "running"), executionId="k1:start.1", stepId="start")
    home.session("k1", "running", rows=[interrupted])
    home.refused(["resume", "k1"], b"INTERRUPTED_STEP_UNKNOWN_EFFECT")
    home.refused(["resume", "k1", "--acknowledge-interrupted", "other"], b"k1:start.1")
    home.refused(["resume", "k1", "--acknowledge-interrupted", "k1:start.1", "--max-steps", "2"], b"cannot be combined")
    home.expect(["resume", "k1", "--acknowledge-interrupted", "k1:start.1"], 5)
    assert [item["status"] for item in home.executions("k1")] == ["cancelled", "completed"]

    home.session("k2", "running", rows=[dict(interrupted, executionId="k2:start.1")])
    home.refused(["resume", "k2", "--cancel-interrupted", "--acknowledge-interrupted", "k2:start.1"], b"mutually exclusive")
    home.expect(["resume", "k2", "--cancel-interrupted"], 0, b"session k2 is cancelled\n")
    assert [item["status"] for item in home.executions("k2")] == ["cancelled"]
    home.expect(["resume", "k2"], 1, b"", b"cannot be resumed")
    home.refused(["resume", "m1", "--cancel-interrupted"], b"not an interrupted running run")


def refusals(home):
    home.session("a1", "failed", "agent")
    home.refused(["resume", "a1"], b"route this command cannot execute")
    home.session("a2", "failed", "unregistered")
    home.refused(["resume", "a2"], b"workflow definition not found")
    home.session("a3", "failed")
    home.refused(["resume", "a3", "--mock-scenario", "x"], b"--mock-scenario is not supported")
    locks = home.directory / ".noko" / "session-locks"
    with open(locks / "a3.lock", "wb") as held:
        fcntl.flock(held, fcntl.LOCK_EX)
        for args in (["resume", "a3"], ["continue", "a3", "--message-json", json.dumps(ANSWER)],
                     ["rerun", "a3", "start"]):
            home.refused(args, b"session execution is locked")


def claim_protocol(home):
    for sid in ("q1", "q2", "q3"):
        home.session(sid, "running")
    with sqlite3.connect(home.database) as db:
        db.executescript(CLAIM_SCHEMA)
        db.execute("INSERT INTO workflow_claim_protocol VALUES('q2',1)")
        db.execute("INSERT INTO workflow_session_claims VALUES('q2','g1','local:owner','active',NULL)")
        db.execute("UPDATE workflow_runtime_snapshots SET parent_session_id='q2',"
                   "header_json=json_set(header_json,'$.parentSessionId','q2') WHERE session_id='q3'")
    # Once the protocol table exists, an unclaimed run cannot be cancelled.
    home.refused(["resume", "q1", "--cancel-interrupted"], b"not an interrupted running run")
    home.expect(["resume", "q2", "--cancel-interrupted"], 0, b"session q2 is cancelled\n")
    assert [home.header(sid)["status"] for sid in ("q1", "q2", "q3")] == ["running", "cancelled", "cancelled"]
    with sqlite3.connect(home.database) as db:
        assert db.execute("SELECT phase FROM workflow_session_claims").fetchall() == [("released",)]


def reconcile_admission(home):
    for sid in ("mine", "gone", "theirs"):
        home.session(sid, "running")
    with sqlite3.connect(home.database) as db:
        db.execute("UPDATE workflow_execution_owners SET owner='someone' WHERE session_id='theirs'")
        db.execute("INSERT INTO session_message_retention_tombstones VALUES('gone')")
    home.refused(["reconcile", "--session", "theirs", "--apply"], b"session not found")
    home.expect(["reconcile", "--session", "mine", "--output", "text"], 0,
                b'{"applied":false,"reason":"candidate","sessionId":"mine"}\n')
    got = home.expect(["reconcile", "--apply", "--output", "text"], 1)
    assert got[1] == (b'{"applied":false,"reason":"locked or retired","sessionId":"gone"}\n'
                      b'{"applied":true,"reason":"reconciled","sessionId":"mine"}\n'), got
    assert [home.header(sid)["status"] for sid in ("mine", "gone", "theirs")] == ["failed", "running", "running"]


def reconcile(home):
    home.session("s1", "running")
    preview = {"sessions": [{"applied": False, "reason": "candidate", "sessionId": "s1"}]}
    before = home.database.read_bytes()
    assert json.loads(home.expect(["reconcile"], 0)[1]) == preview
    assert home.database.read_bytes() == before
    home.refused(["reconcile", "--session", "absent", "--apply"], b"session not found")
    home.expect(["reconcile", "--session-store", "x"], 2, b"")
    locks = home.directory / ".noko" / "session-locks"
    for directory in (locks.parent, locks):
        directory.mkdir(mode=0o700, exist_ok=True)
    with open(locks / "s1.lock", "wb") as held:
        os.chmod(held.name, 0o600)
        fcntl.flock(held, fcntl.LOCK_EX)
        got = home.expect(["reconcile", "--apply"], 1)
        assert json.loads(got[1])["sessions"][0]["reason"] == "locked or retired", got
    assert home.header("s1")["status"] == "running"
    applied = {"sessions": [{"applied": True, "reason": "reconciled", "sessionId": "s1"}]}
    assert json.loads(home.expect(["reconcile", "--apply"], 0)[1]) == applied
    header = home.header("s1")
    assert header["status"] == "failed" and header["failureKind"] == "stalled", header
    assert json.loads(home.expect(["reconcile", "--apply"], 0)[1]) == {"sessions": []}


def native_locators(home):
    literal = home.home / "literal.json"
    literal.write_text(json.dumps({
        "format": "noko-local-v1", "id": "t", "entryStepId": "start",
        "nodes": [{"id": "seed", "kind": "literal", "text": "go"}],
        "steps": [{"id": "start", "nodeId": "seed"}], "transitions": []}))
    root = home.home / "profiles"
    root.mkdir(mode=0o700)
    environment = {"HOME": str(home.home), "PATH": "/usr/bin:/bin"}
    locator = ["--profile-dir", str(root), "--profile", "main"]

    def tool(*args):
        result = subprocess.run([BINARY, *args], cwd=home.home, env=environment, capture_output=True, timeout=60)
        assert result.returncode == 0, (args, result)

    tool("config", "init", *locator)
    store = root / "main" / "runs"
    if not store.exists():
        store.mkdir(mode=0o700)
    tool("workflow", "run", "--store", str(store), "--run-id", "2", str(literal))
    for located in (["--store", str(store)], locator):
        reply = json.loads(home.expect(["progress", "2", *located], 0)[1])
        assert reply["sessionId"] == "2" and reply["terminal"] is True, reply
        home.expect(["resume", "2", *located], 0)
        home.expect(["step-runs", "2", *located], 1, b"", b"record no step run rows")
        home.expect(["continue", "2", *located], 2, b"", b"not supported for a native store")
    home.expect(["progress", "2", "--store", str(store), *locator], 2, b"")
    home.expect(["progress", "2", "--profile", "main"], 2, b"")


def main():
    with tempfile.TemporaryDirectory() as scratch:
        root = Path(os.path.realpath(scratch))
        journeys = (resume_continue_and_rerun, continuation_fences, budgets_and_interruptions,
                    refusals, claim_protocol, reconcile, reconcile_admission, native_locators)
        for journey in journeys:
            journey(Home(root, journey.__name__))
    print("session recovery journeys passed")


if __name__ == "__main__":
    main()
