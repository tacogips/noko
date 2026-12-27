#!/usr/bin/env python3
"""Acceptance for local task handover packets with the real noko executable.

    check.py BINARY DRIVER [BINARY DRIVER ...]

Each pair runs the whole suite over fresh private stores in RAVEN_RUN_DIR with
an offline scripted provider and ephemeral loopback sockets. Expected digests are
computed here from the packet object, not by the code under test. DRIVER is the
same source built with RUNHOST_DRIVER=true. It only supplies the run journal
crash cut after a committed answer.

The suite stays failing while REMAINING is not empty, so an unfinished contract
cannot pass. Remove an entry only together with the check that covers it.
"""
import hashlib
import http.client
import json
import os
import sqlite3
import stat
import subprocess
import sys
import tempfile
import time
from contextlib import contextmanager
from pathlib import Path

sys.path.append(str(Path(__file__).resolve().parents[1]))
import owned  # noqa: E402

REMAINING = []
# Deadlines of an announcement and of the exit of a child.
ANNOUNCE_SECONDS = 20.0
EXIT_SECONDS = 60.0
# The servers that are held for a later request. Collected ones leave it.
HELD = []
# How long an owner has to end after its gate was opened.
GATE_SECONDS = 45.0

# Client documents copied verbatim from the historical remote client.
TAKEOVER = ("mutation($input:TakeoverTaskInput!){takeoverTask(input:$input){attemptId sessionId fence hostId expiresAt "
            "heartbeatToken heartbeatMs packet{handoverId digest resumeStepId} errors{code}}}")
HANDOVER = ("query($taskId:String!,$handoverId:String){taskHandover(taskId:$taskId,handoverId:$handoverId)"
            "{handover{handoverId digest resumeStepId} errors{code}}}")
REPORT = ("mutation($input:ReportAttemptInput!){reportAttempt(input:$input){taskState handoverId errors{code}}}")
HEARTBEAT = ("mutation($id:String!, $token:String!) { heartbeatAttempt(attemptId:$id, token:$token) "
             "{ fenced errors { code } } }")
LAUNCH = ("import os,sys\nfd=int(sys.argv[1])\nos.dup2(fd,3)\nos.set_inheritable(3,True)\n"
          "os.execv(sys.argv[2],sys.argv[2:])\n")

ROOT = Path(__file__).resolve().parents[2]
ENV = {"PATH": "/usr/bin:/bin"}
FAILURES = []
TOKEN = "ab" * 32
ERRORS = "errors { code message }"
PACKET_QUERY = ("taskHandover(%s) { handover { handoverId taskId digest reasonKind resumeStepId brief packet } "
                + ERRORS + " }")
AWAITING_FIELDS = ("{ tasks { taskId handoverId reasonKind requiredTraits needsAnswer questionText createdAt } "
                   + ERRORS + " }")


def release():
    """Collects every held server, before anything it uses is released."""
    owned.reap(HELD, grace=0.0)
    HELD.clear()


def retire(process):
    """A collected server leaves the held list. One with unread output stays."""
    if owned.collected(process) is not None and process in HELD:
        HELD.remove(process)


def clean(ended, wanted=0):
    """Refuses a host that hung, was not cleaned up or did not end as wanted.
    RaceFailed, so that a racing sender's failure is seen."""
    if ended.timed_out:
        raise owned.RaceFailed(f"the host did not exit in {EXIT_SECONDS} seconds: exit {ended.code} "
                               f"stderr {ended.err[-2000:]!r} cleanup {ended.errors}")
    if ended.errors or ended.code != wanted:
        raise owned.RaceFailed(f"the host did not end cleanly: exit {ended.code}, wanted {wanted}, "
                               f"stderr {ended.err[-2000:]!r} cleanup {ended.errors}")


def open_gate(path):
    """Opens the gate that a scripted fixture or a driver waits at."""
    path.touch()


def behind_gate(owner, home, probe):
    """Runs probe() while the scripted worker of the running owner waits at
    gate G of home, then opens the gate and collects the owner. Nothing of it
    survives this call."""
    with owned.gated(owner, lambda: open_gate(home / "release-G"), home=home, limit=GATE_SECONDS):
        deadline = time.monotonic() + 25
        while not (home / "launch-G").exists() and time.monotonic() < deadline and owner.poll() is None:
            time.sleep(0.02)
        need((home / "launch-G").exists(), "the answered worker starts")
        probe()


def behind_barrier(held, gate, label, probe):
    """Runs probe() while the running driver waits at its task barrier, then
    releases it and collects it."""
    with owned.gated(held, lambda: open_gate(gate / "release"), limit=GATE_SECONDS):
        deadline = time.monotonic() + 25
        while not (gate / "reached").exists() and time.monotonic() < deadline and held.poll() is None:
            time.sleep(0.02)
        need((gate / "reached").exists(), f"{label}: the barrier fires")
        probe()


# What a refused requestTaskHandover says on every channel.
REQUEST_CONFLICT = {"taskId": None, "taskState": None, "decisionKind": None, "requestId": None,
                    "errors": [{"code": "conflict", "message": "handover state conflicts with the request"}]}


def request_race(task, reply, command):
    """The request id of one CLI and one HTTP request for the same attempt, or
    None unless each succeeded or conflicted, one at least succeeded and all
    successes name one id. reply is (status, body) and command is (exit status,
    printed payload), where the exit is 0 for a success and 1 for a conflict."""
    status, body = reply
    data = body.get("data")
    if status != 200 or set(body) != {"data"} or not isinstance(data, dict) or set(data) != {"requestTaskHandover"}:
        return None
    exit_code, printed = command
    ids = []
    for value, code in ((data["requestTaskHandover"], None), (printed, exit_code)):
        identity = value.get("requestId") if isinstance(value, dict) else None
        if value == REQUEST_CONFLICT:
            wanted = 1
        elif isinstance(identity, str) and identity and value == {
                "taskId": task, "taskState": "running", "decisionKind": None, "requestId": identity, "errors": []}:
            wanted = 0
            ids.append(identity)
        else:
            return None
        if code is not None and code != wanted:
            return None
    return ids[0] if ids and len(set(ids)) == 1 else None


def check(cond, what):
    if not cond:
        FAILURES.append(what)
        print(f"FAIL {what}", flush=True)
    return cond


def need(cond, what):
    if not check(cond, what):
        raise SystemExit(f"FAIL setup cannot continue: {what}")


def tree(root):
    out = {}
    for path in sorted(root.rglob("*")):
        out[str(path.relative_to(root))] = hashlib.sha256(path.read_bytes()).hexdigest() if path.is_file() else "dir"
    return out


@contextmanager
def tampered(path):
    """Restores the exact bytes and mode of one file in place, keeping its inode."""
    mode = stat.S_IMODE(path.stat().st_mode)
    os.chmod(path, 0o600)
    saved = path.read_bytes()
    try:
        yield saved
    finally:
        os.chmod(path, 0o600)
        path.write_bytes(saved)
        os.chmod(path, mode)


def sql(store, statement, args=()):
    db = sqlite3.connect(store / "task.db")
    try:
        out = db.execute(statement, args).fetchall()
        db.commit()
        return out
    finally:
        db.close()


def canonical(packet):
    return json.dumps(packet, sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode()


def rewrite_packet(store, handover, change):
    """Stores a changed packet with a digest that is valid for the changed bytes."""
    (raw,), = sql(store, "SELECT packet FROM attempts WHERE handover_id=?", (handover,))
    packet = json.loads(raw)
    change(packet)
    packet["digest"] = ""
    packet["digest"] = hashlib.sha256(canonical(packet)).hexdigest()
    sql(store, "UPDATE attempts SET packet=?, digest=?, sealed_at=? WHERE handover_id=?",
        (canonical(packet), packet["digest"], packet["createdAt"], handover))


def error_code(value):
    errors = value.get("errors") or [{}]
    return errors[0].get("code")


class World:
    def __init__(self, binary, base, driver=None):
        base.mkdir(mode=0o700, exist_ok=True)
        self.binary = binary
        self.driver = driver
        self.base = base
        self.store = base / "store"
        self.home = base / "home"
        self.wd = base / "wd"
        for d in (self.store, self.home, self.wd):
            d.mkdir(mode=0o700)
            os.chmod(d, 0o700)
        # The prelude lets a gated owner's fixture be ended and waited for.
        fixture = owned.FIXTURE_PRELUDE + (ROOT / "odin/flowrun/tests/claude_fixture.py").read_text()
        self.claude = base / "claude"
        self.claude.write_text(f"#!{sys.executable}\n" + fixture)
        self.claude.chmod(0o755)
        self.script()

    def script(self, **override):
        rules = [override.get(p, {"prompt": p, "action": "reply", "text": p + "-out"})
                 for p in ("left", "right", "true", "false")]
        (self.home / "script.json").write_text(json.dumps({"rules": rules}))

    def run(self, *args):
        return subprocess.run([str(self.binary), *map(str, args)], capture_output=True, text=True, env=ENV,
                              cwd=self.base, timeout=60)

    def grant(self):
        return ["--authorize-launch", "--claude", self.claude, "--workdir", self.wd, "--home", self.home]

    def launches(self):
        log = self.home / "launches.log"
        return len(log.read_text().splitlines()) if log.exists() else 0

    def park(self, rid, decl="publish", prompt="Publish result?", fmt="noko-plan-1"):
        question = {"item": 0, "prompt": prompt, "response": "boolean"}
        if fmt == "noko-plan-1":
            question.update(id=decl, required=True)
        workflow = {
            "format": fmt, "id": "t", "entryStepId": "start",
            "nodes": [{"id": "seed", "kind": "literal", "text": "go"}, {"id": "ag", "kind": "agent"},
                      {"id": "cp", "kind": "pass"}],
            "steps": [{"id": "start", "nodeId": "seed"}, {"id": "each", "nodeId": "ag"}, {"id": "end", "nodeId": "cp"}],
            "transitions": [{"fromStepId": "start", "target": {
                "kind": "fanout", "targetStepId": "each", "joinStepId": "end",
                "fanoutDecl": {"items": ["left", "right"], "concurrency": 1, "question": question}}}],
        }
        path = self.base / f"wf{rid}.json"
        path.write_text(json.dumps(workflow))
        r = self.run("workflow", "run", "--store", self.store, "--run-id", rid, *self.grant(), path)
        view = json.loads(r.stdout) if r.stdout.startswith("{") else {}
        need(view.get("pending_question"), f"run {rid} parks: {r.returncode} {r.stdout!r} {r.stderr!r}")
        return view["pending_question"]

    def answer_args(self, rid, q, answer):
        return ["workflow", "continue", "--store", self.store, "--run-id", rid, "--question-id", q["id"],
                "--if-revision", q["revision"], "--answer", answer, *self.grant()]

    def answer_then_crash(self, rid, q, answer):
        """Commits the answer and its receipt, then loses the owner before any dispatch."""
        r = subprocess.run([str(self.driver), *map(str, self.answer_args(rid, q, answer))], capture_output=True,
                           text=True, env=dict(ENV, RH_CRASH_POINT="after_answer"), cwd=self.base, timeout=60)
        need(r.returncode == 42, f"crash cut after the answer: {r.returncode} {r.stderr!r}")

    def cancel(self, rid):
        r = self.run("workflow", "cancel", "--store", self.store, "--run-id", rid)
        need(r.returncode == 0, f"cancel run {rid}: {r.returncode} {r.stderr!r}")

    def journals(self):
        return {k: v for k, v in tree(self.store).items() if k.endswith("journal")}

    def scope(self, topic="topic:demo"):
        return ["--store", self.store, "--topic", topic]

    def write(self, leaf, expected):
        return ["--profile", "local", "--target", "local", "--operation", f"noko.task.{leaf}", "--write",
                "--expected", expected]

    def task(self, *args):
        r = self.run("task", *args)
        value = json.loads(r.stdout) if r.stdout.startswith("{") else {}
        return r.returncode, value

    def bind(self, task, rid, q, expected, topic="topic:demo"):
        return self.task("bind", *self.scope(topic), task, "--run-id", rid, "--question-id", q["id"],
                         "--if-revision", q["revision"], *self.write("bind", expected))

    def handover(self, task, generation=1, reason="manual"):
        return self.task("handover", *self.scope(), task, "--reason", reason, *self.write("handover", generation))

    def seal(self, task, request, generation=1):
        return self.task("seal", *self.scope(), task, "--request-id", request, *self.write("seal", generation))

    def sealed(self, task, rid, expected=0, **park):
        """A bound, requested and sealed pause made only with product commands."""
        q = self.park(rid, **park)
        code, value = self.bind(task, rid, q, expected)
        need(code == 0, f"bind {task}: {value}")
        code, value = self.handover(task, expected + 1)
        need(code == 0, f"request {task}: {value}")
        request = value["requestId"]
        code, value = self.seal(task, request, expected + 1)
        need(code == 0, f"seal {task}: {value}")
        return q, request, value["handoverId"]

    def lookup(self, task, handover=None, topic="topic:demo"):
        extra = ["--handover-id", handover] if handover else []
        return self.task("handovers", *self.scope(topic), task, *extra)

    def awaiting(self, *traits, topic="topic:demo"):
        return self.task("awaiting", *self.scope(topic), *[x for t in traits for x in ("--trait", t)])

    @contextmanager
    def server(self, tail):
        """One announced server. Yields a function that sends its one request and
        returns its reply only if the host then ended by itself, with status 0."""
        p = subprocess.Popen([str(self.binary), "task", "serve", *map(str, self.scope()), *map(str, tail)],
                             stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=ENV,
                             cwd=self.base)
        # The context owns the host until post hands it to the drain, which
        # collects it on every path.
        unused = True
        try:
            announced = owned.announce(p, (TOKEN + "\n").encode(), seconds=ANNOUNCE_SECONDS)
            # announce already collected a host that failed to start.
            unused = announced.port is not None
            need(unused, f"server announces: {announced.line!r} {announced.failure}")
            authority = f"127.0.0.1:{announced.port}"

            def post(document, bearer=TOKEN, variables=None):
                request = {"query": document} if variables is None else {"query": document, "variables": variables}

                def talk():
                    conn = http.client.HTTPConnection("127.0.0.1", announced.port, timeout=30)
                    try:
                        conn.request("POST", "/graphql", json.dumps(request),
                                     {"Host": authority, "Authorization": f"Bearer {bearer}",
                                      "Content-Type": "application/json"})
                        response = conn.getresponse()
                        return response.status, response.read().decode()
                    finally:
                        conn.close()

                nonlocal unused
                unused = False
                (status, body), ended = owned.drained(p, talk, EXIT_SECONDS)
                # A complete reply proves nothing about a host that then hung or
                # failed.
                clean(ended)
                return status, json.loads(body) if body.startswith("{") else {}

            post.process = p
            yield post
        finally:
            if unused:
                owned.reap([p], grace=0.0)

    def serve(self, tail, document, bearer=TOKEN):
        with self.server(tail) as post:
            return post(document, bearer)

    def request_tail(self, task, generation=1):
        return ["--profile", "request", "--task", task, "--generation", generation, "--allow", "handover", "--once"]

    def request_document(self, task):
        return ('mutation { requestTaskHandover(input: {taskId:"%s", reason:"manual"}) '
                "{ taskId taskState decisionKind requestId %s } }" % (task, ERRORS))

    def gql_request(self, task, generation=1):
        status, body = self.serve(self.request_tail(task, generation), self.request_document(task))
        return status, (body.get("data") or {}).get("requestTaskHandover")

    def gql_lookup(self, task, handover=None):
        args = f'taskId:"{task}"' + (f', handoverId:"{handover}"' if handover else "")
        status, body = self.serve(["--profile", "packet", "--task", task, "--once"], "{ " + PACKET_QUERY % args + " }")
        return status, (body.get("data") or {}).get("taskHandover")

    def gql_awaiting(self, traits=None):
        args = "" if traits is None else "(traits:%s)" % json.dumps(traits)
        status, body = self.serve(["--profile", "awaiting", "--once"],
                                  "{ tasksAwaitingHandover%s %s }" % (args, AWAITING_FIELDS))
        return status, (body.get("data") or {}).get("tasksAwaitingHandover")


def digest_ok(handover):
    packet = dict(handover["packet"])
    claimed = packet["digest"]
    packet["digest"] = ""
    return claimed == handover["digest"] == hashlib.sha256(canonical(packet)).hexdigest()


def rows(value):
    return [row["taskId"] for row in value.get("tasks", [])]


def suite(binary, base):
    w = World(binary, base)

    before = tree(w.store)
    code, value = w.awaiting()
    check(code == 0 and value == {"tasks": [], "errors": []}, f"pristine awaiting is empty: {value}")
    code, value = w.lookup("t-a")
    check(code == 0 and value == {"handover": None, "errors": []}, f"pristine lookup is null: {value}")
    check(tree(w.store) == before, "pristine reads create nothing")

    legacy = w.park(9, fmt="noko-local-v1")
    code, value = w.bind("t-l", 9, legacy, 0)
    check(code == 1 and value["errors"][0]["code"] == "invalid_input", f"legacy wait is refused: {value}")

    q1 = w.park(1)
    check(w.launches() == 0, "the pause precedes every agent launch")
    code, value = w.bind("t-a", 1, q1, 7)
    check(code == 1 and value["errors"][0]["code"] == "conflict", f"first bind needs generation zero: {value}")
    code, value = w.awaiting()
    check(code == 0 and value["tasks"] == [], f"a refused bind leaves a readable store: {value}")
    wrong = dict(q1, id=("0" if q1["id"][0] != "0" else "1") + q1["id"][1:])
    code, value = w.bind("t-a", 1, wrong, 0)
    check(code == 1, f"wrong attempt is refused: {value}")

    journals = w.journals()
    code, value = w.bind("t-a", 1, q1, 0)
    need(code == 0 and value["generation"] == "1" and value["taskState"] == "running", f"bind: {code} {value}")
    code, value = w.bind("t-a", 1, q1, 0)
    check(code == 0 and value["generation"] == "1", f"bind retry replays: {value}")
    code, value = w.bind("t-z", 1, q1, 0)
    check(code == 1 and value["errors"][0]["code"] == "conflict", f"one run binds once: {value}")

    code, value = w.handover("t-a", reason="deadline")
    check(code == 1 and value["errors"][0]["code"] == "invalid_input" and value["requestId"] is None,
          f"unsupported reason: {value}")
    code, value = w.handover("t-a", generation=2)
    check(code == 1 and value["errors"][0]["code"] == "conflict", f"stale generation: {value}")
    code, value = w.handover("t-a")
    need(code == 0 and value["requestId"] and value["taskState"] == "running" and value["decisionKind"] is None,
         f"CLI request: {code} {value}")
    request = value["requestId"]
    code, value = w.handover("t-a")
    check(code == 0 and value["requestId"] == request, f"duplicate request returns the same id: {value}")
    status, value = w.gql_request("t-a")
    check(status == 200 and value["requestId"] == request, f"HTTP sees the same request: {status} {value}")
    code, value = w.awaiting()
    check(code == 0 and value["tasks"] == [], f"an unsealed request is not listed: {value}")

    code, value = w.seal("t-a", "x-" + "0" * 32)
    check(code == 1 and value["errors"][0]["code"] == "conflict", f"foreign request id: {value}")
    code, value = w.seal("t-a", request)
    need(code == 0 and value["taskState"] == "waiting" and value["handoverId"], f"seal: {code} {value}")
    h1 = value["handoverId"]
    code, value = w.seal("t-a", request)
    check(code == 0 and value["handoverId"] == h1, f"seal retry returns the same packet: {value}")
    code, value = w.handover("t-a")
    check(code == 1 and value["errors"][0]["code"] == "conflict", f"consumed request conflicts: {value}")

    code, first = w.lookup("t-a")
    need(code == 0 and first["handover"], f"latest packet: {code} {first}")
    check(digest_ok(first["handover"]), "digest matches an independent canonical encoding")
    check(first["handover"]["reasonKind"] == "userInputRequired" and first["handover"]["resumeStepId"] == "each"
          and first["handover"]["packet"]["fromAttemptId"] == q1["id"]
          and first["handover"]["packet"]["fromSessionId"] == "1", f"packet fields: {first}")
    status, value = w.gql_lookup("t-a", h1)
    check(status == 200 and value == first, f"HTTP exact read equals the CLI read: {status} {value}")
    text = json.dumps(first)
    check(all(marker not in text for marker in (str(w.base), "left", "right")),
          f"the packet omits paths and source items: {text}")

    q2 = w.park(2, "screen", "Confirm screen access?")
    code, value = w.bind("t-b", 2, q2, 0)
    need(code == 0, f"second bind: {value}")
    status, value = w.gql_request("t-b")
    need(status == 200 and value["requestId"], f"HTTP request: {status} {value}")
    code, value = w.seal("t-b", value["requestId"])
    need(code == 0, f"CLI seal of an HTTP request: {value}")
    h2 = value["handoverId"]
    code, second = w.lookup("t-b")
    need(code == 0 and second["handover"], f"presence packet: {second}")
    check(digest_ok(second["handover"]) and second["handover"]["reasonKind"] == "userPresenceRequired"
          and second["handover"]["packet"]["reason"]["presence"]["traits"] == ["screen"], f"presence: {second}")
    for rejected in ('reason:"deadline"', 'reason:"manual", immediate:true', 'reason:"manual", target:"peer"',
                     'reason:"manual", sinks:["file"]', 'reason:"manual", sinks:["store","store"]'):
        stored = sql(w.store, "SELECT task,phase,request_id FROM attempts ORDER BY task")
        status, body = w.serve(w.request_tail("t-b"), 'mutation { requestTaskHandover(input: {taskId:"t-b", %s}) '
                               "{ requestId %s } }" % (rejected, ERRORS))
        check(status == 200 and error_code((body.get("data") or {}).get("requestTaskHandover") or {}) == "invalid_input"
              and sql(w.store, "SELECT task,phase,request_id FROM attempts ORDER BY task") == stored,
              f"rejected request input {rejected}: {status} {body}")

    code, listed = w.awaiting()
    check(code == 0 and rows(listed) == ["t-a", "t-b"], f"ascending order: {listed}")
    if rows(listed) == ["t-a", "t-b"]:
        a, b = listed["tasks"]
        check(a["needsAnswer"] is True and a["questionText"] == "Publish result?" and a["requiredTraits"] == [],
              f"input summary: {a}")
        check(b["needsAnswer"] is False and b["questionText"] is None and b["requiredTraits"] == ["screen"],
              f"presence summary: {b}")
    status, value = w.gql_awaiting()
    check(status == 200 and value == listed, f"HTTP list equals the CLI list: {value}")
    for traits, want in (([], ["t-a"]), (["other"], ["t-a"]), (["screen"], ["t-a", "t-b"])):
        status, value = w.gql_awaiting(traits)
        check(status == 200 and rows(value) == want, f"HTTP traits {traits}: {value}")
    code, value = w.awaiting("screen")
    check(code == 0 and rows(value) == ["t-a", "t-b"], f"CLI trait filter: {value}")

    code, value = w.lookup("t-a", h2)
    check(code == 1 and value["errors"][0]["code"] == "not_found" and value["handover"] is None,
          f"another task packet is not returned: {value}")
    code, value = w.lookup("t-a", topic="topic:other")
    check(code == 0 and value["handover"] is None, f"another topic sees nothing: {value}")
    code, value = w.awaiting(topic="topic:other")
    check(code == 0 and value["tasks"] == [], f"another topic lists nothing: {value}")
    status, value = w.serve(["--profile", "awaiting", "--once"], "{ tasksAwaitingHandover { tasks { taskId } } }",
                            bearer="cd" * 32)
    check(status == 401 and "data" not in value, f"wrong bearer: {status} {value}")

    check({k: v for k, v in w.journals().items() if k in journals} == journals,
          "task operations never change the run journal")
    check(w.launches() == 0, "task operations never launch")

    r = w.run(*w.answer_args(1, q1, "true"))
    check(r.returncode == 0, f"the sealed pause still continues: {r.returncode} {r.stderr!r}")
    code, value = w.awaiting()
    check(code == 0 and rows(value) == ["t-b"], f"terminal task is excluded: {value}")
    code, value = w.lookup("t-a", h1)
    check(code == 0 and value == first, f"exact history survives completion: {value}")

    q3 = w.park(3)
    code, value = w.bind("t-a", 3, q3, 1)
    need(code == 0 and value["generation"] == "2", f"successor generation: {value}")
    code, value = w.awaiting()
    check(code == 0 and rows(value) == ["t-b"], f"superseded packet is not revived: {value}")
    code, value = w.lookup("t-a")
    check(code == 0 and value == first, f"latest sealed history stays readable: {value}")

    for tail in (["handover", *w.scope(), "t-b", "--reason", "manual"],
                 ["handover", *w.scope(), "t-b", "--reason", "manual", *w.write("seal", 1)],
                 ["serve", *w.scope(), "--profile", "request", "--task", "t-b", "--generation", "1", "--once"]):
        r = w.run("task", *tail)
        check(r.returncode == 2 and r.stdout == "", f"usage refusal {tail[0]}: {r.returncode} {r.stdout!r}")

    sql(w.store, "UPDATE attempts SET digest=? WHERE handover_id=?", ("0" * 64, h2))
    code, value = w.lookup("t-b")
    check(code == 1 and value["handover"] is None and value["errors"][0]["code"] == "internal",
          f"corrupt row fails closed: {value}")
    code, value = w.awaiting()
    check(code == 1 and value["tasks"] == [], f"one corrupt row fails the whole list: {value}")
    (w.store / "task.db").unlink()
    code, value = w.awaiting()
    check(code == 1 and value["tasks"] == [], f"missing enrolled evidence fails closed: {value}")


def answered_cases(binary, driver, base):
    """A confirmed answer ends needsAnswer before the run reaches a terminal."""
    w = World(binary, base / "answered", driver)
    q1, request, h1 = w.sealed("t-a", 1)
    q2, _, _ = w.sealed("t-b", 2)
    q3, _, _ = w.sealed("t-c", 3)
    code, packet = w.lookup("t-a")
    need(code == 0 and packet["handover"], f"packet before the answer: {packet}")

    def flags(what):
        code, listed = w.awaiting()
        need(code == 0, f"{what}: awaiting reads: {listed}")
        return {row["taskId"]: (row["needsAnswer"], row["questionText"]) for row in listed["tasks"]}

    unanswered, answered = (True, "Publish result?"), (False, "Publish result?")
    check(flags("parked") == {"t-a": unanswered, "t-b": unanswered, "t-c": unanswered},
          "every pause needs an answer")

    refused = w.run(*w.answer_args(1, dict(q1, id=q2["id"]), "true"))
    check(refused.returncode == 1, f"a foreign question id is refused: {refused.returncode}")
    check(flags("refused").get("t-a") == unanswered, "a submitted but refused answer proves nothing")

    w.answer_then_crash(1, q1, "true")
    check(flags("true") == {"t-a": answered, "t-b": unanswered, "t-c": unanswered},
          "a confirmed true answer counts only for its own occurrence")
    w.answer_then_crash(2, q2, "false")
    check(flags("false") == {"t-a": answered, "t-b": answered, "t-c": unanswered},
          "a confirmed false answer counts only for its own occurrence")
    status, listed = w.gql_awaiting()
    check(status == 200 and {r["taskId"]: r["needsAnswer"] for r in listed["tasks"]}
          == {"t-a": False, "t-b": False, "t-c": True}, f"HTTP sees the confirmed answers: {status} {listed}")
    code, value = w.lookup("t-a")
    check(code == 0 and value == packet, f"the sealed packet does not change with the answer: {value}")
    code, value = w.seal("t-a", request)
    check(code == 0 and value["handoverId"] == h1, f"seal retry after the answer replays: {value}")

    # A live owner holds the run root while its worker is gated after the answer.
    w.script(true={"prompt": "true", "action": "gate", "key": "G", "text": "true-out"})
    owner = subprocess.Popen([str(binary), *map(str, w.answer_args(3, q3, "true"))], stdout=subprocess.PIPE,
                             stderr=subprocess.PIPE, env=ENV, cwd=w.base)

    def while_gated():
        check(flags("gated").get("t-c") == answered, "a live owner's confirmed answer is visible")
        code, value = w.seal("t-a", request)
        check(code == 1 and error_code(value) == "conflict" and value["handoverId"] is None,
              f"a busy run owner refuses a task write: {value}")

    behind_gate(owner, w.home, while_gated)
    check(owner.returncode == 0, f"the gated run completes: {owner.returncode}")
    check("t-c" not in flags("completed"), "the completed task leaves the list")

    # Each worker result is a file of its run. Losing one fails every read of it.
    host = w.store / "h-0000000000000003"
    paths = sorted(host.glob("r-*"))
    need(len(paths) == 2, f"expected exactly two worker result paths: {paths}")
    results = {p.read_bytes(): p for p in paths}
    need(set(results) == {b"true-out", b"right-out"}, f"two committed worker results: {sorted(results)}")
    code, whole = w.lookup("t-c")
    need(code == 0 and whole["handover"], f"packet of the completed run: {whole}")
    aside = w.base / "aside"
    for text, path in results.items():
        path.rename(aside)
        try:
            code, value = w.lookup("t-c")
            check(code == 1 and value["handover"] is None and error_code(value) == "internal",
                  f"missing result {text}: {value}")
        finally:
            aside.rename(path)
        code, value = w.lookup("t-c")
        check(code == 0 and value == whole, f"restored result {text}: {value}")


def cancelled_cases(binary, base):
    w = World(binary, base / "cancelled")
    q1 = w.park(1)
    code, value = w.bind("t-a", 1, q1, 0)
    need(code == 0, f"bind before cancel: {value}")
    q2 = w.park(2)
    code, value = w.bind("t-b", 2, q2, 0)
    need(code == 0, f"second bind before cancel: {value}")
    code, value = w.handover("t-b")
    need(code == 0, f"request before cancel: {value}")
    request = value["requestId"]
    _, _, h3 = w.sealed("t-c", 3)
    q4 = w.park(4)
    for rid in (1, 2, 3, 4):
        w.cancel(rid)
    journals = w.journals()
    code, value = w.handover("t-a")
    check(code == 1 and error_code(value) == "conflict" and value["requestId"] is None,
          f"request on a cancelled pause: {value}")
    status, value = w.gql_request("t-a")
    check(status == 200 and error_code(value) == "conflict" and value["requestId"] is None,
          f"HTTP request on a cancelled pause: {status} {value}")
    code, value = w.seal("t-b", request)
    check(code == 1 and error_code(value) == "conflict" and value["handoverId"] is None,
          f"seal of a cancelled pause: {value}")
    code, value = w.bind("t-d", 4, q4, 0)
    check(code == 1 and error_code(value) == "conflict", f"bind of a cancelled pause: {value}")
    code, value = w.awaiting()
    check(code == 0 and value["tasks"] == [], f"cancelled sealed task is excluded: {value}")
    code, value = w.lookup("t-c", h3)
    check(code == 0 and value["handover"], f"cancelled history stays readable: {value}")
    check(w.journals() == journals and w.launches() == 0, "refusals change no journal and launch nothing")


def evidence_cases(binary, driver, base):
    """Substituted run files and stored rows fail closed and recover when restored."""
    w = World(binary, base / "evidence", driver)
    q1, _, h1 = w.sealed("t-a", 1)
    q2 = w.park(2)
    code, value = w.bind("t-b", 2, q2, 0)
    need(code == 0, f"bound only task: {value}")
    code, good = w.lookup("t-a")
    need(code == 0 and good["handover"], f"baseline packet: {good}")
    code, listed = w.awaiting()
    need(code == 0 and rows(listed) == ["t-a"], f"baseline list: {listed}")

    def reads_fail(what):
        code, value = w.lookup("t-a")
        check(code == 1 and value["handover"] is None and error_code(value) == "internal", f"{what}: lookup: {value}")
        code, value = w.awaiting()
        check(code == 1 and value["tasks"] == [] and error_code(value) == "internal", f"{what}: list: {value}")

    def reads_recover(what):
        code, value = w.lookup("t-a")
        check(code == 0 and value == good, f"{what}: restored lookup: {value}")
        code, value = w.awaiting()
        check(code == 0 and value == listed, f"{what}: restored list: {value}")

    def host(rid):
        return w.store / f"h-{rid:016x}"

    def substitute(name, saved):
        if name == "source":
            need(b'"go"' in saved, "frozen source holds the seed literal")
            return saved.replace(b'"go"', b'"gp"')
        return bytes([saved[0] ^ 1]) + saved[1:]

    for name in ("source", "instance"):
        with tampered(host(1) / name) as saved:
            (host(1) / name).write_bytes(substitute(name, saved))
            reads_fail(f"substituted {name}")
        reads_recover(f"substituted {name}")
        with tampered(host(2) / name) as saved:
            (host(2) / name).write_bytes(substitute(name, saved))
            code, value = w.handover("t-b")
            check(code == 1 and error_code(value) == "internal" and value["requestId"] is None,
                  f"request over substituted {name}: {value}")

    # Only an agent or command result is a file. The literal's text is replayed
    # from the frozen source, whose substitution is refused above.
    results = sorted(p.name for p in host(1).glob("r-*"))
    check(results == [], f"a parked pause holds no result file: {results}")

    old = (host(1) / "receipt").read_bytes()
    w.answer_then_crash(1, q1, "true")
    code, good = w.lookup("t-a")
    need(code == 0 and good["handover"], f"packet after the answer: {good}")
    code, listed = w.awaiting()
    need(code == 0 and rows(listed) == ["t-a"], f"list after the answer: {listed}")
    with tampered(host(1) / "receipt"):
        (host(1) / "receipt").write_bytes(old)
        reads_fail("stale receipt")
    reads_recover("stale receipt")

    database = w.store / "task.db"

    def substituted(what, change):
        with tampered(database):
            change()
            reads_fail(what)
        reads_recover(what)

    substituted("rehashed brief", lambda: rewrite_packet(w.store, h1, lambda p: p.update(brief="Other brief.")))
    substituted("rehashed resume step", lambda: rewrite_packet(
        w.store, h1, lambda p: p["contract"].update(resumeStepId="end")))
    substituted("unknown packet member", lambda: rewrite_packet(w.store, h1, lambda p: p.update(extra=1)))
    substituted("trailing byte", lambda: sql(
        w.store, "UPDATE attempts SET packet=CAST(packet||' ' AS BLOB) WHERE handover_id=?", (h1,)))
    substituted("oversized packet", lambda: sql(
        w.store, "UPDATE attempts SET packet=zeroblob(8193) WHERE handover_id=?", (h1,)))
    substituted("missing predecessor generation", lambda: sql(
        w.store, "UPDATE attempts SET generation=2 WHERE task='t-a'"))


def tie_cases(binary, base):
    """Stored packets with one createdAt order by handover id."""
    w = World(binary, base / "ties")
    _, _, h1 = w.sealed("t-a", 1)
    _, _, h2 = w.sealed("t-b", 2)
    _, _, h3 = w.sealed("t-c", 3)
    # In the past, so the later successor seal still outranks its predecessor.
    at = "2000-01-01T00:00:00.000Z"
    ids = {h1: "t-a", h2: "t-b", h3: "t-c"}
    for handover in ids:
        rewrite_packet(w.store, handover, lambda p: p.update(createdAt=at))
    code, listed = w.awaiting()
    check(code == 0 and rows(listed) == [ids[h] for h in sorted(ids)], f"equal times order by id: {listed}")

    w.cancel(1)
    _, _, h4 = w.sealed("t-a", 4, expected=1)
    rewrite_packet(w.store, h4, lambda p: p.update(createdAt=at))
    code, value = w.lookup("t-a")
    check(code == 0 and value["handover"] and value["handover"]["handoverId"] == max(h1, h4),
          f"latest breaks an equal time by id: {value}")
    code, listed = w.awaiting()
    ids.pop(h1)
    if h4 > h1:
        ids[h4] = "t-a"
    check(code == 0 and rows(listed) == [ids[h] for h in sorted(ids)],
          f"the winner is chosen before the current filter: {listed}")


def boundary_cases(binary, base):
    w = World(binary, base / "traits")
    w.sealed("t-a", 1, decl="screen", prompt="Confirm screen access?")
    eight = ["screen", *["a" * n for n in range(1, 8)]]
    code, value = w.awaiting(*eight)
    check(code == 0 and rows(value) == ["t-a"], f"eight traits are accepted: {value}")
    code, value = w.awaiting("b" * 32)
    check(code == 0 and value["tasks"] == [], f"a 32 byte trait is accepted: {value}")
    for traits in ([*eight, "z"], ["b" * 33]):
        code, value = w.awaiting(*traits)
        check(code == 2 and value == {}, f"trait bound usage refusal: {code} {value}")
        status, value = w.gql_awaiting(traits)
        check(status == 200 and error_code(value) == "invalid_input" and value["tasks"] == [],
              f"HTTP trait bound: {status} {value}")
    code, value = w.lookup("t-" + "a" * 32)
    check(code == 0 and value["handover"] is None, f"a 32 character task id is accepted: {value}")
    code, value = w.lookup("t-" + "a" * 33)
    check(code == 2, f"a 33 character task id is refused: {code}")

    w = World(binary, base / "generations")
    for generation in range(1, 17):
        q = w.park(generation)
        code, value = w.bind("t-a", generation, q, generation - 1)
        need(code == 0 and value["generation"] == str(generation), f"generation {generation}: {value}")
        w.cancel(generation)
    q = w.park(17)
    code, value = w.bind("t-a", 17, q, 16)
    check(code == 1 and error_code(value) == "conflict", f"a seventeenth generation is refused: {value}")

    w = World(binary, base / "tasks")
    for n in range(1, 65):
        q = w.park(n)
        code, value = w.bind(f"t-n{n}", n, q, 0)
        need(code == 0, f"visible task {n}: {value}")
    q = w.park(65)
    code, value = w.bind("t-n65", 65, q, 0)
    check(code == 1 and error_code(value) == "conflict", f"a 65th visible task is refused: {value}")
    code, value = w.bind("t-n65", 65, q, 0, topic="topic:other")
    check(code == 0, f"the bound is per visible topic: {value}")
    code, value = w.awaiting()
    check(code == 0 and value["tasks"] == [], f"a full unsealed topic still reads: {value}")


def race_cases(binary, base):
    """One CLI and one HTTP request for the same attempt at the same time."""
    w = World(binary, base / "race")
    for n in range(1, 6):
        task = f"t-r{n}"
        code, value = w.bind(task, n, w.park(n), 0)
        need(code == 0, f"race bind: {value}")
        with w.server(w.request_tail(task)) as post:
            # Both are joined before this returns, and a sender that raised fails here.
            reply, cli_reply = owned.race_threads(
                [lambda: post(w.request_document(task)), lambda: w.handover(task)], unblock=[post.process.kill])
        winner = request_race(task, reply, cli_reply)
        need(winner, f"race {n}: each channel succeeds or conflicts, one identity: {cli_reply} {reply}")
        code, value = w.handover(task)
        stored = sql(w.store, "SELECT request_id FROM attempts WHERE task=?", (task,))
        check(code == 0 and value["requestId"] == winner and stored == [(winner,)],
              f"race {n}: the retry resolves to the one stored request: {value} {stored}")


def rows_of(store):
    """Every durable task row, read independently of production code."""
    if not (store / "task.db").exists():
        return {}
    names = [n for (n,) in sql(store, "SELECT name FROM sqlite_master WHERE type='table' AND name!='meta'")]
    return {n: sql(store, f"SELECT * FROM {n} ORDER BY 1,2,3") for n in sorted(names)}


def count(store, table, where="1"):
    if table not in rows_of(store):
        return 0
    return sql(store, f"SELECT count(*) FROM {table} WHERE {where}")[0][0]


def fd3(binary, args, fd, cwd, env):
    return subprocess.Popen([sys.executable, "-I", "-c", LAUNCH, str(fd), str(binary), *map(str, args)],
                            pass_fds=(fd,), stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                            env=env, cwd=cwd)


class Claim:
    """One screen packet and the operator grants of its successor."""

    def __init__(self, w, task="t-a", rid=1):
        self.w, self.task, self.rid = w, task, rid
        _, _, self.handover = w.sealed(task, rid, decl="screen", prompt="Confirm screen access?")
        code, value = w.lookup(task)
        need(code == 0 and value["handover"], f"packet to claim: {value}")
        self.packet = value["handover"]["packet"]
        self.digest = value["handover"]["digest"]

    def head(self):
        code, value = self.w.task("head", *self.w.scope(), self.task)
        need(code == 0, f"head: {value}")
        return value

    def grant(self, operation, **extra):
        head, st = self.head(), os.stat(self.w.store)
        grant = {"operation": operation, "topic": "topic:demo", "task": self.task, "revision": head["revision"],
                 "expected": head["version"], "principal": "alice", "host": "host-1",
                 "device": str(st.st_dev & 0xffffffff), "inode": str(st.st_ino)}
        return {"grant": grant, **extra}

    def take_grant(self, traits=("screen",)):
        source = {"handoverId": self.handover, "sourceAttemptId": self.packet["fromAttemptId"],
                  "sourceSessionId": self.packet["fromSessionId"], "generation": self.packet["generation"],
                  "fence": int(self.head()["fence"]), "digest": self.digest}
        return self.grant("takeoverTask", source=source, placement={"traits": list(traits)})

    def serve(self, binding, binary=None, env=None):
        """A held server, owned until post() or release(). Returns (process, port)."""
        g = binding["grant"]
        args = ["task", "serve", "--attempts", "--store", self.w.store, "--topic", "topic:demo", "--task", self.task,
                "--revision", g["revision"], "--profile", "local", "--target", "local", "--operation", g["operation"],
                "--write", "--expected", g["expected"], "--principal", "alice", "--host", "host-1", "--once"]
        read_end, write_end = os.pipe()
        try:
            try:
                os.write(write_end, json.dumps(binding).encode())
            finally:
                os.close(write_end)
            proc = fd3(binary or self.w.binary, args, read_end, self.w.base, dict(ENV, **(env or {})))
        finally:
            os.close(read_end)
        HELD.append(proc)
        # The exit that the host must then have: 42 only at a requested cut.
        proc.wanted_exit = 42 if "RH_CRASH_POINT" in (env or {}) else 0
        try:
            announced = owned.announce(proc, (TOKEN + "\n").encode(), seconds=ANNOUNCE_SECONDS)
        finally:
            retire(proc)
        need(announced.port is not None, f"{g['operation']} announces: {announced.line!r} {announced.failure}")
        return proc, announced.port

    def post(self, served, document, variables):
        proc, port = served

        def talk():
            conn = http.client.HTTPConnection("127.0.0.1", port, timeout=30)
            try:
                conn.request("POST", "/graphql", json.dumps({"query": document, "variables": variables}),
                             {"Host": f"127.0.0.1:{port}", "Authorization": f"Bearer {TOKEN}",
                              "Content-Type": "application/json"})
                return conn.getresponse().read().decode()
            except (OSError, http.client.HTTPException):
                return ""
            finally:
                conn.close()

        try:
            body, ended = owned.drained(proc, talk, EXIT_SECONDS)
        finally:
            retire(proc)
        clean(ended, proc.wanted_exit)
        data = (json.loads(body).get("data") or {}) if body.startswith("{") else {}
        return ended.code, data, ended.err.decode("utf-8", "replace")

    def take_with_client(self, served):
        """`noko task takeover` against one held server. Returns (client exit,
        its stdout, its stderr, the token it wrote to FD 3, host exit). A client
        that completed is not drained again, whatever fails after it."""
        proc, port = served
        read_end, write_end = os.pipe()
        try:
            with owned.exchanging(proc), os.fdopen(read_end, "rb") as pipe:
                try:
                    client = fd3(self.w.binary, ["task", "takeover", self.task, "--handover-id", self.handover,
                                                 "--endpoint", f"http://127.0.0.1:{port}/graphql"], write_end,
                                 self.w.base, ENV)
                finally:
                    os.close(write_end)
                completed = []

                def talk():
                    got = client.communicate((TOKEN + "\n").encode(), timeout=EXIT_SECONDS)
                    completed.append(got)
                    return got

                try:
                    (out, err), host = owned.drained(proc, talk, EXIT_SECONDS)
                except BaseException as error:
                    # A client that was not drained is still owned here.
                    if not completed:
                        [left] = owned.reap([client], grace=0.0)
                        error.add_note(owned.evidence("client", left))
                    raise
                clean(host, proc.wanted_exit)
                token = pipe.read().decode().strip()
        finally:
            # After a fallback of the host too, also when the client never started.
            retire(proc)
        return client.returncode, out, err, token, host.code

    def call(self, binding, document, variables, binary=None, env=None):
        return self.post(self.serve(binding, binary, env), document, variables)

    def take(self, binding=None, **how):
        variables = {"input": {"taskId": self.task, "handoverId": None, "traits": None, "principal": None,
                               "forceOrphan": False}}
        code, data, err = self.call(binding or self.take_grant(), TAKEOVER, variables, **how)
        return code, data.get("takeoverTask") or {}, err

    def lease(self, got):
        return {"attemptId": got["attemptId"], "sessionId": got["sessionId"],
                "generation": self.packet["generation"] + 1, "fence": got["fence"]}

    def beat(self, got, token=None, lease=None, **how):
        binding = self.grant("heartbeatAttempt", lease=lease or self.lease(got))
        code, data, err = self.call(binding, HEARTBEAT,
                                    {"id": got["attemptId"], "token": token or got["heartbeatToken"]}, **how)
        return code, data.get("heartbeatAttempt") or {}, err

    def evidence(self, got, output="implemented"):
        now = int(time.time() * 1000)
        snapshot = {"schema": "local-terminal-1", "sessionId": got["sessionId"], "parentSessionId": None,
                    "workflowId": self.packet["workflow"]["revision"], "status": "completed", "startedMs": now,
                    "endedMs": now + 1, "priorExecutionIds": [self.packet["fromSessionId"]],
                    "steps": [{"stepId": "each", "executionId": "e1", "status": "completed", "output": output,
                               "outputDigest": hashlib.sha256(output.encode()).hexdigest()}]}
        return snapshot

    def settle_grant(self, got, snapshot):
        report = {"mode": "settle", "snapshotDigest": hashlib.sha256(canonical(snapshot)).hexdigest(),
                  "deliverables": []}
        return self.grant("reportAttempt", lease=self.lease(got), report=report)

    def report(self, got, snapshot, binding, **how):
        variables = {"input": {"attemptId": got["attemptId"], "token": got["heartbeatToken"], "snapshot": snapshot,
                               "deliverables": []}}
        code, data, err = self.call(binding, REPORT, variables, **how)
        return code, data.get("reportAttempt") or {}, err


def claim_cases(binary, base):
    """Real packet into claimed work, heartbeat, report, replay and denials."""
    w = World(binary, base / "claim")
    c = Claim(w)
    status, value = w.gql_lookup("t-a", c.handover)
    check(status == 200 and value["handover"]["digest"] == c.digest, f"HTTP reads the claimed packet: {value}")
    with w.server(["--profile", "packet", "--task", "t-a", "--once"]) as post:
        status, body = post(HANDOVER, variables={"taskId": "t-a", "handoverId": c.handover})
    check(status == 200 and body["data"]["taskHandover"]["handover"]["digest"] == c.digest,
          f"historical selection set: {status} {body}")

    before = rows_of(w.store)
    code, got, _ = c.take(c.take_grant(traits=()))
    check(error_code(got) == "unauthorized" and rows_of(w.store) == before, f"missing trait is refused: {got}")
    stale = c.take_grant()
    stale["source"]["digest"] = "0" * 64
    code, got, _ = c.take(stale)
    check(error_code(got) == "conflict" and rows_of(w.store) == before, f"changed digest is refused: {got}")

    racing = c.take_grant()
    second = c.serve(racing)
    code, got, _ = c.take(racing)
    need(code == 0 and got.get("heartbeatToken") and got["errors"] == [], f"claim: {code} {got}")
    check(got["fence"] == 2 and got["hostId"] == "host-1" and got["heartbeatMs"] == 15000
          and got["packet"] == {"handoverId": c.handover, "digest": c.digest, "resumeStepId": "each"},
          f"claim payload: {got}")
    claimed = rows_of(w.store)
    code, data, _ = c.post(second, TAKEOVER, {"input": {"taskId": "t-a"}})
    check(error_code(data.get("takeoverTask") or {}) == "conflict" and rows_of(w.store) == claimed,
          f"one claim winner: {data}")
    check(count(w.store, "successors") == 1, "one successor")
    database = (w.store / "task.db").read_bytes()
    check(got["heartbeatToken"].encode() not in database, "the lease token is not stored")
    check(sql(w.store, "SELECT verifier FROM successors")[0][0]
          == hashlib.sha256(got["heartbeatToken"].encode()).digest(), "stored verifier")
    code, value = w.awaiting()
    check(code == 0 and value["tasks"] == [], f"a spent seal is not awaiting: {value}")
    code, value = w.bind("t-a", 2, w.park(2), 2)
    check(code == 1 and error_code(value) == "conflict", f"an outstanding successor blocks rebind: {value}")

    code, beat, _ = c.beat(got, token="A" * 43)
    check(error_code(beat) == "unauthorized" and rows_of(w.store) == claimed, f"wrong token: {beat}")
    for member, wrong in (("sessionId", "s-other"), ("generation", 1), ("fence", 1)):
        code, beat, _ = c.beat(got, lease=dict(c.lease(got), **{member: wrong}))
        check(error_code(beat) == "unauthorized" and rows_of(w.store) == claimed, f"wrong {member}: {beat}")
    for member in ("revision", "expected"):
        binding = c.grant("heartbeatAttempt", lease=c.lease(got))
        binding["grant"][member] = str(int(binding["grant"][member]) - 1)
        _, data, _ = c.call(binding, HEARTBEAT, {"id": got["attemptId"], "token": got["heartbeatToken"]})
        check(error_code(data.get("heartbeatAttempt") or {}) == "conflict" and rows_of(w.store) == claimed,
              f"stale {member}: {data}")
    time.sleep(0.01)
    code, beat, _ = c.beat(got)
    check(beat.get("errors") == [] and beat.get("fenced") is False, f"heartbeat: {beat}")

    snapshot = c.evidence(got)
    before = rows_of(w.store)
    broken = dict(snapshot, steps=[])
    _, value, _ = c.report(got, broken, c.settle_grant(got, broken))
    check(error_code(value) == "invalid_input" and rows_of(w.store) == before, f"incomplete work: {value}")
    settling = c.settle_grant(got, snapshot)
    _, done, _ = c.report(got, snapshot, settling)
    need(done == {"taskState": "done", "handoverId": c.handover, "errors": []}, f"report: {done}")
    settled = rows_of(w.store)
    check(count(w.store, "successors", "phase=2 AND fence=3 AND length(verifier)=0") == 1, "settled row")

    receipt = c.grant("reportAttempt", lease=c.lease(got), report={"mode": "receipt"})
    for label, binding in (("settle grant", settling), ("receipt grant", receipt)):
        _, again, _ = c.report(got, snapshot, binding)
        check(again == done and rows_of(w.store) == settled, f"retry with {label}: {again}")
    _, value, _ = c.report(got, c.evidence(got, "changed"), receipt)
    check(error_code(value) == "conflict" and rows_of(w.store) == settled, f"changed report: {value}")
    _, beat, _ = c.beat(got)
    check(error_code(beat) == "conflict" and rows_of(w.store) == settled, f"stale caller: {beat}")

    w.sealed("t-b", 3)
    before = rows_of(w.store)
    _, again, _ = c.report(got, snapshot, settling)
    check(again == done and rows_of(w.store) == before, f"retry after unrelated edits: {again}")

    with tampered(w.store / "task.db"):
        sql(w.store, "UPDATE successors SET receipt_verifier=zeroblob(32)")
        damaged = rows_of(w.store)
        _, value, _ = c.report(got, snapshot, settling)
        check(value.get("taskState") is None and value.get("errors") and rows_of(w.store) == damaged,
              f"damaged receipt: {value}")
    _, again, _ = c.report(got, snapshot, settling)
    check(again == done, f"restored receipt: {again}")

    # The CLI client claims a second real seal on a fresh root.
    w = World(binary, base / "claim-cli")
    c = Claim(w)
    client_code, out, err, token, host_code = c.take_with_client(c.serve(c.take_grant()))
    check(host_code == 0 and client_code == 0 and len(token) == 43, f"CLI claim: {err!r}")
    check(token.encode() not in out + err and count(w.store, "successors") == 1, "CLI claim output and effect")

    # An unanswered input question cannot be taken over.
    w = World(binary, base / "claim-input")
    w.sealed("t-a", 1)
    c = Claim.__new__(Claim)
    c.w, c.task = w, "t-a"
    code, value = w.lookup("t-a")
    c.packet, c.digest = value["handover"]["packet"], value["handover"]["digest"]
    c.handover = value["handover"]["handoverId"]
    before = rows_of(w.store)
    _, got, _ = c.take()
    check(error_code(got) == "conflict" and rows_of(w.store) == before, f"unresolved input: {got}")


def placement_cases(binary, base):
    """Request data may only confirm trusted placement. The token selection is optional."""
    w = World(binary, base / "placement")
    c = Claim(w)
    before = rows_of(w.store)
    for extra in ({"principal": "mallory"}, {"hostId": "host-2"}, {"traits": ["gpu"]}, {"traits": []}):
        _, data, _ = c.call(c.take_grant(), TAKEOVER, {"input": dict({"taskId": "t-a"}, **extra)})
        check(error_code(data.get("takeoverTask") or {}) == "unauthorized" and rows_of(w.store) == before,
              f"placement mismatch {extra}: {data}")

    document = ("mutation($input:TakeoverTaskInput!){takeoverTask(input:$input){attemptId fence hostId "
                "errors{code}}}")
    matching = {"taskId": "t-a", "principal": "alice", "hostId": "host-1", "traits": ["screen"]}
    _, data, _ = c.call(c.take_grant(), document, {"input": matching})
    got = data.get("takeoverTask") or {}
    check(got.get("errors") == [] and got.get("fence") == 2 and got.get("hostId") == "host-1"
          and count(w.store, "successors") == 1, f"claim without a token selection: {data}")
    spent = rows_of(w.store)
    _, again, _ = c.take()
    check(error_code(again) == "conflict" and again.get("heartbeatToken") is None and rows_of(w.store) == spent,
          f"an unselected token is not recovered: {again}")


def settlement_cases(binary, base):
    """Two hosts holding one settle grant agree. An expired lease neither renews, settles nor replays."""
    w = World(binary, base / "settlement")
    c = Claim(w)
    _, got, _ = c.take()
    need(got.get("errors") == [], f"claim before settlement: {got}")
    snapshot = c.evidence(got)
    settling = c.settle_grant(got, snapshot)

    def expired(what, call):
        with tampered(w.store / "task.db"):
            sql(w.store, "UPDATE successors SET expiry_ms=authorized_ms+1")
            time.sleep(0.02)
            held = rows_of(w.store)
            _, value, _ = call()
            check(error_code(value) == "conflict" and rows_of(w.store) == held, f"expired {what}: {value}")

    expired("heartbeat", lambda: c.beat(got))
    expired("report", lambda: c.report(got, snapshot, settling))
    _, beat, _ = c.beat(got)
    check(beat.get("errors") == [], f"restored lease renews: {beat}")

    settling = c.settle_grant(got, snapshot)
    second = c.serve(settling)
    _, done, _ = c.report(got, snapshot, settling)
    need(done.get("taskState") == "done", f"first of two identical reports: {done}")
    settled = rows_of(w.store)
    variables = {"input": {"attemptId": got["attemptId"], "token": got["heartbeatToken"], "snapshot": snapshot,
                           "deliverables": []}}
    _, data, _ = c.post(second, REPORT, variables)
    check(data.get("reportAttempt") == done and rows_of(w.store) == settled, f"second identical report: {data}")
    expired("replay", lambda: c.report(got, snapshot, settling))
    _, again, _ = c.report(got, snapshot, settling)
    check(again == done and rows_of(w.store) == settled, f"restored replay: {again}")


def request_default_cases(binary, base):
    """Absent, null and store-only optional request members are accepted."""
    for n, extra in enumerate(("immediate:false", "immediate:null, target:null, sinks:null", "sinks:[]",
                               'sinks:["store"]')):
        w = World(binary, base / f"defaults-{n}")
        need(w.bind("t-a", 1, w.park(1), 0)[0] == 0, "bind before default request")
        status, body = w.serve(w.request_tail("t-a"), 'mutation { requestTaskHandover(input: {taskId:"t-a", '
                               'reason:"manual", %s}) { requestId %s } }' % (extra, ERRORS))
        value = (body.get("data") or {}).get("requestTaskHandover") or {}
        check(status == 200 and value.get("errors") == [] and value.get("requestId")
              and count(w.store, "attempts", "phase=2") == 1, f"accepted request input {extra}: {status} {body}")


def crash_cases(binary, driver, base):
    """Cuts around every task commit and reply leave zero or one effect."""
    effects = {"bind": ("attempts", "1"), "request": ("attempts", "phase=2"), "seal": ("attempts", "phase=3")}
    for point in ("before_commit", "after_commit", "before_reply"):
        cut = {"RH_CRASH_POINT": "task_" + point}
        expected = 0 if point == "before_commit" else 1
        for op, (table, where) in effects.items():
            w = World(binary, base / f"cut-{op}-{point}")
            q = w.park(1)
            args = ["bind", *w.scope(), "t-a", "--run-id", 1, "--question-id", q["id"], "--if-revision",
                    q["revision"], *w.write("bind", 0)]
            if op != "bind":
                need(w.bind("t-a", 1, q, 0)[0] == 0, "bind before cut")
                args = ["handover", *w.scope(), "t-a", "--reason", "manual", *w.write("handover", 1)]
            if op == "seal":
                code, value = w.handover("t-a")
                need(code == 0, f"request before cut: {value}")
                args = ["seal", *w.scope(), "t-a", "--request-id", value["requestId"], *w.write("seal", 1)]
            r = subprocess.run([str(driver), "task", *map(str, args)], capture_output=True, text=True,
                               env=dict(ENV, **cut), cwd=w.base, timeout=60)
            check(r.returncode == 42 and r.stdout == "", f"{op} {point} fires: {r.returncode}")
            check(count(w.store, table, where) == expected, f"{op} {point} effect count")
            code, value = w.task(*args)
            check(code == 0 and count(w.store, table, where) == 1, f"{op} {point} retry: {value}")

        cut_env = {"binary": driver, "env": cut}
        w = World(binary, base / f"cut-claim-{point}")
        c = Claim(w)
        code, got, _ = c.take(**cut_env)
        check(code == 42 and count(w.store, "successors") == expected, f"claim {point}: {code}")
        code, got, _ = c.take()
        check(count(w.store, "successors") == 1 and (got.get("errors") == []) == (expected == 0),
              f"claim {point} retry: {got}")

        w = World(binary, base / f"cut-beat-{point}")
        c = Claim(w)
        _, got, _ = c.take()
        need(got.get("errors") == [], f"claim before beat cut: {got}")
        expiry = sql(w.store, "SELECT expiry_ms FROM successors")
        time.sleep(0.01)
        code, _, _ = c.beat(got, **cut_env)
        check(code == 42 and (sql(w.store, "SELECT expiry_ms FROM successors") != expiry) == (expected == 1),
              f"beat {point}: {code}")
        _, value, _ = c.beat(got)
        check(value.get("errors") == [] and count(w.store, "successors") == 1, f"beat {point} retry: {value}")

        snapshot = c.evidence(got)
        binding = c.settle_grant(got, snapshot)
        code, _, _ = c.report(got, snapshot, binding, **cut_env)
        check(code == 42 and count(w.store, "successors", "phase=2") == expected, f"settle {point}: {code}")
        _, value, _ = c.report(got, snapshot, binding)
        check(value.get("taskState") == "done" and count(w.store, "successors", "phase=2") == 1,
              f"settle {point} retry: {value}")


def injected_cases(binary, driver, base):
    """Allocation, SQL and sync faults. Every injection must fire."""
    w = World(binary, base / "faults")
    need(w.bind("t-a", 1, w.park(1), 0)[0] == 0, "bind before faults")
    code, value = w.handover("t-a")
    need(code == 0, f"request before faults: {value}")
    request = value["requestId"]
    args = ["task", "seal", *w.scope(), "t-a", "--request-id", request, *w.write("seal", 1)]
    database = w.store / "task.db"

    def run(env):
        return subprocess.run([str(driver), *map(str, args)], capture_output=True, text=True, env=dict(ENV, **env),
                              cwd=w.base, timeout=60)

    for name, limit in (("RH_TASK_ALLOC", 4000), ("RH_TASK_SQL_FAIL", 200)):
        fired = 0
        with tampered(database):
            for n in range(1, limit):
                before = rows_of(w.store)
                r = run({name: str(n)})
                check("allocation imbalance" not in r.stderr, f"{name}={n} releases memory")
                if r.returncode == 0:
                    break
                fired += 1
                if not check(r.returncode == 1 and rows_of(w.store) == before, f"{name}={n}: {r.returncode}"):
                    break
            check(fired > 0 and r.returncode == 0, f"{name} fired {fired} times and then succeeded")

    r = run({"RH_TASK_FAULT": "sync_before"})
    check(r.returncode == 1 and count(w.store, "attempts", "phase=3") == 0, f"failed sync rolls back: {r.stdout}")
    r = run({"RH_TASK_FAULT": "sync_after"})
    check(r.returncode == 1 and count(w.store, "attempts", "phase=3") == 1, f"uncertain commit: {r.stdout}")
    code, value = w.seal("t-a", request)
    check(code == 0 and count(w.store, "attempts", "phase=3") == 1, f"uncertain commit resolves: {value}")

    w = World(binary, base / "faults-claim")
    c = Claim(w)
    _, got, _ = c.take(binary=driver, env={"RH_TASK_FAULT": "sync_before"})
    check(got.get("errors") and count(w.store, "successors") == 0, f"claim rollback: {got}")
    _, got, _ = c.take(binary=driver, env={"RH_TASK_FAULT": "sync_after"})
    check(got.get("errors") == [] and count(w.store, "successors") == 1, f"uncertain claim resolves: {got}")


def owner_cases(binary, driver, base):
    """The owner lock is replaced, then taken over, before the commit."""
    for label in ("replaced", "changed"):
        w = World(binary, base / f"owner-{label}")
        need(w.bind("t-a", 1, w.park(1), 0)[0] == 0, "bind before owner change")
        gate = w.base / "gate"
        gate.mkdir(mode=0o700)
        args = ["task", "handover", *w.scope(), "t-a", "--reason", "manual", *w.write("handover", 1)]
        held = subprocess.Popen([str(driver), *map(str, args)], stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                env=dict(ENV, RH_TASK_BARRIER=str(gate)), cwd=w.base)

        def replace_owner():
            lock = w.store / "owner.lock"
            lock.unlink()
            lock.touch(mode=0o600)
            os.chmod(lock, 0o600)
            if label == "changed":
                code, value = w.handover("t-a")
                check(code == 1 and error_code(value) == "conflict", f"second owner waits on the store: {value}")

        behind_barrier(held, gate, label, replace_owner)
        out = owned.collected(held).out
        check(held.returncode == 1 and b'"conflict"' in out, f"{label} owner refuses: {held.returncode} {out!r}")
        check(count(w.store, "attempts", "phase=2") == 0, f"{label} owner published nothing")
        code, value = w.handover("t-a")
        check(code == 0 and count(w.store, "attempts", "phase=2") == 1, f"{label}: reacquire: {value}")


def tail_cases(binary, driver, base):
    """An answer past the confirmed receipt never ends needsAnswer."""
    w = World(binary, base / "tail", driver)
    q1, _, _ = w.sealed("t-a", 1)
    q2, _, _ = w.sealed("t-b", 2)

    def flags():
        code, listed = w.awaiting()
        return code, {r["taskId"]: r["needsAnswer"] for r in listed.get("tasks", [])}, error_code(listed)

    for rid, q, answer, after in ((1, q1, "true", {"t-a": False, "t-b": True}),
                                  (2, q2, "false", {"t-a": False, "t-b": False})):
        receipt = w.store / f"h-{rid:016x}" / "receipt"
        unconfirmed = receipt.read_bytes()
        w.answer_then_crash(rid, q, answer)
        confirmed = receipt.read_bytes()
        with tampered(receipt):
            receipt.write_bytes(unconfirmed)
            journals = w.journals()
            # The store fails closed on a tail, so no list reports the answer.
            check(flags() == (1, {}, "internal"), f"uncommitted {answer} tail: {flags()}")
            check(w.journals() == journals, "a read leaves the tail")
        need(receipt.read_bytes() == confirmed, "receipt restored")
        check(flags() == (0, after, None), f"confirmed {answer} answer: {flags()}")


def deletion_cases(binary, base):
    """Losing the newest or the only generation fails closed."""
    for label in ("sole", "newest"):
        w = World(binary, base / f"deleted-{label}")
        w.sealed("t-a", 1)
        if label == "newest":
            w.cancel(1)
            w.sealed("t-a", 2, expected=1)
        q = w.park(9)
        code, good = w.lookup("t-a")
        need(code == 0 and good["handover"], f"{label} baseline: {good}")
        with tampered(w.store / "task.db"):
            sql(w.store, "DELETE FROM attempts WHERE generation=?", (2 if label == "newest" else 1,))
            damaged = rows_of(w.store)
            code, value = w.lookup("t-a")
            check(code == 1 and value["handover"] is None and error_code(value) == "internal",
                  f"{label} lookup: {value}")
            code, value = w.awaiting()
            check(code == 1 and value["tasks"] == [], f"{label} list: {value}")
            code, value = w.bind("t-a", 9, q, 2 if label == "newest" else 1)
            check(code == 1 and error_code(value) == "internal", f"{label} rebind: {value}")
            code, value = w.handover("t-a")
            check(code == 1 and rows_of(w.store) == damaged, f"{label} write: {value}")
        code, value = w.lookup("t-a")
        check(code == 0 and value == good, f"{label} restored: {value}")


def main():
    if len(sys.argv) < 3 or len(sys.argv) % 2 != 1 or not os.environ.get("RAVEN_RUN_DIR"):
        sys.exit("usage: .raven/raven builds run -- python check.py BINARY DRIVER...")
    scratch = Path(os.environ["RAVEN_RUN_DIR"]).resolve(strict=True)
    try:
        for binary, driver in zip(sys.argv[1::2], sys.argv[2::2]):
            run_suite(binary, driver, scratch)
    finally:
        release()
    if FAILURES:
        sys.exit(f"task handover process suite: {len(FAILURES)} failures")
    print("task handover process suite: implemented cases passed")
    if REMAINING:
        sys.exit("task handover acceptance is incomplete:\n  " + "\n  ".join(REMAINING))


def run_suite(binary, driver, scratch):
    binary, driver = Path(binary).resolve(strict=True), Path(driver).resolve(strict=True)
    base = Path(tempfile.mkdtemp(prefix="task-handover-", dir=scratch))
    suite(binary, base / "main")
    answered_cases(binary, driver, base)
    cancelled_cases(binary, base)
    evidence_cases(binary, driver, base)
    tie_cases(binary, base)
    boundary_cases(binary, base)
    race_cases(binary, base)
    claim_cases(binary, base)
    placement_cases(binary, base)
    settlement_cases(binary, base)
    request_default_cases(binary, base)
    crash_cases(binary, driver, base)
    injected_cases(binary, driver, base)
    owner_cases(binary, driver, base)
    tail_cases(binary, driver, base)
    deletion_cases(binary, base)
    takeover_after_settlement(binary, base)


def takeover_after_settlement(binary, base):
    """A takeover held across settlement cannot publish another successor."""
    w = World(binary, base / "takeover-after-settlement")
    c = Claim(w)
    code, sealed = w.lookup(c.task, c.handover)
    need(code == 0 and sealed.get("handover"), "named packet before takeover")
    original = sealed["handover"]
    need(digest_ok(original) and original["resumeStepId"] == "each"
         and original["packet"]["contract"]["resumeStepId"] == "each",
         "original sealed digest and resume step")
    attempts = rows_of(w.store)["attempts"]
    journals, launches = w.journals(), w.launches()
    head_fields = ("generation", "revision", "version", "fence")
    sealed_head = c.head()
    need(tuple(sealed_head[key] for key in head_fields) == ("1", "3", "3", "1"), "sealed head counters")

    binding = c.take_grant()
    variables = {"input": {"taskId": c.task, "handoverId": None, "traits": None, "principal": None,
                           "forceOrphan": False}}
    held = c.serve(binding)
    code, winner, claim_err = c.take(binding)
    packet = {key: original[key] for key in ("handoverId", "digest", "resumeStepId")}
    token = winner.get("heartbeatToken")
    need(code == 0 and winner.get("errors") == [] and winner.get("attemptId") and winner.get("sessionId")
         and token and winner.get("hostId") == "host-1" and winner.get("fence") == 2
         and winner.get("heartbeatMs") == 15000 and winner.get("packet") == packet,
         "one winning takeover returns the original packet and a lease")
    check(TOKEN not in claim_err and token not in claim_err, "winning takeover stderr holds no credential")
    claimed_head = c.head()
    check(tuple(claimed_head[key] for key in head_fields) == ("2", "4", "4", "2"), "claimed head counters")
    identity = (winner["attemptId"], winner["sessionId"], c.handover, 2, 2)
    verifier = hashlib.sha256(token.encode()).digest()
    columns = "attempt, session, handover_id, generation, lease_fence, phase, fence, verifier"
    check(sql(w.store, f"SELECT {columns} FROM successors") == [(*identity, 1, 2, verifier)],
          "one live successor matches the winning lease")

    # The report provides synthetic step evidence. It does not execute the step.
    snapshot = c.evidence(winner)
    code, done, report_err = c.report(winner, snapshot, c.settle_grant(winner, snapshot))
    need(code == 0 and done == {"taskState": "done", "handoverId": c.handover, "errors": []},
         "winning lease settles the original handover")
    check(TOKEN not in report_err and token not in report_err, "settlement stderr holds no credential")
    settled_head = c.head()
    check(tuple(settled_head[key] for key in head_fields) == ("2", "5", "5", "3"), "settled head counters")
    settled_rows = rows_of(w.store)
    settled_meta = sql(w.store, "SELECT * FROM meta")
    check(sql(w.store, f"SELECT {columns}, receipt_verifier, receipt_revision, settle_decision != '' "
                       "FROM successors") == [(*identity, 2, 3, b"", verifier, 5, 1)],
          "one settled successor retains the original lease verifier in its receipt")
    check(settled_rows["attempts"] == attempts and w.lookup(c.task, c.handover) == (0, sealed),
          "settlement preserves the source attempt and named packet")

    code, data, stale_err = c.post(held, TAKEOVER, variables)
    conflict = {"attemptId": None, "sessionId": None, "fence": None, "hostId": None, "expiresAt": None,
                "heartbeatToken": None, "heartbeatMs": None, "packet": None, "errors": [{"code": "conflict"}]}
    check(code == 0 and data == {"takeoverTask": conflict}, "held takeover returns the exact conflict projection")
    check(TOKEN not in stale_err and token not in stale_err, "held takeover stderr holds no credential")

    check(c.head() == settled_head, "reopened head is unchanged after the held takeover")
    code, reopened = w.lookup(c.task, c.handover)
    check(code == 0 and reopened == sealed and digest_ok(reopened["handover"]),
          "reopened named packet, digest and resume step are unchanged")
    check(rows_of(w.store) == settled_rows and sql(w.store, "SELECT * FROM meta") == settled_meta,
          "reopened rows retain exactly the settled successor and original receipt")
    check(w.journals() == journals and w.launches() == launches, "no new journal or fixture launch")


if __name__ == "__main__":
    main()
