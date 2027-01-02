#!/usr/bin/env python3
"""Drive the real `noko task list|show|run|answer|decide` over synthetic databases.

Every call is a new process. Fixtures, digests and row checks are built here,
independently of production code. All files stay below the directory in argv.
"""
from contextlib import ExitStack, closing, contextmanager
import hashlib
import json
import os
import select
from pathlib import Path
import signal
import sqlite3
import stat
import subprocess
import sys
import tempfile
import time
from unittest.mock import Mock, patch

SCHEMA = (Path(__file__).resolve().parent / "schema.sql").read_text()
# The runtime session tables are the reconciliation fixture's. The catalog table is local.
RUNTIME_SCHEMA = [line for line in (Path(__file__).resolve().parents[1] / "task_reconcile" / "schema.sql")
                  .read_text().splitlines() if line.startswith("CREATE TABLE workflow_")] + [
    "CREATE TABLE workflows (id TEXT PRIMARY KEY, definition_json TEXT NOT NULL, payloads_json TEXT NOT NULL, "
    "digest TEXT NOT NULL, source_kind TEXT NOT NULL, source_scope TEXT, active INTEGER NOT NULL, "
    "revision INTEGER NOT NULL)"]
DEFAULT_DB = ".noko/nokoapp/sessions/runtime-message-log.sqlite"
STAMP = "2020-01-01T00:00:00Z"
MUTABLE = ("work_tasks", "work_attempts", "work_decisions", "work_decision_applications", "work_evidence",
           "work_pending_reservations", "work_cancellations", "work_handovers")


def need(cond, message):
    if not cond:
        raise SystemExit(f"task command process check failed: {message}")


def canonical(value):
    return json.dumps(value, sort_keys=True, separators=(",", ":"), ensure_ascii=False)


def compact(value):
    return json.dumps(value, separators=(",", ":"), ensure_ascii=False)


def private_dir(path):
    path.mkdir(parents=True, exist_ok=True)
    for part in (path, *path.parents):
        if part == BASE:
            break
        os.chmod(part, 0o700)


def task(name, state="draft", version=1, fence=0, workflow=None, intent="intent-1"):
    value = {"id": name, "intentId": intent, "dependsOn": [], "title": "fixture é", "instruction": "line\nbreak"}
    if workflow:
        value["plan"] = {"kind": "workflow", "workflow": {"name": workflow}}
    value.update({"completion": {"gates": [], "verification": [], "acceptance": [], "requiresHumanAccept": False},
                  "guard": {"onViolation": "fail"}, "director": director(), "trigger": {"kind": "manual"},
                  "state": state, "version": version, "fence": fence})
    return value


def director():
    rules = ("rerunOnAdapterFailure", "rerunOnNodeTimeout", "rerunOnInactivity", "recoverOnGateRejection")
    return {"deterministic": {**{name: True for name in rules}, "handoverOnInactivity": False},
            "humanEscalation": {"escalateOnGuardViolation": True}}


def packet(task_id, questions=None, attempt="attempt-1", session="session-1", created=STAMP, reason=None):
    value = {"version": 1, "contract": {"guardPolicy": {"onViolation": "fail"}}, "sinks": [], "digest": "",
             "taskId": task_id, "fromAttemptId": attempt, "fromSessionId": session, "createdAt": created}
    if questions is not None:
        value["questions"] = questions
    if reason is not None:
        value["reason"] = reason
    value["digest"] = hashlib.sha256(canonical(value).encode()).hexdigest()
    value["sinks"] = [{"kind": "store"}]
    return value


def has_store_files(path):
    for candidate in (path, *(path.with_name(path.name + suffix) for suffix in ("-journal", "-wal", "-shm"))):
        try:
            candidate.lstat()
        except FileNotFoundError:
            continue
        except OSError:
            # Let SQLite handle inaccessible paths.
            return True
        return True
    return False


def publish_seed(path, image):
    try:
        output = open(path, "xb", buffering=0, opener=lambda name, flags: os.open(name, flags, 0o600))
    except OSError:
        return False

    created = None
    try:
        with output as stream:
            fd = stream.fileno()
            created = os.fstat(fd)
            if stream.write(image) != len(image):
                raise OSError(f"short write publishing SQLite seed: {path}")
            stream.flush()
            os.fchmod(fd, 0o600)
    except BaseException as error:
        if created is not None:
            try:
                if os.path.samestat(created, path.lstat()):
                    path.unlink()
            except FileNotFoundError:
                pass
            except OSError as cleanup_error:
                error.add_note(f"could not remove incomplete SQLite seed: {cleanup_error}")
        raise
    return True


class Store:
    def __init__(self, path, generation=15, schema=True):
        private_dir(path.parent)
        self.path = path

        def initialize(db):
            if schema:
                db.executescript(SCHEMA)
                db.execute("INSERT INTO work_intents VALUES('intent-1','{}')")
            db.execute(f"PRAGMA user_version={generation}")
            db.commit()

        if not has_store_files(path):
            with closing(sqlite3.connect(":memory:")) as db:
                initialize(db)
                image = db.serialize()
            if publish_seed(path, image):
                return

        with closing(sqlite3.connect(path)) as db:
            initialize(db)
        os.chmod(path, 0o600)

    def sql(self, statement, args=()):
        db = sqlite3.connect(self.path)
        rows = db.execute(statement, args).fetchall()
        db.commit()
        db.close()
        return rows

    def add(self, value, payload=None):
        self.sql("INSERT INTO work_tasks VALUES(?,?,?,?,?,?)",
                 (value["id"], value["intentId"], value["version"], value["fence"], value["state"],
                  payload or compact(value)))

    def attempt(self, task_id, session="session-1", name="attempt-1", state="reconciled", generation=1,
                superseded=2, outcome="completed"):
        payload = {"id": name, "taskId": task_id, "sessionId": session, "generation": generation, "state": state,
                   "supersededByFence": superseded, "outcome": {"sessionStatus": outcome}}
        self.sql("INSERT INTO work_attempts VALUES(?,?,?,?,?,NULL,?,?)",
                 (session, name, task_id, state, generation, superseded, compact(payload)))

    def handover(self, name, value, status="sealed"):
        self.sql("INSERT INTO work_handovers VALUES(?,?,?,?,?,?)",
                 (name, value["taskId"], value["fromSessionId"], compact(value), value["digest"], status))

    def dump(self):
        return {name: self.sql(f"SELECT * FROM {name} ORDER BY 1") for name in MUTABLE}


def check_store_seed():
    def snapshot(db):
        schema = db.execute("SELECT * FROM sqlite_schema ORDER BY type, name").fetchall()
        return (schema, list(db.iterdump()), db.execute("PRAGMA schema_version").fetchone()[0],
                db.execute("PRAGMA user_version").fetchone()[0])

    def check_fresh(path, generation, schema):
        store = Store(path, generation=generation, schema=schema)
        header = path.read_bytes()[:28]
        need(header[:16] == b"SQLite format 3\x00" and len(header) == 28, "invalid SQLite seed header")
        counter = int.from_bytes(header[24:28], "big")
        need(counter <= 1, f"fresh seed used {counter} disk transactions")
        info = path.lstat()
        need(stat.S_ISREG(info.st_mode) and stat.S_IMODE(info.st_mode) == 0o600, "seed file mode")
        for directory in path.parents:
            if directory == root:
                break
            need(stat.S_IMODE(directory.stat().st_mode) == 0o700, f"seed directory mode: {directory}")
        need(list(path.parent.iterdir()) == [path], "unexpected seed files")

        with closing(sqlite3.connect(":memory:")) as reference, closing(sqlite3.connect(path)) as actual:
            need(actual.execute("PRAGMA database_list").fetchall() == [(0, "main", str(path))], "seed main filename")
            if schema:
                reference.executescript(SCHEMA)
                reference.execute("INSERT INTO work_intents VALUES(?, ?)", ("intent-1", "{}"))
            reference.execute(f"PRAGMA user_version={generation}")
            reference.commit()
            expected = snapshot(reference)
            got = snapshot(actual)
            need(got == expected and got[3] == generation, f"seed contents: generation={generation}, schema={schema}")
            need(schema or not got[0], "bare seed has schema objects")
            need(actual.execute("PRAGMA integrity_check").fetchall() == [("ok",)], "seed integrity")
        need(list(path.parent.iterdir()) == [path], "unexpected files after reopening seed")
        return store

    def expect_sqlite_error(path, code, message):
        try:
            Store(path)
        except sqlite3.DatabaseError as error:
            need(error.sqlite_errorcode == code and message in str(error), f"unexpected seed SQLite error: {error}")
        else:
            need(False, f"seed accepted {path}")

    with tempfile.TemporaryDirectory(prefix="sqlite-seed-", dir=BASE) as scratch:
        root = Path(scratch)
        first = check_fresh(root / "first" / DEFAULT_DB, 15, True)
        peer = check_fresh(root / "peer" / DEFAULT_DB, 15, True)
        need(not first.path.samefile(peer.path), "fresh seeds share an inode")
        first.sql("CREATE TABLE seed_sentinel (value TEXT)")
        first.sql("INSERT INTO seed_sentinel VALUES ('kept')")
        with closing(sqlite3.connect(first.path)) as db:
            mutated = snapshot(db)
        later = check_fresh(root / "later" / DEFAULT_DB, 15, True)
        need(not first.path.samefile(later.path) and not peer.path.samefile(later.path), "later seed reused an inode")
        for clean in (peer, later):
            need(clean.sql("SELECT name FROM sqlite_schema WHERE name='seed_sentinel'") == [], "seed mutation leaked")
        expect_sqlite_error(first.path, sqlite3.SQLITE_ERROR, "already exists")
        with closing(sqlite3.connect(first.path)) as db:
            need(snapshot(db) == mutated, "duplicate schema changed the existing seed")
        Store(first.path, generation=14, schema=False)
        with closing(sqlite3.connect(first.path)) as db:
            need(snapshot(db) == (*mutated[:3], 14), "bare reopen changed data or schema")

        for generation in range(12, 17):
            check_fresh(root / f"generation-{generation}" / DEFAULT_DB, generation, True)
        for generation in (15, 12):
            check_fresh(root / f"bare-{generation}" / DEFAULT_DB, generation, False)

        malformed = root / "malformed.sqlite"
        malformed.write_bytes(b"not a SQLite database")
        expect_sqlite_error(malformed, sqlite3.SQLITE_NOTADB, "file is not a database")
        need(malformed.read_bytes() == b"not a SQLite database", "malformed seed was replaced")
        directory = root / "directory.sqlite"
        directory.mkdir()
        expect_sqlite_error(directory, sqlite3.SQLITE_CANTOPEN, "unable to open database file")
        need(directory.is_dir(), "directory seed target was replaced")

        open_file = open

        @contextmanager
        def short_write(path, mode, **options):
            with open_file(path, mode, **options) as output:
                wrapped = Mock(wraps=output)
                wrapped.write.side_effect = lambda image: output.write(image[:24])
                yield wrapped

        failed = root / "failed" / DEFAULT_DB
        with patch("builtins.open", side_effect=short_write):
            try:
                Store(failed)
            except OSError as error:
                need("short write publishing SQLite seed" in str(error), f"unexpected seed write error: {error}")
            else:
                need(False, "short seed write succeeded")
        need(not list(failed.parent.iterdir()), "short seed write left an incomplete file")


class Home:
    def __init__(self, binary, path):
        self.binary, self.path = binary, path
        private_dir(path)
        self.env = {"PATH": "/usr/bin:/bin", "HOME": str(path), "TMPDIR": str(path)}

    def store(self, **options):
        return Store(self.path / DEFAULT_DB, **options)

    def run(self, *args):
        done = subprocess.run([str(self.binary), "task", *args], stdin=subprocess.DEVNULL, capture_output=True,
                              env=self.env, timeout=60)
        return done.returncode, done.stdout.decode(), done.stderr.decode()

    def files(self):
        return {str(p.relative_to(self.path)): (hashlib.sha256(p.read_bytes()).hexdigest() if p.is_file() else "dir",
                                                 p.stat().st_mtime_ns)
                for p in sorted(self.path.rglob("*"))}


def ok(home, args, out):
    result = home.run(*args)
    need(result == (0, out, ""), f"{args}: {result} != {out!r}")


def fails(home, args, message, code=1):
    got_code, got_out, got_err = home.run(*args)
    need(got_code == code and got_out == "", f"{args}: {(got_code, got_out, got_err)}")
    need(got_err.startswith(message + "\n") and (code == 2 or got_err == message + "\n"), f"{args}: {got_err!r}")


def refused(home, store, args, message):
    before = store.dump()
    fails(home, args, message)
    need(store.dump() == before, f"{args} wrote despite refusal")


def check_grammar(binary):
    home = Home(binary, BASE / "grammar")
    for args, message in ((("list", "extra"), "incorrect task identifier arguments"),
                          (("show",), "incorrect task identifier arguments"),
                          (("show", "a", "b"), "unexpected task argument"),
                          (("run", "a", "--reason", "x"), "unknown option --reason"),
                          (("list", "--store", "x"), "unknown option --store"),
                          (("answer", "a", "--question"), "--question requires a value"),
                          (("list", "--limit", "0"), "--limit requires a positive integer"),
                          (("list", "--output", "yaml"), "invalid task output format"),
                          (("show", "a", "--working-dir", "/x"), "--working-dir is not supported by task commands"),
                          (("list", "--local-root", "relative"),
                           "invalid configuration: --local-root must be an absolute path")):
        fails(home, args, message, 2)
    for args in (("list",), ("list", "--output", "text")):
        ok(home, args, "")
    ok(home, ("list", "--output", "json"), '{"tasks":[]}\n')
    fails(home, ("show", "task-1"), "task not found")
    fails(home, ("run", "task-1", "--dry-run"), "task not found")
    fails(home, ("run", "task-1"), "task is not runnable")
    fails(home, ("answer", "task-1", "--question", "q", "--use-default"), "work store not found")
    fails(home, ("decide", "task-1", "--accept", "--expected-version", "1"), "work store not found")
    need(home.files() == {}, "a missing store was created")
    for args, message in ((("decide", "a"), "select one decision"),
                          (("decide", "a", "--accept", "--cancel"), "select one decision"),
                          (("decide", "a", "--accept"), "--expected-version is required"),
                          (("decide", "a", "--accept", "--expected-version", "-1"), "invalid expected version")):
        fails(home, args, message)
    help_code, help_out, help_err = home.run("list", "--help")
    need(help_code == 0 and help_err == "" and "noko task list|show|run|answer|decide" in help_out, "help")


def check_reads(binary):
    home = Home(binary, BASE / "reads")
    store = home.store()
    first = task("task-1", "ready", workflow="alpha")
    second = task("task-2", "draft", intent="intent-1")
    third = task("task-3", "ready", workflow="beta")
    for value in (third, first, second):
        store.add(value)
    before = home.files()
    ok(home, ("list",), "".join(compact(v) + "\n" for v in (first, second, third)))
    ok(home, ("list", "--output", "json"), canonical({"tasks": [first, second, third]}) + "\n")
    ok(home, ("list", "--state", "ready", "--limit", "1"), compact(first) + "\n")
    ok(home, ("list", "--state", "ready", "--workflow", "beta", "--limit", "1"), compact(third) + "\n")
    ok(home, ("list", "--intent", "absent"), "")
    ok(home, ("show", "task-2"), compact(second) + "\n")
    fails(home, ("show", "task-9"), "task not found")
    ok(home, ("run", "task-2", "--dry-run"), compact(second) + "\n")
    temporary = task("task-4")
    temporary["plan"] = {"kind": "temporaryWorkflow",
                         "temporaryWorkflow": {"name": "w", "definition": {"z": {"y": 1, "a": 2}, "a": 0}}}
    fails(home, ("run", "task-2"), "task is not runnable")
    need(home.files() == before, "a read changed the store")
    store.add(temporary)
    # The stored payload keeps plan last; the preview follows the Rust Task member order.
    expected = task("task-4", workflow="w")
    expected["plan"] = {"kind": "temporaryWorkflow",
                        "temporaryWorkflow": {"name": "w", "definition": {"a": 0, "z": {"a": 2, "y": 1}}}}
    ok(home, ("run", "task-4", "--dry-run"), compact(expected) + "\n")
    # Unknown stored members are dropped and the typed field order is restored.
    shuffled = dict(reversed(list(task("task-6").items())))
    shuffled["unknown"] = "member"
    store.add(task("task-6"), payload=compact(shuffled))
    ok(home, ("run", "task-6", "--dry-run"), compact(task("task-6")) + "\n")
    for index, (field, value) in enumerate((("title", None), ("version", "1"), ("state", "later"),
                                            ("director", None), ("trigger", {"kind": "other"}))):
        name = f"invalid-{index}"
        broken = task(name)
        if value is None:
            del broken[field]
        else:
            broken[field] = value
        store.add(task(name), payload=compact(broken))
        fails(home, ("run", name, "--dry-run"), "invalid task payload")

    store.add(task("task-5"), payload="not json")
    fails(home, ("list", "--output", "json"), "invalid task payload")
    ok(home, ("show", "task-5"), "not json\n")
    for flags in (("--state", "ready"), ("--intent", "absent"), ("--workflow", "alpha", "--limit", "1")):
        fails(home, ("list", *flags), "invalid task payload")
    store.sql("UPDATE work_tasks SET payload_json='[]' WHERE id='task-5'")
    fails(home, ("list", "--state", "ready"), "invalid task payload")

    other = Home(binary, BASE / "explicit")
    other.store().add(task("decoy"))
    chosen = other.path / "base"
    Store(chosen / "sessions" / "runtime-message-log.sqlite").add(task("chosen"))
    ok(other, ("show", "chosen", "--local-root", str(chosen)), compact(task("chosen")) + "\n")
    fails(other, ("show", "decoy", "--local-root", str(chosen)), "task not found")
    config = other.path / ".config" / "noko"
    private_dir(config)
    (config / "config.toml").write_text(f'[paths]\ndatabase = "{chosen}/sessions/runtime-message-log.sqlite"\n')
    os.chmod(config / "config.toml", 0o600)
    ok(other, ("show", "chosen"), compact(task("chosen")) + "\n")
    os.chmod(chosen / "sessions", 0o755)
    fails(other, ("list", "--local-root", str(chosen)), "work store is unsafe or unreadable")

    old = Home(binary, BASE / "old")
    old.store(generation=12)
    fails(old, ("list",), "incompatible work store schema generation")


def answer_store(name, binary, questions=None, state="waiting", version=4, reason=None, status="sealed"):
    home = Home(binary, BASE / name)
    store = home.store()
    store.add(task("task-1", state, version, 2))
    store.add(task("task-9", "waiting", 7, 0))
    store.attempt("task-1")
    store.handover("handover-1", packet("task-1", questions, reason=reason), status)
    return home, store


def check_answers(binary):
    schema = {"type": "object", "required": ["ok"], "properties": {"ok": {"type": "boolean"}},
              "default": {"ok": False}}
    questions = [{"id": "q", "answerSchema": schema}]
    file_answer = BASE / "answer.json"
    file_answer.write_text('{"ok": true}')
    for index, (flags, value) in enumerate((
            (("--answer-json", '{"ok":true}', "--text", "ignored"), {"ok": True}),
            (("--answer-file", str(file_answer)), {"ok": True}),
            (("--use-default",), {"ok": False}))):
        home, store = answer_store(f"answer-{index}", binary, questions)
        neighbour = store.sql("SELECT * FROM work_tasks WHERE id='task-9'")
        args = ("answer", "task-1", "--question", "q", *flags, "--principal", "operator")
        ok(home, args, '{"state":"scheduled","taskId":"task-1"}\n')
        version, fence, state, payload = store.sql(
            "SELECT version,fence,state,payload_json FROM work_tasks WHERE id='task-1'")[0]
        stored = json.loads(payload)
        need((version, fence, state, stored["version"], stored["state"]) == (5, 2, "scheduled", 5, "scheduled"),
             "answered task")
        decision = json.loads(store.sql("SELECT payload_json FROM work_decisions")[0][0])
        need(decision["kind"] == {"kind": "answer", "handover_id": "handover-1", "question_id": "q", "answer": value}
             and decision["producer"] == "human" and decision["reason"] == "operator", f"decision {decision}")
        reservation = json.loads(store.sql("SELECT payload_json FROM work_pending_reservations WHERE consumed=0")[0][0])
        digest = store.sql("SELECT digest FROM work_handovers")[0][0]
        need(reservation["handoverDigest"] == digest and reservation["scheduledVersion"] == 5
             and reservation["decisionId"] == decision["id"], f"reservation {reservation}")
        need(store.sql("SELECT count(*) FROM work_evidence") == [(1,)], "evidence")
        need(store.sql("SELECT * FROM work_tasks WHERE id='task-9'") == neighbour, "neighbour changed")
        refused(home, store, args, "task version conflict")

    home, store = answer_store("answer-refused", binary, questions)
    base = ("answer", "task-1")
    for args, message in (((*base, "--text", "x"), "--question is required"),
                          ((*base, "--question", "q"), "an answer is required"),
                          ((*base, "--question", "q", "--text", "x"), "answer does not match"),
                          ((*base, "--question", "q", "--option", "x"), "answer does not match"),
                          ((*base, "--question", "q", "--answer-json", '{"ok":1}', "--use-default"),
                           "answer does not match"),
                          ((*base, "--question", "q", "--answer-file", str(BASE / "absent"), "--text", "x"),
                           "answer file is not readable"),
                          ((*base, "--question", "other", "--answer-json", "{}"),
                           "invalid answer schema: question not found"),
                          (("answer", "task-9", "--question", "q", "--use-default"), "handover not found")):
        refused(home, store, args, message)
    got = home.run(*base, "--question", "q", "--answer-json", "{")
    need(got[0] == 1 and got[2].startswith("invalid answer JSON"), f"bad JSON {got}")

    store.sql("CREATE TRIGGER reject BEFORE INSERT ON work_pending_reservations BEGIN SELECT RAISE(ABORT,'no'); END")
    refused(home, store, (*base, "--question", "q", "--use-default"), "work store error: no")

    cases = (
        ("duplicate", {"questions": questions * 2}, "invalid answer schema: duplicate question identifier"),
        ("unsupported", {"questions": [{"id": "q", "answerSchema": {"pattern": "a"}}]}, "unsupported answer schema"),
        ("draft", {"questions": questions, "status": "draft"}, "handover is not available for this task"),
        ("running", {"questions": questions, "state": "running"}, "task version conflict"),
    )
    for name, options, message in cases:
        home, store = answer_store(f"answer-{name}", binary, **options)
        refused(home, store, ("answer", "task-1", "--question", "q", "--answer-json", '{"ok":true}'), message)

    home, store = answer_store("answer-seal", binary, questions)
    store.sql("UPDATE work_handovers SET payload_json=json_set(payload_json,'$.fromSessionId','changed')")
    refused(home, store, ("answer", "task-1", "--question", "q", "--use-default"), "handover digest mismatch")

    # A newer damaged packet never uncovers the older sound one.
    home, store = answer_store("answer-latest", binary, questions)
    newer = packet("task-1", questions, created="2021-01-01T00:00:00Z")
    newer["digest"] = "0" * 64
    store.handover("handover-2", newer)
    refused(home, store, ("answer", "task-1", "--question", "q", "--use-default"), "handover digest mismatch")

    reason = {"kind": "userInputRequired", "question": {"id": "q"}}
    home, store = answer_store("answer-reason", binary, reason=reason)
    ok(home, ("answer", "task-1", "--question", "q", "--answer-json", "{}"),
       '{"state":"scheduled","taskId":"task-1"}\n')


def check_answer_schemas(binary):
    scheduled = '{"state":"scheduled","taskId":"task-1"}\n'
    accepted = (
        ({"type": "string"}, ("--text", "stable"), "stable"),
        ({"type": "string"}, ("--option", "beta"), "beta"),
        ({"enum": ["a", "b"]}, ("--option", "b"), "b"),
        ({"type": ["string", "null"]}, ("--text", "x"), "x"),
        ({"type": "string", "default": "kept"}, ("--use-default",), "kept"),
        ({"const": 1}, ("--answer-json", "1.0"), 1.0),
        ({"type": "number", "minimum": 0.5, "exclusiveMaximum": 1.5}, ("--answer-json", "0.5"), 0.5),
        ({"$ref": "#/$defs/name", "$defs": {"name": {"type": "string"}}}, ("--text", "x"), "x"),
        ({"anyOf": [{"type": "string"}, {"type": "array"}]}, ("--answer-json", "[]"), []),
    )
    for index, (schema, flags, value) in enumerate(accepted):
        home, store = answer_store(f"schema-{index}", binary, [{"id": "q", "answerSchema": schema}])
        ok(home, ("answer", "task-1", "--question", "q", *flags), scheduled)
        decision = json.loads(store.sql("SELECT payload_json FROM work_decisions")[0][0])
        need(decision["kind"]["answer"] == value, f"schema {schema} stored {decision}")

    refusals = (
        ({"type": "string"}, ("--answer-json", "1"), "answer does not match"),
        ({"enum": ["a"]}, ("--option", "b"), "answer does not match"),
        ({"type": "number", "exclusiveMinimum": 1}, ("--answer-json", "1.0"), "answer does not match"),
        ({"format": "date"}, ("--text", "x"), "unsupported answer schema"),
        ({"$ref": "#"}, ("--text", "x"), "unsupported answer schema"),
    )
    for index, (schema, flags, message) in enumerate(refusals):
        home, store = answer_store(f"schema-refused-{index}", binary, [{"id": "q", "answerSchema": schema}])
        refused(home, store, ("answer", "task-1", "--question", "q", *flags), message)

    for index, question in enumerate(({"id": "q"}, {"id": "q", "answerSchema": None})):
        reason = {"kind": "userInputRequired", "question": question}
        home, store = answer_store(f"schema-object-{index}", binary, reason=reason)
        refused(home, store, ("answer", "task-1", "--question", "q", "--text", "x"), "answer does not match")


HISTORICAL = Path(__file__).resolve().parent / "historical"


def historical_store(name, binary, change=("", "")):
    """The pinned historical records, sealed over the canonical files.

    change replaces packet text before sealing, so the digest stays sound."""
    home = Home(binary, BASE / name)
    store = Store(home.path / DEFAULT_DB)
    store.sql("DELETE FROM work_intents")
    db = sqlite3.connect(store.path)
    db.executescript((HISTORICAL / "rows.sql").read_text())
    canonical_packet = (HISTORICAL / "packet.canonical.json").read_text().strip()
    need(change[0] in canonical_packet, f"the packet change no longer matches {change[0]}")
    canonical_packet = canonical_packet.replace(*change) if change[0] else canonical_packet
    digest = hashlib.sha256(canonical_packet.encode()).hexdigest()
    packet_text = canonical_packet.replace('"digest":""', f'"digest":"{digest}"')
    db.execute("INSERT INTO work_handovers VALUES('handover-1','task-1','session-1',?,?,'sealed')",
               (packet_text, digest))
    executions = (HISTORICAL / "executions.canonical.json").read_text().strip()
    execution = executions[1:-1]
    execution_digest = hashlib.sha256(execution.encode()).hexdigest()
    db.execute("INSERT INTO workflow_runtime_payloads VALUES('session-2',?,CAST(? AS BLOB))",
               (execution_digest, execution))
    db.execute("INSERT INTO workflow_runtime_executions VALUES('session-2',0,'session-2',?)", (execution_digest,))
    for session, workflow, status, step, array, count in (
            ("session-1", "release", "suspended", "ask", "[]", 0),
            ("session-2", "publish", "completed", None, executions, 1)):
        header = {"sessionId": session, "rootSessionId": session, "parentSessionId": None, "workflowId": workflow,
                  "status": status, "failureKind": None, "currentStepId": step,
                  "createdAt": "2025-11-04T09:00:00Z", "updatedAt": "2025-11-04T09:00:05Z", "executions": [],
                  "_rielaExecutionStorage": "rows",
                  "_rielaExecutionWitness": hashlib.sha256(array.encode()).hexdigest(),
                  "_rielaExecutionCount": count}
        db.execute("INSERT INTO workflow_runtime_snapshots VALUES(?,?,NULL,?)", (session, session, compact(header)))
    db.commit()
    db.close()
    return home, store


def check_historical(binary):
    home, store = historical_store("historical-read", binary)
    before = home.files()
    for name in ("task-1", "task-2"):
        payload = store.sql("SELECT payload_json FROM work_tasks WHERE id=?", (name,))[0][0]
        ok(home, ("show", name), payload + "\n")
        ok(home, ("run", name, "--dry-run"), payload + "\n")
    need(home.files() == before, "a historical read changed the store")

    answer = ("answer", "task-1", "--question", "q", "--text", "stable")
    ok(home, answer, '{"state":"scheduled","taskId":"task-1"}\n')
    need(store.sql("SELECT version,fence,state FROM work_tasks WHERE id='task-1'") == [(5, 2, "scheduled")],
         "historical answer")
    refused(home, store, answer, "task version conflict")

    accept = ("decide", "task-2", "--accept", "--expected-version", "3")
    ok(home, accept, '{"decision":"accept","taskId":"task-2"}\n')
    need(store.sql("SELECT version,fence,state FROM work_tasks WHERE id='task-2'") == [(4, 2, "succeeded")],
         "historical accept")

    header = "UPDATE workflow_runtime_snapshots SET header_json=json_set(header_json,{}) WHERE session_id='{}'"
    admission = "UPDATE workflow_execution_admissions SET admission_json=json_set(admission_json,{})"
    answer_mutations = (
        "UPDATE work_tasks SET payload_json=json_set(payload_json,'$.guard.onViolation','warn') WHERE id='task-1'",
        header.format("'$.currentStepId','finish'", "session-1"),
        header.format("'$.status','running'", "session-1"),
        admission.format("'$.kind','launch'"),
        admission.format("'$.workflowEvidence.workflow.steps[0].transitions',json('[]')"),
        "DELETE FROM workflow_execution_owners",
        "UPDATE work_handovers SET payload_json=json_set(payload_json,'$.progressNote','unsealed')",
    )
    for index, mutation in enumerate(answer_mutations):
        home, store = historical_store(f"historical-answer-{index}", binary)
        store.sql(mutation)
        refused(home, store, answer, "handover digest mismatch")

    # Soundly sealed packets that break one continuation invariant.
    resealed = (
        ('"remainingSteps":["ask","finish"]', '"remainingSteps":["ask"]'),
        ('"metadata":{"_nokoWorkDefaultTimeout":{"mode":"none","version":1}}', '"metadata":{"other":1}'),
        ('"resumeStepId":"ask"', '"resumeStepId":"finish"'),
        ('"workflowId":"release"', '"workflowId":"publish"'),
    )
    for index, change in enumerate(resealed):
        home, store = historical_store(f"historical-sealed-{index}", binary, change)
        refused(home, store, answer, "handover digest mismatch")

    finding = "UPDATE work_findings SET payload_json=json_set(payload_json,'$.status','open')"
    task_json = "UPDATE work_tasks SET payload_json=json_set(payload_json,{}) WHERE id='task-2'"
    accept_mutations = (
        finding,
        "DELETE FROM work_evidence WHERE id='evidence-unit'",
        "UPDATE work_evidence SET payload_json=json_set(payload_json,'$.payloadRef.inline.outcome','failed') "
        "WHERE id='evidence-unit'",
        "DELETE FROM work_evidence WHERE id='evidence-gate'",
        "INSERT INTO work_evidence VALUES('later','task-2','session-2','{\"kind\":\"gate\",\"payload\":{}}')",
        "UPDATE work_evidence SET payload_json=json_set(payload_json,'$.payload.stepId','other') "
        "WHERE id='evidence-gate'",
        "UPDATE work_evidence SET payload_json=json_set(payload_json,'$.payload.stepExecutionId','exec-0') "
        "WHERE id='evidence-gate'",
        task_json.format("'$.guard.budget.maxTotalTokens',40"),
        task_json.format("'$.guard.budget.maxWallClockMs',5000"),
        task_json.format("'$.guard.budget.maxProposals',0"),
        task_json.format("'$.guard.convergence.maxGateVisits',0"),
        "INSERT INTO work_decisions VALUES('corrupt','task-2',NULL,'{}')",
        "UPDATE workflow_runtime_payloads SET payload=CAST('{}' AS BLOB)",
        "DELETE FROM workflow_runtime_snapshots WHERE session_id='session-2'",
    )
    for index, mutation in enumerate(accept_mutations):
        home, store = historical_store(f"historical-accept-{index}", binary)
        store.sql(mutation)
        refused(home, store, accept, "completion is not satisfied")

    # An inactivity rule passes on settled executions and refuses a running one.
    inactivity = task_json.format("'$.guard.inactivity',json('{\"stallTimeoutMs\":1,\"monitorIntervalMs\":1,"
                                  "\"heartbeatBackends\":[]}')")
    home, store = historical_store("historical-settled", binary)
    store.sql(inactivity)
    ok(home, accept, '{"decision":"accept","taskId":"task-2"}\n')
    home, store = historical_store("historical-running", binary)
    store.sql(inactivity)
    running = (HISTORICAL / "executions.canonical.json").read_text().strip()[1:-1].replace(
        '"status":"completed"', '"status":"running"')
    digest = hashlib.sha256(running.encode()).hexdigest()
    store.sql("INSERT INTO workflow_runtime_payloads VALUES('session-2',?,CAST(? AS BLOB))", (digest, running))
    store.sql("UPDATE workflow_runtime_executions SET payload_sha256=?", (digest,))
    witness = hashlib.sha256(f"[{running}]".encode()).hexdigest()
    store.sql(header.format(f"'$._rielaExecutionWitness','{witness}'", "session-2"))
    refused(home, store, accept, "completion is not satisfied")


def decision_snapshot(store):
    db = sqlite3.connect(store.path)
    try:
        tables = db.execute("SELECT name FROM sqlite_schema WHERE type='table' ORDER BY name").fetchall()
        return {name: db.execute(f'SELECT * FROM "{name}" ORDER BY rowid').fetchall() for name, in tables}
    finally:
        db.close()


def check_retained_gates(binary):
    accepted = {"gateId": "review-gate", "stepId": "review", "stepExecutionId": "exec-1",
                "decision": "accepted", "blockingFindingCount": 0}
    rejected = dict(accepted, decision="rejected")
    command = ("decide", "task-2", "--accept", "--expected-version", "3", "--principal", "operator")
    success = (0, '{"decision":"accept","taskId":"task-2"}\n', "")
    not_deciding = (1, "", "task does not need a decision\n")
    writer_busy = (1, "", "work store owner is busy\n")

    def setup(case, clause=False):
        home, store = historical_store(f"retained-gate-{case}", binary)
        home.env.update(TMP=str(home.path), TEMP=str(home.path))
        if not clause:
            store.sql("UPDATE work_tasks SET payload_json=json_remove("
                      "json_set(payload_json,'$.completion.acceptance',json('[]')),'$.guard.convergence') "
                      "WHERE id='task-2'")
        claims_schema = next(sql for sql in RUNTIME_SCHEMA if sql.startswith("CREATE TABLE workflow_session_claims "))
        store.sql(claims_schema.replace("CREATE TABLE ", "CREATE TABLE IF NOT EXISTS ", 1))
        store.sql("INSERT OR IGNORE INTO workflow_session_claims VALUES('session-2','1','work','released','exec-1')")
        store.sql("INSERT INTO work_leases VALUES('session-2',1,'released',NULL,?)", (STAMP,))
        return home, store

    def add(store, payload, *, row="aaa", session="session-2", form="direct", kind="gate"):
        envelope = {"kind": kind}
        if form == "direct":
            envelope["payload"] = payload
        else:
            envelope["payloadRef"] = {"kind": form, "inline": payload}
        store.sql("INSERT INTO work_evidence VALUES(?,'task-2',?,?)", (row, session, compact(envelope)))

    def outcome(store, *, suffix=None, fields=None):
        payload, = store.sql("SELECT payload_json FROM work_attempts WHERE session_id='session-2'")[0]
        value = json.loads(payload)
        full = value["outcome"]["gateResults"][0]
        if suffix is not None:
            value["outcome"]["gateResults"].append(dict(full, **suffix))
        elif fields is not None:
            full.update(fields)
        else:
            return full
        store.sql("UPDATE work_attempts SET payload_json=? WHERE session_id='session-2'", (compact(value),))

    def unchanged(home, store, args, message):
        before = decision_snapshot(store)
        fails(home, args, message)
        need(decision_snapshot(store) == before, f"{home.path.name}: refusal changed stored rows")

    def advanced(store, before, decision_id):
        after = decision_snapshot(store)
        decisions = after["work_decisions"]
        need(len(decisions) == 1, f"expected one decision: {decisions}")
        row_id, task_id, session, payload = decisions[0]
        decision = json.loads(payload)
        stamp = decision.get("created_at")
        need(isinstance(stamp, str) and bool(stamp), f"decision has no timestamp: {decision}")
        need((row_id, task_id, session, decision) == (
            decision_id, "task-2", "session-2",
            dict(id=decision_id, task_id="task-2", attempt_id="attempt-2", producer="human",
                 kind={"kind": "accept"}, reason="operator", caused_by=[], created_at=stamp)), f"decision {decisions}")
        applications = after["work_decision_applications"]
        need(len(applications) == 1, f"expected one application: {applications}")
        row_id, application = applications[0]
        need((row_id, json.loads(application)) == (decision_id, {
            "attemptId": "attempt-2", "fromVersion": 3, "taskId": "task-2", "toVersion": 4}), f"{applications}")
        expected = dict(before, work_decisions=decisions, work_decision_applications=applications)
        tasks = []
        for row in before["work_tasks"]:
            tid, intent, _, fence, _, payload = row
            if tid == "task-2":
                updated = compact(dict(json.loads(payload), version=4, state="succeeded"))
                row = (tid, intent, 4, fence, "succeeded", updated)
            tasks.append(row)
        expected["work_tasks"] = tasks
        need(after == expected, f"unexpected accepted delta: {[key for key in after if after[key] != expected[key]]}")

    for case in ("rejected", "inline-rejected", "malformed", "wrong-step", "wrong-execution", "blocked",
                 "full-count", "outcome-count", "wrong-outcome", "empty-outcome-execution", "failed-unit",
                 "open-finding", "clause-rejected", "clause-malformed", "poison-then-pass", "no-outcome",
                 "compact-outcome", "unavailable-blockers", "direct-over-inline", "clean", "foreign",
                 "outcome-only", "recovery", "outcome-recovery", "inline-accept", "outcome-count-zero"):
        home, store = setup(case, clause=case.startswith("clause-"))
        if case in ("rejected", "clause-rejected", "recovery"):
            add(store, rejected)
        elif case in ("inline-rejected", "inline-accept"):
            add(store, rejected if case == "inline-rejected" else accepted, form="inline")
        elif case == "direct-over-inline":
            add(store, rejected)
            store.sql("UPDATE work_evidence SET payload_json=json_set(payload_json,'$.payloadRef',json(?)) "
                      "WHERE id='aaa'", (compact(dict(kind="inline", inline=accepted)),))
        elif case in ("malformed", "clause-malformed", "poison-then-pass"):
            add(store, {})
        elif case == "wrong-step":
            add(store, dict(accepted, stepId="other"))
        elif case == "wrong-execution":
            add(store, dict(accepted, stepExecutionId="exec-0"))
        elif case == "blocked":
            add(store, dict(outcome(store), blockingFindings=[dict(id="A", severity="high", message="m")]))
        elif case == "full-count":
            add(store, dict(outcome(store), blockingFindingCount=1))
        elif case == "unavailable-blockers":
            add(store, dict(outcome(store), diagnostics=["blocking finding identities unavailable"]))
        elif case in ("outcome-count", "outcome-count-zero"):
            outcome(store, fields={"blockingFindingCount": int(case == "outcome-count")})
        elif case == "compact-outcome":
            store.sql("UPDATE work_attempts SET payload_json=json_set(payload_json,'$.outcome.gateResults',json(?)) "
                      "WHERE session_id='session-2'", (compact([accepted]),))
        elif case == "wrong-outcome":
            outcome(store, suffix={"stepId": "other"})
        elif case == "empty-outcome-execution":
            outcome(store, fields={"stepExecutionId": ""})
        elif case == "failed-unit":
            add(store, {"id": "unit", "outcome": "failed"}, kind="verification")
        elif case == "open-finding":
            store.sql("UPDATE work_findings SET payload_json=json_set(payload_json,'$.status','open')")
        elif case == "foreign":
            add(store, rejected, session="session-1")
        elif case == "outcome-only":
            store.sql("DELETE FROM work_evidence WHERE id='evidence-gate'")
        elif case == "no-outcome":
            store.sql("UPDATE work_attempts SET payload_json=json_remove(payload_json,'$.outcome.gateResults') "
                      "WHERE session_id='session-2'")
        elif case == "outcome-recovery":
            full = outcome(store)
            outcome(store, fields={"decision": "rejected"})
            outcome(store, suffix=full)
        if case in ("recovery", "poison-then-pass"):
            add(store, outcome(store), row="b")
        if case not in ("clean", "foreign", "outcome-only", "recovery", "outcome-recovery", "inline-accept",
                        "outcome-count-zero"):
            unchanged(home, store, command, "completion is not satisfied")
            continue
        if case == "clean":
            unchanged(home, store, (*command[:4], "2", *command[5:]), "task version conflict")
        before = decision_snapshot(store)
        args = (*command, "--decision-id", "human-accept")
        result = home.run(*args)
        need(result == success, f"{case}: expected accepted decision, got {result}")
        advanced(store, before, "human-accept")
        unchanged(home, store, args, "task does not need a decision")

    home, store = setup("race")
    before = decision_snapshot(store)
    ids = ("accept-a", "accept-b")
    def reap(child):
        if child.poll() is None:
            child.kill()
        child.communicate()

    with ExitStack() as stack:
        children = []
        for decision_id in ids:
            child = subprocess.Popen([str(binary), "task", *command, "--decision-id", decision_id],
                                     env=home.env, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                     stderr=subprocess.PIPE, text=True)
            stack.callback(reap, child)
            children.append(child)
        results = []
        for child in children:
            out, err = child.communicate(timeout=60)
            results.append((child.returncode, out, err))
    need(results.count(success) == 1, f"competing accepts: {results}")
    winner = results.index(success)
    # A concurrent process can lose at the writer lock or after reading the settled task.
    need(results[1 - winner] in (not_deciding, writer_busy), f"competing accepts: {results}")
    advanced(store, before, ids[winner])
    unchanged(home, store, (*command, "--decision-id", ids[1 - winner]), "task does not need a decision")


def decide_store(name, binary, **attempt):
    home = Home(binary, BASE / name)
    store = home.store()
    store.add(task("task-1", "needsDecision", 3, 2))
    store.attempt("task-1", **attempt)
    return home, store


def check_decisions(binary):
    for choice, state in (("accept", "succeeded"), ("reject", "failed"), ("rerun", "scheduled")):
        home, store = decide_store(f"decide-{choice}", binary)
        args = ("decide", "task-1", f"--{choice}", "--expected-version", "3", "--decision-id", "d-1")
        ok(home, args, f'{{"decision":"{choice}","taskId":"task-1"}}\n')
        version, fence, column, payload = store.sql("SELECT version,fence,state,payload_json FROM work_tasks")[0]
        stored = json.loads(payload)
        need((version, fence, column, stored["state"], stored["version"]) == (4, 2, state, state, 4), f"{choice} task")
        decision = json.loads(store.sql("SELECT payload_json FROM work_decisions WHERE id='d-1'")[0][0])
        need(decision["kind"]["kind"] == choice and decision["attempt_id"] == "attempt-1"
             and decision["reason"] == "local", f"{choice} decision {decision}")
        applied = json.loads(store.sql("SELECT payload_json FROM work_decision_applications")[0][0])
        need(applied == {"attemptId": "attempt-1", "fromVersion": 3, "taskId": "task-1", "toVersion": 4}, "application")
        refused(home, store, args, "task does not need a decision")
        ok(home, ("show", "task-1"), payload + "\n")

    home, store = decide_store("decide-cancel", binary, state="running", superseded=None)
    task_before = store.sql("SELECT * FROM work_tasks")
    args = ("decide", "task-1", "--cancel", "--expected-version", "3")
    refused(home, store, ("decide", "task-1", "--cancel", "--expected-version", "2"), "task version conflict")
    ok(home, args, '{"decision":"cancel","taskId":"task-1"}\n')
    need(store.sql("SELECT pending,pending_handover,cancellation_kind FROM work_cancellations") == [(1, 0, "cancel")],
         "cancellation")
    need(store.sql("SELECT * FROM work_tasks") == task_before, "cancel changed the task")
    need(store.sql("SELECT count(*) FROM work_decisions") == [(0,)], "cancel recorded a decision")
    refused(home, store, args, "cancellation is pending")

    reject = ("decide", "task-1", "--reject", "--expected-version")
    home, store = decide_store("decide-stale", binary)
    refused(home, store, (*reject, "2"), "task version conflict")
    store.sql("INSERT INTO work_pending_reservations VALUES('r','task-1',0,'{}')")
    refused(home, store, (*reject, "3"), "task reservation is pending")
    store.sql("DELETE FROM work_pending_reservations")
    store.sql("INSERT INTO work_leases VALUES('session-1',2,'active',NULL,'2999-01-01T00:00:00Z')")
    refused(home, store, (*reject, "3"), "task attempt is still active")
    store.sql("DELETE FROM work_leases")
    store.sql("CREATE TRIGGER reject BEFORE UPDATE ON work_tasks BEGIN SELECT RAISE(ABORT,'no'); END")
    refused(home, store, (*reject, "3"), "work store error: no")

    for name, options, choice, message in (
            ("fence", {"superseded": 1}, "reject", "latest attempt cannot be decided"),
            ("state", {"state": "terminal"}, "reject", "latest attempt cannot be decided"),
            ("failed", {"outcome": "failed"}, "accept", "completion is not satisfied")):
        home, store = decide_store(f"decide-{name}", binary, **options)
        refused(home, store, ("decide", "task-1", f"--{choice}", "--expected-version", "3"), message)

    home, store = decide_store("decide-gated", binary)
    store.sql("UPDATE work_tasks SET payload_json=json_set(payload_json,'$.completion.gates',"
              "json('[{\"id\":\"g\",\"stepId\":\"s\",\"required\":true}]'))")
    refused(home, store, ("decide", "task-1", "--accept", "--expected-version", "3"), "completion is not satisfied")


def check_competing(binary):
    home, store = decide_store("competing", binary)
    children = [subprocess.Popen([str(binary), "task", "decide", "task-1", choice, "--expected-version", "3"],
                                 stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                 env=home.env) for choice in ("--accept", "--reject")]
    results = [(child.communicate(timeout=60), child.returncode) for child in children]
    need(sorted(code for _, code in results) == [0, 1], f"competing writers {results}")
    need(store.sql("SELECT version FROM work_tasks") == [(4,)], "one version step")
    need(store.sql("SELECT count(*) FROM work_decisions") == [(1,)], "one decision")


def run_store(name, binary, workflows, **options):
    """A private store with a task and registered workflows, the first being the task's plan."""
    home = Home(binary, BASE / name)
    store = home.store()
    for statement in RUNTIME_SCHEMA:
        store.sql(statement)
    for definition in workflows:
        register(store, definition)
    value = task("task-1", "ready", workflow=workflows[0]["id"])
    value["plan"]["workflow"].update(options.pop("plan", {}))
    value.update(options)
    store.add(value)
    return home, store


def register(store, definition, payloads=None, kind="user", scope=None):
    store.sql("INSERT INTO workflows VALUES(?,?,?,?,?,?,1,1)",
              (definition["id"], compact(definition), compact(payloads or {}), "digest", kind, scope))


# The definitions below have the shape of a5e62e1a:tests/work_task_support/mod.rs.
def compose(node, payload):
    return {"id": node, "kind": "plugin", "pluginId": "noko/json-compose", "version": "1",
            "config": {"payload": payload}}


def step(name, *transitions):
    value = {"id": name, "nodeId": name}
    if transitions:
        value["transitions"] = list(transitions)
    return value


def workflow(name, nodes, steps, **members):
    return {"id": name, "nodes": nodes, "steps": steps, **members}


def chain(name, *nodes):
    """Nodes run in order, one step each."""
    steps = [step(node["id"], *([{"toStepId": nodes[i + 1]["id"]}] if i + 1 < len(nodes) else []))
             for i, node in enumerate(nodes)]
    return workflow(name, list(nodes), steps)


def seeded_handovers(count):
    """The `fixture` workflow of seed_store."""
    nodes, steps, transitions = [], [], []
    for i in range(count):
        name, following = f"s{i}", "next" if i + 1 == count else f"s{i + 1}"
        nodes.append({"id": name, "kind": "plugin", "pluginId": "noko/handover-request", "version": "1",
                      "config": {"reason": "userPresenceRequired",
                                 "presence": {"traits": ["interactive"], "instructions": "Attend"},
                                 "resumeStepId": following}})
        steps.append(step(name))
        transitions.append({"fromStepId": name, "target": {"kind": "local", "toStepId": following}})
    nodes.append(compose("next", {}))
    steps.append(step("next"))
    return workflow("fixture", nodes, steps, transitions=transitions)


def origin(name, source):
    return compose(name, {"from": source})


def caller(first=None):
    """`fixture` calling `callee`, and the callee."""
    first = first or origin("first", "first")
    call = {"toStepId": "work", "toWorkflowId": "callee", "resumeStepId": "after"}
    root = workflow("fixture", [first, origin("call", "caller"), origin("after", "resumed")],
                    [step("first", {"toStepId": "call"}), step("call", call), step("after")])
    return [root, workflow("callee", [origin("work", "callee")], [step("work")])]


def deep_caller(kind="sound"):
    """[caller], whose callee calls `grand`."""
    root = caller()[0]
    call = {"toStepId": "ghost" if kind == "missing-entry" else "leaf", "toWorkflowId": "grand",
            "resumeStepId": "done"}
    callee = workflow("callee", [origin("work", "callee"), origin("done", "callee-done")],
                      [step("work", call), step("done")])
    leaf = step("leaf", {"toStepId": "ghost"}) if kind == "invalid" else step("leaf")
    grand = workflow("grand", [origin("leaf", "grand")], [leaf])
    if kind == "untimed":
        grand["defaults"] = {"nodeTimeoutMs": 60000}
        grand["nodes"] = [{"id": "leaf", "nodeFile": "node-leaf.json"}]
    return [root, callee, grand]


COMMAND_NODE = {"id": "leaf", "nodeType": "command", "variables": {},
                "command": {"executable": "scripts/synthetic.sh", "argvTemplate": []}}


def looping(name, target, limit=3):
    return workflow(name, [compose("repeat", {"v": "done"})], [step("repeat")],
                    loops=[{"fromStepId": "repeat", "maxIterations": limit,
                            "until": {"variable": "v", "equals": target}}])


# Long enough to interrupt, cancel or kill while steps are still running.
def long_running():
    return looping("a", "never", 1000)


def receipt(home, code, *extra):
    got, out, err = home.run("run", "task-1", *extra)
    need(got == code and err == "" and out.endswith("\n") and out.count("\n") == 1, f"run {(got, out, err)}")
    return json.loads(out)


def task_row(store):
    state, version, fence, payload = store.sql("SELECT state,version,fence,payload_json FROM work_tasks WHERE id='task-1'")[0]
    stored = json.loads(payload)
    need((stored["state"], stored["version"], stored["fence"]) == (state, version, fence), "columns and payload differ")
    return state, version, fence


def check_session(store, session, status, outputs):
    return check_session_rows(*session_rows(store, session), status, outputs)


def session_rows(store, session):
    header = json.loads(store.sql("SELECT header_json FROM workflow_runtime_snapshots WHERE session_id=?", (session,))[0][0])
    rows = store.sql("SELECT e.ordinal,e.payload_sha256,p.payload FROM workflow_runtime_executions e JOIN "
                     "workflow_runtime_payloads p ON p.root_session_id=e.root_session_id AND p.sha256=e.payload_sha256 "
                     "WHERE e.session_id=? ORDER BY e.ordinal", (session,))
    return header, rows


def check_session_rows(header, rows, status, outputs):
    texts = [bytes(row[2]).decode() for row in rows]
    need([row[0] for row in rows] == list(range(len(rows))), "ordinals")
    need(all(hashlib.sha256(t.encode()).hexdigest() == row[1] for t, row in zip(texts, rows)), "payload digest")
    need(header["status"] == status and header["_rielaExecutionCount"] == len(rows), f"header {header}")
    need(header["_rielaExecutionWitness"] == hashlib.sha256(("[" + ",".join(texts) + "]").encode()).hexdigest(), "witness")
    for text, output in zip(texts, outputs):
        need(json.loads(text)["acceptedOutput"] == output, f"output {text} != {output}")
    need(len(texts) == len(outputs), f"executions {texts}")
    return header


ECHO = compose("echo", {"greeting": "{{seed}}", "task": "{{taskId}}"})
AGAIN = compose("again", {"greeting": "{{seed}}"})
SEEDED = {"input": {"seed": 1}}
ECHO_OUTPUT = {"greeting": 1, "task": "task-1"}


def outputs_of(*sources):
    return [{"from": source} for source in sources]


def check_nested(binary):
    home, store = run_store("exec-nested", binary, caller())
    got = receipt(home, 0)
    root = got["sessionId"]
    child = root + ".call"
    check_session(store, root, "completed", outputs_of("first", "caller", "resumed"))
    check_session(store, child, "completed", outputs_of("callee"))
    need(store.sql("SELECT parent_session_id,root_session_id FROM workflow_runtime_snapshots WHERE session_id=?", (child,))
         == [(root, root)], "child link")
    need(store.sql("SELECT invocation_key,role FROM workflow_nested_invocation_refs") == [(child, "caller")], "nested ref")
    check_committed_run(store, "completed", "succeeded", got=got)

    home, store = run_store("exec-deep", binary, deep_caller())
    got = receipt(home, 0)
    root = got["sessionId"]
    child, grand = root + ".call", root + ".call.work"
    check_session(store, child, "completed", outputs_of("callee", "callee-done"))
    check_session(store, grand, "completed", outputs_of("grand"))
    need(store.sql("SELECT parent_session_id,root_session_id FROM workflow_runtime_snapshots WHERE session_id=?", (grand,))
         == [(child, root)], "grandchild link")

    # Preflight refuses before anything is written.
    agent = {"id": "work", "kind": "agent"}
    unknown = {"id": "work", "kind": "plugin", "pluginId": "noko/other", "version": "1", "config": {}}
    refusals = [("deep-absent", deep_caller()[:2], {}), ("invalid", deep_caller("invalid"), {}),
                ("missing-entry", deep_caller("missing-entry"), {}), ("untimed", deep_caller("untimed"), {}),
                ("command", caller({**COMMAND_NODE, "id": "first"}), {}),
                ("agent", [caller()[0], workflow("callee", [agent], [step("work")])], {}),
                ("plugin", [caller()[0], workflow("callee", [unknown], [step("work")])], {}),
                ("cycle", [caller()[0], workflow("callee", [origin("work", "callee")], [
                    step("work", {"toStepId": "first", "toWorkflowId": "fixture"})])], {}),
                ("scope", [chain("a", ECHO)], {"scope": "project"})]
    for name, workflows, plan in refusals:
        home, store = run_store(f"exec-preflight-{name}", binary, workflows, plan=plan)
        if name == "untimed":
            store.sql("UPDATE workflows SET payloads_json=? WHERE id='grand'",
                      (compact({"node-leaf.json": COMMAND_NODE}),))
        before = home.files()
        fails(home, ("run", "task-1"), "task is not runnable")
        need(home.files() == before, f"{name} preflight wrote")
    home, store = run_store("exec-preflight-inactive", binary, caller())
    store.sql("UPDATE workflows SET active=0 WHERE id='callee'")
    before = home.files()
    fails(home, ("run", "task-1"), "task is not runnable")
    need(home.files() == before, "inactive callee preflight wrote")

    # A node file is read from the registration.
    home, store = run_store("exec-node-file", binary, [workflow("a", [{"id": "echo", "nodeFile": "n.json"}],
                                                                [step("echo")])], plan=SEEDED)
    store.sql("UPDATE workflows SET payloads_json=?", (compact({"n.json": ECHO}),))
    need(receipt(home, 0)["taskState"] == "succeeded", "node file")


def check_handovers(binary):
    ask = {"id": "ask", "kind": "plugin", "pluginId": "noko/handover-request", "version": "1",
           "config": {"reason": "userInputRequired", "question": {"id": "q", "text": "continue?"}}}
    home, store = run_store("exec-handover", binary, [chain("a", ask, ECHO)])
    got = receipt(home, 5)
    need((got["status"], got["taskState"]) == ("suspended", "waiting"), f"handover {got}")
    need(store.sql("SELECT id,status FROM work_handovers") == [(got["handoverId"], "sealed")], "packet")
    stored = json.loads(store.sql("SELECT payload_json FROM work_handovers")[0][0])
    need(stored["id"] == got["handoverId"] and stored["contract"]["guardPolicy"] == {"onViolation": "fail"}
         and stored["reason"] == {"kind": "userInputRequired", "question": {"id": "q", "text": "continue?"}},
         f"packet {stored}")
    check_session(store, got["sessionId"], "suspended", [None])
    ok(home, ("answer", "task-1", "--question", "q", "--answer-json", "{}"), '{"state":"scheduled","taskId":"task-1"}\n')
    refused(home, store, ("run", "task-1"), "task reservation is pending")

    home, store = run_store("exec-presence", binary, [seeded_handovers(2)])
    got = receipt(home, 5)
    stored = json.loads(store.sql("SELECT payload_json FROM work_handovers")[0][0])
    need(stored["reason"] == {"kind": "userPresenceRequired",
                              "presence": {"traits": ["interactive"], "instructions": "Attend"}}, f"presence {stored}")
    check_session(store, got["sessionId"], "suspended", [None])

    # A handover asked inside a callee suspends the caller with one packet.
    inner = workflow("callee", [{**ask, "id": "work"}], [step("work")])
    home, store = run_store("exec-handover-nested", binary, [caller()[0], inner])
    got = receipt(home, 5)
    root = got["sessionId"]
    check_session(store, root, "suspended", outputs_of("first", "caller"))
    check_session(store, root + ".call", "suspended", [None])
    need(store.sql("SELECT id,status FROM work_handovers") == [(got["handoverId"], "sealed")], "nested packet")
    stored = json.loads(store.sql("SELECT payload_json FROM work_handovers")[0][0])
    need(stored["reason"] == {"kind": "userInputRequired", "question": {"id": "q", "text": "continue?"}},
         f"nested packet {stored}")
    need(store.sql("SELECT phase FROM workflow_session_claims") == [("released",)], "nested claim")


def work_suspension_flow():
    ask = {"id": "ask", "kind": "plugin", "pluginId": "noko/handover-request", "version": "1",
           "config": {"reason": "userInputRequired", "resumeStepId": "next",
                      "question": {"id": "q", "text": "continue?"}}}
    return chain("custody", compose("prefix", {"value": 7}), ask, compose("next", {"effect": "{{value}}"}))


def check_signed_suspension(store, source, packet_expected=True):
    header = check_session(store, source, "suspended", [{"value": 7}, None])
    need(header["currentStepId"] == "next" and header["variables"]["value"] == 7,
         f"suspension did not retain the actual cursor and variables: {header}")
    need(header["priorResults"] == [{"ordinal": 0, "executionId": f"{source}:prefix", "stepId": "prefix",
                                     "acceptedOutput": {"value": 7},
                                     "outputDigest": hashlib.sha256(b'{"value":7}').hexdigest()}], "prior results")
    packets = store.sql("SELECT payload_json,digest FROM work_handovers")
    if not packet_expected:
        need(not packets and task_row(store) == ("running", 2, 1), "report escaped the suspension transaction")
        need(store.sql("SELECT phase FROM workflow_session_claims WHERE session_id=?", (source,)) == [("active",)], "pending report lost claim")
        return
    need(len(packets) == 1, "one packet is required")
    raw, digest = packets[0]
    packet = json.loads(raw)
    fields = packet["contract"]
    need(packet["workflow"] == {"workflowId": "custody"} and packet["generation"] == 1 and
         fields["variables"] == header["variables"] and fields["resumeStepId"] == "next" and
         fields["remainingSteps"] == ["next"] and fields["continuation"]["schema"] == 2 and
         fields["continuation"]["priorResults"] == header["priorResults"] and
         fields["continuation"]["snapshotWitness"] == header["_rielaExecutionWitness"] and
         packet["reason"] == {"kind": "userInputRequired", "question": {"id": "q", "text": "continue?"}}, packet)
    need(packet["sinks"] == [{"kind": "store"}] and packet["digest"] == digest, "packet sink or digest")
    need(digest == hashlib.sha256(canonical({**packet, "sinks": [], "digest": ""}).encode()).hexdigest(), "packet seal")
    need(task_row(store) == ("waiting", 3, 2), "reported task state")
    need(store.sql("SELECT phase FROM workflow_session_claims WHERE session_id=?", (source,)) == [("released",)], "report claim")
    return raw, header


def check_work_successor_settlement(store, source):
    need(task_row(store) == ("succeeded", 6, 4), "successor did not settle the scheduled version and fence")
    attempts = store.sql("SELECT session_id,attempt_id,generation,state,launch_phase,superseded_by_fence,payload_json "
                         "FROM work_attempts WHERE task_id='task-1' ORDER BY generation")
    need(len(attempts) == 2 and attempts[0][0] == source and
         attempts[0][2:6] == (1, "reconciled", "settled", 2), attempts)
    destination, attempt, generation, state, launch, fence, payload = attempts[1]
    need(destination != source and (generation, state, launch, fence) == (2, "reconciled", "settled", 4), attempts)
    entry = json.loads(payload)["entry"]
    need(entry["kind"] == "localSuccessor" and entry["stepId"] == "next" and entry["fromSessionId"] == source
         and entry["fromAttemptId"] == attempts[0][1], entry)
    check_session(store, source, "suspended", [{"value": 7}, None])
    check_session(store, destination, "completed", [{"effect": 7}])
    _, executions = session_rows(store, destination)
    actual = json.loads(bytes(executions[0][2]))
    need(actual["stepId"] == "next" and actual["executionId"] == destination + ":next", actual)
    need(store.sql("SELECT consumed FROM work_pending_reservations") == [(1,)], "reservation not spent exactly once")
    need(store.sql("SELECT state,credential_digest FROM work_leases WHERE session_id IN (?,?)", (source, destination))
         == [("released", None), ("released", None)], "source or destination lease retained after success")
    need(store.sql("SELECT phase FROM workflow_session_claims WHERE session_id IN (?,?)", (source, destination))
         == [("released",), ("released",)], "source or destination claim retained after success")
    rows = store.sql("SELECT id,payload_json FROM work_evidence WHERE id IN (?,?)", (entry["spend"], entry["nonceSpend"]))
    need(len(rows) == 2 and {json.loads(value)["kind"] for _, value in rows}
         == {"successorSpend", "successorNonceSpend"}, rows)
    receipts = store.sql("SELECT payload_json -> '$.receipt' FROM work_evidence WHERE session_id=? "
                         "AND json_type(payload_json,'$.receipt')='object'", (destination,))
    need(len(receipts) == 1 and json.loads(receipts[0][0])["sessionId"] == destination, receipts)
    return destination


def check_local_continuation(binary):
    home, store = run_store("exec-signed-continuation", binary, [work_suspension_flow()])
    got = receipt(home, 5)
    raw, _ = check_signed_suspension(store, got["sessionId"])
    initial = json.loads(raw)
    for change in ("question", "sink", "discriminator"):
        replacement = json.loads(raw)
        if change == "question":
            replacement["reason"]["question"]["text"] = "substituted"
        elif change == "sink":
            replacement["sinks"].append({"kind": "store"})
        else:
            del replacement["contract"]["continuation"]
        replacement["digest"] = hashlib.sha256(
            canonical({**replacement, "sinks": [], "digest": ""}).encode()).hexdigest()
        store.sql("UPDATE work_handovers SET payload_json=?,digest=?", (canonical(replacement), replacement["digest"]))
        refused(home, store, ("answer", "task-1", "--question", "q", "--answer-json", "{}"), "handover digest mismatch")
    store.sql("UPDATE work_handovers SET payload_json=?,digest=?", (raw, initial["digest"]))
    ok(home, ("answer", "task-1", "--question", "q", "--answer-json", "{}"), '{"state":"scheduled","taskId":"task-1"}\n')
    refused(home, store, ("run", "task-1"), "task reservation is pending")

    flow = work_suspension_flow()
    flow["nodes"][1]["config"]["resumeStepId"] = "prefix"
    home, store = run_store("exec-invalid-resume-edge", binary, [flow])
    # A bad authored edge must be caught by preflight, before launch.
    before = run_rows(store)
    fails(home, ("run", "task-1"), "task is not runnable")
    need(run_rows(store) == before, "invalid authored target launched or wrote")


@contextmanager
def held_work(binary, env, point, command, *, input_bytes=None, inherited=()):
    """Own a child stopped at an actual boundary, then always reap it."""
    with ExitStack() as stack:
        event_r, event_w = os.pipe()
        control_r, control_w = os.pipe()
        for fd in (event_r, event_w, control_r, control_w):
            stack.callback(os.close, fd)
        # Copy first so the inherited descriptors cannot alias the reserved pair.
        import fcntl
        event, control = (fcntl.fcntl(fd, fcntl.F_DUPFD, 20) for fd in (event_w, control_r))
        for fd in (event, control):
            stack.callback(os.close, fd)
            os.set_inheritable(fd, True)

        def descriptors():
            os.dup2(event, 3)
            os.dup2(control, 4)

        for fd in inherited:
            os.set_inheritable(fd, True)
        child = subprocess.Popen([str(binary), *command], env=dict(env, NOKO_CATALOG_DURABILITY_TEST=point),
                                 close_fds=False, preexec_fn=descriptors,
                                 stdin=subprocess.PIPE if input_bytes is not None else subprocess.DEVNULL,
                                 stdout=subprocess.PIPE, stderr=subprocess.STDOUT if input_bytes is not None else subprocess.PIPE)
        try:
            if input_bytes is not None:
                child.stdin.write(input_bytes)
                child.stdin.close()
                child.stdin = None
            os.write(control_w, b"NOKODUR1")
            need(select.select([event_r], [], [], 15)[0], f"{point}: no commit notification, exit {child.poll()}")
            need(os.read(event_r, 2) == b"D\n", f"{point}: malformed notification")
            yield child, control_w
        finally:
            if child.poll() is None:
                child.kill()
                child.communicate(timeout=20)


def interrupt_work(binary, env, point, command):
    with held_work(binary, env, point, command) as (child, _):
        child.kill()
        out, err = child.communicate(timeout=20)
        need((child.returncode, out, err) == (-signal.SIGKILL, b"", b""), (point, child.returncode, out, err))


def check_live_custody(probe):
    home, store = run_store("held-live-custody", probe,
                             [chain("held", compose("prefix", {"x": 1}), compose("late", {"x": 2}))])
    with held_work(probe, home.env, "work-second-result", ["task", "run", "task-1"]) as (child, control):
        source = store.sql("SELECT session_id FROM work_attempts")[0][0]
        check_session(store, source, "running", [{"x": 1}])
        store.sql("UPDATE work_leases SET expires_at='2000-01-01T00:00:00Z'")
        durable = run_rows(store)
        code, out, err = home.run("reconcile", "--expired-leases")
        need(code == 1 and out == "" and "custody could not be verified" in err, (code, out, err))
        need(run_rows(store) == durable, "reconcile changed the held owner")
        os.write(control, b"R")
        code, out, err = finished(child)
        need((code, out, err) == (1, "", "task lease lost\n"), (code, out, err))
        need(run_rows(store) == durable, "late result wrote after expiry")


def check_work_pending_report_cancel(probe):
    home, store = run_store("pending-report-cancellation", probe, [work_suspension_flow()])
    with held_work(probe, home.env, "work-suspend-after", ["task", "run", "task-1"]) as (child, control):
        source = store.sql("SELECT session_id FROM work_attempts")[0][0]
        check_signed_suspension(store, source, packet_expected=False)
        store.sql("INSERT INTO work_cancellations VALUES(?,1,0,'explicit cancel')", (source,))
        os.write(control, b"R")
        code, out, err = finished(child)
        need((code, out, err) == (1, "", "task run cancelled\n"), (code, out, err))
        need(not store.sql("SELECT id FROM work_handovers"), "cancellation published a suspended report")
        need(task_row(store) == ("cancelled", 3, 2), "cancel did not close suspended predecessor")
        check_abandoned(store, "released")


def check_work_contention_and_delivery_cuts(probe):
    import fcntl

    home, store = run_store("work-owner-contention", probe, [chain("owned", compose("one", {}))])
    lock_path = store.path.parent / "owner.lock"
    with os.fdopen(os.open(lock_path, os.O_RDWR | os.O_CREAT, 0o600), "wb") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        before = run_rows(store)
        with held_work(probe, home.env, "work-writer-busy", ["task", "run", "task-1"]) as (child, control):
            need(run_rows(store) == before, "busy contender wrote before acquiring ownership")
            fcntl.flock(lock, fcntl.LOCK_UN)
            os.write(control, b"R")
            code, out, err = finished(child)
            need(code == 0 and not err and json.loads(out)["taskState"] == "succeeded", (code, out, err))
        need(store.sql("SELECT count(*) FROM work_attempts") == [(1,)], "contender resubmitted an admission")

    for point, disposition in (("work-delivery-before", "queued"), ("work-delivery-after", "delivered")):
        home, store = run_store(point, probe, [chain("undelivered", compose("one", {}))])
        interrupt_work(probe, home.env, point, ["task", "run", "task-1"])
        need(store.sql("SELECT count(*) FROM workflow_runtime_executions") == [(0,)], point)
        need(store.sql("SELECT json_extract(payload_json,'$.registration') FROM work_evidence "
                       "WHERE json_extract(payload_json,'$.kind')='workflow'") == [(disposition,)], point)
        store.sql("UPDATE work_leases SET expires_at='2000-01-01T00:00:00Z'")
        before = run_rows(store)
        code, out, err = home.run("reconcile", "--expired-leases")
        need(code == 1 and out == "" and "custody could not be verified" in err, (point, code, out, err))
        need(run_rows(store) == before, f"{point}: expired custody was lost")


def check_loops(binary):
    for name, target, code, state, count in (("diverges", "never", 3, "failed", 3), ("converges", "done", 0, "succeeded", 1)):
        home, store = run_store(f"exec-loop-{name}", binary, [looping("a", target)])
        got = receipt(home, code)
        need(got["taskState"] == state and task_row(store)[0] == state, f"loop {got}")
        header = check_session(store, got["sessionId"], "failed" if code else "completed", [{"v": "done"}] * count)
        need(header["failureKind"] == ("loopNotConverging" if code else None), f"loop header {header}")
        if code:
            _, rows = session_rows(store, got["sessionId"])
            final_execution = json.loads(bytes(rows[-1][2]))
            need((final_execution["status"], final_execution["failureKind"]) == ("failed", "loopNotConverging"),
                 f"final execution {final_execution}")
        check_committed_run(store, "failed" if code else "completed", state,
                            "loopNotConverging" if code else None, got)

    # A guarded back edge in the step transitions is the same bounded loop.
    back = workflow("a", [compose("one", {"v": "one"}), compose("two", {"v": "two"})],
                    [step("one", {"toStepId": "two"}), step("two", {"toStepId": "one", "maxIterations": 2})])
    home, store = run_store("exec-back-edge", binary, [back])
    got = receipt(home, 3)
    check_session(store, got["sessionId"], "failed", [{"v": "one"}, {"v": "two"}] * 2)

    # A callee that does not converge fails its caller with the same kind.
    inner = workflow("callee", [compose("work", {"v": "x"})], [step("work")],
                     loops=[{"fromStepId": "work", "maxIterations": 2, "until": {"variable": "v", "equals": "never"}}])
    home, store = run_store("exec-loop-nested", binary, [caller()[0], inner])
    got = receipt(home, 3)
    need(got["taskState"] == "failed", f"nested loop {got}")
    root = got["sessionId"]
    header = check_session(store, root, "failed", outputs_of("first", "caller"))
    need(header["failureKind"] == "loopNotConverging", f"nested loop header {header}")
    check_session(store, root + ".call", "failed", [{"v": "x"}] * 2)
    check_committed_run(store, "failed", "failed", "loopNotConverging", got)


def decide_rerun(home, version):
    ok(home, ("decide", "task-1", "--rerun", "--expected-version", str(version)),
       '{"decision":"rerun","taskId":"task-1"}\n')


def check_recovered_rerun(home, store, version):
    """A reconciled attempt is decided and run again."""
    decide_rerun(home, version)
    store.sql("UPDATE workflows SET definition_json=? WHERE id='a'",
              (compact(chain("a", compose("done", {"recovered": True}))),))
    got = receipt(home, 0)
    need(got["taskState"] == "succeeded", f"recovered {got}")
    need(store.sql("SELECT generation,state FROM work_attempts ORDER BY generation")
         == [(1, "reconciled"), (2, "reconciled")], "recovered attempts")


def check_abandoned(store, lease="fenced"):
    need(store.sql("SELECT state FROM work_attempts") == [("reconciled",)], "abandoned attempt")
    need(store.sql("SELECT state,credential_digest FROM work_leases") == [(lease, None)], "abandoned lease")
    need(store.sql("SELECT count(*) FROM workflow_session_claims WHERE phase<>'released'") == [(0,)], "claim held")


def check_failures(binary):
    broken = chain("a", compose("bad", {"x": "{{absent}}"}))
    home, store = run_store("exec-error", binary, [broken], plan=SEEDED)
    fails(home, ("run", "task-1"), "task execution failed")
    check_abandoned(store)
    need(task_row(store) == ("needsDecision", 3, 2), "failed task")
    refused(home, store, ("run", "task-1"), "task is not runnable")
    check_recovered_rerun(home, store, 3)

    for name, loss in (("lease", "UPDATE work_leases SET state='fenced';"),
                       ("stale-fence", "UPDATE work_leases SET fence=fence+1;"),
                       ("credential", "UPDATE work_leases SET credential_digest='0';")):
        home, store = run_store(f"exec-lost-{name}", binary, [chain("a", ECHO, AGAIN)], plan=SEEDED)
        store.sql(f"CREATE TRIGGER lose AFTER INSERT ON workflow_runtime_executions BEGIN {loss} END")
        fails(home, ("run", "task-1"), "task lease lost")
        need(store.sql("SELECT count(*) FROM workflow_runtime_executions") == [(1,)], "a step ran after lease loss")
        need(task_row(store)[0] == "running" and store.sql("SELECT state FROM work_attempts") == [("running",)],
             "settled without a lease")

    # Task policy decides whether a person may still act on a failure.
    strict = {"humanEscalation": {"escalateOnGuardViolation": False, "escalateAfterFailedAttempts": 1}}
    home, store = run_store("exec-error-strict", binary, [broken], plan=SEEDED, director=strict)
    fails(home, ("run", "task-1"), "task execution failed")
    check_abandoned(store)
    need(task_row(store) == ("failed", 3, 2), "strict failed task")
    refused(home, store, ("decide", "task-1", "--rerun", "--expected-version", "3"), "task does not need a decision")

    # A refused abort is reported and rolls back as a whole.
    home, store = run_store("exec-abort-refused", binary, [broken], plan=SEEDED)
    store.sql("CREATE TRIGGER reject BEFORE UPDATE ON work_tasks WHEN NEW.state='needsDecision' "
              "BEGIN SELECT RAISE(ABORT,'no'); END")
    fails(home, ("run", "task-1"), "work store error: no\ntask execution failed")
    need(task_row(store) == ("running", 2, 1), "partial abort")
    need(store.sql("SELECT state FROM work_attempts") == [("running",)], "abort kept the attempt change")
    need(store.sql("SELECT state FROM work_leases") == [("active",)], "abort kept the lease change")
    need(store.sql("SELECT json_extract(header_json,'$.status') FROM workflow_runtime_snapshots") == [("running",)],
         "abort kept the session change")

    # A failure inside a callee closes the child session with its parent.
    failing = workflow("callee", [compose("work", {"x": "{{absent}}"})], [step("work")])
    home, store = run_store("exec-error-nested", binary, [caller()[0], failing])
    fails(home, ("run", "task-1"), "task execution failed")
    check_abandoned(store)
    need(task_row(store) == ("needsDecision", 3, 2), "failed nested task")
    root = store.sql("SELECT session_id FROM work_attempts")[0][0]
    need(store.sql("SELECT session_id,json_extract(header_json,'$.status') FROM workflow_runtime_snapshots "
                   "ORDER BY session_id") == [(root, "failed"), (root + ".call", "cancelled")], "child left open")

    # A cancellation seen by the live owner closes attempt and task.
    home, store = run_store("exec-lost-cancel", binary, [chain("a", ECHO, AGAIN)], plan=SEEDED)
    store.sql("CREATE TRIGGER lose AFTER INSERT ON workflow_runtime_executions BEGIN INSERT OR IGNORE INTO "
              "work_cancellations SELECT session_id,1,0,'cancel' FROM work_leases; END")
    fails(home, ("run", "task-1"), "task run cancelled")
    check_cancelled(store)

    # The owner of an expired lease stops and gives up its own attempt without settling it.
    home, store = run_store("exec-expired", binary, [chain("a", ECHO, AGAIN)], plan=SEEDED)
    store.sql("CREATE TRIGGER lose AFTER INSERT ON workflow_runtime_executions BEGIN "
              "UPDATE work_leases SET expires_at='2000-01-01T00:00:00Z'; END")
    fails(home, ("run", "task-1"), "task lease lost")
    need(store.sql("SELECT count(*) FROM workflow_runtime_executions") == [(1,)], "a step ran after expiry")
    check_abandoned(store)
    need(task_row(store) == ("needsDecision", 3, 2), "expired task")
    need(store.sql("SELECT count(*) FROM work_handovers") == [(0,)], "expiry issued a packet")
    store.sql("DROP TRIGGER lose")
    check_recovered_rerun(home, store, 3)


def check_cancelled(store):
    check_abandoned(store, "released")
    need(task_row(store) == ("cancelled", 3, 2), "cancelled task")
    need(store.sql("SELECT pending,pending_handover FROM work_cancellations") == [(0, 0)], "cancellation not retired")
    need(store.sql("SELECT json_extract(header_json,'$.status'),json_extract(header_json,'$.failureKind') "
                   "FROM workflow_runtime_snapshots") == [("cancelled", "cancelled")], "cancelled snapshot")
    need(store.sql("SELECT json_extract(payload_json,'$.outcome.sessionStatus'),json_extract(payload_json,"
                   "'$.outcome.failureKind'),json_array_length(payload_json,'$.outcome.costs') FROM work_attempts")
         == [("cancelled", "cancelled", 1)], "cancel outcome")


def start_long_run(name, binary):
    """A run that has committed at least one step and is still going."""
    home, store = run_store(name, binary, [long_running()])
    child = subprocess.Popen([str(binary), "task", "run", "task-1"], stdin=subprocess.DEVNULL,
                             stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=home.env)
    deadline = time.monotonic() + 30
    try:
        while store.sql("SELECT count(*) FROM workflow_runtime_executions") == [(0,)]:
            need(child.poll() is None and time.monotonic() < deadline, f"{name} did not start")
            time.sleep(0.005)
    except BaseException:
        if child.poll() is None:
            child.kill()
        child.communicate(timeout=20)
        raise
    return home, store, child


def finished(child):
    try:
        out, err = child.communicate(timeout=60)
    except subprocess.TimeoutExpired:
        child.kill()
        child.communicate(timeout=20)
        raise
    return child.returncode, out.decode(), err.decode()


def expire_run(home, store):
    session = store.sql("SELECT session_id FROM work_leases")[0][0]
    store.sql("UPDATE work_leases SET expires_at='2000-01-01T00:00:00Z'")
    return session, home.run("reconcile", "--expired-leases")


def orphaned_run(name, binary):
    """A killed owner whose expired lease reconciliation has fenced."""
    home, store, child = start_long_run(name, binary)
    child.kill()
    finished(child)
    session, reconciled = expire_run(home, store)
    need(reconciled == (0, compact([session]) + "\n", ""), f"reconcile {reconciled}")
    need(task_row(store) == ("running", 3, 2), "orphaned task")
    return home, store


def check_interruptions(binary):
    for interrupt in (signal.SIGINT, signal.SIGTERM):
        home, store, child = start_long_run(f"exec-{interrupt.name.lower()}", binary)
        child.send_signal(interrupt)
        got = finished(child)
        need(got == (1, "", "task run interrupted\n"), f"{interrupt.name} {got}")
        check_abandoned(store)
        need(task_row(store) == ("needsDecision", 3, 2), "interrupted task")
        check_recovered_rerun(home, store, 3)

    home, store, child = start_long_run("exec-cancel-live", binary)
    store.sql("INSERT INTO work_cancellations SELECT session_id,1,0,'cancel' FROM work_leases")
    got = finished(child)
    need(got == (1, "", "task run cancelled\n"), f"cancel {got}")
    need(task_row(store) == ("cancelled", 3, 2), "cancelled live task")
    check_abandoned(store, "released")
    need(store.sql("SELECT pending,pending_handover FROM work_cancellations") == [(0, 0)], "cancellation not retired")

    # A killed owner leaves a live lease. Expiry and reconciliation fence it.
    home, store = orphaned_run("exec-killed", binary)
    refused(home, store, ("run", "task-1"), "task is not runnable")
    check_recovered_rerun(home, store, 3)

    # A reject also recovers the fenced attempt. An accept never does.
    home, store = orphaned_run("exec-killed-reject", binary)
    refused(home, store, ("decide", "task-1", "--accept", "--expected-version", "3"), "task does not need a decision")
    # A refused recovery writes nothing, also when the refusal follows the reconciliation.
    reject = ("decide", "task-1", "--reject", "--expected-version")
    refused(home, store, (*reject, "2"), "task version conflict")
    used = store.sql("SELECT id FROM work_decisions")[0][0]
    refused(home, store, (*reject, "3", "--decision-id", used), "decision id conflict")
    store.sql("INSERT INTO work_pending_reservations VALUES('r','task-1',0,'{}')")
    refused(home, store, (*reject, "3"), "task reservation is pending")
    store.sql("DELETE FROM work_pending_reservations")
    ok(home, ("decide", "task-1", "--reject", "--expected-version", "3"), '{"decision":"reject","taskId":"task-1"}\n')
    need(task_row(store) == ("failed", 4, 2), "rejected orphan")
    need(store.sql("SELECT state FROM work_attempts") == [("reconciled",)], "rejected orphan attempt")


def check_race(binary):
    home, store = run_store("exec-race", binary, [chain("a", ECHO, AGAIN)], plan=SEEDED)
    children = [subprocess.Popen([str(binary), "task", "run", "task-1"], stdin=subprocess.DEVNULL,
                                 stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=home.env) for _ in range(2)]
    results = [finished(child) for child in children]
    need(sorted(code for code, _, _ in results) == [0, 1], f"racing runs {results}")
    loser = next(result for result in results if result[0] == 1)
    need(loser[1] == "" and (loser[2] in ("task is not runnable\n", "task version conflict\n",
                                          "task attempt is still active\n", "work store owner is busy\n")
                             or loser[2].startswith("work store error")), f"losing run {loser}")
    need(task_row(store) == ("succeeded", 3, 2), "one settlement")
    need(store.sql("SELECT count(*) FROM work_attempts") == [(1,)], "one attempt")


# The members and order of a pinned Rust Task::new payload with its policies.
def rust_task():
    return {
        "id": "task-1", "intentId": "intent-1", "parentId": "task-0", "dependsOn": [], "title": "fixture",
        "instruction": "fixture",
        "plan": {"kind": "workflow", "workflow": {"name": "fixture", "scope": "auto",
                                                  "workflowDefinitionDir": "/synthetic/workflows"}},
        "context": {"kind": "repository", "root": "/synthetic/repo", "base_revision": None, "isolation": "worktree",
                    "write_scopes": ["src"]},
        "completion": {"gates": [], "verification": [], "acceptance": [], "requiresHumanAccept": False},
        "guard": {"onViolation": "fail", "lease": {"ttlMs": 300000, "heartbeatMs": 15000},
                  "handover": {"onWaitSignal": True, "checkpoint": {"kind": "everyMs", "intervalMs": 5},
                               "sinks": [{"kind": "file", "path": "/synthetic/sink"}],
                               "publish": {"remote": "origin", "branchTemplate": "noko/task/{taskId}/g{generation}",
                                           "branchAllowlist": "noko/task/*", "allowCreateBranch": True}}},
        "director": {"deterministic": {"rerunOnAdapterFailure": True, "rerunOnNodeTimeout": True,
                                       "rerunOnInactivity": True, "recoverOnGateRejection": True,
                                       "handoverOnInactivity": False},
                     "agentWorkflow": {"name": "director"},
                     "humanEscalation": {"escalateOnGuardViolation": True, "escalateAfterFailedAttempts": 2}},
        "trigger": {"kind": "schedule", "cron": "0 0 * * *", "timezone": "UTC"},
        "owner": {"identity": "operator", "lane": "main"}, "state": "ready", "version": 1, "fence": 0}


def check_projection(binary):
    for name, trigger in (("schedule", None), ("event", {"kind": "event", "bindingId": "binding-1"})):
        home = Home(binary, BASE / f"projection-{name}")
        store = home.store()
        expected = rust_task()
        if trigger:
            expected["trigger"] = trigger
        noisy = json.loads(compact(expected))
        for member in (noisy, noisy["context"], noisy["guard"]["lease"], noisy["guard"]["handover"]["publish"],
                       noisy["guard"]["handover"]["sinks"][0], noisy["director"]["deterministic"], noisy["owner"],
                       noisy["trigger"], noisy["plan"]["workflow"]):
            member["unknown"] = "x"
        # Stored member order is not the projected order.
        store.add(expected, payload=compact(dict(reversed(list(noisy.items())))))
        before = home.files()
        ok(home, ("run", "task-1", "--dry-run"), compact(expected) + "\n")
        need(home.files() == before, "a preview wrote")

    home = Home(binary, BASE / "projection-temporary")
    home.store().add({**rust_task(), "plan": {"kind": "temporaryWorkflow", "temporaryWorkflow": {
        "name": "w", "definition": {"z": 1, "a": 2}}}})
    code, out, _ = home.run("run", "task-1", "--dry-run")
    need(code == 0 and '"definition":{"a":2,"z":1}' in out, f"temporary {out}")


def run_rows(store):
    tables = ("work_leases", "workflow_session_claims", "workflow_runtime_snapshots", "workflow_runtime_executions",
              "workflow_runtime_payloads", "workflow_nested_invocation_refs")
    return store.dump() | {table: store.sql(f"SELECT * FROM {table} ORDER BY rowid") for table in tables}


def run_attempt(store, state, phase, superseded, task_id=None):
    rows = store.sql("SELECT attempt_id,session_id,generation,state,launch_phase,superseded_by_fence,payload_json "
                     "FROM work_attempts WHERE ? IS NULL OR task_id=?", (task_id, task_id))
    need(len(rows) == 1, f"attempt count {rows}")
    attempt, session, generation, actual_state, actual_phase, fence, payload = rows[0]
    record = json.loads(payload)
    expected = (1, state, phase, superseded)
    need((generation, actual_state, actual_phase, fence) == expected, f"attempt {rows}")
    need((record["generation"], record["state"], record["launch"]["phase"], record["supersededByFence"]) == expected
         and (record["id"], record["taskId"], record["sessionId"]) == (attempt, task_id or "task-1", session),
         f"attempt payload {record}")
    return record


def run_evidence(store, attempt, *kinds):
    evidence = [json.loads(text) for text, in store.sql("SELECT payload_json FROM work_evidence")]
    need(sorted(row["kind"] for row in evidence) == sorted(kinds)
         and all(row["attemptId"] == attempt for row in evidence), f"evidence {evidence}")
    return {row["kind"]: row for row in evidence}


def check_committed_run(store, status, state, failure=None, got=None):
    attempt = run_attempt(store, "reconciled", "settled", 2)
    root = attempt["sessionId"]
    if got is not None:
        expected = dict(taskId="task-1", attemptId=attempt["id"], sessionId=root, status=status, taskState=state)
        need(list(got.items()) == list(expected.items()), f"receipt {got}")
    need(task_row(store) == (state, 3, 2), "settled task")
    header, rows = session_rows(store, root)
    need((header["status"], header["failureKind"]) == (status, failure), f"terminal header {header}")
    costs = [{"stepExecutionId": json.loads(bytes(payload))["executionId"], "backend": "local", "diagnostics": []}
             for _, _, payload in rows]
    need(attempt["outcome"] == {"sessionStatus": status, "failureKind": failure, "gateResults": [], "costs": costs},
         f"outcome {attempt['outcome']}")
    evidence = run_evidence(store, attempt["id"], "placement", "workflow", "sessionOutcome")
    need(evidence["sessionOutcome"]["sessionStatus"] == status, f"outcome evidence {evidence}")
    need(store.sql("SELECT session_id,fence,state,credential_digest FROM work_leases") == [(root, 1, "released", None)],
         "settled lease")
    need(store.sql("SELECT session_id,phase FROM workflow_session_claims") == [(root, "released")], "settled claim")
    return root


def abort_settlement(store, state):
    store.sql(f"CREATE TRIGGER reject BEFORE UPDATE ON work_tasks WHEN NEW.state='{state}' "
              "BEGIN SELECT RAISE(ABORT,'no'); END")


def check_settlement_rollback(home, store, outputs, *, child_status=None, child_outputs=(), rerun=False):
    need(task_row(store) == ("running", 2, 1), "rollback task")
    attempt = run_attempt(store, "running", "started", None)
    root = attempt["sessionId"]
    before = session_rows(store, root)
    child = root + ".call"
    child_before = session_rows(store, child) if child_status else None
    refs = store.sql("SELECT invocation_key,root_session_id,role FROM workflow_nested_invocation_refs")
    stored = run_rows(store)
    evidence = run_evidence(store, attempt["id"], "placement", "workflow")
    need(attempt["outcome"] is None and evidence["placement"]["placement"] == "local", f"admission {attempt}")
    need(store.sql("SELECT session_id,fence,state,length(credential_digest) FROM work_leases")
         == [(root, 1, "active", 64)], "rollback lease")
    need(store.sql("SELECT session_id,phase FROM workflow_session_claims") == [(root, "active")], "rollback claim")
    need(store.sql("SELECT json_extract(payload_json,'$.kind.kind') FROM work_decisions") == [("start",)],
         "rollback decision")

    store.sql("DROP TRIGGER reject")
    session, reconciled = expire_run(home, store)
    if reconciled[0] != 0:
        reject = home.run("decide", "task-1", "--reject", "--expected-version", "2")
        header = check_session_rows(*before, before[0]["status"], outputs)
        need(False, f"rollback left verified root {header}, reconcile {reconciled}, reject {reject}")
    need((session, reconciled) == (root, (0, compact([root]) + "\n", "")), f"reconcile {reconciled}")
    header = check_session_rows(*before, "running", outputs)
    need(header["failureKind"] is None, f"rollback header {header}")
    for _, _, payload in before[1]:
        execution = json.loads(bytes(payload))
        need(execution["status"] == "completed" and execution["failureKind"] is None, f"rollback execution {execution}")
    need(len(stored["workflow_runtime_payloads"]) == len({row[1] for row in before[1] + (child_before[1] if child_status else [])}),
         "rollback left a payload outside the committed prefix")
    need(task_row(store) == ("running", 3, 2), "fenced task")
    fenced = check_session(store, root, "failed", outputs)
    need(fenced["failureKind"] == {"unknown": "leaseLost"}, f"fenced header {fenced}")
    after = run_rows(store)
    for table in ("workflow_runtime_executions", "workflow_runtime_payloads", "workflow_nested_invocation_refs", "work_decisions"):
        need(after[table] == stored[table], f"expiry changed {table}")
    if child_status:
        check_session_rows(*child_before, child_status, child_outputs)
        need(session_rows(store, child) == child_before and refs == [(child, root, "caller")], "child or ref lost")
        need(store.sql("SELECT parent_session_id,root_session_id FROM workflow_runtime_snapshots WHERE session_id=?", (child,))
             == [(root, root)], "child identity")
    fenced_attempt = run_attempt(store, "terminal", "fenced", 2)
    need(fenced_attempt["outcome"]["failureKind"] == fenced["failureKind"], "fenced outcome")
    owner_loss = run_evidence(store, attempt["id"], "placement", "workflow", "ownerLoss")["ownerLoss"]
    need((owner_loss["previousFence"], owner_loss["fence"]) == (1, 2), f"owner loss {owner_loss}")
    need(store.sql("SELECT session_id,state,credential_digest FROM work_leases") == [(root, "fenced", None)], "fenced lease")
    need(store.sql("SELECT session_id,phase FROM workflow_session_claims") == [(root, "released")], "fenced claim")

    ok(home, ("reconcile", "--expired-leases"), "[]\n")
    refused(home, store, ("run", "task-1"), "task is not runnable")
    refused(home, store, ("decide", "task-1", "--accept", "--expected-version", "3"), "task does not need a decision")
    reject = ("decide", "task-1", "--reject", "--expected-version")
    refused(home, store, (*reject, "2"), "task version conflict")
    need(run_rows(store) == after, "repeat expiry or a refused recovery wrote")
    if rerun:
        check_recovered_rerun(home, store, 3)
        need(task_row(store) == ("succeeded", 6, 4), "rerun settlement")
        reran = run_rows(store)
        refused(home, store, ("decide", "task-1", "--rerun", "--expected-version", "6"), "task does not need a decision")
        need(run_rows(store) == reran, "repeat rerun wrote")
        need(store.sql("SELECT count(*) FROM work_decisions WHERE json_extract(payload_json,'$.producer')='human'")
             == [(1,)], "more than one recovery decision")
    else:
        ok(home, (*reject, "3"), '{"decision":"reject","taskId":"task-1"}\n')
        need(task_row(store) == ("failed", 4, 2), "rejected task")
        run_attempt(store, "reconciled", "fenced", 2)
        need(store.sql("SELECT json_extract(payload_json,'$.kind.kind') FROM work_decisions ORDER BY rowid")
             == [("start",), ("reject",)], "recovery decision")
        decided = run_rows(store)
        refused(home, store, (*reject, "4"), "task does not need a decision")
        need(run_rows(store) == decided, "repeat recovery wrote")


def check_execution(binary):
    for index, seed in enumerate(("first", {"nested": [1, 2]})):
        home, store = run_store(f"exec-ok-{index}", binary, [chain("alpha", ECHO)], plan={"input": {"seed": seed}})
        got = receipt(home, 0)
        need(list(got) == ["taskId", "attemptId", "sessionId", "status", "taskState"], f"receipt {got}")
        need((got["status"], got["taskState"]) == ("completed", "succeeded"), f"receipt {got}")
        need(task_row(store) == ("succeeded", 3, 2), "settled task")
        ok(home, ("show", "task-1"), store.sql("SELECT payload_json FROM work_tasks")[0][0] + "\n")
        check_session(store, got["sessionId"], "completed", [{"greeting": seed, "task": "task-1"}])
        need(store.sql("SELECT state,superseded_by_fence FROM work_attempts") == [("reconciled", 2)], "attempt")
        need(store.sql("SELECT state,credential_digest FROM work_leases") == [("released", None)], "lease")
        need(store.sql("SELECT phase FROM workflow_session_claims") == [("released",)], "claim")
        need(store.sql("SELECT count(*) FROM workflow_runtime_snapshots") == [(1,)], "one settled session")
        check_committed_run(store, "completed", "succeeded", got=got)
        refused(home, store, ("run", "task-1"), "task is not runnable")

    # A live attempt or a pending cancellation blocks admission.
    home, store = run_store("exec-busy", binary, [chain("a", ECHO)], plan=SEEDED)
    store.attempt("task-1", state="running", superseded=None)
    refused(home, store, ("run", "task-1"), "task attempt is still active")
    home, store = run_store("exec-cancelling", binary, [chain("a", ECHO)], plan=SEEDED)
    store.attempt("task-1", superseded=0)
    store.sql("INSERT INTO work_cancellations VALUES('session-1',1,0,'cancel')")
    refused(home, store, ("run", "task-1"), "cancellation is pending")
    home, store = run_store("exec-bad-scope", binary, [chain("a", ECHO)], plan={"scope": "team"})
    refused(home, store, ("run", "task-1"), "invalid workflow scope")
    home, store = run_store("exec-bad-lease", binary, [chain("a", ECHO)],
                            guard={"onViolation": "fail", "lease": {"ttlMs": 10, "heartbeatMs": 10}})
    refused(home, store, ("run", "task-1"), "invalid task lease policy")
    home, store = run_store("exec-depends", binary, [chain("a", ECHO)], dependsOn=["task-0"])
    refused(home, store, ("run", "task-1"), "task dependencies are not satisfied")
    home, store = run_store("exec-budget", binary, [chain("a", ECHO)],
                            guard={"onViolation": "fail", "budget": {"maxTokens": 1}})
    refused(home, store, ("run", "task-1"), "unsupported task guard")
    home, store = run_store("exec-remote", binary, [chain("a", ECHO)], placement={"kind": "remote"})
    refused(home, store, ("run", "task-1"), "unsupported task placement")
    home, store = run_store("exec-admission", binary, [chain("a", ECHO)], plan=SEEDED)
    store.sql("CREATE TRIGGER reject BEFORE INSERT ON workflow_session_claims BEGIN SELECT RAISE(ABORT,'no'); END")
    refused(home, store, ("run", "task-1"), "work store error: no")
    need(store.sql("SELECT count(*) FROM workflow_runtime_snapshots") == [(0,)], "admission left a session")

    home, store = run_store("exec-rerun", binary, [chain("a", ECHO)], plan=SEEDED,
                            completion={"gates": [], "verification": [], "acceptance": [], "requiresHumanAccept": True})
    first = receipt(home, 0)
    need(first["taskState"] == "needsDecision", f"acceptance {first}")
    check_committed_run(store, "completed", "needsDecision", got=first)
    refused(home, store, ("run", "task-1"), "task is not runnable")
    ok(home, ("decide", "task-1", "--rerun", "--expected-version", "3"), '{"decision":"rerun","taskId":"task-1"}\n')
    second = receipt(home, 0)
    need(second["sessionId"] != first["sessionId"], "rerun reused a session")
    need(store.sql("SELECT generation,state FROM work_attempts ORDER BY generation")
         == [(1, "reconciled"), (2, "reconciled")], "rerun attempts")
    store.sql("UPDATE work_tasks SET state='scheduled',payload_json=json_set(payload_json,'$.state','scheduled')")
    refused(home, store, ("run", "task-1"), "a prior attempt requires a full rerun decision")

    home, store = run_store("exec-unsettled", binary, [chain("a", ECHO)], plan=SEEDED)
    store.sql("CREATE TRIGGER reject BEFORE UPDATE ON work_tasks WHEN NEW.state='succeeded' "
              "BEGIN SELECT RAISE(ABORT,'no'); END")
    fails(home, ("run", "task-1"), "report failed")
    need(task_row(store) == ("running", 2, 1), "partial settlement")
    need(store.sql("SELECT state FROM work_leases") == [("active",)], "settlement did not roll back")


    check_settlement_rollback(home, store, [ECHO_OUTPUT])

    home, store = run_store("exec-unsettled-loop", binary, [looping("a", "never")])
    abort_settlement(store, "failed")
    fails(home, ("run", "task-1"), "report failed")
    need(task_row(store) == ("running", 2, 1), "partial failed settlement")
    check_settlement_rollback(home, store, [{"v": "done"}] * 2, rerun=True)

    inner = workflow("callee", [compose("work", {"v": "x"})], [step("work")],
                     loops=[{"fromStepId": "work", "maxIterations": 2, "until": {"variable": "v", "equals": "never"}}])
    home, store = run_store("exec-unsettled-child-failure", binary, [caller()[0], inner])
    abort_settlement(store, "failed")
    fails(home, ("run", "task-1"), "report failed")
    check_settlement_rollback(home, store, outputs_of("first", "caller"), child_status="failed",
                              child_outputs=[{"v": "x"}] * 2)

    home, store = run_store("exec-unsettled-child-completion", binary, caller())
    abort_settlement(store, "succeeded")
    fails(home, ("run", "task-1"), "report failed")
    check_settlement_rollback(home, store, outputs_of("first", "caller", "resumed"), child_status="completed",
                              child_outputs=outputs_of("callee"))

    home, store = run_store("exec-gated", binary, [chain("a", ECHO)], plan=SEEDED, completion={
        "gates": [{"id": "g", "stepId": "echo", "required": True}],
        "verification": [], "acceptance": [], "requiresHumanAccept": False,
    })
    got = receipt(home, 0)
    root = check_committed_run(store, "completed", "needsDecision", got=got)
    check_session(store, root, "completed", [ECHO_OUTPUT])
    before = decision_snapshot(store)
    refused(home, store, ("decide", "task-1", "--accept", "--expected-version", "3"), "completion is not satisfied")
    need(decision_snapshot(store) == before, "acceptance without gate evidence changed the settled run or released claim")

    home, store = run_store("exec-output-lost", binary, [chain("a", ECHO)], plan=SEEDED)
    with store.path.open("rb") as readonly:
        done = subprocess.run([str(binary), "task", "run", "task-1"], stdin=subprocess.DEVNULL,
                              stdout=readonly, stderr=subprocess.PIPE, env=home.env, timeout=60)
    need((done.returncode, done.stderr) == (1, b""), f"lost output {done}")
    root = check_committed_run(store, "completed", "succeeded")
    check_session(store, root, "completed", [ECHO_OUTPUT])
    committed = run_rows(store)
    ok(home, ("reconcile", "--expired-leases"), "[]\n")
    refused(home, store, ("run", "task-1"), "task is not runnable")
    need(run_rows(store) == committed, "lost receipt led to repeat settlement")

    home, store = run_store("exec-projection", binary, [chain("a", ECHO)])
    stored = json.loads(store.sql("SELECT payload_json FROM work_tasks")[0][0])
    noisy = {"secret": "x", **stored, "guard": {"onViolation": "fail", "extra": 1}}
    store.sql("UPDATE work_tasks SET payload_json=?", (compact(noisy),))
    before = home.files()
    ok(home, ("run", "task-1", "--dry-run"), compact(stored) + "\n")
    need(home.files() == before, "a preview wrote")


def check_run(binary):
    # A plan naming no registered workflow is refused without any write.
    home = Home(binary, BASE / "run")
    store = home.store()
    store.add(task("task-1", "ready", workflow="unregistered"))
    before = home.files()
    refused(home, store, ("run", "task-1"), "task is not runnable")
    need(home.files() == before, "a refused run changed the store")


def main():
    global BASE
    BASE = Path(sys.argv[1])
    BASE.mkdir(mode=0o700)
    BASE = BASE.resolve()
    check_store_seed()
    sys.path.insert(0, str(Path(__file__).resolve().parent / "replay"))
    from latest_record import check as check_latest_record
    check_latest_record(BASE.parent)
    for binary in map(Path, sys.argv[2:]):
        root = BASE
        BASE = root / binary.name
        BASE.mkdir(mode=0o700)
        for check in (check_grammar, check_reads, check_answers, check_answer_schemas, check_historical,
                      check_retained_gates, check_decisions, check_competing, check_run, check_execution, check_nested, check_handovers,
                      check_local_continuation, check_loops, check_failures, check_interruptions, check_race, check_projection):
            check(binary.resolve())
        from enforcement import check as check_enforcement
        check_enforcement(binary.resolve(), BASE / "enforcement-evidence")
        BASE = root
        print(f"task command process checks passed: {binary.name}")


if __name__ == "__main__":
    # Keep the enforcement consumer on the same private fixture root.
    sys.modules["process"] = sys.modules[__name__]
    main()
