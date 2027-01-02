#!/usr/bin/env python3
"""Gate for events that start agent workflows
(docs/migration/noko-events-agents.md).

Stages: source rules, the Lean axiom audit with a failure control, the Quint
named runs with the spawn-before-record control, the production replay with two
rejected mutants, native unit tests by exact count with mutants, and the cases
P1 to P17 against real noko processes with only HOME set. The only agent is the
offline fixture tests/services_claude.py. No network but owned loopback,
no provider and no user data. The Lean proof, the Quint check and the model run
are in the mise task.

Run through `.raven/raven builds run` so RAVEN_RUN_DIR names private scratch.
At most two jobs run at once.
"""
import atexit
from concurrent.futures import ThreadPoolExecutor
import fcntl
import hashlib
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
import check_modes  # noqa: E402
import fault_controls  # noqa: E402
import owned  # noqa: E402
import services_agent  # noqa: E402
import verdicts  # noqa: E402

PKG = ROOT / "odin/eventsserve"
PROOF = PKG / "proofs/EventsAgents.lean"
SPEC = PKG / "agents.qnt"
THEOREMS = ["launch_needs_grant", "launch_within_limit", "no_agents_in_process", "last_wins",
            "accepted_append_fits", "admitted_line_readable", "receipt_allowance_is_tight"]
NAMED = ["launch", "ungranted", "ceiling", "mock", "spawn_failed", "absent", "crash_before_spawn",
         "crash_after_spawn", "redelivery", "stop_before_record"]
# mutant: (named run, the field that must differ)
REPLAY_MUTANTS = {"ignore_grant": ("ungranted", "verdict"), "ignore_limit": ("ceiling", "verdict"),
                  "ignore_stop": ("stop_before_record", "verdict")}
UNIT_MUTANTS = {"ignore_grant": "verdict_table", "ignore_limit": "verdict_never_exceeds_the_limit",
                "spawn_unrecorded": "launch_steps", "first_receipt": "the_last_receipt_wins",
                "ignore_stop": "a_stop_publishes_nothing"}
ATTR = "-custom-attribute:raven_checked,raven_wrap"
LIMIT = 3600
MODEL = services_agent.MODEL
APP = ".noko/nokoapp"
TESTS = re.compile(r"^@\(test\)\n(\w+) :: proc", re.M)
PRINT = threading.Lock()


def require(ok, *detail):
    if not ok:
        raise ValueError(" ".join(str(d) for d in detail)[:3000])


def declared(path):
    return TESTS.findall(path.read_text())


def source_rules():
    for source in sorted(PKG.glob("*.odin")):
        if source.name.endswith("_test.odin"):
            continue
        for imported in re.findall(r'^\s*import\s+(?:\w+\s+)?"([^"]+)"', source.read_text(), re.M):
            require(imported.startswith(("core:", "base:")), source.name, "imports", imported)
    text = PROOF.read_text()
    proof_rules(text)
    proof_rule_controls(text)


def proof_rules(text):
    code = "\n".join(line.split("--")[0] for line in re.sub(r"/-.*?-/", "", text, flags=re.S).splitlines())
    for banned in ("sorry", "admit", "axiom", "native_decide", "unsafe", "implemented_by", "opaque"):
        require(re.search(r"\b" + banned + r"\b", code) is None, "proof uses", banned)
    for theorem in THEOREMS:
        require(re.search(r"\btheorem " + theorem + r"\b", code), "missing theorem", theorem)
        require(re.search(r"^#print axioms " + theorem + r"[ \t]*$", code, re.M), "no axiom audit of", theorem)


def proof_rule_controls(text):
    """Every theorem and every print is needed. The changes exist only in memory."""
    for theorem in THEOREMS:
        printing = "#print axioms " + theorem + "\n"
        require(text.count(printing) == 1, "the source control lost the print of", theorem)
        missing = "missing theorem " + theorem
        unaudited = "no axiom audit of " + theorem
        for label, changed, expected in (
                ("declaration", re.sub(r"\btheorem " + theorem + r"\b", "", text), missing),
                ("print", text.replace(printing, ""), unaudited),
                ("commented print", text.replace(printing, "-- " + printing), unaudited)):
            require(changed != text, "the source control changed nothing:", label, theorem)
            try:
                proof_rules(changed)
            except ValueError as error:
                require(str(error) == expected, "rejected for another reason:", label, theorem, error)
            else:
                require(False, "accepted a proof without its", label, theorem)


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


def agent_workflow(ident, level=None):
    node = {"id": "a", "kind": "agent"}
    if level:
        node["agentSandbox"] = level
    return {"format": "noko-plan-1", "id": ident, "entryStepId": "s",
            "parameters": [{"name": "text", "type": "text"}],
            "nodes": [{"id": "n", "kind": "literal", "text": "context"}, node],
            "steps": [{"id": "s", "nodeId": "n"},
                      {"id": "a", "nodeId": "a", "input": {"kind": "prefix", "value": {"param": "text"}}}],
            "transitions": [{"fromStepId": "s", "target": {"kind": "local", "toStepId": "a"}}]}


LITERAL = {"format": "noko-local-v1", "id": "plain", "entryStepId": "s",
           "nodes": [{"id": "n", "kind": "literal", "text": "hi"}], "steps": [{"id": "s", "nodeId": "n"}],
           "transitions": []}


class Box:
    """A private HOME with a registered catalog, an event source and a fixture agent."""

    def __init__(self, scratch, binary, rules=("triage",)):
        self.binary = binary
        self.base = private(Path(tempfile.mkdtemp(prefix="box.", dir=scratch)))
        self.home = private(self.base / "home")
        self.cwd = private(self.base / "cwd")
        self.record = private(self.base / "record")
        private(self.base / "work")
        private(self.base / "agent-home")
        self.env = {"PATH": "/usr/bin:/bin", "HOME": str(self.home), "TMPDIR": str(private(self.base / "tmp"))}
        self.command("workflow", "catalog", "init")
        for workflow in (agent_workflow("triage"), agent_workflow("triage-ro", "read-only"), LITERAL):
            ident = workflow["id"]
            put(self.cwd / f"{ident}.json", compact(workflow))
            extra = ["--param", "text=seed"] if "parameters" in workflow else []
            self.command("workflow", "catalog", "import", ident, f"{ident}.json", "--request",
                         secrets.token_hex(16), "--reason", "fixture", *extra)
        self.events = private(self.home / APP / "events")
        put(self.events / "events.json", compact({
            "sources": [{"kind": "webhook", "id": "hook"}],
            "rules": [{"id": f"r{i + 1}", "source": "hook", "workflow": workflow,
                       "input_template": {} if workflow == "plain" else {"text": "{{ event.payload.text }}"}}
                      for i, workflow in enumerate(rules)]}))
        put(self.home / APP / "models.conf", services_agent.settings())
        self.claude = services_agent.install(self.base, self.record)
        self.grant = ["--authorize-launch", "--claude", str(self.claude), "--workdir", str(self.base / "work"),
                      "--home", str(self.base / "agent-home")]

    def run(self, *args):
        return subprocess.run([self.binary, *args], cwd=self.cwd, env=self.env, capture_output=True,
                              stdin=subprocess.DEVNULL, timeout=600)

    def command(self, *args):
        done = self.run(*args)
        require(done.returncode == 0, args[:3], done.returncode, done.stderr[-600:])
        return done.stdout

    def hold(self):
        put(self.record / "mode", "hold")

    def starts(self):
        ledger = self.record / "ledger"
        return [json.loads(line) for line in ledger.read_text().splitlines()] if ledger.exists() else []

    def receipts(self):
        log = self.events / "receipts.jsonl"
        return [json.loads(line) for line in log.read_text().splitlines()] if log.exists() else []

    def runs(self):
        path = self.home / APP / "runs"
        return sorted(os.listdir(path)) if path.is_dir() else []

    def session(self, number):
        return json.loads(self.command("session", "show", str(number), "--output", "json"))

    def event_file(self, ident, text="disk full"):
        path = self.cwd / f"{ident}.event.json"
        put(path, compact({"source_id": "hook", "event_id": ident, "occurred_at": 1, "payload": {"text": text}}))
        return str(path)


class Server:
    def __init__(self, box, *args):
        self.log = box.base / f"server-{secrets.token_hex(4)}.err"
        with self.log.open("wb") as err:
            self.process = subprocess.Popen([box.binary, "events", "serve", *args], cwd=box.cwd, env=box.env,
                                            stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=err)

        def ready(process):
            # The ready line is the first one.
            info = json.loads(owned.wait_line(self.log, process, seconds=120))
            require(info.get("ready") is True, "not ready", info)
            self.port, self.token = info["port"], info["probe_token"]

        owned.started(self.process, ready)

    def request(self, method, path, body=None):
        connection = http.client.HTTPConnection("127.0.0.1", self.port, timeout=300)
        try:
            connection.request(method, path, body=body, headers={
                "Content-Type": "application/json", "Authorization": f"Bearer {self.token}"})
            response = connection.getresponse()
            return response.status, json.loads(response.read())
        finally:
            connection.close()

    def event(self, ident, text="disk full"):
        return self.request("POST", "/events/emit",
                            compact({"source_id": "hook", "event_id": ident, "payload": {"text": text}}))

    def status(self):
        query = "{ eventsServeStatus { limitRemaining agentSandboxLimit agentRunsActive } }"
        code, reply = self.request("POST", "/graphql", compact({"query": query}))
        require(code == 200, "graphql", code, reply)
        return reply["data"]["eventsServeStatus"]

    def stopped(self):
        out, _ = self.process.communicate(timeout=300)
        require(self.process.returncode == 0 and out == b'{"stopped":true}\n', "stop", self.process.returncode,
                out, self.log.read_bytes()[-600:])

    def terminate(self):
        self.process.send_signal(signal.SIGTERM)
        self.stopped()

    def close(self):
        """Ends a server that is still running; a teardown, not a crash."""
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


def only(reply):
    require(len(reply["receipts"]) == 1, "one receipt expected", reply)
    return reply["receipts"][0]


def done(box, number, status="completed"):
    wait_until(f"run {number} {status}", lambda: box.session(number)["status"] == status)


def p1_p4_launch_and_duplicate(scratch, binary):
    box = Box(scratch, binary)
    with Serving(box, *box.grant) as server:
        code, reply = server.event("e1")
        receipt = only(reply)
        require(code == 200 and receipt["outcome"] == {"kind": "dispatched", "session_id": "1"}, "P1", reply)
        require(receipt["agent_access"] == "danger-full-access" and receipt["duplicate"] is False, "P1", receipt)
        done(box, 1)
        starts = box.starts()
        require(len(starts) == 1, "P1 starts", starts)
        require("disk full" in starts[0]["prompt"] and "seed" not in starts[0]["prompt"], "P1 prompt", starts[0])
        argv = starts[0]["argv"]
        require(argv[argv.index("--permission-mode") + 1] == "bypassPermissions", "P1 argv", argv)
        require(argv[argv.index("--model") + 1] == MODEL, "P1 model", argv)
        code, reply = server.event("e1")
        again = only(reply)
        require(code == 200 and again["duplicate"] is True and again["outcome"] == receipt["outcome"], "P4", reply)
        server.terminate()
    with Serving(box, *box.grant) as server:
        code, reply = server.event("e1")
        require(only(reply)["duplicate"] is True and only(reply)["outcome"]["session_id"] == "1", "P4 restart", reply)
        server.terminate()
    require(len(box.starts()) == 1, "P4 started twice", box.starts())


def p2_no_grant(scratch, binary):
    box = Box(scratch, binary)
    with Serving(box) as server:
        code, reply = server.event("e1")
        receipt = only(reply)
        require(code == 200 and receipt["outcome"] == {"kind": "failed", "reason": "agent launch not granted"},
                "P2", reply)
        require(receipt["agent_access"] == "none", "P2 level", receipt)
        require(server.status()["agentSandboxLimit"] is None, "P2 status")
        server.terminate()
    require(box.starts() == [] and not (box.home / APP / "runs").exists(), "P2 left something")


def p3_ceiling(scratch, binary):
    box = Box(scratch, binary, ("triage", "triage-ro"))
    with Serving(box, *box.grant, "--max-agent-sandbox", "read-only") as server:
        code, reply = server.event("e1")
        require(code == 200 and len(reply["receipts"]) == 2, "P3", reply)
        refused, ran = reply["receipts"]
        require(refused["outcome"] == {"kind": "failed", "reason": "agentSandbox exceeds the launch grant"}
                and refused["agent_access"] == "none", "P3 refusal", refused)
        require(ran["outcome"]["kind"] == "dispatched" and ran["agent_access"] == "read-only", "P3 run", ran)
        require(server.status()["agentSandboxLimit"] == "read-only", "P3 status")
        done(box, int(ran["outcome"]["session_id"]))
        server.terminate()
    starts = box.starts()
    require(len(starts) == 1, "P3 starts", starts)
    argv = starts[0]["argv"]
    require(argv[argv.index("--permission-mode") + 1] == "plan", "P3 argv", argv)


def p5_p7_p14_held_run(scratch, binary):
    box = Box(scratch, binary)
    box.hold()
    with Serving(box, *box.grant) as server:
        code, reply = server.event("e1", "secret-event-text")
        require(code == 200 and only(reply)["outcome"]["kind"] == "dispatched", "P5", reply)
        wait_until("the agent", box.starts)
        pid = box.starts()[0]["pid"]
        require(server.request("GET", "/healthz") == (200, {"ok": True}), "P5 health")
        require(server.status()["agentRunsActive"] == 1, "P5 active")
        listing = subprocess.run(["/bin/ps", "-axww", "-o", "args="], capture_output=True, timeout=60, check=True).stdout
        require(b"__agent-run" in listing, "P14 did not see the child")
        require(b"secret-event-text" not in listing and server.token.encode() not in listing, "P14 leaked argv")
        require([p.name for p in box.events.iterdir() if p.name.startswith(".agent-run.")] == [], "P14 request file")
        server.terminate()
        wait_until("the agent to end", lambda: not alive(pid))
    done(box, 1, "cancelled")


def p6_busy(scratch, binary):
    box = Box(scratch, binary)
    box.hold()
    with Serving(box, *box.grant, "--limit", "10") as server:
        for i in range(4):
            code, reply = server.event(f"e{i}")
            require(code == 200 and only(reply)["outcome"]["kind"] == "dispatched", "P6 launch", i, reply)
        lines = len(box.receipts())
        code, reply = server.event("e4")
        require(code == 503 and reply == {"error": "busy", "receipts": []}, "P6", code, reply)
        require(len(box.receipts()) == lines == 4, "P6 wrote a receipt", box.receipts())
        status = server.status()
        require(status["limitRemaining"] == 6 and status["agentRunsActive"] == 4, "P6 status", status)
        server.terminate()


def p8_limit(scratch, binary):
    box = Box(scratch, binary)
    with Serving(box, *box.grant, "--limit", "1") as server:
        code, reply = server.event("e1")
        require(code == 200 and reply["remaining"] == 0, "P8", reply)
        server.stopped()
    require(box.session(1)["status"] == "completed", "P8 the run was cancelled", box.session(1))


def p9_quiet(scratch, binary):
    box = Box(scratch, binary)
    scenario = box.cwd / "scenario.json"
    put(scenario, compact({"mode": "strict", "nodes": {"a": [{"output": "x"}]}}))
    for flags, outcome in ((["--dry-run"], {"kind": "skipped", "reason": "read-only"}),
                           (["--mock-scenario", str(scenario)],
                            {"kind": "failed", "reason": "mock agent execution unavailable"})):
        ident = flags[0].strip("-")
        with Serving(box, *box.grant, *flags) as server:
            code, reply = server.event(ident)
            require(code == 200 and only(reply)["outcome"] == outcome and only(reply)["agent_access"] == "none",
                    "P9", flags, reply)
            server.terminate()
    require(box.starts() == [] and box.runs() == [], "P9 started something", box.starts(), box.runs())


def p10_not_recorded(scratch, binary):
    box = Box(scratch, binary)
    with Serving(box, *box.grant) as server:
        os.chmod(box.claude, 0o777)
        code, reply = server.event("e1")
        require(code == 200 and only(reply)["outcome"] == {"kind": "failed", "reason": "agent run was not recorded"},
                "P10", reply)
        kinds = [line["outcome"]["kind"] for line in box.receipts()]
        require(kinds == ["dispatched", "failed"], "P10 log", kinds)
        code, reply = server.event("e1")
        again = only(reply)
        require(again["duplicate"] is True and again["outcome"]["kind"] == "failed", "P10 resend", reply)
        server.terminate()
    require(box.starts() == [], "P10 started an agent", box.starts())


def p11_crash(scratch, binary):
    box = Box(scratch, binary)
    box.hold()
    try:
        with_first = Server(box, *box.grant)
        try:
            code, reply = with_first.event("e1")
            require(code == 200 and only(reply)["outcome"]["kind"] == "dispatched", "P11", reply)
            wait_until("the agent", box.starts)
            owned.crash(with_first.process)
        finally:
            with_first.close()
        second = Server(box, *box.grant)
        try:
            code, reply = second.event("e1")
            require(code == 200 and only(reply)["duplicate"] is True, "P11 resend", reply)
            second.terminate()
        finally:
            second.close()
        require(len(box.starts()) == 1, "P11 started twice", box.starts())
    finally:
        services_agent.end(box.record, sys.exception())


def p12_emit(scratch, binary):
    box = Box(scratch, binary)
    finished = box.run("events", "emit", "hook", "--event-file", box.event_file("e1"), *box.grant)
    require(finished.returncode == 0, "P12", finished.returncode, finished.stderr[-600:])
    rows = json.loads(finished.stdout)
    require(len(rows) == 1 and rows[0]["outcome"] == {"kind": "dispatched", "session_id": "1"}, "P12", rows)
    require(len(box.starts()) == 1 and not alive(box.starts()[0]["pid"]), "P12 agent", box.starts())
    require(box.session(1)["status"] == "completed", "P12 session", box.session(1))


def p13_bad_start(scratch, binary):
    box = Box(scratch, binary)
    missing = list(box.grant)
    missing[2] = str(box.base / "absent")
    refused = [("missing executable", missing, 1), ("partial grant", box.grant[:3], 2)]
    for label, args, code in refused:
        finished = box.run("events", "serve", *args)
        require(finished.returncode == code and finished.stdout == b"" and b'"ready"' not in finished.stderr,
                "P13", label, finished.returncode, finished.stderr[-600:])
    os.unlink(box.home / APP / "models.conf")
    finished = box.run("events", "serve", *box.grant)
    require(finished.returncode == 2 and b'"ready"' not in finished.stderr, "P13 model", finished.returncode,
            finished.stderr[-600:])
    require(box.receipts() == [] and not (box.events / "receipts.jsonl").exists(), "P13 wrote a log")


def p15_two_rules(scratch, binary):
    box = Box(scratch, binary, ("plain", "triage"))
    with Serving(box, *box.grant) as server:
        code, reply = server.event("e1")
        require(code == 200 and [r["rule_id"] for r in reply["receipts"]] == ["r1", "r2"], "P15", reply)
        require([r["agent_access"] for r in reply["receipts"]] == ["none", "danger-full-access"], "P15", reply)
        require(reply["receipts"][0]["outcome"]["session_id"].startswith("local-"), "P15 local", reply)
        done(box, int(reply["receipts"][1]["outcome"]["session_id"]))
        server.terminate()


def p16_stop_loses_nothing(scratch, binary):
    box = Box(scratch, binary)
    lock = os.open(box.home / APP / "catalog/store/catalog.lock", os.O_RDWR)
    replies = []

    def post(server):
        try:
            replies.append(server.event("e1"))
        except (OSError, http.client.HTTPException):
            replies.append(None)  # the stopping server closed the connection

    sender = None
    try:
        # Dispatch waits for this lock, so nothing can run before the stop.
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        with Serving(box, *box.grant) as server:
            sender = threading.Thread(target=post, args=(server,))
            sender.start()
            # The log is created just before dispatch opens the catalog.
            wait_until("the receipt log", (box.events / "receipts.jsonl").exists)
            server.process.send_signal(signal.SIGTERM)
            server.stopped()
    finally:
        os.close(lock)  # releases the lock
        if sender is not None:
            sender.join(timeout=600)
    require(replies and (replies[0] is None or replies[0][0] == 503), "P16 reply", replies)
    require(box.receipts() == [], "P16 the stop left a receipt", box.receipts())
    require(box.runs() == [] and box.starts() == [], "P16 the stop started something", box.runs())
    with Serving(box, *box.grant) as server:
        code, reply = server.event("e1")
        receipt = only(reply)
        require(code == 200 and receipt["outcome"]["kind"] == "dispatched" and receipt["duplicate"] is False,
                "P16 resend", reply)
        done(box, int(receipt["outcome"]["session_id"]))
        server.terminate()
    require(len(box.starts()) == 1, "P16 starts", box.starts())


def p17_emit_stopped(scratch, binary):
    box = Box(scratch, binary)
    box.hold()
    process = None
    try:
        process = subprocess.Popen(
            [box.binary, "events", "emit", "hook", "--event-file", box.event_file("e1"), *box.grant],
            cwd=box.cwd, env=box.env, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        wait_until("the agent", box.starts)
        pid = box.starts()[0]["pid"]
        process.send_signal(signal.SIGINT)
        out, err = process.communicate(timeout=600)
        require(process.returncode == 130, "P17 exit", process.returncode, err[-600:])
        rows = json.loads(out)
        require(len(rows) == 1 and rows[0]["outcome"] == {"kind": "dispatched", "session_id": "1"}, "P17", rows)
        wait_until("the agent to end", lambda: not alive(pid))
        done(box, 1, "cancelled")
    finally:
        if process is not None and process.poll() is None:
            owned.reap([process], grace=0.0)
        services_agent.end(box.record, sys.exception())


def recorded_agent_source(scratch, binary):
    for authorized in (False, True):
        box = Box(scratch, binary)
        path = box.events / "events.json"
        config = json.loads(path.read_bytes())
        config["sources"] = [{"kind": "webhooky", "id": "hook", "fetch_uuid": "recorded"}]
        put(path, compact(config))
        put(box.events / "source-grants.json", compact({
            "version": 1, "grants": [{"source_id": "hook", "adapter": "webhooky", "account": "private",
                                      "config_sha256": hashlib.sha256(path.read_bytes()).hexdigest(),
                                      "recording": "relay.jsonl"}]}))
        recording = private(box.events / "recordings") / "relay.jsonl"
        raw = compact({"t": 1, "payload": {"text": "recorded-only input"}}) + "\n"
        put(recording, raw)
        argv = ["--source-grants", *(box.grant if authorized else [])]
        log = box.events / "receipts.jsonl"
        put(log, "")
        with log.open("r+b") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            with Serving(box, *argv) as server:
                state_root = box.events / "sources.v1"
                wait_until("pending relay page", lambda: [
                    p for p in state_root.iterdir() if len(p.name) == 64])
                require(not box.starts() and not box.receipts(), "source started before receipt lock")
                server.terminate()
        with Serving(box, *argv, "--limit", "1") as server:
            server.stopped()
        receipts = box.receipts()
        expected = "dispatched" if authorized else "failed"
        require(len(receipts) == 1 and receipts[0]["outcome"]["kind"] == expected, "source agent verdict", receipts)
        require(len(box.starts()) == int(authorized), "source child count", box.starts())
        if authorized:
            require("recorded-only input" in box.starts()[0]["prompt"], "source child prompt", box.starts())
        with Serving(box, *argv) as server:
            require(server.request("GET", "/healthz")[0] == 200, "source reopen")
            server.terminate()
        require(box.receipts() == receipts and len(box.starts()) == int(authorized), "source replay started a child")


CASES = [p1_p4_launch_and_duplicate, p2_no_grant, p3_ceiling, p5_p7_p14_held_run, p6_busy, p8_limit, p9_quiet,
         p10_not_recorded, p11_crash, p12_emit, p13_bad_start, p15_two_rules,
         p16_stop_loses_nothing, p17_emit_stopped, recorded_agent_source]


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
    path = Path(tempfile.mkdtemp(prefix="events-agents.", dir=os.path.realpath(user))).resolve()
    path.chmod(0o700)
    atexit.register(shutil.rmtree, path, True)
    return path


LEAN_LIMIT = "decide (level.rank ≤ limit.rank)"


def main():
    faults = fault_controls.wanted("verify:events-agents", [
        ("Lean rank", PROOF, LEAN_LIMIT),
        *fault_controls.defines("EVENTS_AGENTS_MUTANT",
                                dict.fromkeys([*REPLAY_MUTANTS, *UNIT_MUTANTS, "first_receipt"]), PKG),
    ])
    os.chdir(ROOT)
    scratch = os.environ.get("RAVEN_RUN_DIR")
    if not scratch:
        sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
    evidence = Path(tempfile.mkdtemp(prefix="events-agents-check.", dir=ROOT / ".raven"))
    work = Path(tempfile.mkdtemp(prefix="events-agents.", dir=os.path.realpath(scratch)))
    (work / "tmp").mkdir(mode=0o700)
    env = dict(os.environ, TMPDIR=str(work / "tmp"), TMP=str(work / "tmp"), TEMP=str(work / "tmp"))
    cases = private_scratch()
    print("evidence", evidence.relative_to(ROOT), flush=True)

    def run(name, argv, expect_fail=False, replay=None, tmp=None):
        log = evidence / (name + ".log")
        with log.open("x") as output:
            child_env = env if tmp is None else dict(env, TMPDIR=str(tmp), TMP=str(tmp), TEMP=str(tmp))
            result = subprocess.run([str(a) for a in argv], stdout=output, stderr=subprocess.STDOUT, env=child_env,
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

    def proofs_and_replay():
        out = run("lean-audit", [".raven/raven", "lean", "prove", PROOF.relative_to(ROOT)])
        require("warning:" not in out.lower() and "sorryAx" not in out, "the Lean log has warnings or sorryAx")
        for used in re.findall(r"depends on axioms: \[([^\]]*)\]", out):
            extra = {a.strip() for a in used.split(",")} - {"propext", "Classical.choice", "Quot.sound"}
            require(not extra, "unexpected axioms", sorted(extra))
        if faults:
            text = PROOF.read_text()
            comparison = LEAN_LIMIT
            require(text.count(comparison) == 1, "the proof failure control lost its target")
            broken = work / "Broken.lean"
            broken.write_text(text.replace(comparison, "true"))
            out = run("lean-failure-control", [".raven/raven", "lean", "prove", broken], expect_fail=True)
            require("error" in out, "the failure control failed for another reason")

        traces = work / "traces"
        traces.mkdir()
        run("quint-named-runs", ["quint", "test", SPEC, "--main=agents", "--match=_run$", "--backend", "rust",
                                 "--seed=12345", "--out-itf", f"{traces}/{{test}}.itf.json"])
        out = run("quint-spawn-first", ["quint", "run", SPEC, "--main=agents", "--init=initSpawnFirst",
                                        "--invariant=safe", "--max-samples=2000", "--max-steps=16", "--seed=12345",
                                        "--backend", "rust", "--verbosity=1"], expect_fail=True)
        require("violation" in out, "spawning before the record did not violate the invariant")
        named = {name: traces / f"{name}_run.itf.json" for name in NAMED}
        require(all(path.is_file() for path in named.values()), "a named trace is missing")
        replay = work / "replay"
        run("replay-build", ["odin", "build", "odin/eventsserve/agents_replay", check_modes.tool(), "-vet", ATTR,
                             f"-out:{replay}"])
        run("replay-named", [replay, *named.values()])
        for mutant, (rejected, field) in REPLAY_MUTANTS.items() if faults else ():
            bad = work / ("replay-" + mutant)
            run("replay-build-" + mutant,
                ["odin", "build", "odin/eventsserve/agents_replay", check_modes.tool(), "-vet", ATTR,
                 f"-define:EVENTS_AGENTS_MUTANT={mutant}", f"-out:{bad}"])
            run("replay-rejects-" + mutant, [bad, named[rejected]], replay=(named[rejected], field))

    def units():
        pure = sum(len(declared(path)) for path in sorted(PKG.glob("*_test.odin")))
        host = declared(ROOT / "odin/cmd/noko/events_agents_darwin_test.odin")
        require(pure > 0 and len(host) == 12, "unexpected test declarations", pure, host)
        for mode in check_modes.select(("none", "speed")):
            for label, package, count, extra in (
                    ("decisions", "odin/eventsserve", pure, []),
                    ("host", "odin/cmd/noko", len(host),
                     ["-define:ODIN_TEST_NAMES=" + ",".join("main." + n for n in host)])):
                name = f"unit-{label}-{mode}"
                out = run(name, ["odin", "test", package, "-vet", f"-o:{mode}", ATTR, "-define:ODIN_TEST_THREADS=1",
                                 "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", *extra, f"-out:{work}/{name}"],
                          tmp=private(cases / name))
                require(re.search(rf"Finished {count} tests?\b", out), name, "did not run exactly", count)
        for mutant, test in UNIT_MUTANTS.items() if faults else ():
            out = run("unit-rejects-" + mutant,
                      ["odin", "test", "odin/eventsserve", check_modes.tool(), ATTR, "-define:ODIN_TEST_THREADS=1",
                       f"-define:EVENTS_AGENTS_MUTANT={mutant}", f"-define:ODIN_TEST_NAMES=eventsserve.{test}",
                       f"-out:{work}/unit-{mutant}"], expect_fail=True)
            require("Finished 1 test" in out and test in out, "mutant", mutant, "was not rejected by", test)

    def processes():
        binaries = {}
        for mode in check_modes.select(("none", "speed")):
            binaries[mode] = work / f"noko-{mode}"
            run(f"build-noko-{mode}", ["odin", "build", "odin/cmd/noko", "-vet", f"-o:{mode}", ATTR,
                                       f"-out:{binaries[mode]}"])
        for mode, binary in binaries.items():
            for case in CASES:
                run_case(case, private(cases / f"{mode}-{case.__name__}"), str(binary))
                with PRINT:
                    print("ok  ", mode, case.__name__, flush=True)
        if faults:
            mutant = work / "noko-first-receipt"
            run("build-noko-first-receipt", ["odin", "build", "odin/cmd/noko", check_modes.tool(), ATTR,
                                             "-define:EVENTS_AGENTS_MUTANT=first_receipt", f"-out:{mutant}"])
            try:
                run_case(p10_not_recorded, private(cases / "mutant"), str(mutant))
            except ValueError as rejected:
                require("P10 resend" in str(rejected), "the mutant failed for another reason", rejected)
            else:
                require(False, "P10 did not reject first_receipt")

    with ThreadPoolExecutor(max_workers=2) as pool:
        for future in [pool.submit(job) for job in (proofs_and_replay, units, processes)]:
            future.result()
    print("events agents check passed", evidence.relative_to(ROOT))


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, KeyError, subprocess.TimeoutExpired, http.client.HTTPException,
            owned.RaceFailed) as error:
        print(f"{type(error).__name__}: {error}", file=sys.stderr)
        sys.exit(1)
