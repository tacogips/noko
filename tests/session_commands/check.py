"""Process acceptance of the history and recovery verbs over private synthetic stores.

Every call is a fresh process. The store uses the historical header, execution
and payload layout. No provider runs and no verb may change the database.
"""
import fcntl
import hashlib
import json
import os
from pathlib import Path
import sqlite3
import subprocess
import sys
import tempfile

BINARY = str(Path(sys.argv[1]).resolve())
SCHEMA = """
CREATE TABLE workflow_runtime_snapshots (session_id TEXT PRIMARY KEY, root_session_id TEXT NOT NULL, parent_session_id TEXT, header_json TEXT NOT NULL);
CREATE TABLE workflow_runtime_executions (session_id TEXT NOT NULL, ordinal INTEGER NOT NULL, root_session_id TEXT NOT NULL, payload_sha256 TEXT NOT NULL, PRIMARY KEY(session_id,ordinal));
CREATE TABLE workflow_runtime_payloads (root_session_id TEXT NOT NULL, sha256 TEXT NOT NULL, payload BLOB NOT NULL, PRIMARY KEY(root_session_id,sha256));
CREATE TABLE workflow_execution_owners (session_id TEXT PRIMARY KEY, owner TEXT NOT NULL, workflow_name TEXT NOT NULL);
CREATE TABLE session_message_retention_tombstones (session_id TEXT PRIMARY KEY);
"""


def canonical(value):
    return json.dumps(value, sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode()


def digest(data):
    return hashlib.sha256(data).hexdigest()


def execution(number, status):
    return {
        "executionId": f"exec-{number}", "stepId": "work", "nodeId": "node", "attempt": number,
        "status": status, "failureKind": None, "failureReason": None,
        "inputSnapshot": {"text": "é \"quoted\"", "big": 18446744073709551615},
        "acceptedOutput": None, "outputDigest": None, "startedAt": "2026-01-01T00:00:00Z",
        "completedAt": None, "tokens": 0, "cost": 0, "durationMs": 0, "backend": "fake", "metadata": {},
    }


def add(db, sid, status, executions, owner="local:owner"):
    rows = [canonical(item) for item in executions]
    header = {
        "sessionId": sid, "rootSessionId": sid, "parentSessionId": None, "workflowId": "flow",
        "status": status, "failureKind": None, "currentStepId": "work",
        "createdAt": "2026-01-01T00:00:00Z", "updatedAt": "2026-01-01T00:00:01Z",
        "executions": [], "messages": [], "variables": {}, "recoveryLineage": None, "metadata": {},
        "_rielaExecutionStorage": "rows", "_rielaExecutionCount": len(rows),
        "_rielaExecutionWitness": digest(b"[" + b",".join(rows) + b"]"),
    }
    db.execute("INSERT INTO workflow_runtime_snapshots VALUES(?,?,NULL,?)", (sid, sid, json.dumps(header)))
    for ordinal, row in enumerate(rows):
        db.execute("INSERT OR IGNORE INTO workflow_runtime_payloads VALUES(?,?,?)", (sid, digest(row), row))
        db.execute("INSERT INTO workflow_runtime_executions VALUES(?,?,?,?)", (sid, ordinal, sid, digest(row)))
    if owner:
        db.execute("INSERT INTO workflow_execution_owners VALUES(?,?,'flow')", (sid, owner))
    return rows


def main():
    with tempfile.TemporaryDirectory() as scratch:
        home = Path(os.path.realpath(scratch))
        directory = home
        for part in (".noko", "nokoapp", "sessions"):
            directory = directory / part
            directory.mkdir(mode=0o700)
        database = directory / "runtime-message-log.sqlite"
        with sqlite3.connect(database) as db:
            db.executescript(SCHEMA)
            rows = add(db, "done", "completed", [execution(1, "failed"), execution(2, "completed")])
            add(db, "stopped", "cancelled", [])
            add(db, "broken", "failed", [execution(1, "failed")])
            add(db, "foreign-owner", "completed", [], owner="someone")
            add(db, "retired", "completed", [])
            db.execute("INSERT INTO session_message_retention_tombstones VALUES('retired')")
            add(db, "tampered", "completed", [execution(1, "completed")])
            db.execute("UPDATE workflow_runtime_payloads SET payload=X'7B7D' WHERE root_session_id='tampered'")
        with sqlite3.connect(database) as db:
            add(db, "live", "running", [
                dict(execution(1, "completed"), metadata={"gateId": "g", "importedFrom": {}}),
                dict(execution(2, "failed"), metadata={"gateId": "g"}),
                dict(execution(3, "running"), metadata={"gateId": "g"}),
            ])
            add(db, "unowned", "completed", [], owner=None)
            for sid, lost in (("gap", 1), ("torn", 2)):
                add(db, sid, "completed", [execution(number, "completed") for number in (1, 2, 3)])
                db.execute("DELETE FROM workflow_runtime_executions WHERE session_id=? AND ordinal=?", (sid, lost))
        database.chmod(0o600)
        before = database.read_bytes()
        environment = {"HOME": str(home), "PATH": "/usr/bin:/bin"}

        def run(*args):
            result = subprocess.run([BINARY, "session", *args], env=environment, cwd=home,
                                    capture_output=True, timeout=60)
            return result.returncode, result.stdout, result.stderr

        def expect(args, code, stdout=b"", stderr=None):
            got = run(*args)
            assert got[0] == code and got[1] == stdout, (args, got)
            if stderr is not None:
                assert got[2] == stderr, (args, got)

        history = b'{"stepRuns":[' + b",".join(rows) + b"]}\n"
        for _ in range(2):
            expect(["step-runs", "done"], 0, history, b"")
        expect(["step-runs", "--follow", "ignored", "--message-file=/nonexistent", "done", "extra"], 0, history, b"")
        expect(["step-runs", "stopped"], 0, b'{"stepRuns":[]}\n', b"")

        code, stdout, stderr = run("progress", "done", "--output", "text", "--follow", "--include-children")
        assert code == 0 and stderr == b"", (code, stderr)
        progress = json.loads(stdout)
        assert list(progress) == sorted(progress) and len(progress) == 15, progress
        assert progress["newExecutionCount"] == 2 and progress["currentStep"] == "work", progress
        assert progress["latestBackendEventAgeMs"] is None and progress["activeBackend"] is None, progress

        expect(["resume", "done"], 0, b"session done is already completed\n", b"")
        code, stdout, _ = run("continue", "done")
        reply = json.loads(stdout)
        assert code == 0 and reply["recovery"]["rootSessionId"] == "done" and reply["type"] == "resume_result", reply
        assert run("resume", "done", "--output=json")[1] == stdout
        expect(["continue", "done", "--message-json", '{"a":1}'], 1,
               b'{"accepted":false,"diagnostics":["session is already completed; the continuation input was not delivered"],"status":"completed"}\n', b"")
        hint = b"session stopped is cancelled and cannot be resumed; rerun from a step with `noko session rerun stopped <step-id>`\n"
        expect(["resume", "stopped"], 1, b"", hint)
        assert json.loads(run("continue", "stopped")[1])["exitCode"] == 1

        refusals = [
            (["step-runs", "absent"], 1, b"session not found\n"),
            (["progress", "foreign-owner"], 1, b"session not found\n"),
            (["resume", "foreign-owner"], 1, b"session not found\n"),
            (["resume", "retired"], 1, b"cannot resume session: session messages have been retired\n"),
            (["step-runs", "tampered"], 1, b"session history digest mismatch\n"),
            (["progress"], 1, b"missing session id\n"),
            (["resume", "done", "stopped"], 1, b"expected one session id\n"),
            (["rerun", "done"], 1, b"expected 2 positional arguments\n"),
            (["step-runs", "../done"], 1, b"invalid session id\n"),
            (["progress", "done", "--scope", "user"], 2, b"unknown option: --scope\n"),
            (["rerun", "done", "work", "--output", "text"], 2, b"unsupported output format: text (supported: json)\n"),
            (["continue", "done", "--follow"], 2, None),
            (["continue", "done", "--message-json", "[1]"], 1, None),
            (["continue", "done", "--message-json", "{} x"], 1, None),
            (["continue", "retired"], 1, b"cannot resume session: session messages have been retired\n"),
            (["resume", "unowned"], 1, b"session not found\n"),
            (["step-runs", "gap"], 1, b"session history digest mismatch\n"),
            (["progress", "torn"], 1, b"session history digest mismatch\n"),
            (["continue", "done", "--message-json", "{}", "--message-file", "absent"], 1,
             b"--message-json and --message-file are mutually exclusive\n"),
            (["continue", "done", "--message-file", "absent"], 1, b"cannot read message file\n"),
            (["continue", "done", "--scope", "bogus", "--message-json", '{"a":1}'], 1, b"invalid scope\n"),
        ]
        for args, code, stderr in refusals:
            expect(args, code, b"", stderr)
        expect(["rerun", "--help"], 0,
               b"Usage: noko session rerun [arguments]\nOptions: --scope --output --mock-scenario --max-steps --preserve-history\n", b"")

        live = (b'{"activeBackend":"fake","createdAt":"2026-01-01T00:00:00Z","currentStage":null,"currentStep":"work",'
                b'"effectiveStepBudget":null,"failureKind":null,"gateVisitCounts":{"g":2},"latestBackendEventAgeMs":null,'
                b'"newExecutionCount":2,"parentSessionId":null,"previousStatus":null,"sessionId":"live",'
                b'"status":"running","updatedAt":"2026-01-01T00:00:01Z","workflowId":"flow"}\n')
        expect(["progress", "live"], 0, live, b"")
        # An unrecorded owner may be read. No attempt means no backend or visit.
        unowned = (live.replace(b'"activeBackend":"fake"', b'"activeBackend":null')
                   .replace(b'{"g":2}', b'{}').replace(b'"newExecutionCount":2', b'"newExecutionCount":0')
                   .replace(b'"sessionId":"live"', b'"sessionId":"unowned"')
                   .replace(b'"status":"running"', b'"status":"completed"'))
        expect(["progress", "unowned"], 0, unowned, b"")
        (home / "message.json").write_text('{"a":1}')
        code, stdout, stderr = run("continue", "--message-file", "message.json", "done")
        assert code == 1 and stderr == b"" and json.loads(stdout)["accepted"] is False, (code, stdout, stderr)

        assert database.read_bytes() == before, "a verb changed the store"
        assert sorted(item.name for item in directory.iterdir()) == [database.name], "a verb created a file"

        # Another process holds the execution lock. Reads still answer.
        locks = directory / ".noko" / "session-locks"
        locks.mkdir(mode=0o700, parents=True)
        with open(locks / "done.lock", "wb") as held:
            fcntl.flock(held, fcntl.LOCK_EX)
            for verb in ("resume", "continue"):
                code, stdout, stderr = run(verb, "done")
                assert code == 1 and stdout == b"" and stderr, (verb, code, stdout, stderr)
            expect(["step-runs", "done"], 0, history, b"")
        expect(["resume", "done"], 0, b"session done is already completed\n", b"")
        assert database.read_bytes() == before, "a locked session was changed"

        # The configured database replaces the default one.
        elsewhere = home / "elsewhere"
        elsewhere.mkdir(mode=0o700)
        configured = elsewhere / "configured.sqlite"
        with sqlite3.connect(configured) as db:
            db.executescript(SCHEMA)
            add(db, "configured", "completed", [])
        configured.chmod(0o600)
        config = home / "xdg" / "noko"
        config.mkdir(mode=0o700, parents=True)
        (config / "config.toml").write_text(f"[paths]\ndatabase = {json.dumps(str(configured))}\n")
        (config / "config.toml").chmod(0o600)
        environment["XDG_CONFIG_HOME"] = str(home / "xdg")
        expect(["step-runs", "configured"], 0, b'{"stepRuns":[]}\n', b"")
        expect(["step-runs", "done"], 1, b"", b"session not found\n")
        del environment["XDG_CONFIG_HOME"]

        missing = home / "empty"
        missing.mkdir(mode=0o700)
        environment["HOME"] = str(missing)
        expect(["step-runs", "done"], 1, b"", b"session store unavailable\n")
        assert not list(missing.iterdir()), "a missing store was created"
    print("session commands acceptance passed")


if __name__ == "__main__":
    main()
