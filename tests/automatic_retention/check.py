#!/usr/bin/env python3
"""Offline run-end retention through the public CLI, using a private TMPDIR.

python3 -B tests/automatic_retention/check.py /absolute/path/to/noko-driver

The supplied binary is built with GC_AUTOMATIC_DRIVER, GCDELETE_FAULTS and
RUNHOST_DRIVER enabled. Every finish runs in a fresh process. The test owns all
SQLite rows, artifacts, config, cwd, subprocesses and the fixture clock.
"""
from contextlib import ExitStack, closing, contextmanager
import fcntl
import json
import os
from pathlib import Path
import select
import signal
import sqlite3
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "tests"))
from gcsweep import check as gc  # noqa: E402

SINK = b"retention fixture\n"


def literal(typed=False):
    return {
        "format": "noko-plan-1" if typed else "noko-local-v1", "id": "retain",
        "entryStepId": "start", "nodes": [{"id": "seed", "kind": "literal", "text": SINK.decode().strip()}],
        "steps": [{"id": "start", "nodeId": "seed"}], "transitions": [],
    }


def agent_plan(question=False):
    plan = literal()
    plan["nodes"].append({"id": "ag", "kind": "agent"})
    plan["steps"].append({"id": "turn", "nodeId": "ag"})
    target = {"kind": "local", "toStepId": "turn"}
    if question:
        plan["nodes"].append({"id": "cp", "kind": "pass"})
        plan["steps"].append({"id": "end", "nodeId": "cp"})
        target = {"kind": "fanout", "targetStepId": "turn", "joinStepId": "end", "fanoutDecl": {
            "items": ["left", "right"], "concurrency": 1,
            "question": {"item": 1, "prompt": "Publish result?", "response": "boolean"},
        }}
    plan["transitions"].append({"fromStepId": "start", "target": target})
    return plan


def failure_plan():
    plan = literal()
    plan["nodes"].append({"id": "reject", "kind": "fail"})
    plan["steps"].append({"id": "fail", "nodeId": "reject"})
    plan["transitions"].append({"fromStepId": "start", "target": {"kind": "local", "toStepId": "fail"}})
    return plan


class Case(gc.Fixture):
    def __init__(self, work, binary, minutes=1):
        super().__init__(work, binary)
        self.store = gc.Store(self.home / gc.DATABASE)
        self.clock = int(time.time())
        self.runs = self.work / "runs"
        self.tmp = self.work / "tmp"
        self.xdg = self.work / "xdg"
        self.agent = self.work / "fixture-agent"
        for path in (self.runs, self.tmp, self.xdg, self.agent):
            gc.directory(path)
        self.file = self.source("literal.json", literal())
        self.config = self.home / ".noko/config.json"
        self.policy = {"automatic": True, "minIntervalMinutes": minutes}
        self.write_policy()
        self.launcher = self.work / "claude-fixture"
        gc.put(self.launcher, data=(f"#!{sys.executable}\n" +
                                    (ROOT / "odin/flowrun/tests/claude_fixture.py").read_text()).encode())
        self.launcher.chmod(0o700)
        self.agent_rule("reply")

    def write_policy(self):
        gc.put(self.config, data=json.dumps({"retention": self.policy}).encode())

    def source(self, name, plan):
        path = self.project / name
        gc.put(path, data=json.dumps(plan).encode())
        return path

    def agent_rule(self, action, **fields):
        gc.put(self.agent / "script.json", data=json.dumps(
            {"rules": [], "default": {"action": action, "text": "offline", **fields}}).encode())

    def grant(self):
        return ("--authorize-launch", "--claude", self.launcher, "--home", self.agent,
                "--workdir", self.project)

    def environment(self, seconds=None, extra=None):
        env = {"HOME": str(self.home), "PATH": "/usr/bin:/bin", "XDG_CONFIG_HOME": str(self.xdg),
               "NOKO_TEST_GC_SECONDS": str(self.clock if seconds is None else seconds),
               **{key: str(self.tmp) for key in ("TMPDIR", "TMP", "TEMP")}, "OTEL_SDK_DISABLED": "true"}
        env.update(extra or {})
        return env

    def invoke(self, *args, seconds=None, extra=None, cwd=None, code=0, pass_fds=()):
        def spawn():
            return self.spawn(args, extra, pass_fds, seconds=seconds, cwd=cwd)

        status, out, err = gc.noko_children.run_together([spawn], gc.BUDGET)[0]
        r = subprocess.CompletedProcess(args, status, out, err)
        assert r.returncode == code, (args, r.returncode, r.stdout, r.stderr)
        return r

    def spawn(self, args, extra=None, pass_fds=(), *, seconds=None, cwd=None):
        argv = [str(self.binary), *map(str, args)]
        return subprocess.Popen(argv, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                stderr=subprocess.PIPE, pass_fds=pass_fds, cwd=cwd or self.project,
                                env=self.environment(seconds, extra))

    @contextmanager
    def catalog_descriptors(self):
        # Registration owns creation of the default catalog. For an explicit
        # durable start, lend its existing directory descriptors to one child.
        with ExitStack() as stack:
            binding = {}
            fds = []
            for role in ("config", "store"):
                path = self.app / "catalog" / role
                fd = os.open(path, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC)
                stack.callback(os.close, fd)
                binding[f"NOKO_CATALOG_{role.upper()}_FD"] = str(fd)
                fds.append(fd)
            yield binding, tuple(fds)

    def arm(self, scope="user", *args, **kw):
        result = self.invoke("gc", "--scope", scope, "--arm-automatic", "--yes", *args, **kw)
        assert not result.stderr, result
        return json.loads(result.stdout)

    def disarm(self, scope="user", *args):
        return json.loads(self.invoke("gc", "--scope", scope, "--disarm-automatic", *args).stdout)

    def finish(self, *args, **kw):
        r = self.invoke("workflow", "run", *(args or (self.file,)), **kw)
        assert r.stdout == SINK, r
        return r.stderr

    def base(self, rid):
        return ("--store", self.runs, "--run-id", rid)

    def durable(self, rid, file=None, *args, code=0, **kw):
        return self.invoke("workflow", "run", *self.base(rid), *args, file or self.file, code=code, **kw)

    def insert(self, sid, *, parent=None, family=None, workflow="wf"):
        family = family or sid
        record = json.dumps({"sessionId": sid, "rootSessionId": family, "parentSessionId": parent,
                             "workflowId": workflow, "status": "completed", "updatedAt": gc.stamp(100)})
        with closing(sqlite3.connect(self.store.database)) as db, db:
            db.execute("INSERT INTO workflow_runtime_snapshots VALUES (?,?,?,?)", (sid, family, parent, record))
            db.execute("INSERT INTO workflow_runtime_executions VALUES (?,1,?,?)", (sid, family, sid))
            db.execute("INSERT INTO workflow_runtime_payloads VALUES (?,?,?)", (family, sid, sid.encode()))

    def ids(self):
        return set(self.store.ids("workflow_runtime_snapshots", "session_id"))

    def state(self):
        return next(self.store.database.parent.glob(".noko/retention-*.state"))

    def pending(self):
        with closing(sqlite3.connect(self.store.database)) as db:
            return db.execute("SELECT session_id, cleanup_pending FROM session_retention_tombstones "
                              "ORDER BY session_id").fetchall()


def emitted(stderr, scope="user", reason=b"done", attempts=1):
    line = (b"noko: automatic retention: " + scope.encode() + b" " + reason +
            b" attempted=" + str(attempts).encode() + b" ")
    assert line in stderr, stderr


def trigger_and_policy(root, binary):
    c = Case(root / "trigger", binary)
    before = gc.snapshot(c.work)
    assert c.finish() == b""
    assert gc.snapshot(c.work) == before
    for flags in (("--arm-automatic", "--yes"), ("--scope", "all", "--arm-automatic", "--yes"),
                  ("--scope", "user", "--arm-automatic"), ("--scope", "user", "--disarm-automatic", "--yes"),
                  ("--scope", "user", "--arm-automatic", "--disarm-automatic", "--yes"),
                  ("--scope", "user", "--logs-max-age-days", "5", "--arm-automatic", "--yes"),
                  ("--scope", "project", "--working-dir", ".", "--arm-automatic", "--yes")):
        assert c.invoke("gc", *flags, code=2).stdout == b""
    preview = c.arm("user", "--dry-run")
    assert preview["dryRun"] and not preview["consentMatches"] and gc.snapshot(c.work) == before
    arm = c.arm()
    assert arm["enabled"] and arm["minIntervalMinutes"] == 1 and arm["consentMatches"]
    assert arm["database"] == str(c.store.database)
    c.store.expect(deleted=False)
    original = c.state().read_bytes()
    assert c.disarm("user", "--dry-run")["consentMatches"] and c.state().read_bytes() == original

    disabled = {"NOKO_RETENTION_AUTOMATIC": "false"}
    emitted(c.finish(extra=disabled), reason=b"disabled", attempts=0)
    assert c.state().read_bytes() == original
    c.policy["automatic"] = False
    c.write_policy()
    emitted(c.finish(extra={"NOKO_RETENTION_AUTOMATIC": "1"}), reason=b"disabled", attempts=0)
    c.policy["automatic"] = True
    c.write_policy()
    narrow = {"NOKO_RETENTION": '{"results":{"maxAgeDays":90}}'}
    for bad in ({"NOKO_RETENTION": '{"results":{"maxAgeDays":1}}'},
                {"NOKO_RETENTION": '{"minIntervalMinutes":10081}'},
                {"NOKO_RETENTION": '{"minIntervalMinutes":0}'},
                {"NOKO_RETENTION_AUTOMATIC": "sometimes"}, {"NOKO_GC_RETENTION_DAYS": "30"}):
        emitted(c.finish(extra=bad), reason=b"invalid_policy", attempts=0)
        c.store.expect(deleted=False)
    extra_config = c.project / ".noko/config.json"
    gc.put(extra_config, data=b'{"retention":{"results":{"maxAgeDays":0}}}')
    emitted(c.finish(), reason=b"invalid_policy", attempts=0)
    extra_config.unlink()
    alias = c.work / "config-alias"
    os.link(c.config, alias)
    emitted(c.finish(), reason=b"invalid_policy", attempts=0)
    c.store.expect(deleted=False)
    alias.unlink()
    runtime = c.xdg / "noko/config.toml"
    gc.put(runtime, data=b"[paths]\nunknown = 1\n")
    emitted(c.finish(), reason=b"invalid_policy", attempts=0)
    c.store.expect(deleted=False)
    runtime.unlink()

    emitted(c.finish(extra=narrow))
    c.store.expect(deleted=True)
    c.insert("late")
    first = c.state().read_bytes()
    emitted(c.finish(seconds=c.clock - 1), reason=b"invalid_clock", attempts=0)
    emitted(c.finish(seconds=c.clock + 59), reason=b"early", attempts=0)
    assert c.state().read_bytes() == first and "late" in c.ids()
    emitted(c.finish(seconds=c.clock + 60))
    assert "late" not in c.ids()
    c.insert("later")
    c.policy["results"] = {"maxAgeDays": 40}
    c.write_policy()
    emitted(c.finish(seconds=c.clock + 120), reason=b"consent_mismatch", attempts=0)
    assert "later" in c.ids()
    assert c.arm()["consentMatches"]
    emitted(c.finish(seconds=c.clock + 119), reason=b"early", attempts=0)
    emitted(c.finish(seconds=c.clock + 120))
    assert "later" not in c.ids()

    c.insert("last")
    gc.put(c.config, data=b"invalid config")
    assert not c.disarm()["consentMatches"]
    c.write_policy()
    assert c.finish(seconds=c.clock + 179) == b"" and "last" in c.ids()
    assert c.arm()["consentMatches"]
    emitted(c.finish(seconds=c.clock + 179), reason=b"early", attempts=0)
    emitted(c.finish(seconds=c.clock + 180))
    assert "last" not in c.ids()
    gc.put(runtime, data=b"[paths]\nunknown = 1\n")
    assert not c.disarm()["consentMatches"]
    assert c.finish(seconds=c.clock + 240) == b""
    runtime.unlink()

    manual = Case(root / "unarmed-manual", binary)
    manual.invoke("gc", "--scope", "user", "--yes")
    manual.store.expect(deleted=True)
    manual.insert("after-manual")
    assert manual.finish() == b"" and "after-manual" in manual.ids()

    longest = Case(root / "maximum", binary, minutes=10080)
    longest.arm()
    emitted(longest.finish())
    longest.insert("second")
    emitted(longest.finish(seconds=longest.clock + 604799), reason=b"early", attempts=0)
    assert "second" in longest.ids()
    emitted(longest.finish(seconds=longest.clock + 604800))
    assert "second" not in longest.ids()


def ownership_and_protections(root, binary):
    c = Case(root / "protections", binary)
    c.policy["messages"] = {"keepForever": True}
    c.write_policy()
    c.arm()
    c.arm("project")
    paths = [c.app / "logs/expired.log", c.project / ".noko/logs/expired.log"]
    for path in paths:
        gc.put(path, data=b"expired", days=100)
    armed = gc.snapshot(c.work)
    stderr = c.finish(extra={"NOKO_RETENTION_AUTOMATIC": "false"})
    emitted(stderr, reason=b"disabled", attempts=0)
    emitted(stderr, "project", reason=b"disabled", attempts=0)
    assert gc.snapshot(c.work) == armed
    # The first target retains store custody, even when the user lock is busy.
    lock = c.state().with_suffix(".lock")
    with lock.open("rb") as held:
        fcntl.flock(held, fcntl.LOCK_EX | fcntl.LOCK_NB)
        stderr = c.finish()
        emitted(stderr, reason=b"busy", attempts=0)
        emitted(stderr, "project")
        assert c.invoke("gc", "--scope", "user", "--disarm-automatic", code=1).stdout == b""
        assert paths[0].read_bytes() == b"expired" and not paths[1].exists()
        c.store.expect(deleted=False)

    for name in ("busy", "handover", "work", "pin", "baseline", "kept", "linked", "claim"):
        c.insert(name)
    c.insert("busy-child", parent="busy", family="busy")
    c.insert("pin-child", parent="pin", family="pin")
    with closing(sqlite3.connect(c.store.database)) as db, db:
        db.executescript("""
        CREATE TABLE work_cancellations (session_id TEXT, pending_handover INTEGER);
        CREATE TABLE work_tasks (id TEXT PRIMARY KEY, state TEXT);
        CREATE TABLE work_attempts (session_id TEXT PRIMARY KEY, task_id TEXT, state TEXT);
        CREATE TABLE definition_pins (session_id TEXT, version_id INTEGER);
        CREATE TABLE workflow_loop_baselines (workflow_id TEXT PRIMARY KEY, session_id TEXT);
        CREATE TABLE workflow_nested_invocations (invocation_key TEXT, parent_session_id TEXT, child_session_id TEXT);
        CREATE TABLE workflow_nested_invocation_refs (invocation_key TEXT, root_session_id TEXT, payload_sha256 TEXT);
        CREATE TABLE workflow_session_claims (session_id TEXT, phase TEXT);
        INSERT INTO work_cancellations VALUES ('handover', 1);
        INSERT INTO work_tasks VALUES ('task', 'running');
        INSERT INTO work_attempts VALUES ('work', 'task', 'terminal');
        INSERT INTO definition_pins VALUES ('pin-child', 1);
        INSERT INTO workflow_loop_baselines VALUES ('wf', 'baseline');
        INSERT INTO workflow_nested_invocations VALUES ('rerun-edge', 'linked', 'new');
        INSERT INTO workflow_nested_invocation_refs VALUES ('rerun-edge', 'linked', 'linked');
        INSERT INTO workflow_session_claims VALUES ('claim', 'active');
        """)
        db.execute("UPDATE workflow_runtime_snapshots SET header_json=json_set(header_json,'$.workflowId','keep-me') "
                   "WHERE session_id='kept'")
    gc.put(c.project / ".noko/config.json", data=b'{"retention":{"results":{"keepWorkflowIds":["keep-me"]}}}')
    artifact = c.app / "artifacts/old/result"
    foreign = c.app / "artifacts/old-c/result"
    gc.put(artifact, data=b"old-owned")
    gc.put(foreign, data=b"old-foreign")
    gc.put(foreign.parent / ".noko-artifact-owner.json", data=json.dumps(
        {"version": 1, "sessionId": "old-c", "sessionStore": str(c.work / "different")}).encode())
    linked_log = c.app / "logs/linked"
    canary = c.work / "canary"
    gc.put(canary, data=b"symlink target")
    linked_log.symlink_to(canary)
    os.link(canary, c.app / "logs/hardlinked")
    native = [c.app / "runs/fake/journal", c.app / "memory/notes", c.app / "workflow-history/keep"]
    for path in native:
        gc.put(path, data=b"protected", days=100)
    session_lock = c.store.database.parent / ".noko/session-locks/busy-child.lock"
    gc.put(session_lock)
    with session_lock.open("rb") as held:
        fcntl.flock(held, fcntl.LOCK_EX | fcntl.LOCK_NB)
        stderr = c.finish()
    emitted(stderr)
    assert c.ids() == {"new", "run", "busy", "busy-child", "handover", "work", "pin", "pin-child",
                       "baseline", "kept", "linked", "claim"}
    assert c.store.ids("workflow_messages", "workflow_execution_id") == ["new", "old-c"]
    assert not artifact.exists() and foreign.read_bytes() == b"old-foreign"
    assert ("old-c", 1) in c.pending()
    assert not paths[0].exists() and linked_log.is_symlink() and canary.read_bytes() == b"symlink target"
    assert (c.app / "logs/hardlinked").read_bytes() == b"symlink target"
    assert all(path.read_bytes() == b"protected" for path in native)
    with closing(sqlite3.connect(c.store.database)) as db, db:
        assert db.execute("SELECT payload FROM workflow_runtime_payloads WHERE sha256='linked'").fetchone() == (b"linked",)
        assert db.execute("SELECT * FROM workflow_nested_invocation_refs").fetchall() == [("rerun-edge", "linked", "linked")]
        try:
            db.execute("INSERT INTO workflow_runtime_snapshots VALUES ('old','old',NULL,'{}')")
        except sqlite3.IntegrityError:
            pass
        else:
            raise AssertionError("the retired session write fence admitted recreation")
        db.execute("DELETE FROM definition_pins")
    emitted(c.finish(seconds=c.clock + 60))
    assert not {"pin", "pin-child", "busy", "busy-child"} & c.ids()
    assert foreign.read_bytes() == b"old-foreign" and ("old-c", 1) in c.pending()
    assert c.disarm("user")["consentMatches"] is False
    c.insert("late")
    emitted(c.finish(seconds=c.clock + 120), "project")
    assert "late" in c.ids()
    c.invoke("gc", "--scope", "project", "--arm-automatic", "--yes", cwd=c.home, code=2)


def ambiguous_agent_result(root, binary):
    c = Case(root / "ambiguous-agent", binary)
    artifact = c.app / "artifacts/old/result"
    log = c.app / "logs/expired.log"
    gc.put(artifact, data=b"retained result")
    gc.put(log, data=b"retained log", days=100)
    assert c.arm()["consentMatches"]
    before = c.state().read_bytes()
    plan = c.source("agent.json", agent_plan())
    c.agent_rule("error_result")

    # The provider reported a process failure after launch. Runhost requires
    # verified turn completion to settle a launched agent (design step 6).
    result = c.durable(1, plan, *c.grant(), code=1)
    view = json.loads(result.stdout)
    seed, lost = view["receipts"]
    assert seed["disposition"] == "success"
    assert lost["disposition"] == "uncertain" and lost["failure"] == "none" and lost["output"] is None
    assert view["terminal"] == {
        "cause": "ambiguous", "decisive": lost["key"], "sink": None, "uncertain": [lost["key"]],
    }
    launches = c.agent / "launches.log"
    launch_record = launches.read_bytes()
    launch, = map(json.loads, launch_record.splitlines())
    assert launch["prompt"] == SINK.decode().strip()
    assert result.stderr == b""
    reopened = c.invoke("workflow", "resume", *c.base(1), *c.grant(), code=1)
    assert reopened.stdout == result.stdout and reopened.stderr == b""
    assert launches.read_bytes() == launch_record and c.state().read_bytes() == before
    c.store.expect(deleted=False)
    assert artifact.read_bytes() == b"retained result" and log.read_bytes() == b"retained log"


def routes(root, binary):
    c = Case(root / "routes", binary)
    c.arm()
    for args in (("workflow", "validate", "--file", c.file), ("workflow", "run", "--help"), ("run", "--help"),
                 ("workflow", "run", "--http", "--help")):
        assert b"automatic retention" not in c.invoke(*args).stderr
    c.store.expect(deleted=False)

    first = c.durable(1)
    assert json.loads(first.stdout)["terminal"]["cause"] == "succeeded"
    emitted(first.stderr)
    c.insert("second")
    for command in ("status", "resume"):
        got = c.invoke("workflow", command, *c.base(1), seconds=c.clock + 60)
        assert json.loads(got.stdout)["terminal"]["cause"] == "succeeded"
        assert b"automatic retention" not in got.stderr
        assert "second" in c.ids()

    direct = c.invoke("run", c.file, seconds=c.clock + 60)
    assert direct.stdout == SINK
    emitted(direct.stderr)
    c.insert("effective")
    typed = c.source("typed.json", literal(True))
    result = c.invoke("run", typed, *c.base(2), "--entry-step", "start", seconds=c.clock + 120)
    assert json.loads(result.stdout)["terminal"]["cause"] == "succeeded"
    emitted(result.stderr)

    c.insert("named")
    c.invoke("workflow", "register", typed.name)
    named = c.invoke("run", "retain", seconds=c.clock + 180)
    assert json.loads(named.stdout)["terminal"]["cause"] == "succeeded"
    emitted(named.stderr)
    number = json.loads(named.stdout)["id"]
    assert b"automatic retention" not in c.invoke("session", "resume", number, seconds=c.clock + 240).stderr

    c.insert("catalog")
    token = json.loads(c.invoke("workflow", "catalog", "show", "retain").stdout)["snapshot"]
    snapshot = ("--catalog-snapshot", token)
    start = ("workflow", "run", *c.base(3), *snapshot)
    before = gc.snapshot(c.work)
    missing = c.invoke(*start, code=1, seconds=c.clock + 240)
    assert missing.stdout == b"" and missing.stderr == b"noko: catalog root unavailable\n"
    with c.catalog_descriptors() as (binding, fds):
        partial = c.invoke(*start, code=1, seconds=c.clock + 240,
                           extra={"NOKO_CATALOG_CONFIG_FD": binding["NOKO_CATALOG_CONFIG_FD"]},
                           pass_fds=fds[:1])
        assert partial.stdout == b"" and partial.stderr == missing.stderr
        overlap = c.invoke("workflow", "run", "--store", c.app / "catalog", "--run-id", 3, *snapshot,
                           code=1, seconds=c.clock + 240, extra=binding, pass_fds=fds)
        assert overlap.stdout == b"" and overlap.stderr == b"noko: store root overlaps the catalog or is unavailable\n"
        assert gc.snapshot(c.work) == before and "catalog" in c.ids()
        catalog = c.invoke(*start, seconds=c.clock + 240, extra=binding, pass_fds=fds)
    durable = json.loads(catalog.stdout)
    assert durable["terminal"]["cause"] == "succeeded" and durable["snapshot"] == token
    emitted(catalog.stderr)
    assert "catalog" not in c.ids()
    c.insert("catalog-standalone")
    frozen = c.invoke("workflow", "resume", *c.base(3), seconds=c.clock + 300)
    reopened = json.loads(frozen.stdout)
    for field in ("id", "snapshot", "revision", "digest", "terminal"):
        assert reopened[field] == durable[field], (field, reopened, durable)
    assert b"automatic retention" not in frozen.stderr
    assert "catalog-standalone" in c.ids()
    selected = c.invoke("workflow", "catalog", "run", "retain", "--expected", token, seconds=c.clock + 300)
    assert selected.stdout == SINK
    emitted(selected.stderr)
    assert "catalog-standalone" not in c.ids()

    c.insert("failed")
    failing = c.source("fail.json", failure_plan())
    prior = c.state().read_bytes()
    failed = c.durable(4, failing, code=1, seconds=c.clock + 360)
    view = json.loads(failed.stdout)
    seed, failure = view["receipts"]
    assert seed["disposition"] == "success"
    assert failure["disposition"] == "failure" and failure["failure"] == "failed" and failure["output"] is None
    assert view["terminal"] == {
        "cause": "failed", "decisive": failure["key"], "sink": None, "uncertain": [],
    }
    emitted(failed.stderr)
    assert "failed" not in c.ids() and c.state().read_bytes() != prior

    c.insert("parked")
    prior = c.state().read_bytes()
    c.agent_rule("reply")
    wait = c.source("wait.json", agent_plan(question=True))
    parked = c.durable(5, wait, *c.grant(), seconds=c.clock + 420)
    question = json.loads(parked.stdout)["pending_question"]
    assert b"automatic retention" not in parked.stderr
    waiting = c.invoke("workflow", "resume", *c.base(5), *c.grant(), seconds=c.clock + 420)
    assert json.loads(waiting.stdout)["pending_question"]["id"] == question["id"]
    assert b"automatic retention" not in waiting.stderr and "parked" in c.ids()
    assert c.state().read_bytes() == prior
    launches = (c.agent / "launches.log").read_bytes()
    stale = c.invoke("workflow", "continue", *c.base(5), "--question-id", question["id"],
                     "--if-revision", int(question["revision"]) + 1, "--answer", "true", *c.grant(),
                     seconds=c.clock + 420, code=1)
    assert stale.stdout == b"" and stale.stderr == b"noko: workflow continue: stale_question\n"
    assert c.state().read_bytes() == prior and "parked" in c.ids()
    assert (c.agent / "launches.log").read_bytes() == launches
    answered = c.invoke("workflow", "continue", *c.base(5), "--question-id", question["id"],
                        "--if-revision", question["revision"], "--answer", "true", *c.grant(),
                        seconds=c.clock + 420)
    assert json.loads(answered.stdout)["terminal"]["cause"] == "succeeded"
    emitted(answered.stderr)
    assert "parked" not in c.ids()

    c.insert("cancelled")
    agent = c.source("agent.json", agent_plan())
    prior = c.state().read_bytes()
    c.agent_rule("stall", key="cancel")
    # Wait for the synthetic launch marker, then cancel the owning CLI and reap.
    (c.agent / "launches.log").unlink(missing_ok=True)
    child = c.spawn(("workflow", "run", *c.base(6), *c.grant(), agent),
                    {"NOKO_TEST_GC_SECONDS": str(c.clock + 480)})
    try:
        deadline = time.monotonic() + 20
        while not (c.agent / "launch-cancel").exists():
            assert child.poll() is None and time.monotonic() < deadline
            time.sleep(0.02)
        child.send_signal(signal.SIGINT)
        out, err = child.communicate(timeout=30)
        assert child.returncode == 130 and json.loads(out)["terminal"]["cause"] == "cancelled", (out, err)
        assert b"automatic retention" not in err and "cancelled" in c.ids()
        assert c.state().read_bytes() == prior
    finally:
        if child.poll() is None:
            child.kill()
        child.communicate(timeout=30)

    # The admitted resume actually executes after a known journal fault, unlike
    # the status and terminal reopen above.
    c.insert("resumed")
    c.agent_rule("reply")
    prior = c.state().read_bytes()
    begun = c.durable(7, agent, *c.grant(), code=42, seconds=c.clock + 480,
                      extra={"RH_CRASH_POINT": "after_create"})
    assert b"automatic retention" not in begun.stderr
    assert c.state().read_bytes() == prior and "resumed" in c.ids()
    resumed = c.invoke("workflow", "resume", *c.base(7), *c.grant(), seconds=c.clock + 480)
    assert json.loads(resumed.stdout)["terminal"]["cause"] == "succeeded"
    emitted(resumed.stderr)
    assert "resumed" not in c.ids() and "cancelled" not in c.ids()


def faults(root, binary):
    for cut in ("write", "close", "stamp_sync", "parent_sync", "before_commit", "after_commit",
                "before_marker", "before_rmdir"):
        c = Case(root / ("cut-" + cut), binary)
        artifact = c.app / "artifacts/old/result"
        marker = artifact.parent / ".noko-artifact-owner.json"
        gc.put(artifact, data=b"recoverable")
        gc.put(marker, data=json.dumps({"version": 1, "sessionId": "old",
                                        "sessionStore": str(c.store.database.parent)}).encode())
        c.arm()
        start = c.state().read_bytes()
        ordinary_failure = cut in ("write", "close")
        got = c.invoke("workflow", "run", c.file, code=0 if ordinary_failure else 86,
                       extra={"NOKO_TEST_GC_FAULT": cut})
        assert got.stdout == SINK
        if ordinary_failure:
            emitted(got.stderr, reason=b"reservation_failed", attempts=0)
        committed = cut in ("after_commit", "before_marker", "before_rmdir")
        c.store.expect(deleted=committed)
        not_reserved = ordinary_failure or cut == "stamp_sync"
        assert (c.state().read_bytes() == start) == not_reserved
        if committed:
            assert ("old", 1) in c.pending()
        if not not_reserved:
            for _ in range(2):
                emitted(c.finish(seconds=c.clock + 59), reason=b"early", attempts=0)
                c.store.expect(deleted=committed)
        emitted(c.finish(seconds=c.clock if not_reserved else c.clock + 60))
        c.store.expect(deleted=True)
        assert not artifact.parent.exists() and all(pending == 0 for _, pending in c.pending())
        emitted(c.finish(seconds=c.clock + 60 if not not_reserved else c.clock), reason=b"early", attempts=0)


@contextmanager
def barriers(c, stage, count):
    ready, announce = os.pipe()
    latch, release = os.pipe()
    children = []
    try:
        variables = {"NOKO_TEST_GC_BARRIER": stage, "NOKO_TEST_GC_RELEASE_FD": str(latch),
                     "NOKO_TEST_GC_READY_FD": str(announce)}
        for _ in range(count):
            children.append(c.spawn(("workflow", "run", c.file), extra=variables, pass_fds=(latch, announce)))
        for _ in range(count):
            assert select.select([ready], [], [], 20)[0] and os.read(ready, 1) == b"R"
        yield children, lambda: os.write(release, b"R" * count)
    finally:
        for fd in (ready, announce, latch, release):
            os.close(fd)
        for child in children:
            if child.poll() is None:
                child.kill()
            child.communicate(timeout=30)


def binding_and_races(root, binary):
    c = Case(root / "binding", binary)
    c.arm()
    configured = gc.Store(c.work / "alternative/session/db.sqlite")
    runtime = c.xdg / "noko/config.toml"
    gc.put(runtime, data=(f"[paths]\ndatabase = '{configured.database}'\n"
                          f"artifact_root = '{c.work / 'alternative/artifacts'}'\n").encode())
    emitted(c.finish(), reason=b"binding_changed", attempts=0)
    c.store.expect(deleted=False)
    configured.expect(deleted=False)
    c.arm()
    emitted(c.finish())
    configured.expect(deleted=True)
    c.store.expect(deleted=False)
    runtime.unlink()
    emitted(c.finish(), reason=b"binding_changed", attempts=0)
    c.arm()

    record = c.state()
    symlink = record.with_suffix(".saved")
    record.rename(symlink)
    record.symlink_to(symlink)
    emitted(c.finish(), reason=b"invalid_record", attempts=0)
    c.store.expect(deleted=False)
    record.unlink()
    symlink.rename(record)

    # Hold one finish after observation with its actual target lock.
    # Disarm is a nonblocking competitor. A config edit before release is
    # visible to the second admission and cannot reserve on the stale plan.
    with barriers(c, "before_recheck", 1) as (children, release):
        assert c.invoke("gc", "--scope", "user", "--disarm-automatic", code=1).stdout == b""
        c.policy["logs"] = {"keepForever": True}
        c.write_policy()
        release()
        out, err = children[0].communicate(timeout=30)
        assert children[0].returncode == 0 and out == SINK, (out, err)
        emitted(err, reason=b"policy_changed", attempts=0)
    c.store.expect(deleted=False)
    del c.policy["logs"]
    c.write_policy()

    # Both processes have finished reporting before either can lock.
    with barriers(c, "finished", 2) as (children, release):
        release()
        results = []
        for child in children:
            out, err = child.communicate(timeout=30)
            assert child.returncode == 0 and out == SINK, (out, err)
            results.append(err)
        assert sum(err.count(b"attempted=1") for err in results) == 1, results
        assert sum(err.count(b"removed=1") for err in results) == 1, results
    c.store.expect(deleted=True)

    c.insert("manual")
    state = c.state().read_bytes()
    preview = c.invoke("gc")
    dry = c.invoke("gc", "--yes", "--dry-run")
    assert preview.stdout == dry.stdout and not preview.stderr and not dry.stderr and "manual" in c.ids()
    manual = c.invoke("gc", "--scope", "user", "--yes")
    assert json.loads(manual.stdout)["results"]["deletedFamilies"] == 1
    assert c.state().read_bytes() == state and "manual" not in c.ids()

    c.insert("race")
    def automatic():
        return c.spawn(("workflow", "run", c.file), {"NOKO_TEST_GC_SECONDS": str(c.clock + 60)})
    def explicit():
        return c.spawn(("gc", "--scope", "user", "--yes"))
    auto, manual = gc.noko_children.run_together([automatic, explicit], gc.BUDGET)
    assert auto[0:2] == (0, SINK), auto
    assert manual[0] in (0, 1) and "race" not in c.ids(), manual
    report = json.loads(manual[1])
    auto_removed = 1 if b"removed=1" in auto[2] else 0
    assert report["results"]["deletedFamilies"] + auto_removed == 1, (auto, manual)


def main():
    if len(sys.argv) != 2 or not Path(sys.argv[1]).is_absolute() or not os.environ.get("TMPDIR"):
        sys.exit(__doc__)
    binary = Path(sys.argv[1]).resolve(strict=True)
    root = Path(tempfile.mkdtemp(prefix="automatic-retention.", dir=os.environ["TMPDIR"])).resolve()
    for case in (trigger_and_policy, ownership_and_protections, ambiguous_agent_result, routes, faults, binding_and_races):
        case(root, binary)
        print(case.__name__, "passed", flush=True)


if __name__ == "__main__":
    main()
