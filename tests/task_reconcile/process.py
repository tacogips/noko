#!/usr/bin/env python3
"""Drive the real `noko task reconcile` against synthetic private databases.

Every call is a new process. Fixtures, digests and row checks are built here,
independently of production code. All files stay below the directory in argv.
"""
from contextlib import closing, contextmanager
import fcntl
import hashlib
import json
import os
from pathlib import Path
import sqlite3
import stat
import subprocess
import sys
import tempfile
import time
from unittest.mock import Mock, patch

SCHEMA = (Path(__file__).resolve().parent / "schema.sql").read_text()
PAST = "2020-01-01T00:00:00+00:00"
FUTURE = "2999-01-01T00:00:00+00:00"
STAMP = "2020-01-01T00:00:00Z"
DEFAULT_DB = ".noko/nokoapp/sessions/runtime-message-log.sqlite"


def need(cond, message):
    if not cond:
        raise SystemExit(f"task reconcile process check failed: {message}")


def canonical(value):
    return json.dumps(value, sort_keys=True, separators=(",", ":"), ensure_ascii=False)


def sha(text):
    return hashlib.sha256(text.encode()).hexdigest()


def private_dir(path):
    path.mkdir(parents=True, exist_ok=True)
    for part in (path, *path.parents):
        if part == BASE:
            break
        os.chmod(part, 0o700)


def execution(name, status, output=None):
    return {"executionId": name, "stepId": "step", "nodeId": "node", "attempt": 1, "status": status,
            "failureKind": None, "failureReason": None, "inputSnapshot": {}, "acceptedOutput": output,
            "outputDigest": None, "startedAt": STAMP, "completedAt": None, "tokens": 7, "cost": 0,
            "durationMs": 9, "backend": "fixture", "metadata": {"pendingRoutePublication": {}, "kept": "é"}}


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

    def session(self, sid, status="running", parent=None, root=None, executions=()):
        root = root or sid
        payloads = [canonical(e) for e in executions]
        header = {"sessionId": sid, "rootSessionId": root, "parentSessionId": parent, "workflowId": "flow",
                  "status": status, "failureKind": None, "currentStepId": None, "createdAt": STAMP,
                  "updatedAt": STAMP, "executions": [], "messages": [], "variables": {}, "recoveryLineage": None,
                  "metadata": {}, "_rielaExecutionStorage": "rows",
                  "_rielaExecutionWitness": sha("[" + ",".join(payloads) + "]"),
                  "_rielaExecutionCount": len(payloads)}
        self.sql("INSERT INTO workflow_runtime_snapshots VALUES(?,?,?,?)", (sid, root, parent, canonical(header)))
        for ordinal, payload in enumerate(payloads):
            self.sql("INSERT OR IGNORE INTO workflow_runtime_payloads VALUES(?,?,?)", (root, sha(payload), payload.encode()))
            self.sql("INSERT INTO workflow_runtime_executions VALUES(?,?,?,?)", (sid, ordinal, root, sha(payload)))

    def leased(self, sid, name, expires=PAST, state="running", task_fence=3, lease_fence=4, lease="active",
               executions=()):
        task = {"id": f"t-{name}", "intentId": "i", "version": 1, "fence": task_fence, "state": "running",
                "title": "kept"}
        phase = "nodeStarted" if state == "running" else "reserved"
        attempt = {"id": f"a-{name}", "taskId": task["id"], "sessionId": sid, "generation": 1, "state": state,
                   "entry": {"kind": "start"},
                   "launch": {"phase": phase, "tokenDigest": "", "reservedAt": STAMP, "updatedAt": STAMP}}
        self.session(sid, executions=executions)
        self.sql("INSERT INTO work_tasks VALUES(?,?,?,?,?,?)", (task["id"], "i", 1, task_fence, "running", canonical(task)))
        self.sql("INSERT INTO work_attempts VALUES(?,?,?,?,?,NULL,?)",
                 (sid, attempt["id"], task["id"], state, phase, canonical(attempt)))
        self.sql("INSERT INTO work_leases VALUES(?,?,?,?,?)", (sid, lease_fence, lease, "secret", expires))

    def dump(self):
        db = sqlite3.connect(self.path)
        out = {name: sorted(map(repr, db.execute(f"SELECT * FROM {name}").fetchall()))
               for (name,) in db.execute("SELECT name FROM sqlite_master WHERE type='table'")}
        db.close()
        return out

    def header(self, sid):
        return json.loads(self.sql("SELECT header_json FROM workflow_runtime_snapshots WHERE session_id=?", (sid,))[0][0])

    def executions(self, sid):
        rows = self.sql("SELECT e.payload_sha256,p.payload FROM workflow_runtime_executions e JOIN workflow_runtime_payloads p "
                        "ON p.root_session_id=e.root_session_id AND p.sha256=e.payload_sha256 WHERE e.session_id=? ORDER BY ordinal", (sid,))
        texts = []
        for digest, payload in rows:
            text = payload.decode()
            need(sha(text) == digest and canonical(json.loads(text)) == text, f"{sid} payload is not canonical")
            texts.append(text)
        header = self.header(sid)
        need(header["_rielaExecutionWitness"] == sha("[" + ",".join(texts) + "]"), f"{sid} witness")
        need(header["_rielaExecutionCount"] == len(texts), f"{sid} count")
        return [json.loads(t) for t in texts]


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

    def run(self, *args, env=None, stdout=subprocess.PIPE):
        done = subprocess.run([str(self.binary), "task", "reconcile", *args], stdin=subprocess.DEVNULL,
                              stdout=stdout, stderr=subprocess.PIPE, env=env or self.env, timeout=60)
        out = done.stdout.decode() if done.stdout is not None else ""
        return done.returncode, out, done.stderr.decode()

    def config(self, text, mode=0o600, base=None):
        directory = (base or self.path / ".config") / "noko"
        private_dir(directory)
        target = directory / "config.toml"
        target.write_text(text)
        os.chmod(target, mode)

    def files(self):
        return {str(p.relative_to(self.path)): hashlib.sha256(p.read_bytes()).hexdigest() if p.is_file() else "dir"
                for p in sorted(self.path.rglob("*"))}


def expect(result, code, out="", err=None, label=""):
    got_code, got_out, got_err = result
    need(got_code == code and got_out == out, f"{label}: {result}")
    need(got_err == "" if code == 0 else (err or "") in got_err, f"{label}: {got_err!r}")


def check_grammar(binary):
    home = Home(binary, BASE / "grammar")
    code, out, err = home.run("--help", env={"PATH": "/usr/bin:/bin"})
    need(code == 0 and err == "" and "noko task reconcile --expired-leases [--dry-run]" in out, "help")
    for args, text in ((("t-a",), "unexpected task argument"), (("--scope", "x"), "not supported by task commands"),
                       (("--working-dir", "x"), "not supported by task commands"),
                       (("--output", "json"), "not supported by task commands"), (("--store", "x"), "unknown option --store"),
                       (("--sink",), "--sink requires a value"), (("--sink", "file"), "--sink is not supported"),
                       (("--expired-leases", "--profile", "local"), "unknown option --profile")):
        expect(home.run(*args), 2, err=text, label=str(args))
    for args in ((), ("--dry-run",)):
        expect(home.run(*args), 1, err="--expired-leases is required\n", label=str(args))
    need(home.files() == {}, "grammar created files")
    expect(home.run("--expired-leases"), 0, "[]\n", label="missing database")
    need(home.files() == {}, "a missing database was created")
    expect(home.run("--expired-leases", env={"PATH": "/usr/bin:/bin", "HOME": "relative"}), 2, err="HOME", label="relative HOME")


def check_config(binary):
    home = Home(binary, BASE / "config")
    default = Store(home.path / DEFAULT_DB)
    default.leased("decoy", "decoy")
    before = default.dump()
    chosen = Store(home.path / "data" / "chosen.sqlite")
    chosen.leased("chosen", "chosen")
    good = f'[paths]\ndatabase = "{chosen.path}"\n'
    for text, mode in ((good, 0o644), ("[paths\n", 0o600), ('[paths]\ndatabase = "relative/db"\n', 0o600),
                       ('[paths]\nunknown = "/a/b"\n', 0o600), (f'paths.database = "{chosen.path}"\n', 0o600),
                       ('[paths]\ndatabase = "/top"\n', 0o600)):
        home.config(text, mode)
        for args in (("--expired-leases",), ()):
            expect(home.run(*args), 2, err="invalid configuration", label=f"{text!r} {mode:o} {args}")
    need(default.dump() == before, "invalid configuration fell back to the default store")
    home.config(good)
    expect(home.run("--expired-leases", "--dry-run"), 0, '["chosen"]\n', label="configured database")
    xdg = home.path / "xdg"
    home.config(f'[paths]\ndatabase = "{default.path}"\n', base=xdg)
    expect(home.run("--dry-run", "--expired-leases", env={**home.env, "XDG_CONFIG_HOME": str(xdg)}), 0,
           '["decoy"]\n', label="XDG configuration")
    expect(home.run("--expired-leases"), 0, '["chosen"]\n', label="apply configured")
    need(default.dump() == before, "the decoy store changed")


def check_stores(binary):
    for name, options, code, text in (("bare", {"schema": False}, 0, ""), ("old", {"generation": 12}, 1, "incompatible"),
                                      ("new", {"generation": 16}, 1, "incompatible")):
        home = Home(binary, BASE / name)
        Store(home.path / DEFAULT_DB, **options)
        before = home.files()
        expect(home.run("--expired-leases"), code, "[]\n" if code == 0 else "", text, name)
        need(home.files() == before, f"{name} store changed")
    for generation in (13, 14):
        home = Home(binary, BASE / f"gen{generation}")
        Store(home.path / DEFAULT_DB, generation=generation).leased("s", "s")
        expect(home.run("--expired-leases"), 0, '["s"]\n', label=f"generation {generation}")
    home = Home(binary, BASE / "corrupt")
    path = home.path / DEFAULT_DB
    private_dir(path.parent)
    path.write_bytes(b"not a database" * 200)
    os.chmod(path, 0o600)
    before = home.files()
    expect(home.run("--expired-leases"), 1, err="work store", label="corrupt")
    need(home.files() == before, "corrupt store changed")


def check_unsafe(binary):
    """A path that is not private and direct is refused for preview and apply."""

    def link_database(home, store):
        real = store.path.with_name("real.sqlite")
        store.path.rename(real)
        store.path.symlink_to(real)
        store.path = real

    def link_parent(home, store):
        parent = store.path.parent
        real = parent.with_name("real-sessions")
        parent.rename(real)
        parent.symlink_to(real)
        store.path = real / store.path.name

    cases = (
        ("symlink", link_database),
        ("linked-parent", link_parent),
        ("hardlink", lambda home, store: os.link(store.path, store.path.with_name("second.sqlite"))),
        ("writable", lambda home, store: os.chmod(store.path, 0o620)),
        ("shared-parent", lambda home, store: os.chmod(store.path.parent, 0o755)),
    )
    for name, damage in cases:
        home = Home(binary, BASE / f"unsafe-{name}")
        store = Store(home.path / DEFAULT_DB)
        store.leased("s", "s")
        damage(home, store)
        before = home.files()
        for args in (("--expired-leases", "--dry-run"), ("--expired-leases",)):
            expect(home.run(*args), 1, err="work store is unsafe or unreadable", label=f"unsafe {name} {args}")
        need(home.files() == before, f"unsafe {name} store changed")

    home = Home(binary, BASE / "unsafe-config")
    Store(home.path / DEFAULT_DB).leased("s", "s")
    home.config("")
    target = home.path / ".config" / "noko" / "config.toml"
    real = target.with_name("real.toml")
    target.rename(real)
    target.symlink_to(real)
    before = home.files()
    expect(home.run("--expired-leases"), 2, err="invalid configuration", label="symlinked config")
    need(home.files() == before, "a refused config reached the store")


def check_selection(binary):
    home = Home(binary, BASE / "selection")
    store = Store(home.path / DEFAULT_DB)
    odd = 'z"q\\é'
    store.leased(odd, "odd", expires="2020-01-01T09:00:00+09:00")
    store.leased("b", "b", state="prepared")
    store.leased("a", "a")
    store.leased("live", "live", expires=FUTURE)
    store.leased("released", "released", lease="released")
    store.leased("fenced", "fenced", lease="fenced", state="terminal")
    store.leased("malformed", "malformed", expires="not a date")
    before = home.files()
    listed = canonical(["a", "b", odd]) + "\n"
    expect(home.run("--expired-leases", "--dry-run"), 0, listed, label="preview")
    need(home.files() == before, "preview changed a file")
    kept = {sid: store.header(sid) for sid in ("live", "released", "fenced", "malformed")}
    expect(home.run("--expired-leases"), 0, listed, label="apply")
    need({sid: store.header(sid) for sid in kept} == kept, "an unselected session changed")
    need(sorted(r[0] for r in store.sql("SELECT session_id FROM work_leases WHERE state='active'")) == ["live", "malformed"], "leases")
    before = home.files()
    expect(home.run("--expired-leases"), 0, "[]\n", label="repeat")
    need(home.files() == before, "repeat changed a file")


def check_blocked(binary):
    cases = (
        ("cancel", "INSERT INTO work_cancellations VALUES('b',1,0,'cancel')", "session cancellation is pending"),
        ("handover", "INSERT INTO work_cancellations VALUES('b',0,1,'handover')", "session cancellation is pending"),
        ("trigger", "CREATE TRIGGER reject BEFORE INSERT ON work_evidence WHEN NEW.id='evidence-a-b-owner-loss' "
                    "BEGIN SELECT RAISE(ABORT,'reject evidence'); END", "reject evidence"),
        ("collision", "INSERT INTO work_evidence VALUES('evidence-a-b-owner-loss','t-b','b','{}')", "UNIQUE"),
        ("mismatch", "UPDATE work_tasks SET fence=9 WHERE id='t-b'", "inconsistent task or attempt record"),
        ("missing", "DELETE FROM workflow_runtime_snapshots WHERE session_id='b'", "session missing"),
        ("tampered", "UPDATE workflow_runtime_payloads SET payload=CAST('{}' AS BLOB) WHERE root_session_id='b'",
         "failed verification"),
        ("terminal", "UPDATE workflow_runtime_snapshots SET header_json=json_set(header_json,'$.status','completed') "
                     "WHERE session_id='b'", "session cannot be fenced"),
        ("future", "UPDATE workflow_runtime_snapshots SET header_json=json_set(header_json,'$.updatedAt','2999-01-01T00:00:00Z') "
                   "WHERE session_id='b'", "session cannot be fenced"),
        ("attempt", "UPDATE work_attempts SET state='terminal' WHERE session_id='b'", "live leased attempt not found"),
        ("overflow", "UPDATE work_leases SET fence=9223372036854775807 WHERE session_id='b'", "fence overflow"),
        ("linked", "INSERT INTO workflow_local_fanout_child_claims VALUES('b')", "invocation conflict"),
        # julianday selects a zoneless time, which the strict parser then refuses.
        ("expiry", "UPDATE work_leases SET expires_at='2020-01-01 00:00:00' WHERE session_id='b'", "invalid lease expiry"),
        ("negative", "UPDATE work_leases SET fence=-1 WHERE session_id='b'", "fence or version out of range"),
        ("task-fence", "UPDATE work_tasks SET fence=9223372036854775807,"
                       "payload_json=json_set(payload_json,'$.fence',9223372036854775807) WHERE id='t-b'", "fence overflow"),
        ("version", "UPDATE work_tasks SET version=9223372036854775807,"
                    "payload_json=json_set(payload_json,'$.version',9223372036854775807) WHERE id='t-b'", "version overflow"),
    )
    for name, statement, message in cases:
        home = Home(binary, BASE / f"blocked-{name}")
        store = Store(home.path / DEFAULT_DB)
        store.leased("a", "a")
        store.leased("b", "b", executions=(execution("e-b", "running"),))
        store.sql(statement)
        before = store.dump()
        expect(home.run("--expired-leases", "--dry-run"), 0, '["a","b"]\n', label=f"{name} preview")
        expect(home.run("--expired-leases"), 1, err=message, label=name)
        need(store.dump() == before, f"{name} left a partial repair")
        if name == "cancel":
            store.sql("UPDATE work_cancellations SET pending=0")
            expect(home.run("--expired-leases"), 0, '["a","b"]\n', label="acknowledged")


def check_ownership(binary):
    home = Home(binary, BASE / "ownership")
    store = Store(home.path / DEFAULT_DB)
    store.leased("s", "s")
    before = store.dump()
    lock = store.path.parent / "owner.lock"
    with open(lock, "w") as held:
        os.chmod(lock, 0o600)
        fcntl.flock(held, fcntl.LOCK_EX)
        expect(home.run("--expired-leases"), 1, err="work store owner is busy", label="owner")
    need(store.dump() == before, "a refused owner wrote")

    # Interrupted while waiting for the writer, before any commit.
    writer = sqlite3.connect(store.path, isolation_level=None)
    writer.execute("BEGIN IMMEDIATE")
    child = subprocess.Popen([str(binary), "task", "reconcile", "--expired-leases"], env=home.env,
                             stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    time.sleep(1)
    child.kill()
    out, _ = child.communicate(timeout=30)
    writer.execute("ROLLBACK")
    writer.close()
    need(out == b"" and store.dump() == before, "an interrupted repair wrote")

    # The commit survives a reply that cannot be delivered.
    read_end, write_end = os.pipe()
    os.close(read_end)
    code, _, _ = home.run("--expired-leases", stdout=write_end)
    os.close(write_end)
    need(code == 1, f"lost reply exit {code}")
    need(store.sql("SELECT version,fence FROM work_tasks") == [(2, 5)], "lost reply did not commit")
    expect(home.run("--expired-leases"), 0, "[]\n", label="after lost reply")


def check_records(binary):
    home = Home(binary, BASE / "records")
    store = Store(home.path / DEFAULT_DB)
    store.leased("run", "run", executions=(execution("e1", "completed", {"ok": True}),))
    store.leased("prepared", "prepared", state="prepared", task_fence=8, lease_fence=2)
    store.leased("other", "other", expires=FUTURE)
    store.session("child", parent="run", root="run", executions=(execution("c1", "running", {"staged": 1}),))
    store.session("done", status="completed", parent="run", root="run", executions=(execution("d1", "completed"),))
    store.session("grand", parent="child", root="run", executions=(execution("g1", "running"),))
    for parent, children in (("run", ("child", "done", "never-admitted")), ("child", ("grand",))):
        branches = [{"index": i, "reservation": {"childSessionId": c}} for i, c in enumerate(children)]
        store.sql("INSERT INTO workflow_local_fanout_waves VALUES(?,?)", (parent, canonical({"branches": branches})))
    for sid in ("run", "child", "grand", "other"):
        store.sql("INSERT INTO workflow_session_claims VALUES(?,'g','o','active','e')", (sid,))
        store.sql("INSERT INTO workflow_attempt_proofs VALUES(?,'p','o',0)", (sid,))
    store.sql("INSERT INTO work_handover_requests VALUES('r','run',0,'{}')")
    store.sql("INSERT INTO workflow_inbound_receipt_state VALUES('run',NULL,'pending')")
    proofs = store.sql("SELECT * FROM workflow_attempt_proofs ORDER BY session_id")
    other = (store.header("other"), store.sql("SELECT * FROM work_tasks WHERE id='t-other'"))
    done = (store.header("done"), store.executions("done"))

    expect(home.run("--expired-leases"), 0, '["prepared","run"]\n', label="records")

    for name, fence, previous in (("run", 5, 4), ("prepared", 9, 2)):
        version, got_fence, state, payload = store.sql("SELECT version,fence,state,payload_json FROM work_tasks WHERE id=?", (f"t-{name}",))[0]
        task = json.loads(payload)
        need((version, got_fence, state, task["version"], task["fence"], task["state"], task["title"])
             == (2, fence, "running", 2, fence, "running", "kept"), f"{name} task")
        state, phase, superseded, payload = store.sql(
            "SELECT state,launch_phase,superseded_by_fence,payload_json FROM work_attempts WHERE session_id=?", (name,))[0]
        attempt = json.loads(payload)
        need((state, phase, superseded, attempt["state"], attempt["launch"]["phase"], attempt["supersededByFence"])
             == ("terminal", "fenced", fence, "terminal", "fenced", fence), f"{name} attempt")
        outcome = attempt["outcome"]
        costs = [{"stepExecutionId": "e1", "backend": "fixture", "totalTokens": 7, "durationMs": 9,
                  "diagnostics": []}] if name == "run" else []
        need(outcome == {"sessionStatus": "failed", "failureKind": {"unknown": "leaseLost"}, "gateResults": [],
                         "costs": costs}, f"{name} outcome {outcome}")
        need(store.sql("SELECT state,credential_digest,fence FROM work_leases WHERE session_id=?", (name,))
             == [("fenced", None, previous)], f"{name} lease")
        header = store.header(name)
        need(header["status"] == "failed" and header["failureKind"] == {"unknown": "leaseLost"}
             and header["updatedAt"] != STAMP, f"{name} session")
        rows = store.sql("SELECT task_id,session_id,payload_json FROM work_evidence WHERE id=?", (f"evidence-a-{name}-owner-loss",))
        need(len(rows) == 1 and rows[0][:2] == (f"t-{name}", name), f"{name} evidence row")
        evidence = json.loads(rows[0][2])
        need(evidence["observedAt"].endswith("Z") and len(evidence.pop("observedAt")) == 24, "observedAt")
        need(evidence == {"kind": "ownerLoss", "attemptId": f"a-{name}", "previousFence": previous, "fence": fence,
                          "expiredAt": "2020-01-01T00:00:00.000Z"}, f"{name} evidence {evidence}")

    for sid in ("child", "grand"):
        header = store.header(sid)
        need(header["status"] == "cancelled" and header["failureKind"] == "cancelled", f"{sid} status")
        entry = store.executions(sid)[0]
        need(entry["status"] == "cancelled" and entry["failureKind"] == "cancelled" and entry["completedAt"]
             and entry["acceptedOutput"] is None and entry["metadata"] == {"kept": "é"}, f"{sid} execution {entry}")
    need((store.header("done"), store.executions("done")) == done, "a terminal child changed")
    need(store.sql("SELECT count(*) FROM workflow_runtime_payloads")[0][0] == 4, "replaced payloads were not released")
    claims = dict(store.sql("SELECT session_id,phase FROM workflow_session_claims"))
    need(claims == {"run": "released", "child": "released", "grand": "released", "other": "active"}, f"claims {claims}")
    need(store.sql("SELECT * FROM workflow_attempt_proofs ORDER BY session_id") == proofs, "attempt proofs changed")
    need(store.sql("SELECT consumed,payload_json FROM work_handover_requests") == [(1, '{"cancelled":true}')], "request")
    need(store.sql("SELECT terminal_at IS NOT NULL,outcome FROM workflow_inbound_receipt_state") == [(1, "no_effect")], "receipt")
    need((store.header("other"), store.sql("SELECT * FROM work_tasks WHERE id='t-other'")) == other, "unrelated rows changed")


def main():
    global BASE
    BASE = Path(sys.argv[1])
    BASE.mkdir(mode=0o700)
    BASE = BASE.resolve()
    check_store_seed()
    for binary in map(Path, sys.argv[2:]):
        root = BASE
        BASE = root / binary.name
        BASE.mkdir(mode=0o700)
        for check in (check_grammar, check_config, check_stores, check_unsafe, check_selection, check_blocked,
                      check_ownership, check_records):
            check(binary.resolve())
        BASE = root
        print(f"task reconcile process checks passed: {binary.name}")


if __name__ == "__main__":
    main()
