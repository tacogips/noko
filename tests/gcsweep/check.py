#!/usr/bin/env python3
"""Real `noko gc` processes over synthetic private trees.

usage: check.py WORK NOKO...

Every HOME, XDG base and working directory lives below WORK, which this script
creates and which must not exist. Each executable is checked against the same
independent expectations. A run without `--yes`, or with `--dry-run`, must leave
the whole tree unchanged. A run with `--yes` may remove only what the scenario
lists.
"""
import datetime
import json
import os
from pathlib import Path
import sqlite3
import subprocess
import sys
import time

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "scripts"))
import noko_children  # noqa: E402

# What the parent gate left this run for all of its children.
BUDGET = noko_children.Budget(float(os.environ.get(noko_children.BUDGET_VARIABLE, noko_children.CLI_BUDGET)))

DAY = 86_400
CANARY = "SYNTHETIC-GC-CANARY"
TOP_KEYS = ["dryRun", "dry_run", "logs", "messages", "removed", "results", "skipped", "targets",
            "trigger", "would_delete"]
DATABASE = ".noko/nokoapp/sessions/runtime-message-log.sqlite"


def directory(path):
    missing = []
    probe = path
    while not probe.exists():
        missing.append(probe)
        probe = probe.parent
    for part in reversed(missing):
        part.mkdir(mode=0o700)
        part.chmod(0o700)


def put(path, size=0, days=0.0, data=None):
    directory(path.parent)
    path.write_bytes(data if data is not None else b"x" * size)
    path.chmod(0o600)
    age(path, days)


def age(path, days):
    stamp = time.time() - days * DAY
    os.utime(path, (stamp, stamp), follow_symlinks=False)


def snapshot(root):
    out = []
    for base, dirs, files in os.walk(root):
        for name in dirs + files:
            path = os.path.join(base, name)
            st = os.lstat(path)
            if os.path.islink(path):
                body = os.readlink(path)
            elif os.path.isfile(path):
                body = Path(path).read_bytes()
            else:
                body = None
            out.append((path, st.st_ino, st.st_mode, st.st_size, st.st_mtime_ns, st.st_ctime_ns, body))
    return sorted(out, key=lambda row: row[0])


class Fixture:
    def __init__(self, work, binary):
        directory(work)
        self.work, self.binary = work, binary
        self.home = work / "home"
        self.project = self.home / "work" / "project with space"
        directory(self.project)
        self.app = self.home / ".noko" / "nokoapp"

    def command(self, args, env=None):
        environment = {"HOME": str(self.home), "CANARY": CANARY}
        environment.update(env or {})
        return [str(self.binary), "gc", *args], environment

    def run(self, *args, env=None, cwd=None, unchanged=True, message="tree changed"):
        argv, environment = self.command(args, env)
        before = snapshot(self.work)
        p = noko_children.bounded(argv, BUDGET, env=environment, cwd=cwd or self.project)
        if unchanged:
            assert snapshot(self.work) == before, f"{message}: {args}"
        assert CANARY.encode() not in p.stdout + p.stderr, f"environment leaked by {args}"
        return p

    def parse(self, p, args, code, warnings):
        stderr = "".join(f"noko: error: gc: {w}\n" for w in warnings).encode()
        assert p.returncode == code and p.stderr == stderr, (args, p.returncode, p.stderr, p.stdout)
        assert p.stdout.endswith(b"\n") and p.stdout.count(b"\n") == 1, p.stdout
        value = json.loads(p.stdout)
        assert list(value) == TOP_KEYS, list(value)
        assert value["trigger"] == "manual" and value["removed"] == [] and value["would_delete"] == []
        return value

    def report(self, *args, code=0, warnings=(), **kw):
        """The default and `--dry-run` give one report and change nothing."""
        outputs = []
        for extra in (["--dry-run"], []):
            p = self.run(*args, *extra, message="C1 report changed the tree", **kw)
            value = self.parse(p, args, code, warnings)
            outputs.append(p.stdout)
        assert outputs[0] == outputs[1], ("--dry-run differs from the default", outputs)
        assert value["dry_run"] is True and value["dryRun"] is True
        assert value["logs"]["removed"] == 0
        assert value["results"]["deletedFamilies"] == 0 and value["messages"]["deletedFamilies"] == 0
        for target in value["targets"]:
            assert target["generated"] == {"removedBytes": 0, "removedEntryCount": 0}
            assert target["reclamation"] == []
            for name in ("results", "messages", "logs"):
                category = target[name]
                assert category["removedCount"] == 0 and category["removedBytes"] == 0, (name, category)
        return value

    def apply(self, *args, code=0, warnings=(), unchanged=False, **kw):
        p = self.run(*args, "--yes", unchanged=unchanged, **kw)
        value = self.parse(p, args, code, warnings)
        if "configurationUnsupported" not in warnings:
            assert value["dry_run"] is False and value["dryRun"] is False
        return value


def kinds(value):
    return [t["kind"] for t in value["targets"]]


def usage_and_help(f):
    for flag in ("--help", "-h"):
        p = f.run(flag, env={"HOME": "relative"})
        assert p.returncode == 0 and p.stderr == b"" and p.stdout.startswith(b"Usage: noko gc "), p
    bad = [["sweep"], ["--unknown"], ["--scope"], ["--scope="], ["--scope", "both"], ["--output", "yaml"],
           ["--session-store", ""], ["--session-store=x", "--scope", "all"], ["--working-dir", "--dry-run"],
           ["--dry-run=1"], ["--yes=1"]]
    for category in ("results", "messages", "logs"):
        for suffix, top in (("max-age-days", 36_500), ("max-total-bytes", 2 ** 50)):
            for value in ("0", str(top + 1), "-1", "+1", "1.5", "bad"):
                bad.append([f"--{category}-{suffix}", value])
    for args in bad:
        p = f.run(*args)
        assert p.returncode == 2 and p.stdout == b"" and p.stderr.startswith(b"noko: error: gc: "), (args, p)
        assert len(p.stderr) < 600, p.stderr
    for category in ("results", "messages", "logs"):
        for suffix, top in (("max-age-days", 36_500), ("max-total-bytes", 2 ** 50)):
            for value in ("1", str(top)):
                assert f.run(f"--{category}-{suffix}={value}").returncode == 0
    # The last value of a repeated option wins.
    assert f.run("--scope", "both", "--scope", "user").returncode == 0
    for env in ({"HOME": "relative"}, {"XDG_CONFIG_HOME": "relative"}, {"NOKO_GC_RETENTION_DAYS": "3"},
                {"NOKO_RETENTION": "{"}, {"NOKO_RETENTION": '{"results":{"maxAgeDays":0}}'},
                {"NOKO_RETENTION_AUTOMATIC": "yes"}):
        p = f.run("--scope", "user", env=env)
        assert p.returncode == 2 and p.stdout == b"", (env, p)
    # A prefix lookalike of the current directory is outside it.
    outside = f.project.parent / (f.project.name + " other")
    directory(outside)
    for escape in (str(outside), ".."):
        p = f.run("--working-dir", escape)
        assert p.returncode == 2 and p.stdout == b"", (escape, p)


def neighbors(f):
    help_text = noko_children.bounded([str(f.binary), "--help"], BUDGET, env={"HOME": str(f.home)})
    assert help_text.returncode == 0 and b"noko gc" not in help_text.stdout, help_text
    doctor = noko_children.bounded([str(f.binary), "doctor", "storage", "--help"], BUDGET,
                                   env={"HOME": str(f.home)})
    assert doctor.returncode == 0 and b"doctor storage" in doctor.stdout, doctor


def check(work, binary):
    f = Fixture(work / "base", binary)
    usage_and_help(f)
    neighbors(f)

    # No target keeps the scope default policy and ignores a conflicting override.
    value = f.report()
    assert value["targets"] == [] and value["skipped"] == []
    assert value["results"] == {"beforeBytes": 0, "capAchieved": True, "deletedFamilies": 0,
                                "protectedFamilies": 0, "remainingBytes": 0, "selectedFamilies": 0,
                                "state": "active"}
    assert value["messages"]["state"] == "followsResults"
    value = f.report("--results-max-age-days", "1", env={"NOKO_RETENTION": '{"results":{"keepForever":true}}'})
    assert value["results"]["state"] == "keepForever"

    # Store table with an absent database.
    directory(f.app)
    value = f.report("--scope", "user")
    target = value["targets"][0]
    assert target["kind"] == "user" and target["root"] == str(f.home / ".noko")
    assert target["status"] == "completed" and target["warnings"] == []
    assert target["orphanLocks"] == {"removedCount": 0, "selectedCount": 0, "skippedBusy": 0}
    assert target["results"]["policy"] == {"maxAgeDays": 30} and "policy" not in target["messages"]
    assert target["results"]["policySource"] == "default" and "capAchieved" not in target["results"]
    applied = f.apply("--scope", "user", unchanged=True)["targets"][0]
    assert applied["reclamation"] == [{
        "action": "none", "autoVacuum": "unknown", "database": str(f.home / DATABASE),
        "fileBytesAfter": 0, "fileBytesBefore": 0, "reclaimedBytes": 0, "reusableFreeBytes": 0}]

    # A present database is never opened and fails only a pruning run.
    put(f.home / DATABASE, data=b"not a database")
    value = f.report("--scope", "user", code=1, warnings=["sessionStoreUnsupported"])
    target = value["targets"][0]
    assert target["status"] == "failed" and "orphanLocks" not in target and target["reclamation"] == []
    assert value["results"]["capAchieved"] is False and value["messages"]["capAchieved"] is False
    keep = {"NOKO_RETENTION": '{"results":{"keepForever":true}}'}
    value = f.report("--scope", "user", env=keep)
    assert value["targets"][0]["status"] == "completed" and "orphanLocks" not in value["targets"][0]

    # Both configuration locations leave the binding unresolved, and XDG wins.
    (f.home / DATABASE).unlink()
    put(f.home / ".config/noko/config.toml", data=b"[paths]\nunknown = 1\n")
    f.report("--scope", "user", code=1, warnings=["configurationUnsupported"])
    f.report("--scope", "user", env=keep)
    xdg = f.work / "xdg"
    directory(xdg)
    value = f.report("--scope", "user", env={"XDG_CONFIG_HOME": str(xdg)})
    assert value["targets"][0]["status"] == "completed"
    put(xdg / "noko/config.toml", data=b"[paths]\nunknown = 1\n")
    (f.home / ".config/noko/config.toml").unlink()
    f.report("--scope", "user", env={"XDG_CONFIG_HOME": str(xdg)}, code=1, warnings=["configurationUnsupported"])

    # One shared store, owned by the first selected target.
    put(f.home / DATABASE)
    directory(f.project / ".noko")
    value = f.report("--scope", "all", code=1, warnings=["sessionStoreUnsupported"])
    assert kinds(value) == ["user", "project"]
    other = value["targets"][1]
    assert other["status"] == "completed" and "policy" not in other["results"] and other["reclamation"] == []
    value = f.report("--scope", "project", code=1, warnings=["sessionStoreUnsupported"])
    assert kinds(value) == ["project"]
    assert kinds(f.report("--scope", "user", code=1, warnings=["sessionStoreUnsupported"])) == ["user"]
    (f.home / DATABASE).unlink()
    assert kinds(f.report("--working-dir", ".")) == ["user", "project"]

    # An independent messages policy alone requests pruning of the shared store.
    put(f.home / DATABASE)
    value = f.report("--scope", "user", "--messages-max-age-days", "1", env=keep, code=1,
                   warnings=["sessionStoreUnsupported"])
    assert value["results"]["state"] == "keepForever" and value["messages"]["state"] == "active"
    (f.home / DATABASE).unlink()

    # A link on the way to the database leaves its absence unestablished.
    sessions = (f.home / DATABASE).parent
    sessions.rmdir()
    os.symlink(f.work / "nowhere", sessions)
    f.report("--scope", "user", code=1, warnings=["sessionStoreUnsupported"])
    sessions.unlink()

    # A linked runtime configuration entry is never followed and leaves the binding unresolved.
    linked = f.home / ".config/noko/config.toml"
    os.symlink("missing", linked)
    f.report("--scope", "user", code=1, warnings=["configurationUnsupported"])
    linked.unlink()

    # Different user and project policies, and flag replacement precedence.
    put(f.home / ".noko/config.json", data=b'{"retention":{"logs":{"maxAgeDays":7}},"other":1}')
    put(f.project / ".noko/config.json", data=b'{"retention":{"logs":{"maxTotalBytes":500}}}')
    value = f.report()
    user, project = value["targets"]
    assert user["logs"]["policy"] == {"maxAgeDays": 7} and project["logs"]["policy"] == {"maxTotalBytes": 500}
    assert value["logs"]["state"] == "active"
    value = f.report("--logs-max-age-days", "9")
    user, project = value["targets"]
    assert user["logs"]["policy"] == {"maxAgeDays": 9}
    assert project["logs"]["policy"] == {"maxAgeDays": 9, "maxTotalBytes": 500}
    assert project["logs"]["policySource"] == "override"
    put(f.project / ".noko/config.json", data=b'{"gc":{}}')
    p = f.run("--scope", "user")
    assert p.returncode == 2 and p.stdout == b"", p
    (f.project / ".noko/config.json").unlink()
    (f.home / ".noko/config.json").unlink()


def check_logs(work, binary):
    f = Fixture(work / "logs", binary)
    user, project = f.app / "logs", f.project / ".noko" / "logs"
    for root, names in ((user, ("b", "a")), (project, ("z", "y"))):
        put(root / names[0], 60, days=40)
        put(root / names[1], 60, days=40)
    value = f.report("--logs-max-total-bytes", "100")
    assert kinds(value) == ["user", "project"]
    for target in value["targets"]:
        logs = target["logs"]
        assert logs["beforeBytes"] == 120 and logs["remainingBytes"] == 0, logs
        assert logs["capAchieved"] is True and target["status"] == "completed"
        assert logs["selectedCount"] == 2 and logs["selectedBytes"] == 120 and logs["protected"] == {}, logs
    assert value["logs"] == {"beforeBytes": 240, "capAchieved": True, "remainingBytes": 0, "removed": 0,
                             "selected": 4, "state": "active"}

    put(user / ".hidden", 9, days=40)
    put(user / "new", 11, days=1 - 0.01)
    put(user / "past-grace", 13, days=1.01)
    directory(user / "dir")
    os.symlink("a", user / "link")
    value = f.report("--scope", "user", "--logs-max-age-days", "1")
    logs = value["targets"][0]["logs"]
    assert logs["beforeBytes"] == 144, logs
    assert logs["protected"] == {"hidden": 1, "notRegularFile": 1, "symlink": 1, "withinGraceWindow": 1}, logs
    # a, b and past-grace; new is inside the grace window.
    assert logs["selectedCount"] == 3 and logs["selectedBytes"] == 133 and logs["remainingBytes"] == 11, logs
    assert "capAchieved" not in logs
    value = f.report("--scope", "user", "--logs-max-total-bytes", "144")
    assert value["targets"][0]["logs"]["capAchieved"] is True and value["logs"]["capAchieved"] is True

    user.chmod(0o755)
    value = f.report("--scope", "all", code=1, warnings=["logsUnavailable"])
    logs = value["targets"][0]["logs"]
    assert logs["beforeBytes"] == 0 and "capAchieved" not in logs and value["logs"]["capAchieved"] is False
    assert value["targets"][1]["status"] == "completed", "a failure must not stop other targets"
    user.chmod(0o700)

    text = f.run("--scope", "project", "--output", "text", "--dry-run")
    assert text.returncode == 0 and text.stderr == b"", text
    families = " selectedFamilies=0 deletedFamilies=0 protectedFamilies=0 beforeBytes=0 remainingBytes=0"
    assert text.stdout.decode() == (
        "gc (dry run)\n  removed: 0\n  would delete: 0\n  skipped: 0\n"
        f"  results: state=active{families} capAchieved=true\n"
        f"  messages: state=followsResults{families} capAchieved=true\n"
        "  logs: state=active selected=2 removed=0 beforeBytes=120 remainingBytes=0 capAchieved=true\n"
        f"  target: {f.project / '.noko'}\n"
        "  nothing was deleted; add --yes to delete\n"), text.stdout


def check_generated(work, binary):
    f = Fixture(work / "generated", binary)
    receipts = f.app / "events" / "receipts"
    snapshots = f.app / "workflow-history" / "flow one" / "snapshots"
    put(receipts / "old", 1, days=31)
    put(receipts / "young", 1, days=29)
    put(receipts / "mixed" / "leaf", 1, days=29)
    put(snapshots / "s1" / "leaf", 1, days=45)
    directory(receipts / "linked")
    os.symlink("../old", receipts / "linked" / "link")
    for path in (receipts / "linked" / "link", receipts / "linked", receipts / "mixed", snapshots / "s1"):
        age(path, 45)
    put(f.project / ".noko" / "events" / "receipts" / 'quote"name', 1, days=90)
    value = f.report()
    assert value["skipped"] == ["events/receipts/old", "workflow-history/flow one/snapshots/s1",
                                'events/receipts/quote"name'], value["skipped"]
    assert all(t["status"] == "completed" for t in value["targets"])
    receipts.chmod(0o755)
    value = f.report(code=1, warnings=["generatedUnavailable"])
    assert value["skipped"] == ['events/receipts/quote"name'], value["skipped"]
    receipts.chmod(0o700)


def check_roots(work, binary):
    f = Fixture(work / "roots", binary)
    real = f.work / "elsewhere"
    put(real / "logs" / "a", 5, days=40)
    os.symlink(real, f.project / ".noko")
    value = f.report("--scope", "project", code=1, warnings=["storeRootUnsafe"])
    target = value["targets"][0]
    assert target["status"] == "failed" and target["logs"]["beforeBytes"] == 0 and value["skipped"] == []
    assert value["logs"]["capAchieved"] is False and value["results"]["capAchieved"] is False
    f.apply("--scope", "project", code=1, warnings=["storeRootUnsafe"], unchanged=True)
    (f.project / ".noko").unlink()
    directory(f.project / ".noko")
    (f.project / ".noko").chmod(0o755)
    f.report("--scope", "project", code=1, warnings=["storeRootUnsafe"])
    (f.project / ".noko").chmod(0o700)
    f.report("--scope", "project")
    # A project equal to HOME is not listed twice.
    directory(f.home / ".noko")
    assert kinds(f.report(cwd=f.home)) == ["user"]


# The tables and delete triggers of the Rust store that these scenarios use.
SCHEMA = """
CREATE TABLE workflow_runtime_snapshots (session_id TEXT PRIMARY KEY, root_session_id TEXT NOT NULL, parent_session_id TEXT, header_json TEXT NOT NULL);
CREATE TABLE workflow_runtime_executions (session_id TEXT NOT NULL, ordinal INTEGER NOT NULL, root_session_id TEXT NOT NULL, payload_sha256 TEXT NOT NULL, PRIMARY KEY(session_id,ordinal));
CREATE TABLE workflow_runtime_payloads (root_session_id TEXT NOT NULL, sha256 TEXT NOT NULL, payload BLOB NOT NULL, PRIMARY KEY(root_session_id,sha256));
CREATE TABLE workflow_messages (workflow_execution_id TEXT NOT NULL, payload_json TEXT NOT NULL, artifact_refs_json TEXT NOT NULL, created_at TEXT NOT NULL);
PRAGMA user_version=15;
"""
MESSAGE_BYTES = len('{"m":1}') + len("[]")


def stamp(days):
    at = datetime.datetime.now(datetime.timezone.utc) - datetime.timedelta(days=days)
    return at.strftime("%Y-%m-%dT%H:%M:%SZ")


class Store:
    """`old` with its child `old-c` is expired, `new` is fresh and `run` is running."""

    def __init__(self, database, workflow="wf"):
        self.database = database
        directory(database.parent)
        rows = [("old", "old", None, workflow, "completed", 100), ("old-c", "old", "old", workflow, "completed", 100),
                ("new", "new", None, "wf", "completed", 1), ("run", "run", None, "wf", "running", 100)]
        self.bytes = {}
        with_db = sqlite3.connect(database)
        with_db.executescript(SCHEMA)
        for ordinal, (session, root, parent, name, status, days) in enumerate(rows):
            header = json.dumps({"sessionId": session, "rootSessionId": root, "parentSessionId": parent,
                                 "workflowId": name, "status": status, "updatedAt": stamp(days)},
                                separators=(",", ":"))
            payload = "P" * (ordinal + 3)
            with_db.execute("INSERT INTO workflow_runtime_snapshots VALUES (?,?,?,?)", (session, root, parent, header))
            with_db.execute("INSERT INTO workflow_runtime_executions VALUES (?,1,?,?)", (session, root, session))
            with_db.execute("INSERT INTO workflow_runtime_payloads VALUES (?,?,?)", (root, session, payload.encode()))
            self.bytes[session] = len(header) + len(payload)
        for session in ("old-c", "new"):
            with_db.execute("INSERT INTO workflow_messages VALUES (?,?,?,?)", (session, '{"m":1}', "[]", stamp(1)))
        with_db.commit()
        with_db.close()
        database.chmod(0o600)

    def ids(self, table, column):
        db = sqlite3.connect(self.database)
        try:
            return sorted(row[0] for row in db.execute(f"SELECT {column} FROM {table}"))
        finally:
            db.close()

    def expect(self, deleted):
        kept = ["new", "run"] if deleted else ["new", "old", "old-c", "run"]
        assert self.ids("workflow_runtime_snapshots", "session_id") == kept
        assert self.ids("workflow_runtime_executions", "session_id") == kept
        assert self.ids("workflow_runtime_payloads", "sha256") == kept
        messages = ["new"] if deleted else ["new", "old-c"]
        assert self.ids("workflow_messages", "workflow_execution_id") == messages


def contents(root):
    """Identity and content of every entry; directory times change with their entries."""
    out = {}
    for row in snapshot(root):
        path, ino, mode, size, mtime, _, body = row
        out[path] = (ino, mode, None, None, None) if body is None else (ino, mode, size, mtime, body)
    return out


def populate(f):
    """A store, its artifacts, user and project logs and data gc must never remove."""
    store = Store(f.home / DATABASE)
    logs = [f.app / "logs" / "old.log", f.project / ".noko" / "logs" / "old.log"]
    for log in logs:
        put(log, 17, days=40)
    put(f.app / "logs" / "young.log", 19, days=2)
    artifact = f.app / "artifacts" / "old" / "result"
    put(artifact, 23, days=100)
    put(f.app / "memory" / "notes.sqlite", 29, days=400)
    put(f.app / "runs" / "1" / "record", 31, days=400)
    put(f.app / "events" / "receipts" / "r1", 1, days=400)
    put(f.app / "workflow-history" / "flow" / "snapshots" / "s1" / "leaf", 1, days=400)
    return store, logs, artifact


def check_delete(work, binary):
    f = Fixture(work / "delete", binary)
    store, logs, artifact = populate(f)
    family = store.bytes["old"] + store.bytes["old-c"]
    total = sum(store.bytes.values())

    # C1: the report shows the selection and removes nothing, also with --yes --dry-run.
    value = f.report()
    assert value["results"]["selectedFamilies"] == 1 and value["results"]["protectedFamilies"] == 1
    assert value["results"]["beforeBytes"] == total and value["results"]["remainingBytes"] == total - family
    assert value["logs"]["selected"] == 2
    user = value["targets"][0]
    assert user["results"]["selectedCount"] == 1 and user["results"]["selectedBytes"] == family
    assert user["results"]["protectedFamilies"] == [{"reason": "nonterminalOrConflictingStatus", "rootId": "run"}]
    p = f.run("--yes", "--dry-run", message="C1 report changed the tree")
    assert f.parse(p, ["--yes", "--dry-run"], 0, ()) == value
    store.expect(deleted=False)

    # C2: exactly the selection goes.
    before = contents(f.work)
    value = f.apply()
    assert value["results"]["deletedFamilies"] == 1 and value["results"]["pendingCleanup"] == 0
    assert value["results"]["remainingBytes"] == total - family and value["logs"]["removed"] == 2
    user, project = value["targets"]
    assert user["results"]["removedCount"] == 1 and user["results"]["removedBytes"] == family
    assert user["messages"]["removedCount"] == 1 and user["messages"]["removedBytes"] == MESSAGE_BYTES
    assert user["logs"]["removedCount"] == 1 and project["logs"]["removedBytes"] == 17
    assert project["results"]["removedCount"] == 0 and project["reclamation"] == []
    assert user["reclamation"][0]["action"] == "none" and user["reclamation"][0]["autoVacuum"] == "none"
    store.expect(deleted=True)
    after = contents(f.work)
    sessions = store.database.parent
    removed = {str(path) for path in (*logs, artifact, artifact.parent)}
    assert set(before) - set(after) == removed, set(before) - set(after)
    added = {str(sessions / name) for name in (
        "owner.lock", ".noko", ".noko/session-locks", ".noko/session-locks/old.lock",
        ".noko/session-locks/old-c.lock")}
    assert set(after) - set(before) == added, set(after) - set(before)
    for path in set(before) & set(after):
        if path != str(store.database):
            assert after[path] == before[path], f"changed: {path}"

    # C3: a second run finds nothing to remove.
    before = contents(f.work)
    value = f.apply()
    assert value["results"]["deletedFamilies"] == 0 and value["results"]["selectedFamilies"] == 0
    assert value["logs"]["removed"] == 0
    store.expect(deleted=True)
    after = contents(f.work)
    assert set(after) == set(before)
    for path in set(before):
        if path != str(store.database):
            assert after[path] == before[path], f"changed: {path}"

    text = f.run("--yes", "--output", "text", unchanged=False)
    assert text.returncode == 0 and text.stdout.startswith(b"gc complete\n"), text
    assert b"nothing was deleted" not in text.stdout


def check_flags(work, binary):
    """All four combinations of --yes and --dry-run, and what the guide says first."""
    for index, (flags, deletes) in enumerate((
            ((), False), (("--dry-run",), False), (("--yes",), True), (("--yes", "--dry-run"), False))):
        f = Fixture(work / f"flags-{index}", binary)
        store, logs, artifact = populate(f)
        p = f.run(*flags, "--output", "text", unchanged=not deletes, message="a preview changed the tree")
        assert p.returncode == 0 and p.stderr == b"", (flags, p)
        hint = b"  nothing was deleted; add --yes to delete\n"
        assert (hint in p.stdout) != deletes, (flags, p.stdout)
        assert p.stdout.startswith(b"gc complete\n" if deletes else b"gc (dry run)\n"), (flags, p.stdout)
        store.expect(deleted=deletes)
        assert any(log.exists() for log in logs) != deletes and artifact.exists() != deletes, flags

    guide = noko_children.bounded([str(binary), "help", "gc"], BUDGET, env={"HOME": str(work)})
    text = " ".join(guide.stdout.decode().split())
    assert guide.returncode == 0 and "nothing in any mode" not in text, guide
    for warning in ("cannot be recovered", "`--dry-run` always keeps the run a preview", "Without `--yes` nothing is deleted"):
        assert warning in text, (warning, text)


def check_refusals(work, binary):
    # C4: an invalid runtime configuration or retention policy removes nothing.
    f = Fixture(work / "refusals", binary)
    store, _, _ = populate(f)
    config = f.home / ".config/noko/config.toml"
    put(config, data=b"[paths]\nunknown = 1\n")
    f.apply(code=1, warnings=["configurationUnsupported"], unchanged=True)
    config.unlink()
    put(f.project / ".noko/config.json", data=b'{"retention":{"results":{"maxAgeDays":0}}}')
    p = f.run("--yes")
    assert p.returncode == 2 and p.stdout == b"", p
    store.expect(deleted=False)

    # C5: a workflow the project keeps is protected in the store the user target owns.
    f = Fixture(work / "kept", binary)
    store = Store(f.home / DATABASE, workflow="keep-me")
    put(f.project / ".noko/config.json", data=b'{"retention":{"results":{"keepWorkflowIds":["keep-me"]}}}')
    value = f.apply()
    assert value["results"]["deletedFamilies"] == 0
    assert {"reason": "keptWorkflow", "rootId": "old"} in value["targets"][0]["results"]["protectedFamilies"]
    store.expect(deleted=False)


def check_kept_messages(work, binary):
    """Messages kept forever stay, in the database and in the counts of the very
    apply that deletes their results."""
    f = Fixture(work / "kept-messages", binary)
    store = Store(f.home / DATABASE)
    value = f.apply("--scope", "user", env={"NOKO_RETENTION": '{"messages":{"keepForever":true}}'})
    assert value["results"]["deletedFamilies"] == 1 and value["messages"]["deletedFamilies"] == 0, value
    user = value["targets"][0]
    assert user["results"]["removedCount"] == 1, user["results"]
    assert user["messages"]["removedCount"] == 0 and user["messages"]["removedBytes"] == 0, user["messages"]
    for table, column in (("workflow_runtime_snapshots", "session_id"),
                          ("workflow_runtime_executions", "session_id"),
                          ("workflow_runtime_payloads", "sha256")):
        assert store.ids(table, column) == ["new", "run"], (table, store.ids(table, column))
    assert store.ids("workflow_messages", "workflow_execution_id") == ["new", "old-c"]


def check_binding(work, binary):
    # C6: the configured database and artifact root are used, the default store is not.
    f = Fixture(work / "binding", binary)
    default = Store(f.home / DATABASE)
    other = f.work / "other"
    configured = Store(other / "sessions" / "db.sqlite")
    artifact = other / "artifacts" / "old" / "result"
    put(artifact, 5)
    put(f.home / ".config/noko/config.toml",
        data=f"[paths]\ndatabase = '{configured.database}'\nartifact_root = '{other / 'artifacts'}'\n".encode())
    untouched = default.database.read_bytes()
    value = f.apply("--scope", "user")
    assert value["results"]["deletedFamilies"] == 1 and value["results"]["pendingCleanup"] == 1
    assert value["targets"][0]["skippedArtifacts"] == [
        {"path": str(artifact.parent), "reason": "artifactRootNotBoundToStore", "sessionId": "old"}]
    configured.expect(deleted=True)
    default.expect(deleted=False)
    assert default.database.read_bytes() == untouched and artifact.exists()


def judge_race(results):
    allowed = {"noko: error: gc: sessionStoreBusy", "noko: error: gc: logsUnavailable"}
    deleted = 0
    for code, out, err in results:
        lines = set(err.decode().splitlines())
        assert lines <= allowed and code == (1 if lines else 0), (code, err, out)
        deleted += json.loads(out)["results"]["deletedFamilies"]
    assert deleted == 1, deleted


def check_children():
    """The race accepts exactly one deletion, from stand-ins for noko."""
    noko_children.require_gate_controls()

    def child(source):
        return lambda: subprocess.Popen([sys.executable, "-I", "-c", source], stdin=subprocess.DEVNULL,
                                        stdout=subprocess.PIPE, stderr=subprocess.PIPE)

    good = 'import json; print(json.dumps({"results": {"deletedFamilies": 1}}))'
    for first, failure in (("print('not json')", ValueError), ("raise SystemExit(3)", AssertionError)):
        results = noko_children.run_together([child(first), child(good)], BUDGET)
        try:
            judge_race(results)
        except failure:
            continue
        raise AssertionError(f"the race accepted {first!r}")


def check_concurrent(work, binary):
    # C7: two deleting runs remove each family and log once.
    f = Fixture(work / "concurrent", binary)
    store, logs, artifact = populate(f)
    argv, environment = f.command(["--yes"])

    def spawn():
        return subprocess.Popen(argv, env=environment, cwd=f.project, stdin=subprocess.DEVNULL,
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE)

    judge_race(noko_children.run_together([spawn, spawn], BUDGET))
    store.expect(deleted=True)
    assert not any(log.exists() for log in logs) and not artifact.parent.exists()


def check_retention_report(work, binary):
    f = Fixture(work / "retention-report", binary)
    put(f.home / ".noko/config.json",
        data=b'{"retention":{"results":{"maxAgeDays":1},"messages":{"maxAgeDays":1}}}')
    put(f.project / ".noko/config.json",
        data=b'{"retention":{"results":{"keepForever":true},"messages":{}}}')

    database = f.home / DATABASE
    states = {"results": "keepForever", "messages": "followsResults"}
    zero = {"beforeBytes": 0, "deletedFamilies": 0, "protectedFamilies": 0,
            "remainingBytes": 0, "selectedFamilies": 0, "capAchieved": True}
    examined = {"changedDuringAdmission": 0, "executionLocked": 0,
                "pendingCleanup": 0, "workLimitReached": False}
    counts = " selectedFamilies=0 deletedFamilies=0 protectedFamilies=0 beforeBytes=0 remainingBytes=0"
    expected_lines = [f"  {name}: state={state}{counts} capAchieved=true" for name, state in states.items()]

    for admitted in (False, True):
        if admitted:
            directory(database.parent)
            db = sqlite3.connect(database)
            try:
                db.executescript(SCHEMA)
                db.commit()
            finally:
                db.close()
            database.chmod(0o600)

        value = f.report("--scope", "all")
        assert kinds(value) == ["user", "project"]
        assert value["skipped"] == [] and value["logs"]["selected"] == 0
        user, project = value["targets"]
        assert "orphanLocks" not in project
        assert project["results"]["state"] == "keepForever"
        assert project["messages"]["state"] == "notConfigured"
        for target in (user, project):
            assert target["status"] == "completed" and target["warnings"] == []
            for name in ("results", "messages", "logs"):
                assert target[name]["selectedCount"] == 0 and target[name]["selectedBytes"] == 0
        for name, state in states.items():
            expected = dict(zero, state=state)
            if admitted:
                expected.update(examined)
            assert value[name] == expected, (admitted, name, value[name])
            assert user[name]["state"] == "active"
            assert "policy" not in project[name] and "capAchieved" not in project[name]
            assert "capAchieved" not in user[name]
            if admitted or name == "results":
                assert user[name]["policy"] == {"maxAgeDays": 1}
            else:
                assert "policy" not in user[name]

        p = f.run("--scope", "all", "--output", "text", "--dry-run")
        assert p.returncode == 0 and p.stderr == b"", p
        lines = p.stdout.decode().splitlines()
        assert lines[0] == "gc (dry run)" and lines[4:6] == expected_lines, p.stdout

    value = f.report("--scope", "user")
    assert kinds(value) == ["user"] and value["targets"][0]["status"] == "completed"
    for name in states:
        assert value[name] == dict(zero, state="active", **examined), (name, value[name])


def main(argv):
    work = Path(argv[0]).resolve()
    directory(work)
    check_children()
    for index, binary in enumerate(argv[1:]):
        base = work / str(index)
        directory(base)
        # The deletion scenario is first: its report is control C1.
        for scenario in (check_delete, check, check_logs, check_generated, check_roots, check_flags,
                         check_refusals, check_kept_messages, check_binding, check_concurrent,
                         check_retention_report):
            scenario(base, Path(binary).resolve())
    print(f"gcsweep cli ok: {len(argv) - 1} executables")


if __name__ == "__main__":
    main(sys.argv[1:])
