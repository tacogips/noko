#!/usr/bin/env python3
"""Gate for schedules and routines that really fire
(docs/migration/noko-schedules.md).

Stages: the Lean axiom audit with a failure control, the Quint named runs with
the ignore-active control, the production replay with three rejected mutants,
unit and host tests by exact count with unit mutants, and the cases S1 to S12
against real noko processes with only HOME set, with one process mutant. The
only agent is the offline fixture tests/services_claude.py. No network
but owned loopback, no provider and no user data. The Lean proof, the Quint
check and the model run are in the mise task.

Run through `.raven/raven builds run` so RAVEN_RUN_DIR names private scratch.
At most two jobs run at once. S11 waits for real minutes.
"""
import atexit
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timezone
import fcntl
import http.client
import json
import os
from pathlib import Path
import re
import secrets
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time

ROOT = Path(__file__).resolve().parents[2]
sys.path.append(str(ROOT / "scripts"))
sys.path.append(str(ROOT / "tests"))
sys.path.append(str(ROOT / "tests" / "routine"))
from bound import approve as approve_routine  # noqa: E402
import check_modes  # noqa: E402
import fault_controls  # noqa: E402
import native_tests  # noqa: E402
import owned  # noqa: E402
import services_agent  # noqa: E402
import verdicts  # noqa: E402

PKG = ROOT / "odin/schedulefire"
PROOF = PKG / "proofs/Schedules.lean"
SPEC = PKG / "model.qnt"
THEOREMS = ["due_is_new", "decided_once", "clock_back_is_quiet", "skip_starts_idle", "queue_within_cap"]
NAMED = ["skip", "skip_settle", "queue", "queue_full", "cancel", "concurrent_cap", "busy", "lock", "collapse",
         "clock_back"]
# mutant: (named run, the field that must differ)
REPLAY_MUTANTS = {"ignore_overlap": ("skip", "skipped"), "stuck_clock": ("clock_back", "lastChecked"),
                  "queue_inclusive": ("queue_full", "queued")}
UNIT_MUTANTS = {"ignore_overlap": "skip_drops_while_active", "stuck_clock": "fires_on_the_second",
                "queue_inclusive": "queue_keeps_order", "newest_first": "queue_keeps_order"}
HOST_TESTS = ["slots_count_by_schedule", "offered_values_are_the_declared_ones", "overlap_names_map",
              "events_schedule_drops_the_authority_of_a_replaced_routine_store",
              "events_schedule_rejects_a_page_of_another_directory",
              "events_schedule_reopens_a_contended_store_after_the_path_moves",
              "events_schedule_drops_the_routine_rows_without_moving_them"]
ATTR = "-custom-attribute:raven_checked,raven_wrap"
LIMIT = 3600
MODEL = services_agent.MODEL
APP = ".noko/nokoapp"
EVERY_SECOND = "* * * * * *"
TESTS = re.compile(r"^@\(test\)\n(\w+) :: proc", re.M)
EVENT_ID = re.compile(r"at\.\d{8}T\d{6}Z")
ROWS = "{ eventSchedules { id kind nextFireTime overlapPolicy active queued fired skipped firing } }"
PRINT = threading.Lock()


def require(ok, *detail):
    if not ok:
        raise ValueError(" ".join(str(d) for d in detail)[:3000])


def declared(path):
    return TESTS.findall(path.read_text())


def source_rules():
    text = PROOF.read_text()
    code = "\n".join(line.split("--")[0] for line in re.sub(r"/-.*?-/", "", text, flags=re.S).splitlines())
    for banned in ("sorry", "axiom", "native_decide", "unsafe", "implemented_by", "opaque"):
        require(re.search(r"\b" + banned + r"\b", code) is None, "proof uses", banned)
    # admit is also the name of the modeled admission step, so only the tactic is refused.
    require(re.search(r"(?m)(^|by|;|·)\s*admit\s*$", code) is None, "proof uses the admit tactic")
    for theorem in THEOREMS:
        require(re.search(r"\btheorem " + theorem + r"\b", code), "missing theorem", theorem)
        require(f"#print axioms Schedules.{theorem}" in text, "no axiom audit of", theorem)


# ---------------------------------------------------------------------------
# Process fixtures
# ---------------------------------------------------------------------------

def private(path):
    path.mkdir(mode=0o700, parents=True, exist_ok=True)
    os.chmod(path, 0o700)
    return path


def put(path, data, mode=0o600):
    path.write_bytes(data.encode() if isinstance(data, str) else data)
    os.chmod(path, mode)


def compact(value):
    return json.dumps(value, separators=(",", ":"), sort_keys=True)


def wait_until(what, probe, seconds=120):
    deadline = time.monotonic() + seconds
    while True:
        value = probe()
        if value:
            return value
        require(time.monotonic() < deadline, "timed out waiting for", what)
        time.sleep(0.05)


def alive(pid):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    return True


def agent_workflow(ident, params):
    """A workflow whose agent receives the first parameter."""
    return {"format": "noko-plan-1", "id": ident, "entryStepId": "s",
            "parameters": [{"name": name, "type": "text"} for name in params],
            "nodes": [{"id": "n", "kind": "literal", "text": "context"}, {"id": "a", "kind": "agent"}],
            "steps": [{"id": "s", "nodeId": "n"},
                      {"id": "a", "nodeId": "a", "input": {"kind": "prefix", "value": {"param": params[0]}}}],
            "transitions": [{"fromStepId": "s", "target": {"kind": "local", "toStepId": "a"}}]}


LITERAL = {"format": "noko-local-v1", "id": "plain", "entryStepId": "s",
           "nodes": [{"id": "n", "kind": "literal", "text": "hi"}], "steps": [{"id": "s", "nodeId": "n"}],
           "transitions": []}


def cron(ident, workflow="triage", schedule=EVERY_SECOND, **extra):
    source = dict({"kind": "cron", "id": ident, "schedule": schedule}, **extra)
    template = {} if workflow == "plain" else {"text": "tick"}
    return source, {"id": "r-" + ident, "source": ident, "workflow": workflow, "input_template": template}


class Box:
    """A private HOME with a registered default catalog, event sources and a fixture agent."""

    def __init__(self, scratch, binary, schedules=(), extra_sources=(), extra_rules=(), *, private_catalog=False):
        self.binary = binary
        self.base = private(Path(tempfile.mkdtemp(prefix="box.", dir=scratch)))
        self.home = private(self.base / "home")
        self.cwd = private(self.base / "cwd")
        self.record = private(self.base / "record")
        private(self.base / "work")
        private(self.base / "agent-home")
        self.env = {"PATH": "/usr/bin:/bin", "HOME": str(self.home), "TMPDIR": str(private(self.base / "tmp"))}
        if private_catalog:
            private(self.home / ".noko")
            private(self.home / APP)
            self.config = private(self.base / "catalog-config")
            self.catalog = private(self.base / "catalog-store")
            self.env.update(NOKO_CATALOG_CONFIG=str(self.config), NOKO_CATALOG_STORE=str(self.catalog),
                            NOKO_CATALOG_PROJECT=str(self.cwd))
        self.command("workflow", "catalog", "init")
        self.heads = {}
        self.register(agent_workflow("triage", ["text"]), "--param", "text=seed")
        self.register(LITERAL)
        self.events = private(self.home / APP / "events")
        sources = [source for source, _ in schedules] + list(extra_sources)
        rules = [rule for _, rule in schedules] + list(extra_rules)
        put(self.events / "events.json", compact({"sources": sources, "rules": rules}))
        put(self.home / APP / "models.conf", services_agent.settings())
        self.claude = services_agent.install(self.base, self.record)
        self.grant = ["--authorize-launch", "--claude", str(self.claude), "--workdir", str(self.base / "work"),
                      "--home", str(self.base / "agent-home")]

    def register(self, workflow, *params):
        ident = workflow["id"]
        put(self.cwd / f"{ident}.json", compact(workflow))
        out = self.command("workflow", "catalog", "import", ident, f"{ident}.json", "--request",
                           secrets.token_hex(16), "--reason", "fixture", *params)
        self.heads[ident] = json.loads(out)["snapshots"][0]

    def update(self, workflow, *params):
        ident = workflow["id"]
        put(self.cwd / f"{ident}.json", compact(workflow))
        self.command("workflow", "catalog", "update", ident, f"{ident}.json", "--expected", self.heads[ident],
                     "--request", secrets.token_hex(16), "--reason", "fixture", *params)

    def run(self, *args):
        return subprocess.run([self.binary, *args], cwd=self.cwd, env=self.env, capture_output=True,
                              stdin=subprocess.DEVNULL, timeout=600)

    def command(self, *args):
        done = self.run(*args)
        require(done.returncode == 0, args[:3], done.returncode, done.stderr[-600:])
        return done.stdout

    def hold(self):
        put(self.record / "mode", "hold")

    def release(self):
        (self.record / "mode").unlink()

    def starts(self):
        ledger = self.record / "ledger"
        return [json.loads(line) for line in ledger.read_text().splitlines()] if ledger.exists() else []

    def receipts(self):
        log = self.events / "receipts.jsonl"
        if not log.exists():
            return []
        # The last line may still be in progress.
        return [json.loads(line) for line in log.read_text().split("\n")[:-1] if line]

    def runs(self):
        path = self.home / APP / "runs"
        return sorted(os.listdir(path)) if path.is_dir() else []

    def session(self, number):
        return json.loads(self.command("session", "show", str(number), "--output", "json"))


class Server:
    def __init__(self, box, *args):
        self.log = box.base / f"server-{secrets.token_hex(4)}.err"
        with self.log.open("wb") as err:
            self.process = subprocess.Popen([box.binary, "events", "serve", *args], cwd=box.cwd, env=box.env,
                                            stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=err)

        def ready(process):
            # Schedule notices can precede the ready line.
            info = json.loads(owned.wait_line(self.log, process, b'{"ready"', seconds=120, live=True))
            require(info.get("ready") is True, "not ready", info)
            self.port, self.token = info["port"], info["probe_token"]

        owned.started(self.process, ready)

    def output(self):
        return self.log.read_bytes()[-900:]

    def request(self, method, path, body=None):
        connection = http.client.HTTPConnection("127.0.0.1", self.port, timeout=300)
        try:
            connection.request(method, path, body=body, headers={
                "Content-Type": "application/json", "Authorization": f"Bearer {self.token}"})
            response = connection.getresponse()
            return response.status, json.loads(response.read())
        finally:
            connection.close()

    def rows(self):
        code, reply = self.request("POST", "/graphql", compact({"query": ROWS}))
        require(code == 200 and "errors" not in reply, "graphql", code, reply)
        return reply["data"]["eventSchedules"]

    def row(self, ident):
        found = [row for row in self.rows() if row["id"] == ident]
        require(len(found) == 1, "schedule row", ident, found)
        return found[0]

    def stopped(self):
        out, _ = self.process.communicate(timeout=300)
        require(self.process.returncode == 0 and out == b'{"stopped":true}\n', "stop", self.process.returncode,
                out, self.output())

    def terminate(self):
        self.process.send_signal(signal.SIGTERM)
        self.stopped()

    def close(self):
        owned.reap([self.process], grace=0.0)


class Serving:
    """A server that is always ended, with any fixture agent it left."""

    def __init__(self, box, *args):
        self.box, self.args = box, args

    def __enter__(self):
        self.server = Server(self.box, *self.args)
        return self.server

    def __exit__(self, _kind, failure, _trace):
        self.server.close()
        services_agent.end(self.box.record, failure)


def second_of(event_id):
    """The UTC second an event id names, computed without noko."""
    moment = datetime.strptime(event_id, "at.%Y%m%dT%H%M%SZ").replace(tzinfo=timezone.utc)
    return int(moment.timestamp())


def check_ids(receipts, started, ended):
    previous = 0
    for receipt in receipts:
        ident, envelope = receipt["event_id"], receipt["envelope"]
        require(EVENT_ID.fullmatch(ident), "event id", ident)
        require(second_of(ident) == envelope["occurred_at"], "id and time differ", receipt)
        require(started <= envelope["occurred_at"] <= ended, "time outside the test", receipt, started, ended)
        require(envelope["occurred_at"] > previous, "not increasing", receipts)
        previous = envelope["occurred_at"]


# ---------------------------------------------------------------------------
# Cases
# ---------------------------------------------------------------------------

def s1_fires(scratch, binary):
    started = int(time.time())
    box = Box(scratch, binary, [cron("tick", "plain")])
    with Serving(box, "--limit", "3") as server:
        server.stopped()
    receipts = box.receipts()
    require(len(receipts) == 3, "S1 receipts", receipts)
    check_ids(receipts, started, int(time.time()))
    for receipt in receipts:
        require(receipt["envelope"]["payload"] == {} and receipt["envelope"]["source_id"] == "tick"
                and receipt["rule_id"] == "r-tick" and receipt["outcome"]["kind"] == "dispatched", "S1", receipt)


def s2_skip_s10_http(scratch, binary):
    hook = {"kind": "webhook", "id": "hook"}
    rule = {"id": "r-hook", "source": "hook", "workflow": "plain", "input_template": {}}
    box = Box(scratch, binary, [cron("tick")], [hook], [rule])
    box.hold()
    with Serving(box, *box.grant) as server:
        wait_until("three skips or a second agent",
                   lambda: len(box.starts()) > 1 or server.row("tick")["skipped"] >= 3)
        require(len(box.starts()) == 1, "S2 second agent", box.starts())
        argv = box.starts()[0]["argv"]
        require(argv[argv.index("--model") + 1] == MODEL, "S2 model", argv)
        row = server.row("tick")
        require(row["active"] == 1 and row["kind"] == "cron" and row["overlapPolicy"] == "skip" and row["firing"],
                "S2 row", row)
        ticks = [r for r in box.receipts() if r["rule_id"] == "r-tick"]
        require(len(ticks) == 1, "S2 receipts", ticks)
        require(server.request("GET", "/healthz") == (200, {"ok": True}), "S10 health")
        code, reply = server.request("POST", "/events/emit",
                                     compact({"source_id": "hook", "event_id": "h1", "payload": {}}))
        require(code == 200 and reply["receipts"][0]["outcome"]["kind"] == "dispatched", "S10", code, reply)
        require(server.row("tick")["active"] == 1, "S10 active")
        server.terminate()


def s3_queue(scratch, binary):
    box = Box(scratch, binary, [cron("tick", overlap_policy="queue")])
    box.hold()
    with Serving(box, *box.grant) as server:
        wait_until("a full queue", lambda: (row := server.row("tick"))["queued"] == 1 and row["skipped"] >= 1)
        noted = int(time.time())
        require(len(box.starts()) == 1, "S3 second agent while the first runs", box.starts())
        box.release()
        services_agent.wake(box.record, box.starts()[0]["pid"])
        wait_until("the first run to end", lambda: box.session(1)["status"] == "completed")
        wait_until("the queued run", lambda: len(box.starts()) >= 2)
        ticks = box.receipts()
        first, second = ticks[0]["envelope"]["occurred_at"], ticks[1]["envelope"]["occurred_at"]
        require(first < second <= noted, "S3 the queued occurrence", first, second, noted)
        server.terminate()


def s4_cancel_running(scratch, binary):
    box = Box(scratch, binary, [cron("tick", schedule="*/3 * * * * *", overlap_policy="cancel-running")])
    box.hold()
    with Serving(box, *box.grant) as server:
        wait_until("a second agent", lambda: len(box.starts()) >= 2)
        first = box.starts()[0]["pid"]
        wait_until("the first agent to end", lambda: not alive(first))
        wait_until("run 1 cancelled", lambda: box.session(1)["status"] == "cancelled")
        server.terminate()


def s5_concurrent(scratch, binary):
    box = Box(scratch, binary, [cron("tick", overlap_policy="concurrent")])
    box.hold()
    with Serving(box, *box.grant) as server:
        wait_until("four runs", lambda: server.row("tick")["active"] == 4 and len(box.starts()) == 4)
        until = time.monotonic() + 3
        while time.monotonic() < until:
            require(server.row("tick")["active"] == 4 and len(box.starts()) == 4, "S5 bound", box.starts())
            time.sleep(0.1)
        server.terminate()


def s6_two_servers(scratch, binary):
    box = Box(scratch, binary, [cron("tick", "plain")])
    first = Server(box)
    try:
        wait_until("the first server to fire", box.receipts)
        second = Server(box)
        try:
            require(b"noko: events serve: another server fires these schedules\n" in second.log.read_bytes(),
                    "S6 line", second.output())
            require(second.row("tick")["firing"] is False and second.row("tick")["fired"] == 0, "S6 quiet")
            owned.crash(first.process)
            wait_until("the second server to fire", lambda: second.row("tick")["fired"] >= 1, 15)
            require(second.row("tick")["firing"] is True, "S6 firing")
            second.terminate()
        finally:
            second.close()
    finally:
        first.close()
    ids = [receipt["event_id"] for receipt in box.receipts()]
    require(len(ids) == len(set(ids)), "S6 an occurrence fired twice", ids)


def s7_read_only(scratch, binary):
    box = Box(scratch, binary, [cron("tick")])
    with Serving(box, *box.grant, "--dry-run", "--limit", "2") as server:
        server.stopped()
    require(not (box.events / "receipts.jsonl").exists() and box.runs() == [] and box.starts() == [],
            "S7 wrote or started", box.runs(), box.starts())


def s8_quiet_sources(scratch, binary):
    source, rule = cron("asleep", "plain", paused=True)
    box = Box(scratch, binary, [(source, rule)], [{"kind": "cron", "id": "ruleless", "schedule": EVERY_SECOND}])
    with Serving(box) as server:
        require(server.rows() == [], "S8 rows", server.rows())
        time.sleep(3)
        require(box.receipts() == [], "S8 fired", box.receipts())
        server.terminate()


def s9_restart(scratch, binary):
    box = Box(scratch, binary, [cron("tick", "plain")])
    with Serving(box) as server:
        wait_until("a first fire", box.receipts)
        server.terminate()
    stopped = int(time.time())
    time.sleep(3)
    restarted = int(time.time())
    before = len(box.receipts())
    with Serving(box) as server:
        wait_until("a fire after the restart", lambda: len(box.receipts()) > before)
        server.terminate()
    times = [receipt["envelope"]["occurred_at"] for receipt in box.receipts()]
    require(not [t for t in times if stopped < t < restarted], "S9 caught up", times, stopped, restarted)


def routine_create(box, store, name, workflow, task, *flags):
    out = box.command("routine", "create", "--routine-store", str(store), "--name", name, "--task", task,
                      "--workflow", workflow, "--catalog-token", box.heads[workflow], "--every", "1m",
                      "--request-id", secrets.token_hex(16), *flags)
    return json.loads(out)


def parse_utc(text):
    return int(datetime.strptime(text, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=timezone.utc).timestamp())


def s11_routine(scratch, binary):
    hook = {"kind": "webhook", "id": "hook"}
    box = Box(scratch, binary, (), [hook], private_catalog=True)
    store = private(box.base / "routines")
    box.register(agent_workflow("mail", ["task", "scheduledAt"]), "--param", "task=seed", "--param",
                 "scheduledAt=seed")
    box.register(agent_workflow("stale", ["task"]), "--param", "task=seed")
    good = routine_create(box, store, "good", "mail", "Sort synthetic mail")
    bad = routine_create(box, store, "bad", "stale", "Never runs")
    changed = agent_workflow("stale", ["task"])
    changed["nodes"][0]["text"] = "changed context"
    box.update(changed, "--param", "task=seed")

    def of(routine):
        return [r for r in box.receipts() if r["envelope"]["source_id"] == routine["id"] + "-cron"]

    with Serving(box, *box.grant, "--routine-store", str(store)) as server:
        row = server.row(good["id"] + "-cron")
        require(row["kind"] == "routine" and row["firing"] and row["overlapPolicy"] == "skip", "S11 row", row)
        wait_until("the routine to fire", lambda: of(good), 75)
        require(len(of(good)) == 1, "S11 once", of(good))
        receipt = of(good)[0]
        envelope, payload = receipt["envelope"], receipt["envelope"]["payload"]
        require(receipt["rule_id"] == good["id"] + "-binding" and receipt["outcome"]["kind"] == "dispatched",
                "S11 receipt", receipt)
        require(envelope["occurred_at"] % 60 == 0, "S11 minute", envelope)
        require(parse_utc(payload["scheduledAt"]) == envelope["occurred_at"], "S11 scheduledAt", payload)
        require(parse_utc(payload["scheduledAt"]) - parse_utc(payload["previousScheduledAt"]) == 60,
                "S11 previous", payload)
        require(payload["task"] == "Sort synthetic mail" and payload["timezone"] == "UTC"
                and "completionCriteria" not in payload and "instruction" not in payload, "S11 payload", payload)
        wait_until("the agent", box.starts)
        require("Sort synthetic mail" in box.starts()[0]["prompt"], "S11 prompt", box.starts()[0])
        box.command("routine", "disable", good["id"], "--routine-store", str(store), "--request-id",
                    secrets.token_hex(16), "--expected-revision", "1")
        opted = routine_create(box, store, "opted", "mail", "Must stop when completed",
                               "--deactivate-workflow-on-completion")
        opted_id = opted["id"] + "-cron"
        wait_until("the opted routine to be visible before completion",
                   lambda: any(r["id"] == opted_id and r["firing"] for r in server.rows()), 15)
        request = secrets.token_hex(16)
        grant, pipe = approve_routine(box.cwd, box.config, box.catalog, store, opted["id"], 1, request, box.heads["mail"])
        # Mail is the third catalog revision and holds ordinal 3. A shared pin
        # leaves launch admission usable but prevents this exclusive activation.
        fd = os.open(box.catalog / "0003", os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
        try:
            fcntl.flock(fd, fcntl.LOCK_SH | fcntl.LOCK_NB)
            completed = subprocess.run(
                [binary, "routine", "complete", opted["id"], "--routine-store", str(store), "--request-id", request,
                 "--expected-revision", "1", "--bound-deactivation", "--grant-id", grant, "--catalog-token",
                 box.heads["mail"]], cwd=box.cwd, env=box.env, input=pipe, capture_output=True, timeout=30)
            require(completed.returncode == 0, "S11 bound completion", completed)
            outcome = json.loads(completed.stdout)
            require(outcome["status"] == "completed" and outcome["workflowDeactivation"] == "failed"
                    and outcome["workflowDeactivationReason"] == "catalog-pinned", "S11 separate effect", outcome)
        finally:
            os.close(fd)
        wait_until("the completed row to disappear after refresh",
                   lambda: all(r["id"] != opted_id for r in server.rows()), 15)
        next_refusal = max(2, len(of(bad)) + 1)
        wait_until("a refusal after completion", lambda: len(of(bad)) >= next_refusal, 140)
        for refused in of(bad):
            require(refused["outcome"] == {"kind": "failed", "reason": "routine workflow changed"}, "S11 stale",
                    refused)
        require(len(of(good)) == 1, "S11 a disabled routine fired", of(good))
        require(len(box.starts()) == 1, "S11 starts", box.starts())
        require(not of(opted), "S11 completed routine fired on an active workflow", of(opted))
        server.terminate()


def s12_refused(scratch, binary):
    box = Box(scratch, binary)
    loose = box.base / "loose"
    loose.mkdir()
    os.chmod(loose, 0o755)
    for label, args, code in (
            ("open store", ["serve", "--routine-store", str(loose)], 1),
            ("relative store", ["serve", "--routine-store", "relative"], 2),
            ("emit with a store", ["emit", "hook", "--event-file", "x", "--routine-store", str(loose)], 2)):
        finished = box.run("events", *args)
        require(finished.returncode == code and finished.stdout == b"" and b'"ready"' not in finished.stderr,
                "S12", label, finished.returncode, finished.stderr[-600:])
    box.register(agent_workflow("needy", ["task", "other"]), "--param", "task=seed", "--param", "other=seed")
    finished = box.run("routine", "create", "--routine-store", str(private(box.base / "routines")), "--name", "n",
                       "--task", "t", "--workflow", "needy", "--catalog-token", box.heads["needy"], "--every", "1m",
                       "--request-id", secrets.token_hex(16))
    require(finished.returncode == 1 and finished.stderr == b"noko: routine: unapproved\n", "S12 needy",
            finished.returncode, finished.stderr[-600:])


CASES = [s1_fires, s2_skip_s10_http, s3_queue, s4_cancel_running, s5_concurrent, s6_two_servers, s7_read_only,
         s8_quiet_sources, s9_restart, s12_refused]


def run_case(case, scratch, binary):
    """One case, after which no fixture of its boxes runs or can start."""
    try:
        case(scratch, binary)
    finally:
        services_agent.close_below(scratch, sys.exception())


def private_scratch():
    """Below the per-user temporary directory, whose ancestors no other user can write."""
    user = subprocess.run(["getconf", "DARWIN_USER_TEMP_DIR"], check=True, capture_output=True,
                          timeout=30).stdout.decode().strip()
    path = Path(tempfile.mkdtemp(prefix="schedules.", dir=os.path.realpath(user))).resolve()
    path.chmod(0o700)
    atexit.register(shutil.rmtree, path, True)
    return path


SCHEDULE_COMPARISON = "decide (lastChecked < t)"


def main():
    faults = fault_controls.wanted("verify:schedules", [
        ("Lean clock comparison", PROOF, SCHEDULE_COMPARISON),
        *fault_controls.defines("SCHEDULES_MUTANT", dict.fromkeys(
            [*REPLAY_MUTANTS, *UNIT_MUTANTS, "ignore_overlap"]), PKG),
    ])
    from topic_jobs import check as topic_jobs_check

    os.chdir(ROOT)
    scratch = os.environ.get("RAVEN_RUN_DIR")
    if not scratch:
        sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
    evidence = Path(tempfile.mkdtemp(prefix="schedules-check.", dir=ROOT / ".raven"))
    work = Path(tempfile.mkdtemp(prefix="schedules.", dir=os.path.realpath(scratch)))
    (work / "tmp").mkdir(mode=0o700)
    env = dict(os.environ, TMPDIR=str(work / "tmp"), TMP=str(work / "tmp"), TEMP=str(work / "tmp"))
    cases = private_scratch()
    print("evidence", evidence.relative_to(ROOT), flush=True)

    def run(name, argv, expect_fail=False, replay=None):
        log = evidence / (name + ".log")
        with log.open("x") as output:
            result = subprocess.run([str(a) for a in argv], stdout=output, stderr=subprocess.STDOUT, env=env,
                                    cwd=ROOT, stdin=subprocess.DEVNULL, timeout=LIMIT)
        with PRINT:
            print(name, "exit", result.returncode, "log", log.relative_to(ROOT),
                  "(expected failure)" if expect_fail or replay else "", flush=True)
        text = log.read_text(errors="replace")
        if replay:
            verdicts.replay_rejected(result.returncode, text, *replay)
            return text
        require((result.returncode != 0) == expect_fail, name, "exit", result.returncode, text[-2500:])
        return text

    source_rules()
    modes = check_modes.select(("none", "speed"))
    binaries = {mode: work / f"noko-{mode}" for mode in modes}
    built = threading.Event()

    def passed(mode, name):
        with PRINT:
            print("ok  ", mode, name, flush=True)

    def proofs_and_replay():
        out = run("lean-audit", [".raven/raven", "lean", "prove", PROOF.relative_to(ROOT)])
        require("warning:" not in out.lower() and "sorryAx" not in out, "the Lean log has warnings or sorryAx")
        for used in re.findall(r"depends on axioms: \[([^\]]*)\]", out):
            extra = {a.strip() for a in used.split(",")} - {"propext", "Classical.choice", "Quot.sound"}
            require(not extra, "unexpected axioms", sorted(extra))
        if faults:
            text = PROOF.read_text()
            comparison = SCHEDULE_COMPARISON
            require(text.count(comparison) == 1, "the proof failure control lost its target")
            broken = work / "Broken.lean"
            broken.write_text(text.replace(comparison, "decide (lastChecked ≤ t)"))
            out = run("lean-failure-control", [".raven/raven", "lean", "prove", broken], expect_fail=True)
            require("error" in out, "the failure control failed for another reason")

        traces = work / "traces"
        traces.mkdir()
        run("quint-named-runs", ["quint", "test", SPEC, "--main=schedules", "--match=_run$", "--backend", "rust",
                                 "--seed=12345", "--out-itf", f"{traces}/{{test}}.itf.json"])
        out = run("quint-ignore-active", ["quint", "run", SPEC, "--main=schedules", "--init=initIgnoreActive",
                                          "--invariant=safe", "--max-samples=2000", "--max-steps=20",
                                          "--seed=12345", "--backend", "rust", "--verbosity=1"], expect_fail=True)
        require("violation" in out, "ignoring the active runs did not violate the invariant")
        named = {name: traces / f"{name}_run.itf.json" for name in NAMED}
        require(all(path.is_file() for path in named.values()), "a named trace is missing")
        replay = work / "replay"
        run("replay-build", ["odin", "build", "odin/schedulefire/replay", check_modes.tool(), "-vet", ATTR,
                             f"-out:{replay}"])
        run("replay-named", [replay, *named.values()])
        for mutant, (rejected, field) in REPLAY_MUTANTS.items() if faults else ():
            bad = work / ("replay-" + mutant)
            run("replay-build-" + mutant,
                ["odin", "build", "odin/schedulefire/replay", check_modes.tool(), "-vet", ATTR,
                 f"-define:SCHEDULES_MUTANT={mutant}", f"-out:{bad}"])
            run("replay-rejects-" + mutant, [bad, named[rejected]], replay=(named[rejected], field))

        topic_jobs_check.proofs_and_replay(run, work)

    def units():
        sources = sorted(PKG.glob("*_test.odin"))
        pure = [name for source in sources for name in declared(source)]
        host = declared(ROOT / "odin/cmd/noko/events_schedule_darwin_test.odin")
        require(len(pure) == 13 and host == HOST_TESTS, "unexpected test declarations", len(pure), host)
        binaries = native_tests.Binaries(work, run)
        for mode in modes:
            flags = ["-vet", f"-o:{mode}", ATTR, "-define:ODIN_TEST_THREADS=1",
                     "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true"]
            for label, package, names in (
                    ("decisions", "odin/schedulefire", ["schedulefire." + name for name in pure]),
                    ("options", "odin/eventsserve", ["eventsserve.routine_store_belongs_to_serve"]),
                    ("host", "odin/cmd/noko", ["main." + name for name in host]),
                    ("topic-jobs-store", "odin/topicjobs/store", [
                        "topicjobs_store.codec_refuses_allocation_failures",
                        "topicjobs_store.codec_rejects_scoped_image_changes"])):
                binaries.select(f"unit-{label}-{mode}", package, flags, names)
        for mutant, test in UNIT_MUTANTS.items() if faults else ():
            out = run("unit-rejects-" + mutant,
                      ["odin", "test", "odin/schedulefire", check_modes.tool(), ATTR, "-define:ODIN_TEST_THREADS=1",
                       f"-define:SCHEDULES_MUTANT={mutant}", f"-define:ODIN_TEST_NAMES=schedulefire.{test}",
                       f"-out:{work}/unit-{mutant}"], expect_fail=True)
            require("Finished 1 test" in out and test in out, "mutant", mutant, "was not rejected by", test)

    def processes():
        try:
            for mode, binary in binaries.items():
                run(f"build-noko-{mode}", ["odin", "build", "odin/cmd/noko", "-vet", f"-o:{mode}", ATTR,
                                           f"-out:{binary}"])
        finally:
            built.set()
        for mode, binary in binaries.items():
            for case in CASES:
                run_case(case, private(cases / f"{mode}-{case.__name__}"), str(binary))
                passed(mode, case.__name__)
        driver = work / "topic-jobs-driver"
        run("build-topic-jobs-driver", ["odin", "build", "odin/cmd/noko", "-vet", check_modes.tool(), ATTR,
                                        "-define:TOPIC_JOB_DRIVER=true", f"-out:{driver}"])
        run("topic-jobs-consumer", [sys.executable, "-B", "tests/topic_jobs/check.py", evidence / "topic-jobs",
                                   binaries[check_modes.last()], driver])
        if faults:
            mutant = work / "noko-ignore-overlap"
            run("build-noko-ignore-overlap", ["odin", "build", "odin/cmd/noko", check_modes.tool(), ATTR,
                                              "-define:SCHEDULES_MUTANT=ignore_overlap", f"-out:{mutant}"])
            try:
                run_case(s2_skip_s10_http, private(cases / "mutant"), str(mutant))
            except ValueError as rejected:
                require("S2 second agent" in str(rejected), "the mutant failed for another reason", rejected)
            else:
                require(False, "S2 did not reject ignore_overlap")

    def minutes():
        built.wait()
        for mode, binary in binaries.items():
            require(binary.is_file(), "no binary for the routine case", mode)
            run_case(s11_routine, private(cases / f"{mode}-s11"), str(binary))
            passed(mode, "s11_routine")

    # minutes mostly sleeps. It takes the place of a job that has ended and runs
    # beside the other process cases.
    with ThreadPoolExecutor(max_workers=2) as pool:
        for future in [pool.submit(job) for job in (processes, proofs_and_replay, units, minutes)]:
            future.result()
    print("schedules check passed", evidence.relative_to(ROOT))


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, KeyError, subprocess.TimeoutExpired, http.client.HTTPException,
            owned.RaceFailed, native_tests.Rejected) as error:
        print(f"{type(error).__name__}: {error}", file=sys.stderr)
        sys.exit(1)
