"""Offline acceptance for native specialist tracker and the Matrix handoff.

Usage: python3 -B tests/wrike_tracker/check.py NOKO_OFFLINE MATRIX_DRIVER PRIVATE_RUN_DIR
The caller owns and builds both binaries. Only the fixture processes see test
credentials, loopback grants, the wall clock file and the cut selectors.
"""
import base64
import concurrent.futures
import contextlib
import hashlib
import json
import os
import signal
import sqlite3
import stat
import subprocess
import sys
import threading
import time
from pathlib import Path

if sys.flags.optimize:
    raise SystemExit("Assertions are required for Wrike tracker acceptance")

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "wrike"))
from peer import DROP, HOST, TENANT, TOKEN, OversizedBody, Peer, entry, fixture, private, row  # noqa: E402


FOLDER = "tracking-folder"
REMOTE = "RemoteTask"
READ_TOKEN = "wrike-tracker-reader-canary"
WRITE_TOKEN = "wrike-tracker-writer-canary"
MATRIX_TOKEN = "matrix-tracker-handoff-canary"
LIST = f"/api/v4/folders/{FOLDER}/tasks"
PUT = f"/api/v4/tasks/{REMOTE}"
ISSUE = 2_000_000_000
LIFECYCLE = {"active": "Active", "succeeded": "Completed", "failed": "Deferred", "cancelled": "Cancelled"}
LEASE = "WHERE name='noko-specialist'"
CONTROL_LEASE = "noko-specialist-tracker-control"


def canary_free(data):
    for token in (READ_TOKEN, WRITE_TOKEN, MATRIX_TOKEN, TOKEN):
        raw = token.encode()
        needles = (raw, raw.hex().encode(), raw.hex().upper().encode(), base64.urlsafe_b64encode(raw).rstrip(b"="))
        assert all(needle not in data for needle in needles), "a credential appeared in output or durable evidence"


def put_json(path, value):
    return private(path, json.dumps(value, ensure_ascii=False).encode())


class Wrike:
    def __init__(self):
        self.task = None
        self.expected = []
        self.writes = []
        self.read_mode = "normal"
        self.effect = "normal"

    def expect(self, event, operation, payload, status=""):
        self.expected.append((event, operation, payload, status))

    def __call__(self, call):
        method, path, query, body, bearer, authority = call
        assert authority == HOST
        if method == "GET":
            assert path == LIST and bearer == "Bearer " + READ_TOKEN and body == {}
            assert query["pageSize"] == ["100"]
            assert json.loads(query["fields"][0]) == ["description", "parentIds", "customStatusId"]
            cursor = query.get("nextPageToken", [])
            assert set(query) == ({"pageSize", "fields", "nextPageToken"} if cursor else {"pageSize", "fields"})
            rows = [self.task] if self.task else []
            if self.read_mode == "absent":
                rows = []
            elif self.read_mode == "foreign" and rows:
                rows = [dict(self.task, accountId="wrong-tenant")]
            elif self.read_mode == "legacy" and rows:
                rows = [dict(self.task, description=self.task["description"].replace("[noko-", "[riela-", 1))]
            elif self.read_mode == "ambiguous" and rows:
                rows = [self.task, dict(self.task, id="other-remote")]
            elif self.read_mode == "oversize":
                return 200, OversizedBody(b" " * (1024 * 1024 + 1))
            elif self.read_mode == "exact-cap":
                data = json.dumps({"data": rows}).encode()
                return 200, data + b" " * (1024 * 1024 - len(data))
            if self.read_mode in ("page-two", "legacy", "cycle"):
                if not cursor:
                    return 200, {"data": [row("first-page", parentIds=[FOLDER])], "nextPageToken": "next/+?"}
                assert cursor == ["next/+?"]
                if self.read_mode == "cycle":
                    return 200, {"data": [], "nextPageToken": "next/+?"}
            if self.read_mode == "ten-pages":
                n = int(cursor[0]) if cursor else 1
                return 200, {"data": [], "nextPageToken": str(n + 1)}
            return 200, {"data": rows}
        assert bearer == "Bearer " + WRITE_TOKEN and query == {}
        assert len(self.writes) < len(self.expected), "unapproved or duplicate write"
        event, operation, payload, status = self.expected[len(self.writes)]
        description = f"[noko-correlation:{event}] {payload[:3000]}"
        if operation == "tasks.create":
            assert method == "POST" and path == LIST
            assert body == {"title": [payload[:200]], "description": [description]}
            self.task = row(REMOTE, title=payload[:200], description=description, parentIds=[FOLDER])
        else:
            assert method == "PUT" and path == PUT and self.task is not None
            field = "status" if status in {"Active", "Completed", "Deferred", "Cancelled"} else "customStatus"
            assert body == {field: [status], "description": [description]}
            self.task = dict(self.task, description=description, **{field if field == "status" else "customStatusId": status})
        self.writes.append((method, path, body))
        if self.effect == "drop":
            return DROP
        if self.effect == "wrong-receipt":
            return 200, {"data": [row("foreign", parentIds=["another-folder"])]}
        if self.effect == "encoded-echo":
            encoded = base64.urlsafe_b64encode(WRITE_TOKEN.encode()).decode().rstrip("=")
            return 200, {"data": [dict(self.task, id=encoded)]}
        return 200, {"data": [self.task]}


class Job:
    def __init__(self, cli, peer, service, name="job"):
        self.cli, self.peer, self.remote = cli, peer, service
        self.name = name
        self.root = cli.root / "sessions"
        self.root.mkdir(mode=0o700)
        self.db = self.root / "runtime-message-log.sqlite"
        self.clock = private(cli.work / "tracker-clock", str(ISSUE).encode())
        self.env = {"NOKO_WRIKE_TRACKER_TEST_CLOCK": str(self.clock)}
        self.policy = self.root / "tracker.json"
        self.transport = put_json(cli.work / "wrike.json", {"matrix": None, "wrike": {
            "folderId": FOLDER, "statusByLifecycle": LIFECYCLE,
        }})
        self.catalog_ready = False

    def run(self, *args, codes=0, env=None, cwd=None, parse=True):
        result = subprocess.run([self.cli.binary, *map(str, args)], cwd=cwd or self.cli.work,
                                env=self.cli.env | self.env | (env or {}), stdin=subprocess.DEVNULL,
                                capture_output=True, timeout=65)
        canary_free(result.stdout + result.stderr)
        expected = codes if isinstance(codes, tuple) else (codes,)
        assert result.returncode in expected, (args, result.returncode, result.stdout, result.stderr)
        if result.returncode:
            assert not result.stdout and result.stderr, (args, result.returncode, result.stdout, result.stderr)
            return result.stderr.decode()
        if not parse:
            return result.stdout
        try:
            return json.loads(result.stdout)
        except json.JSONDecodeError as exc:
            raise AssertionError((args, result.returncode, result.stdout, result.stderr)) from exc

    def sql(self, sql, *args):
        with contextlib.closing(sqlite3.connect(self.db)) as db, db:
            return db.execute(sql, args).fetchall()

    def set_time(self, n):
        path = private(self.clock.with_suffix(".next"), str(n).encode())
        path.replace(self.clock)

    def catalog(self):
        if self.catalog_ready:
            return
        config = self.cli.work / ".noko" / "config"
        config.mkdir(mode=0o700, parents=True)
        config.parent.chmod(0o700)
        catalog = self.cli.work / "state"
        project = self.cli.work / "project"
        catalog.mkdir(mode=0o700)
        project.mkdir(mode=0o700)
        source = {"format": "noko-local-v1", "id": "flow", "entryStepId": "s",
                  "nodes": [{"id": "n", "kind": "literal", "text": "local tracker fixture"}],
                  "steps": [{"id": "s", "nodeId": "n"}], "transitions": []}
        put_json(project / "flow.json", source)
        put_json(self.cli.work / "specialist.json", {"name": "tracker-fixture"})
        catalog_env = {"NOKO_CATALOG_CONFIG": str(config), "NOKO_CATALOG_STORE": str(catalog),
                       "NOKO_CATALOG_PROJECT": str(project)}
        self.run("workflow", "catalog", "init", env=catalog_env, cwd=project, parse=False)
        self.run("workflow", "catalog", "import", "flow", "flow.json", "--request", "1" * 32,
                 "--reason", "tracker-fixture", env=catalog_env, cwd=project, parse=False)
        self.catalog_ready = True

    def submit(self, name):
        self.catalog()
        assert self.run("specialist", "submit", name, "--workflow", "flow", "--specialist-config", "specialist.json")["created"]

    def profiles(self, *, folder=FOLDER, missing=None, wrong_tenant=False, host=HOST):
        write = [entry(op, "folder", folder) for op in ("tasks.create", "tasks.update") if op != missing]
        read = [] if missing == "tasks.list" else [entry("tasks.list", "folder", folder, items=1000)]
        if not read:
            read = [entry("tasks.get", "task", REMOTE)]
        self.cli.login("reader", "reader", read, token=READ_TOKEN, host=host)
        if wrong_tenant:
            filepath = self.cli.policy("writer", "writer", write, host=host)
            policy = json.loads(filepath.read_text())
            policy["subject"] = "another-tenant"
            put_json(filepath, policy)
            self.cli.wrike("auth", "login", "--account", "writer", "--host", host, "--role", "writer",
                           "--policy", filepath.name, env={"WRIKE_ACCESS_TOKEN": WRITE_TOKEN})
        else:
            self.cli.login("writer", "writer", write, token=WRITE_TOKEN, host=host)
        self.reader = self.cli.wrike("auth", "status", "--account", "reader")["login"]
        self.writer = self.cli.wrike("auth", "status", "--account", "writer")["login"]

    def policy_body(self, **overrides):
        root = self.root.stat()
        return {"version": 1, "revision": 1, "uid": root.st_uid,
                "jobRoot": {"device": root.st_dev, "inode": root.st_ino}, "taskId": self.name,
                "principal": "cli", "owner": "specialist-runner", "folderId": FOLDER,
                "statusByLifecycle": LIFECYCLE, "host": HOST, "readerAccount": "reader", "readerLogin": self.reader,
                "writerAccount": "writer", "writerLogin": self.writer, **overrides}

    def authorize(self, **overrides):
        put_json(self.policy, self.policy_body(**overrides))

    def enrollment(self, version=0, **kw):
        return self.run("specialist", "tracker", "enroll", "--task", self.name, "--expected-version", version,
                        "--tracker-policy", self.policy.name, **kw)

    def events(self):
        value = self.run("specialist", "tracker", "status", "--task", self.name, "--tracker-policy", self.policy.name)
        assert value["enrolled"] and all("payload" not in event and "confirmation" not in event for event in value["events"])
        return value["events"]

    def serve_args(self, once=True):
        return ["specialist", "serve", *(["--once"] if once else []),
                "--transport-config", str(self.transport), "--tracker-policy", self.policy.name]

    def serve(self, **kw):
        return self.run(*self.serve_args(), **kw)

    def op_args(self, event, operation):
        return ["connector", "wrike", operation, "--account", "writer", "--grant", operation,
                "--reader-account", "reader", "--reader-grant", "tasks.list",
                "--tracker-event", event["eventId"], "--tracker-policy", self.policy.name]

    def plan(self, event, operation, **kw):
        return self.run(*self.op_args(event, operation), "--plan", **kw)

    def approve(self, event, operation, plan, **kw):
        return self.run(*self.op_args(event, operation), "--apply", plan["id"], "--confirm", plan["confirmation"], **kw)

    def start_job(self):
        assert self.serve()["executed"] == [self.name]
        assert self.run("specialist", "status", self.name)["state"] == "completed"
        events = self.events()
        assert [(x["operation"], x["version"]) for x in events] == [("ownership", 1), ("running", 2), ("completed", 3)]
        assert [e["sequence"] for e in events] == sorted({e["sequence"] for e in events})
        return events

    def prepare(self, event, operation, status="", approve=True):
        payload, = self.sql("SELECT payload FROM specialist_outbox WHERE seq=?", event["sequence"])[0]
        planned = self.plan(event, operation)
        assert planned["eventId"] == event["eventId"] and planned["sequence"] == event["sequence"]
        assert planned["folder"] == FOLDER and planned["description"] == f"[noko-correlation:{event['eventId']}] {payload[:3000]}"
        assert (planned["status"] or planned["customStatus"]) == status
        assert planned["expires"] - planned["issued"] == 300
        self.remote.expect(event["eventId"], operation, payload, status)
        if approve:
            before = self.peer.count()
            acknowledgment = self.approve(event, operation, planned)
            assert acknowledgment == {"state": "approved", "eventId": event["eventId"], "expires": planned["expires"]}
            assert self.peer.count() == before
        return planned

    def ready(self):
        self.profiles()
        self.submit(self.name)
        self.authorize()
        assert self.enrollment() == {"enrolled": True}
        assert self.events() == []
        return self.start_job()

    def expire_lease(self):
        assert self.sql("UPDATE specialist_service_leases SET stale_after='2000-01-01T00:00:00Z' " + LEASE + " RETURNING generation")

    @contextlib.contextmanager
    def live(self, phase=None, once=True):
        env = self.cli.env | self.env
        if phase:
            env["NOKO_WRIKE_TRACKER_TEST_STOP"] = phase
        child = subprocess.Popen([self.cli.binary, *self.serve_args(once)], cwd=self.cli.work, env=env,
                                 stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        try:
            if phase:
                end = time.monotonic() + 30
                while time.monotonic() < end:
                    pid, code = os.waitpid(child.pid, os.WNOHANG | os.WUNTRACED)
                    if pid == child.pid:
                        if os.WIFSTOPPED(code):
                            assert os.WSTOPSIG(code) == signal.SIGSTOP
                            break
                        child.returncode = os.waitstatus_to_exitcode(code)
                        out, err = child.communicate(timeout=5)
                        raise AssertionError((phase, child.returncode, out, err))
                    time.sleep(0.01)
                else:
                    raise AssertionError(f"process never reached {phase}")
            yield child
        finally:
            if child.poll() is None:
                child.kill()
            out, err = child.communicate(timeout=10)
            canary_free(out + err)

    def evidence(self):
        files = [self.db, *(self.cli.root / "wrike-tracker-intents-v1").glob("*")]
        for path in files:
            if path.is_file():
                canary_free(path.read_bytes())
        assert all(call[0] in ("GET", "POST", "PUT") for call in self.peer.calls)


@contextlib.contextmanager
def case(binary):
    remote = Wrike()
    with fixture(binary, remote) as (cli, peer):
        subject = Job(cli, peer, remote)
        yield subject
        subject.evidence()


def policy_denials(binary):
    with case(binary) as j:
        j.profiles()
        assert "Wrike transport is not supported" in j.run(
            "specialist", "serve", "--once", "--transport-config", j.transport, codes=1)
        assert "Wrike transport is not supported" in j.run(
            *j.serve_args(), "--mock-scenario", j.cli.work / "unused.json", codes=1)
        assert "tracker policy refused" in j.serve(codes=1)
        assert not j.db.exists()
        base = j.policy_body()
        variants = [json.dumps(base).replace('"revision": 1', '"revision": 1, "revision": 2').encode(),
                    json.dumps([base]).encode(), json.dumps(dict(base, token="raw-secret")).encode(),
                    json.dumps(dict(base, uid=base["uid"] + 1)).encode(),
                    json.dumps(dict(base, jobRoot={"device": base["jobRoot"]["device"], "inode": 1})).encode(),
                    json.dumps(dict(base, writerLogin=j.reader, readerLogin=j.writer)).encode(),
                    json.dumps(dict(base, owner="other")).encode(),
                    json.dumps(dict(base, statusByLifecycle={"active": "Active"})).encode(),
                    json.dumps(dict(base, folderId="")).encode(), b"x" * (65536 + 1)]
        for raw in variants:
            private(j.policy, raw)
            j.serve(codes=1)
            assert not j.db.exists() and not j.peer.calls
        padded = json.dumps(base).encode()
        private(j.policy, padded + b" " * (65536 - len(padded)))
        assert "not found" in j.serve(codes=1)  # valid policy may reach the absent store
        j.policy.unlink()
        target = put_json(j.root / "target.json", base)
        j.policy.symlink_to(target)
        assert "tracker policy refused" in j.serve(codes=1)
        j.policy.unlink()
        j.authorize()
        j.policy.chmod(0o640)
        j.serve(codes=1)
        j.policy.chmod(0o600)
        for config in ({"matrix": {"roomId": "!other:fixture"}, "wrike": {}},
                       {"wrike": {"folderId": FOLDER, "statusByLifecycle": LIFECYCLE, "accessToken": "raw-secret"}},
                       {"wrike": {"folderId": "other", "statusByLifecycle": LIFECYCLE}},
                       {"wrike": None}, {"matrix": None}, {"wrike": ["invalid"]}):
            put_json(j.transport, config)
            j.serve(codes=1)
            assert not j.db.exists() and not j.peer.calls
        private(j.transport, b'{"wrike":null,"wrike":{"folderId":"tracking-folder","statusByLifecycle":{"active":"Active","succeeded":"Completed","failed":"Deferred","cancelled":"Cancelled"}}}')
        j.serve(codes=1)
        assert not j.db.exists() and not j.peer.calls
    for kwargs in ({"folder": "another-folder"}, {"missing": "tasks.update"}, {"missing": "tasks.list"},
                   {"missing": "tasks.create"}, {"wrong_tenant": True}, {"host": "app-eu.wrike.com"}):
        with case(binary) as j:
            j.profiles(**kwargs)
            j.authorize()
            assert "account or folder grant refused" in j.serve(codes=1)
            assert not j.db.exists() and not j.peer.calls


def clean_lifecycle(binary):
    with case(binary) as j:
        j.profiles()
        j.submit(j.name)
        j.submit("unrelated")
        j.submit("history")
        j.run("specialist", "execute", "history")
        j.authorize(principal="someone-else")
        j.enrollment(codes=1)
        j.authorize()
        j.enrollment(1, codes=1)
        with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
            results = list(pool.map(lambda _: j.enrollment(codes=(0, 1)), range(2)))
        assert sum(isinstance(x, dict) for x in results) == 1 and not j.peer.calls
        assert j.events() == []
        events = j.start_job()
        assert j.sql("SELECT DISTINCT task_id FROM specialist_tracker_events") == [(j.name,)]
        assert j.run("specialist", "status", "unrelated")["state"] == "queued"
        j.plan(events[1], "tasks.update", codes=3)
        first = j.prepare(events[0], "tasks.create", approve=False)
        j.approve(events[0], "tasks.create", dict(first, confirmation="0" * 64), codes=3)
        assert j.serve()["deliveries"] == []
        race_approvals(j, events[0], "tasks.create", (first, first))
        assert j.serve()["deliveries"] == [events[0]["eventId"]]
        assert j.serve()["deliveries"] == []
        for e, state in zip(events[1:], ("Active", "Completed")):
            j.prepare(e, "tasks.update", state)
            assert j.serve()["deliveries"] == [e["eventId"]]
        assert [(x[0], x[1]) for x in j.remote.writes] == [("POST", LIST), ("PUT", PUT), ("PUT", PUT)]
        assert [e["receipt"] for e in j.events()] == [REMOTE] * 3
        assert j.sql("SELECT remote_id,folder,tenant FROM specialist_tracker_mappings") == [(REMOTE, FOLDER, TENANT)]
        assert j.sql("SELECT DISTINCT state FROM specialist_outbox WHERE task_id=?", j.name) == [("pending",)]
        j.enrollment(codes=1)
        # The folder-update grant is deliberately useless to the ordinary CLI.
        j.cli.op("tasks.update", "writer", "--task-id", REMOTE, "--title", "denied", "--plan", expected=3, result=False)
        same = j.policy.read_bytes()
        private(j.policy.with_suffix(".replacement"), same).replace(j.policy)
        before = j.peer.count()
        j.serve(codes=1)
        assert j.peer.count() == before


def race_approvals(j, event, operation, plans):
    ready = threading.Barrier(2, timeout=10)

    def apply(plan):
        ready.wait()
        return j.approve(event, operation, plan, codes=(0, 3))

    before = j.peer.count()
    with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
        results = list(pool.map(apply, plans))
    success, = [i for i, result in enumerate(results) if isinstance(result, dict)]
    plan = plans[success]
    assert results[success] == {"state": "approved", "eventId": event["eventId"], "expires": plan["expires"]}
    refusal = results[1 - success]
    assert refusal in {f"noko connector wrike: {reason}\n" for reason in (
        "tracker event does not accept a new approval",
        "specialist service lease is held",
        "delivery fence refused",
    )}, results
    assert j.peer.count() == before
    assert j.sql("SELECT intent,state FROM specialist_tracker_approvals WHERE seq=?", event["sequence"]) == [
        (plan["id"], "approved")]
    assert j.sql("SELECT state,intent FROM specialist_tracker_events WHERE seq=?", event["sequence"]) == [
        ("approved", plan["id"])]
    assert j.sql("SELECT holder FROM specialist_service_leases WHERE name=?", CONTROL_LEASE) == [(None,)]
    intents = j.cli.root / "wrike-tracker-intents-v1"
    assert all(not (intents / (candidate["id"] + ".used")).exists() for candidate in plans)


def approval_refusals_and_rollback(binary):
    with case(binary) as j:
        head, update, _ = j.ready()
        plan = j.prepare(head, "tasks.create", approve=False)
        before = j.peer.count()
        assert "tracker approval refused" in j.approve(
            head, "tasks.create", dict(plan, confirmation="0" * 64), codes=3)
        assert "tracker event is not the unresolved head" in j.approve(update, "tasks.update", plan, codes=3)
        assert "tracker event cannot use that operation" in j.approve(head, "tasks.update", plan, codes=3)

        path = j.cli.root / "wrike-tracker-intents-v1" / (plan["id"] + ".plan")
        original = path.read_bytes()
        private(path, original[:-1])
        assert "tracker approval refused" in j.approve(head, "tasks.create", plan, codes=3)
        private(path, original)
        assert j.peer.count() == before
        assert not j.sql("SELECT intent FROM specialist_tracker_approvals")

        assert j.sql("""UPDATE specialist_service_leases SET holder='rival',stale_after='9999-01-01T00:00:00Z'
            WHERE name=? RETURNING holder""", CONTROL_LEASE) == [("rival",)]
        assert "specialist service lease is held" in j.approve(head, "tasks.create", plan, codes=3)
        assert j.sql("SELECT holder FROM specialist_service_leases WHERE name=?", CONTROL_LEASE) == [("rival",)]
        assert not j.sql("SELECT intent FROM specialist_tracker_approvals")
        j.sql("UPDATE specialist_service_leases SET stale_after='2000-01-01T00:00:00Z' WHERE name=?", CONTROL_LEASE)

        # Abort exactly the lease release write while leaving lease acquisition
        # and the approval writes eligible. A refusal must roll them back.
        j.sql(f"""CREATE TRIGGER fixture_fail_approval_release BEFORE UPDATE OF holder ON specialist_service_leases
            WHEN OLD.name='{CONTROL_LEASE}' AND NEW.holder IS NULL
            BEGIN SELECT RAISE(ABORT,'fixture release failure'); END""")
        assert "state store failed" in j.approve(head, "tasks.create", plan, codes=3)
        assert j.peer.count() == before
        assert not j.sql("SELECT intent FROM specialist_tracker_approvals")
        assert j.sql("SELECT state,intent,payload_digest FROM specialist_tracker_events WHERE seq=?", head["sequence"]) == [
            ("pending", None, None)]
        assert j.serve()["deliveries"] == [] and not j.remote.writes

        j.sql("DROP TRIGGER fixture_fail_approval_release")
        j.sql("UPDATE specialist_service_leases SET stale_after='2000-01-01T00:00:00Z' WHERE name=?", CONTROL_LEASE)
        assert j.approve(head, "tasks.create", plan) == {
            "state": "approved", "eventId": head["eventId"], "expires": plan["expires"]}
        assert j.serve()["deliveries"] == [head["eventId"]]
        assert "tracker event is not the unresolved head" in j.approve(head, "tasks.create", plan, codes=3)

        first = j.prepare(update, "tasks.update", "Active", approve=False)
        second = j.plan(update, "tasks.update")
        assert first["id"] != second["id"]
        race_approvals(j, update, "tasks.update", (first, second))
        assert j.serve()["deliveries"] == [update["eventId"]]
        assert j.serve()["deliveries"] == []
        assert [(x[0], x[1]) for x in j.remote.writes] == [("POST", LIST), ("PUT", PUT)]


def expiry_and_first_write(binary):
    for delta in (299, 300, -1):
        with case(binary) as j:
            event = j.ready()[0]
            plan = j.prepare(event, "tasks.create")
            j.set_time(plan["issued"] + delta)
            j.serve(codes=1 if delta < 0 else 0)
            assert len(j.remote.writes) == int(delta == 299)
            if delta == 300:
                assert j.events()[0]["state"] == "pending"
                assert j.sql("SELECT state,expires FROM specialist_tracker_approvals") == [("expired", plan["expires"])]
                j.approve(event, "tasks.create", plan, codes=3)
                new = j.plan(event, "tasks.create")
                assert new["id"] != plan["id"]
                j.approve(event, "tasks.create", new)
                j.serve()
                assert len(j.remote.writes) == 1
    for delta in (300, -1):
        with case(binary) as j:
            event = j.ready()[0]
            plan = j.prepare(event, "tasks.create")
            with j.live("before-send") as child:
                assert j.events()[0]["state"] == "delivering"
                assert "tracker event does not accept a new approval" in j.approve(event, "tasks.create", plan, codes=3)
                j.set_time(plan["issued"] + delta)
                child.send_signal(signal.SIGCONT)
                out, err = child.communicate(timeout=25)
                assert child.returncode == 0, (out, err)
            assert not j.remote.writes
            assert j.events()[0]["state"] == "pending"
            assert j.sql("SELECT state FROM specialist_tracker_approvals") == [("pre_send_failure",)]
            j.set_time(plan["issued"] + 301)
            newer = j.plan(event, "tasks.create")
            j.approve(event, "tasks.create", newer)
            j.serve()
            assert len(j.remote.writes) == 1


def restart_cuts(binary):
    for op, i, status in (("tasks.create", 0, ""), ("tasks.update", 1, "Active")):
        for phase in ("claimed", "before-send", "before-settlement", "dropped-reply", "before-settlement-fenced"):
            with case(binary) as j:
                events = j.ready()
                if i:
                    j.prepare(events[0], "tasks.create")
                    assert j.serve()["deliveries"] == [events[0]["eventId"]]
                event = events[i]
                plan = j.prepare(event, op, status)
                count = len(j.remote.writes)
                if phase == "dropped-reply":
                    j.remote.effect = "drop"
                    assert j.serve()["deliveries"] == []
                    assert j.events()[i]["state"] == "uncertain"
                    j.remote.effect = "normal"
                else:
                    with j.live("before-settlement" if phase == "before-settlement-fenced" else phase) as child:
                        assert len(j.remote.writes) == count + int(phase.startswith("before-settlement"))
                        j.serve(codes=1)  # competing service before lease expiry
                        if phase == "before-settlement-fenced":
                            j.expire_lease()
                            j.remote.read_mode = "absent"
                            assert j.serve()["deliveries"] == []
                            child.send_signal(signal.SIGCONT)
                            _, err = child.communicate(timeout=25)
                            assert child.returncode == 1, err
                            assert j.events()[i]["state"] == "uncertain"
                        else:
                            child.kill()
                    j.expire_lease()
                if phase == "before-send":
                    assert j.serve()["deliveries"] == []
                    assert j.events()[i]["state"] == "uncertain"
                    j.approve(event, op, plan, codes=3)
                    assert len(j.remote.writes) == count
                    continue
                if phase != "claimed":
                    j.remote.read_mode = "legacy" if phase == "dropped-reply" else "page-two"
                assert j.serve()["deliveries"] == [event["eventId"]]
                assert len(j.remote.writes) == count + 1
                assert j.events()[i]["receipt"] == REMOTE
                if phase != "claimed":
                    assert j.peer.calls[-1][2]["nextPageToken"] == ["next/+?"]


def uncertain_cases(binary):
    with case(binary) as j:
        events = j.ready()
        head = events[0]
        j.prepare(head, "tasks.create")
        j.remote.effect = "encoded-echo"
        assert j.serve()["deliveries"] == []
        assert j.events()[0]["state"] == "uncertain"
        j.run("specialist", "reconcile", "--event-id", head["eventId"], "--expected-generation", "1",
              "--remote-receipt-id", REMOTE, codes=1)
        with contextlib.closing(sqlite3.connect(j.db)) as db:
            for table, predicate in (("specialist_tracker_events", "event_id"), ("specialist_outbox", "seq")):
                try:
                    db.execute(f"DELETE FROM {table} WHERE {predicate}=?",
                               (head["eventId"] if predicate == "event_id" else head["sequence"],))
                except sqlite3.IntegrityError:
                    pass
                else:
                    raise AssertionError("unresolved evidence could be deleted")
        for scenario in ("absent", "ambiguous", "foreign", "cycle", "ten-pages", "oversize"):
            j.remote.read_mode = scenario
            before = len(j.peer.calls)
            assert j.serve()["deliveries"] == []
            assert j.events()[0]["state"] == "uncertain"
            if scenario == "ten-pages":
                assert len(j.peer.calls) - before == 10
        j.plan(events[1], "tasks.update", codes=3)
        assert len(j.remote.writes) == 1
        j.remote.read_mode = "exact-cap"
        assert j.serve()["deliveries"] == [head["eventId"]]
        j.sql("DELETE FROM specialist_tracker_mappings")
        assert j.serve()["deliveries"] == []
        assert j.events()[1]["state"] == "uncertain"
        assert len(j.remote.writes) == 1
    with case(binary) as j:
        first = j.ready()[0]
        plan = j.prepare(first, "tasks.create")
        with j.live("before-settlement") as child:
            child.kill()
        j.expire_lease()
        receipt = j.cli.root / "wrike-tracker-intents-v1" / (plan["id"] + ".receipt")
        private(receipt, b"bad receipt")
        assert j.serve()["deliveries"] == []
        assert j.events()[0]["state"] == "uncertain"
        assert len(j.remote.writes) == 1
    with case(binary) as j:
        first = j.ready()[0]
        j.prepare(first, "tasks.create")
        j.sql("""INSERT INTO specialist_tracker_mappings VALUES('other', ?, ?, ?, ?, 'other-event')""",
              HOST, TENANT, FOLDER, REMOTE)
        assert j.serve()["deliveries"] == []
        assert j.events()[0]["state"] == "uncertain"
        assert j.serve()["deliveries"] == [] and len(j.remote.writes) == 1
        again = j.events()[0]
        assert again["eventId"] == first["eventId"] and again["state"] == "uncertain"
        with contextlib.closing(sqlite3.connect(j.db)) as db:
            assert db.execute("SELECT * FROM specialist_tracker_mappings").fetchall() == [
                ("other", HOST, TENANT, FOLDER, REMOTE, "other-event")]


def private_schema_and_sync_failure(binary):
    with case(binary) as j:
        j.profiles()
        j.submit(j.name)
        j.authorize()
        extensions = j.sql("""SELECT type,name FROM sqlite_master
            WHERE name LIKE 'specialist_tracker_%' ORDER BY type='trigger' DESC""")
        assert extensions
        for kind, name in extensions:
            assert kind in ("table", "trigger", "index") and name.startswith("specialist_tracker_")
            j.sql(f'DROP {kind} "{name}"')
        j.run("specialist", "tracker", "status", "--task", j.name, "--tracker-policy", j.policy.name, codes=1)
        assert not j.sql("SELECT 1 FROM sqlite_master WHERE name LIKE 'specialist_tracker_%'")
        j.enrollment()
        first = j.start_job()[0]
        j.prepare(first, "tasks.create")
        # Exclusive creation succeeded but marker sync was reported as failed.
        # A potentially durable marker blocks the intent after restart.
        assert j.serve(env={"NOKO_WRIKE_TRACKER_TEST_FAIL": "marker-sync"})["deliveries"] == []
        assert not j.remote.writes and j.events()[0]["state"] == "uncertain"
        assert j.serve()["deliveries"] == []
        assert j.events()[0]["state"] == "uncertain"
        j.plan(first, "tasks.create", codes=3)
    with case(binary) as j:
        j.profiles()
        j.submit(j.name)
        j.authorize()
        j.sql("DROP TABLE specialist_tracker_mappings")
        j.sql("CREATE TABLE specialist_tracker_mappings (fake TEXT)")
        assert "foreign or damaged" in j.enrollment(codes=1)
        assert not j.peer.calls
    with case(binary) as j:
        j.ready()
        j.sql("UPDATE specialist_tasks SET version=version+2 WHERE task_id=?", j.name)
        j.sql("UPDATE specialist_tasks SET version=version+1,owner='second-owner' WHERE task_id=?", j.name)
        events = j.events()
        assert [e["state"] for e in events[-2:]] == ["quarantined", "quarantined"]
        for event, op, status in zip(events, ("tasks.create", "tasks.update", "tasks.update"), ("", "Active", "Completed")):
            j.prepare(event, op, status)
            j.serve()
        j.plan(events[-2], "tasks.update", codes=3)
        assert len(j.remote.writes) == 3 and j.events()[-2]["state"] == "quarantined"


def continuous_and_revocation(binary):
    with case(binary) as j:
        head = j.ready()[0]
        plan = j.prepare(head, "tasks.create", approve=False)
        with j.live(once=False) as child:
            until(lambda: j.sql("SELECT holder FROM specialist_service_leases " + LEASE) not in ([], [(None,)]))
            assert j.approve(head, "tasks.create", plan)["state"] == "approved"
            until(lambda: j.events()[0]["state"] == "delivered")
            child.terminate()
            out, err = child.communicate(timeout=15)
            assert child.returncode == 0 and json.loads(out)["mode"] == "durable_supervised_lanes", err
        assert j.sql("SELECT holder FROM specialist_service_leases " + LEASE) == [(None,)]
        assert len(j.remote.writes) == 1
    with case(binary) as j:
        head = j.ready()[0]
        j.prepare(head, "tasks.create")
        with j.live("before-send", once=False) as child:
            child.terminate()
            child.send_signal(signal.SIGCONT)
            out, err = child.communicate(timeout=15)
            assert child.returncode == 0 and json.loads(out)["mode"] == "durable_supervised_lanes", err
        assert j.sql("SELECT holder FROM specialist_service_leases " + LEASE) == [(None,)]
        assert j.events()[0]["state"] == "pending" and not j.remote.writes
    with case(binary) as j:
        head = j.ready()[0]
        j.prepare(head, "tasks.create")
        j.cli.wrike("auth", "logout", "--account", "writer")
        before = j.peer.count()
        assert "account or folder grant refused" in j.serve(codes=1)
        assert j.peer.count() == before


def until(predicate):
    end = time.monotonic() + 35
    while time.monotonic() < end:
        if predicate():
            return
        time.sleep(0.02)
    raise AssertionError("timed out waiting for a tracker operation")


def matrix_handoff(binary, driver):
    with case(binary) as j:
        j.catalog()
        j.profiles()
        matrix_dir = j.cli.work / "matrix-peer"
        matrix_dir.mkdir(mode=0o700)
        room = "!tracker:fixture"
        event_id = "$handoff"
        matrix_puts = []
        cursors = []

        def matrix(call):
            method, path, query, _, auth, authority = call
            assert auth == "Bearer " + MATRIX_TOKEN and authority == HOST
            if method == "GET":
                assert path == "/_matrix/client/v3/sync"
                cursors.append(query.get("since"))
                assert cursors in ([None], [None, ["cursor-1"]])
                first = len(cursors) == 1
                return 200, {"next_batch": "cursor-1" if first else "cursor-2", "rooms": {"join": {room: {"timeline": {"events": [{
                    "type": "m.room.message", "event_id": "$history" if first else event_id, "sender": "@owner:fixture",
                    "content": {"msgtype": "m.text", "body": "explicit handoff"},
                }]}}}}}
            assert method == "PUT" and path.startswith("/_matrix/client/v3/rooms/%21tracker%3Afixture/send/m.room.message/")
            matrix_puts.append(path)
            return 200, {"event_id": f"$receipt-{len(matrix_puts)}"}

        peer = Peer(matrix_dir, matrix)
        try:
            def drive(mode):
                cfg = {"matrix": {"homeserver": f"https://{HOST}", "roomId": room, "accountId": "matrix-owner",
                                  "localUserId": "@bot:fixture", "accessTokenEnvironment": "MATRIX_FIXTURE_TOKEN"}}
                path = put_json(matrix_dir / "input.json", {"config": json.dumps(cfg), "port": peer.port,
                    "ca": str(peer.ca), "root": str(j.root), "routing": json.dumps({
                        "workflow": "flow", "specialistConfig": "{}", "variables": {}, "body": "",
                    }), "position": "", "mode": mode})
                proc = subprocess.run([driver, str(path)], input=MATRIX_TOKEN.encode(), cwd=matrix_dir,
                                      env=j.cli.env, capture_output=True, timeout=45)
                canary_free(proc.stdout + proc.stderr)
                assert proc.returncode == 0, (proc.stdout, proc.stderr)
                return json.loads(proc.stdout)

            # A fresh Matrix consumer establishes its position before accepting
            # new messages. Reopen it with no explicit cursor on both passes.
            assert drive("once-intake")["accepted"] == []
            assert not matrix_puts and not j.remote.writes
            assert drive("once-intake")["accepted"] == [event_id]
            assert cursors == [None, ["cursor-1"]]
            j.name = "matrix-" + hashlib.sha256(event_id.encode()).hexdigest()[:48]
            principal, = j.sql("SELECT principal FROM specialist_tasks WHERE task_id=?", j.name)[0]
            j.authorize(principal=principal)
            j.enrollment()
            events = j.start_job()
            assert not matrix_puts and not j.remote.writes
            j.prepare(events[0], "tasks.create")
            j.serve()
            tracker_before = j.events()
            assert tracker_before[0]["state"] == "delivered" and tracker_before[1]["state"] == "pending"
            # The Matrix lane consumes the original outbox and its acknowledgments
            # never settle any tracker version.
            assert drive("once-delivery")["delivered"]
            assert matrix_puts and j.events() == tracker_before
            assert len(j.remote.writes) == 1
        finally:
            peer.close()


def main():
    if len(sys.argv) != 4:
        raise SystemExit(__doc__)
    binary, driver, scratch = map(lambda p: Path(p).resolve(strict=True), sys.argv[1:])
    for path in (scratch, *scratch.parents):
        info = path.stat()
        assert info.st_uid in (0, os.geteuid()) and stat.S_IMODE(info.st_mode) & 0o022 == 0, path
    os.environ["NOKO_WRIKE_TMP"] = str(scratch)
    for check in (policy_denials, clean_lifecycle, approval_refusals_and_rollback, expiry_and_first_write, restart_cuts, uncertain_cases,
                  private_schema_and_sync_failure, continuous_and_revocation):
        check(binary)
        print(f"ok {check.__name__}", flush=True)
    matrix_handoff(binary, driver)
    print("ok matrix_handoff", flush=True)


if __name__ == "__main__":
    main()
