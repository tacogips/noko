"""Offline public specialist classifier cases.

Usage: NOKO_CLASSIFIER_TEST_BIN=... RAVEN_RUN_DIR=... python3 -B check.py NOKO
The test executable contains the CLI loopback test selected at runtime below.
The only online-looking traffic is Matrix TLS on 127.0.0.1 with synthetic data.
"""
import importlib.util
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import threading
import time

ROOT = Path(__file__).resolve().parents[2]
PREFIX = "Choose billing or support and return only votes."
BODY = 'Help "please"\nperhaps {{message}} ü'
CLASSIFIER_PROMPT = PREFIX + "\n" + json.dumps(BODY, ensure_ascii=False)
TOKEN = "classifier-matrix-fixture-token"
EVENT = "$classify"
TIMEOUT = 18


def module(path, name):
    spec = importlib.util.spec_from_file_location(name, path)
    imported = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(imported)
    return imported


def private_json(path, data):
    path.write_text(json.dumps(data, ensure_ascii=False))
    path.chmod(0o600)


def agent_graph(ident, literal, access):
    agent = {"id": "work", "kind": "agent"}
    if access is not None:
        agent["agentSandbox"] = access
    return {
        "format": "noko-local-v1", "id": ident, "entryStepId": "s1",
        "nodes": [{"id": "ask", "kind": "literal", "text": literal}, agent],
        "steps": [{"id": "s1", "nodeId": "ask"}, {"id": "s2", "nodeId": "work"}],
        "transitions": [{"fromStepId": "s1", "target": {"kind": "local", "toStepId": "s2"}}],
    }


def vote(ident):
    return json.dumps([{"specialistId": ident, "kind": "claim", "reason": "PRIVATE MODEL TEXT"}])


def completed_notice(task, effect):
    # The specialist Matrix completion contract includes the task state.
    return f"task {task} is completed\n\n{effect}"


class Case:
    def __init__(self, suite, name, access=None, prefix=PREFIX):
        self.suite = suite
        self.f = suite.matrix.base.Fixture(name, suite.noko)
        self.jobs = self.f.job / "jobs"
        self.f.database = self.jobs / "runtime-message-log.sqlite"
        self.policy = self.f.wd / "policy.json"
        self.transport = self.f.wd / "matrix.json"
        self.home = self.f.job / "agent-home"
        self.home.mkdir(mode=0o700)
        self.peer = self.f.job / "claude"
        self.env = {
            **self.f.env, "NOKO_MATRIX_TOKEN": TOKEN, "PYTHONDONTWRITEBYTECODE": "1",
            "XDG_CONFIG_HOME": str(self.f.home / "config"), "XDG_STATE_HOME": str(self.f.home / "state"),
            "XDG_CACHE_HOME": str(self.f.home / "cache"),
        }
        self.input_number = 0
        self.heads = {}
        self.scope = {
            "account": "acc", "room": suite.matrix.ROOM, "classifier": "triage",
            "eligible": [{"id": "billing", "workflow": "invoice"}, {"id": "support", "workflow": "help"}],
            "priority": ["support"],
        }
        private_json(self.policy, self.scope)
        private_json(self.transport, json.loads(suite.matrix.configuration()))
        for ordinal, (ident, literal, level) in enumerate((
            ("triage", prefix + "\n{{message}}", access),
            ("invoice", "{{message}}", "read-only"),
            ("help", "{{message}}", "workspace-write"),
        ), 2):
            private_json(self.f.project / f"{ident}.json", agent_graph(ident, literal, level))
            self.heads[ident] = self.catalog_change(
                "import", ident, f"{ident}.json", "--request", f"{ordinal:032x}", "--reason", "fixture"
            )
        fixture = (ROOT / "odin/flowrun/tests/claude_fixture.py").read_text()
        # Keep the existing recorded-peer protocol and process ownership. The
        # destination's authored access distinguishes the two effects without
        # changing the message passed to either destination.
        original = 'if candidate.get("prompt") == prompt:'
        assert fixture.count(original) == 1
        fixture = fixture.replace(original, '''if candidate.get("prompt") == prompt and (
            "mode" not in candidate or candidate["mode"] ==
            sys.argv[sys.argv.index("--permission-mode") + 1]
        ):''')
        self.peer.write_text(f"#!{sys.executable}\n" + suite.owned.FIXTURE_PRELUDE + fixture)
        self.peer.chmod(0o700)
        self.grant = ["--authorize-launch", "--claude", str(self.peer), "--home", str(self.home)]

    def catalog_change(self, *args):
        env = dict(self.env, NOKO_CATALOG_CONFIG=str(self.f.config), NOKO_CATALOG_STORE=str(self.f.catalog_store),
                   NOKO_CATALOG_PROJECT=str(self.f.project))
        result = subprocess.run([self.suite.noko, "workflow", "catalog", *args], cwd=self.f.project, env=env,
                                stdin=subprocess.DEVNULL, capture_output=True, timeout=TIMEOUT)
        assert result.returncode == 0, (args, result.returncode, result.stderr)
        return json.loads(result.stdout)["snapshots"][0]

    def script(self, output, action="reply", alternate=(), dest_action="reply"):
        private_json(self.home / "script.json", {"rules": [
            {"prompt": CLASSIFIER_PROMPT, "mode": "dontAsk", "action": action, "key": "classifier", "text": output},
            {"prompt": BODY, "mode": "plan", "action": dest_action, "key": "invoice", "text": "invoice-effect"},
            {"prompt": BODY, "mode": "acceptEdits", "action": dest_action, "key": "help", "text": "help-effect"},
            *alternate,
        ]})

    def argv(self, *extra, classify=True, once=True, cursor=True):
        args = ["serve", "--transport-config", str(self.transport), "--state-root", str(self.jobs), *self.grant]
        if classify:
            args += ["--classifier", str(self.policy)]
        if once:
            args.append("--once")
        if cursor:
            args += ["--cursor", "s0"]
        return [*args, *extra]

    def start(self, owner, server, argv, expected=0):
        self.input_number += 1
        path = self.f.job / f"cli-{self.input_number}.json"
        private_json(path, {"ca": str(self.suite.pki.ca_pem), "port": server.port, "argv": argv, "expect": expected})
        return owner.start([self.suite.driver],
                           cwd=self.f.wd, env={**self.env, "NOKO_CLASSIFIER_TEST_INPUT": str(path)})

    def finished(self, proc):
        ended = self.suite.owned.settle(proc, limit=TIMEOUT)
        for forbidden in (TOKEN, "PRIVATE MODEL TEXT", CLASSIFIER_PROMPT):
            assert forbidden.encode() not in ended.out + ended.err
        assert ended.code == 0 and not ended.errors and not ended.timed_out, self.suite.owned.evidence("CLI", ended)
        return ended

    def call(self, *argv, expected=0):
        proc = subprocess.run([self.suite.noko, "specialist", *argv], cwd=self.f.wd, env=self.env,
                              stdin=subprocess.DEVNULL, capture_output=True, timeout=TIMEOUT)
        assert proc.returncode == expected, (argv, proc.returncode, proc.stderr)
        assert TOKEN.encode() not in proc.stdout + proc.stderr
        return proc.stdout if expected == 0 else proc.stderr

    def launches(self):
        log = self.home / "launches.log"
        return [json.loads(line) for line in log.read_text().splitlines()] if log.exists() else []

    def until(self, proc, predicate, seconds=TIMEOUT):
        until = time.monotonic() + seconds
        while time.monotonic() < until:
            try:
                if predicate():
                    return
            except (FileNotFoundError, self.suite.matrix.sqlite3.OperationalError):
                pass
            assert proc.poll() is None, "classifier CLI exited during a barrier"
            time.sleep(0.02)
        raise AssertionError("classifier barrier expired")

    def server(self, events=(), release=None, parked=None, send=None):
        matrix = self.suite.matrix
        def put(request):
            return matrix.receipt("$receipt-" + request["path"].rsplit("/", 1)[1])

        def answer(request):
            if request["method"] == "PUT":
                return send(request) if send else put(request)
            since = matrix.since_of(request)
            if since == "s0" and (release is None or release.is_set()):
                return matrix.page("s1", events)
            if since == "s1" and parked is not None:
                # Keep the next sync in flight through the classification and
                # dispatch assertions. It cannot produce a new data_version.
                parked.wait(TIMEOUT)
            return matrix.page(since or "s0")

        return matrix.Server(*self.suite.pki.leaves["good"], script=answer)

    def owner(self):
        return self.suite.owned.Launches(self.home, limit=TIMEOUT)

    def inbound(self, body=BODY, event_id=EVENT):
        return self.suite.matrix.event(event_id, body, thread="$thread")

    def status(self, event_id=EVENT):
        return self.status_for_task(self.suite.matrix.task_of(event_id))

    def status_for_task(self, task):
        return json.loads(self.call("status", task, "--state-root", self.jobs))

    def check_result(self, target, source):
        calls = self.launches()
        assert [row["prompt"] for row in calls] == [CLASSIFIER_PROMPT, BODY]
        argv = calls[0]["argv"]
        at = argv.index("--tools")
        assert argv[at:at + 4] == ["--tools", "", "--permission-mode", "dontAsk"]
        assert argv.count("--tools") == argv.count("--permission-mode") == 1
        expected_mode = "plan" if target == "invoice" else "acceptEdits"
        dest = calls[1]["argv"]
        assert dest[dest.index("--permission-mode") + 1] == expected_mode
        assert self.f.sql("SELECT phase,source_access,restriction,length(selection_pin) FROM specialist_classifications") == [
            ("selected", source, "no-tools", 64)]
        payload, = self.f.sql("SELECT payload FROM specialist_continuations")[0]
        assert json.loads(payload) == {"body": BODY, "workflow": target}
        assert self.f.sql("SELECT state,launch_phase FROM specialist_dispatches") == [("completed", 3)]
        rows = self.f.sql("SELECT operation,state,remote_receipt_id,json_extract(payload,'$.message'),"
                          "account_id,actor_id,room_id,thread_id FROM specialist_outbox ORDER BY seq")
        assert [row[0] for row in rows] == ["queued", "ownership", "running", "completed"]
        assert all(row[1] == "delivered" and row[2] for row in rows)
        task = self.suite.matrix.task_of(EVENT)
        assert rows[-1][3] == completed_notice(task, target + "-effect"), rows[-1]
        assert all(row[4:] == ("acc", "@ann:x", self.suite.matrix.ROOM, "$thread") for row in rows)
        assert self.status()["classification"] == {"state": "selected"}
        for row in calls:
            assert self.suite.matrix.base.gone(row["pid"])
        return rows


class Suite:
    def __init__(self, noko, driver, run):
        self.noko, self.driver = noko, driver
        self.matrix = module(ROOT / "tests/matrix/check.py", "matrix")
        self.matrix.load(run)
        self.owned = self.matrix.base.owned
        pki_home = self.matrix.base.FIXTURES / "pki"
        pki_home.mkdir(mode=0o700)
        self.pki = self.matrix.Pki.generate(pki_home, domain=self.matrix.HOST)


def once(suite, name, ident, target, access, waiting=False):
    c = Case(suite, name, access)
    c.script(vote(ident))
    with c.server([c.inbound()]) as server, c.owner() as owner:
        if waiting:
            c.finished(c.start(owner, server, c.argv(classify=False)))
            assert c.launches() == []
        c.finished(c.start(owner, server, c.argv(cursor=not waiting)))
        source = "default/danger-full-access" if access is None else "stated/" + access
        before = c.check_result(target, source)
        for _ in range(2):
            c.finished(c.start(owner, server, c.argv(cursor=False)))
            assert c.check_result(target, source) == before
        puts = suite.matrix.puts(server)
        assert len(puts) == 4 and len({item["path"] for item in puts}) == 4
        task = suite.matrix.task_of(EVENT)
        notices = [json.loads(item["body"]) for item in puts]
        assert [notice["body"] for notice in notices] == [
            f"task {task} is queued",
            f"task {task} is owned by specialist-runner and queued",
            f"task {task} is running",
            completed_notice(task, target + "-effect"),
        ]
        assert all(notice["msgtype"] == "m.notice" and notice["m.relates_to"] == {
            "event_id": "$thread", "rel_type": "m.thread",
        } for notice in notices)
        assert [row[2] for row in before] == ["$receipt-" + item["path"].rsplit("/", 1)[1] for item in puts]


def continuous(suite, name, ident, target):
    c = Case(suite, name)
    c.script(vote(ident), action="gate")
    release, parked = threading.Event(), threading.Event()
    with c.server([c.inbound()], release, parked) as server, c.owner() as owner:
        proc = c.start(owner, server, c.argv(once=False, cursor=False))
        try:
            c.until(proc, lambda: c.f.sql("SELECT cursor FROM specialist_provider_cursors") == [("s0",)])
            assert c.f.sql("SELECT count(*) FROM specialist_tasks") == [(0,)]
            release.set()
            owner.launched("classifier", proc, TIMEOUT)
            phase, payload = c.f.sql("SELECT a.phase,c.payload FROM specialist_classifications a "
                                     "JOIN specialist_continuations c ON c.id=a.continuation_id")[0]
            assert phase == "reserved" and json.loads(payload) == {"body": BODY, "route": "work"}
            assert c.f.sql("SELECT count(*) FROM specialist_dispatches") == [(0,)]
            # Demonstrate renewal across the original five-second TTL.
            stale = c.f.sql("SELECT stale_after FROM specialist_service_leases")[0][0]
            c.until(proc, lambda: c.f.sql(
                "SELECT stale_after>=strftime('%Y-%m-%dT%H:%M:%SZ',?,'+5 seconds') "
                "FROM specialist_service_leases", stale
            ) == [(1,)])
            (c.home / "release-classifier").touch()
            c.until(proc, lambda: c.f.sql("SELECT count(*) FROM specialist_outbox WHERE state='delivered'") == [(4,)])
            c.check_result(target, "default/danger-full-access")
        finally:
            if proc.poll() is None:
                proc.send_signal(signal.SIGTERM)
            parked.set()
        c.finished(proc)


def refusal_cases(suite):
    c = Case(suite, "refusals")
    c.script(vote("billing"))
    for extra in (["--workflow", "help", "--specialist-config", "specialist.json"],
                  ["--variables", "{}"], ["--mock-scenario", "scenario.json"]):
        c.call(*c.argv(*extra), expected=2)
    c.call("serve", "--once", "--classifier", str(c.policy), expected=2)
    c.call("execute", "other", "--classifier", str(c.policy), expected=2)
    c.call("serve", "--once", "--classifier", str(c.policy), "--transport-config", str(c.transport), expected=2)
    false_scope = {**c.scope, "room": "!other:x"}
    private_json(c.policy, false_scope)
    assert b"classifier policy refused" in c.call(*c.argv(), expected=1)
    private_json(c.policy, c.scope)
    c.policy.chmod(0o644)
    assert b"classifier policy refused" in c.call(*c.argv(), expected=1)
    c.policy.chmod(0o600)
    private_json(c.transport, {"wrike": {"tracker": True}, **json.loads(suite.matrix.configuration())})
    c.call(*c.argv(), expected=1)
    private_json(c.transport, json.loads(suite.matrix.configuration()))
    c.policy.unlink()
    c.policy.symlink_to(c.f.wd / "specialist.json")
    c.call(*c.argv(), expected=1)
    assert c.launches() == [] and not c.jobs.exists()

    bad = Case(suite, "missing-prefix", prefix="")
    bad.script(vote("billing"))
    assert b"classifier workflow or launch grant refused" in bad.call(*bad.argv(), expected=1)
    assert bad.launches() == [] and not bad.jobs.exists()


def invalid_output_and_controls(suite):
    c = Case(suite, "held-output")
    c.script(vote("foreign"))
    controls = [c.inbound("/status", "$status"),
                suite.matrix.event("$cancel", "/cancel " + suite.matrix.task_of(EVENT), sender="@other:x", thread="$thread")]
    with c.server([c.inbound(), *controls]) as server, c.owner() as owner:
        c.finished(c.start(owner, server, c.argv(), expected=1))
        assert c.status()["classification"] == {"state": "held", "reason": "invalid_classifier_result"}
        assert len(c.launches()) == 1
        assert c.f.sql("SELECT count(*) FROM specialist_dispatches") == [(0,)]
        c.finished(c.start(owner, server, c.argv("--workflow", "help", "--specialist-config", "specialist.json",
                                                classify=False, cursor=False)))
        task = suite.matrix.task_of(EVENT)
        c.call("execute", task, "--state-root", c.jobs, *c.grant, expected=1)
        c.finished(c.start(owner, server, c.argv(cursor=False)))
        assert c.f.sql("SELECT json_type(payload,'$.workflow') FROM specialist_continuations WHERE task_id=?", task) == [(None,)]
        assert len(c.launches()) == 1


def cancel_or_timeout(suite, cancel):
    c = Case(suite, "cancel" if cancel else "timeout")
    c.script(vote("support"), action="gate")
    with c.server([c.inbound()]) as server, c.owner() as owner:
        proc = c.start(owner, server, c.argv("--deadline-ms", "3500"), expected=0 if cancel else 1)
        pid = int(owner.launched("classifier", proc, TIMEOUT))
        if cancel:
            task = suite.matrix.task_of(EVENT)
            c.call("cancel", task, "--state-root", c.jobs)
        c.finished(proc)
        assert c.f.sql("SELECT count(*) FROM specialist_dispatches") == [(0,)]
        assert suite.matrix.base.gone(pid) and len(c.launches()) == 1
        if cancel:
            assert c.status()["state"] == "cancelled"
        else:
            assert c.status()["classification"] == {"state": "held", "reason": "classifier_failed"}


def passed_cursor(suite):
    """A ready job sorts after the winner and runs while the first vote holds."""
    c = Case(suite, "dispatch-passed-winner")
    matrix = suite.matrix
    ready = "zz-existing"
    c.call("submit", ready, "--workflow", "flow", "--specialist-config", "specialist.json", "--state-root", c.jobs)
    first, winner = sorted([EVENT, "$precedes"], key=matrix.task_of)
    earlier = "unclaimed"
    alternate = [{"prompt": PREFIX + "\n" + json.dumps(earlier), "mode": "dontAsk", "action": "reply", "text": "[]"}]
    c.script(vote("billing"), action="gate", alternate=alternate)
    parked = threading.Event()
    with c.server([c.inbound(earlier, first), c.inbound(BODY, winner)], parked=parked) as server, c.owner() as owner:
        proc = c.start(owner, server, c.argv(once=False))
        try:
            owner.launched("classifier", proc, TIMEOUT)
            assert c.f.sql("SELECT state FROM specialist_dispatches WHERE task_id=?", ready) == [("completed",)]
            assert c.status(first)["classification"] == {"state": "unclaimed"}
            assert c.status(winner)["classification"] == {"state": "reserved"}
            (c.home / "release-classifier").touch()
            c.until(proc, lambda: c.f.sql("SELECT state FROM specialist_dispatches WHERE task_id=?",
                                          matrix.task_of(winner)) == [("completed",)])
            assert [row["prompt"] for row in c.launches()] == [
                PREFIX + "\n" + json.dumps(earlier), CLASSIFIER_PROMPT, BODY]
        finally:
            if proc.poll() is None:
                proc.send_signal(signal.SIGTERM)
            parked.set()
        c.finished(proc)


def recover_stranded(suite):
    c = Case(suite, "stranded")
    c.script(vote("billing"), action="gate")
    with c.server([c.inbound()]) as server, c.owner() as owner:
        first = c.start(owner, server, c.argv())
        owner.launched("classifier", first, TIMEOUT)
        assert c.status()["classification"] == {"state": "reserved"}
        rival = c.start(owner, server, c.argv(cursor=False), expected=1)
        c.finished(rival)
        first.kill()
        ended = suite.owned.settle(first, limit=TIMEOUT)
        assert ended.code == -signal.SIGKILL and not ended.errors and not ended.timed_out
        # Release the fixture behind the dead coordinator. Its result cannot
        # select a workflow, and the successor must not invoke it again.
        (c.home / "release-classifier").touch()
        suite.owned.wait_unlocked(c.home, TIMEOUT)
        wait_lease_expiry(c)
        c.finished(c.start(owner, server, c.argv(cursor=False), expected=1))
        assert c.status()["classification"] == {"state": "held", "reason": "classifier_attempt_indeterminate"}
        assert c.f.sql("SELECT count(*) FROM specialist_dispatches") == [(0,)]
        assert len(c.launches()) == 1


def changes_during_provider(suite, catalog=False):
    c = Case(suite, "changed-catalog" if catalog else "changed-policy")
    c.script(vote("support"), action="gate")
    with c.server([c.inbound()]) as server, c.owner() as owner:
        proc = c.start(owner, server, c.argv(), expected=1)
        owner.launched("classifier", proc, TIMEOUT)
        if catalog:
            private_json(c.f.project / "help-updated.json", agent_graph("help", "{{message}}", "read-only"))
            head = c.catalog_change("update", "help", "help-updated.json", "--expected", c.heads["help"],
                                    "--request", f"{8:032x}", "--reason", "fixture")
            assert head != c.heads["help"]
        else:
            private_json(c.policy, {**c.scope, "priority": ["billing"]})
        (c.home / "release-classifier").touch()
        c.finished(proc)
        assert c.status()["classification"] == {"state": "held", "reason": "classifier_authority_changed"}
        assert c.f.sql("SELECT count(*) FROM specialist_dispatches") == [(0,)]
        assert len(c.launches()) == 1


def cancel_target(suite):
    c = Case(suite, "cancel-target")
    c.script(vote("support"), dest_action="gate")
    with c.server([c.inbound()]) as server, c.owner() as owner:
        proc = c.start(owner, server, c.argv(), expected=1)
        pid = int(owner.launched("help", proc, TIMEOUT))
        assert c.status()["state"] == "running"
        c.call("cancel", suite.matrix.task_of(EVENT), "--state-root", c.jobs)
        c.finished(proc)
        # Once a dispatch starts, cancellation is fenced for reconciliation.
        assert c.status()["state"] == "cancel_requested"
        assert c.f.sql("SELECT state,launch_phase FROM specialist_dispatches") == [("recovery_required", 3)]
        assert c.f.sql("SELECT count(*) FROM specialist_outbox WHERE operation='completed' "
                       "OR instr(json_extract(payload,'$.message'), 'help-effect') > 0") == [(0,)]
        assert all("help-effect" not in json.loads(item["body"])["body"] for item in suite.matrix.puts(server))
        assert suite.matrix.base.gone(pid) and len(c.launches()) == 2


def selected_before_other_job_failure(suite):
    c = Case(suite, "selection-before-failure")
    ready = "aaa-first"
    fixed_prompt = "fixture earlier failure"
    private_json(c.f.project / "earlier.json", agent_graph("earlier", fixed_prompt, "read-only"))
    c.f.catalog("import", "earlier", "earlier.json", "--request", f"{9:032x}", "--reason", "fixture")
    c.call("submit", ready, "--workflow", "earlier", "--specialist-config", "specialist.json", "--state-root", c.jobs)
    alternate = [{"prompt": fixed_prompt, "action": "error_result", "text": "fixture failure"}]
    c.script(vote("support"), alternate=alternate)
    with c.server([c.inbound()]) as server, c.owner() as owner:
        c.finished(c.start(owner, server, c.argv(), expected=1))
        task = suite.matrix.task_of(EVENT)
        assert c.status()["state"] == "queued" and c.status()["classification"] == {"state": "selected"}
        assert c.status_for_task(ready)["state"] == "failed"
        assert c.f.sql("SELECT task_id,state,launch_phase FROM specialist_dispatches") == [
            (ready, "recovery_required", 3)]
        c.call("execute", task, "--state-root", c.jobs, *c.grant, expected=1)
        c.call("serve", "--once", "--state-root", c.jobs, *c.grant, expected=1)
        c.finished(c.start(owner, server, c.argv(cursor=False)))
        assert c.status()["state"] == "completed"
        assert [row["prompt"] for row in c.launches()] == [CLASSIFIER_PROMPT, fixed_prompt, BODY]


def retry_delivery_receipt(suite):
    c = Case(suite, "lost-receipt")
    c.script(vote("billing"))
    retried = []
    expected_notice = completed_notice(suite.matrix.task_of(EVENT), "invoice-effect")

    def reply(request):
        message = json.loads(request["body"])["body"]
        if message == expected_notice:
            retried.append((request["path"], request["body"]))
            if len(retried) == 1:
                return suite.matrix.reply(close=True)
        return suite.matrix.receipt("$receipt-" + request["path"].rsplit("/", 1)[1])

    with c.server([c.inbound()], send=reply) as server, c.owner() as owner:
        c.finished(c.start(owner, server, c.argv(), expected=1))
        assert len(retried) == 1
        assert c.status()["state"] == "completed"
        assert c.f.sql("SELECT state FROM specialist_outbox WHERE operation='completed'") == [("retryable_failure",)]
        deadline = time.monotonic() + TIMEOUT
        while c.f.sql("SELECT next_retry_at>strftime('%Y-%m-%dT%H:%M:%SZ','now') "
                      "FROM specialist_outbox WHERE operation='completed'") == [(1,)]:
            assert time.monotonic() < deadline, "delivery retry was never due"
            time.sleep(0.05)
        c.finished(c.start(owner, server, c.argv(cursor=False)))
        assert len(retried) == 2 and retried[0] == retried[1]
        rows = c.check_result("invoice", "default/danger-full-access")
        assert rows[-1][2] == "$receipt-" + retried[0][0].rsplit("/", 1)[1]
        assert len(suite.matrix.puts(server)) == 5


def recover_after_claim(suite):
    c = Case(suite, "stranded-dispatch")
    c.script(vote("support"), dest_action="gate")
    with c.server([c.inbound()]) as server, c.owner() as owner:
        first = c.start(owner, server, c.argv())
        owner.launched("help", first, TIMEOUT)
        assert c.status()["classification"] == {"state": "selected"} and c.status()["state"] == "running"
        first.kill()
        ended = suite.owned.settle(first, limit=TIMEOUT)
        assert ended.code == -signal.SIGKILL and not ended.errors and not ended.timed_out
        (c.home / "release-help").touch()
        suite.owned.wait_unlocked(c.home, TIMEOUT)
        wait_lease_expiry(c)
        c.finished(c.start(owner, server, c.argv(cursor=False)))
        assert c.f.sql("SELECT state,launch_phase FROM specialist_dispatches") == [("recovery_required", 3)]
        assert c.status()["classification"] == {"state": "selected"}
        assert len(c.launches()) == 2


def wait_lease_expiry(case):
    until = time.monotonic() + TIMEOUT
    while case.f.sql("SELECT stale_after>=strftime('%Y-%m-%dT%H:%M:%SZ','now') "
                     "FROM specialist_service_leases") == [(1,)]:
        assert time.monotonic() < until, "lease did not expire"
        time.sleep(0.1)


def main():
    assert len(sys.argv) == 2 and not sys.flags.optimize, __doc__
    run = Path(os.environ["RAVEN_RUN_DIR"]).resolve() / "specialist-classifier"
    suite = Suite(Path(sys.argv[1]).resolve(), Path(os.environ["NOKO_CLASSIFIER_TEST_BIN"]).resolve(), run)
    refusal_cases(suite)
    once(suite, "same-policy-invoice", "billing", "invoice", None)
    once(suite, "same-policy-help", "support", "help", None)
    once(suite, "stated-read", "billing", "invoice", "read-only")
    once(suite, "stated-write", "support", "help", "workspace-write", waiting=True)
    once(suite, "stated-full", "support", "help", "danger-full-access")
    continuous(suite, "continuous-invoice", "billing", "invoice")
    continuous(suite, "continuous-help", "support", "help")
    passed_cursor(suite)
    invalid_output_and_controls(suite)
    changes_during_provider(suite)
    changes_during_provider(suite, catalog=True)
    recover_stranded(suite)
    recover_after_claim(suite)
    selected_before_other_job_failure(suite)
    retry_delivery_receipt(suite)
    cancel_target(suite)
    cancel_or_timeout(suite, cancel=True)
    cancel_or_timeout(suite, cancel=False)
    print("specialist classifier offline cases passed", flush=True)


if __name__ == "__main__":
    main()
