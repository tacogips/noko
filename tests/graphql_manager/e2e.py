#!/usr/bin/env python3
"""Acceptance for the historical manager GraphQL schema over real executables.

    .raven/raven builds run -- python -B tests/graphql_manager/e2e.py \
        NOKO_DEBUG NOKO_SPEED DRIVER_DEBUG DRIVER_SPEED

Synthetic parked runs are made by the real CLI with the offline scripted
fixture. Loopback hosts and the typed CLI share the runs and their ledgers.
SQLite is opened from Python only to observe or damage a synthetic ledger.
Standard library only.

No flow advances the head of a run that stays open. A local plan admits one
question and every other advance ends the run. The refusal to dispatch pending
work from an older revision is checked on the production journal instead, by
odin/managerjournal/journal_darwin_test.odin, and on the production decision by
the stale_pending_run replay.
"""
import hashlib
import json
import os
from pathlib import Path
import sqlite3
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
from noko_simulation import run_dir  # noqa: E402
sys.path.append(str(ROOT / "tests"))
import one_shot  # noqa: E402
import owned  # noqa: E402

if not os.environ.get("RAVEN_RUN_DIR"):
    sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
if len(sys.argv) != 5 or not all(os.path.isabs(a) for a in sys.argv[1:] if a) or not (sys.argv[1] and sys.argv[3]):
    sys.exit("usage: e2e.py NOKO_DEBUG NOKO_SPEED DRIVER_DEBUG DRIVER_SPEED")
DEBUG, SPEED, DRIVER_DEBUG, DRIVER_SPEED = sys.argv[1:]
# Without an optimized build its steps run on the checked binary.
SPEED, DRIVER_SPEED = SPEED or DEBUG, DRIVER_SPEED or DRIVER_DEBUG
RUN = Path(tempfile.mkdtemp(prefix="graphql-manager.", dir=run_dir(ROOT)))
(RUN / "no-home").mkdir()
ENV = {"PATH": "/usr/bin:/bin", "HOME": str(RUN / "no-home"), "TMPDIR": str(RUN), "TMP": str(RUN), "TEMP": str(RUN)}
FAILURES = []
REFUSE = {"NOKO_MANAGER_REFUSE": "1"}

# The historical client documents, verbatim.
QUERY = "query($id: String) { managerSession(managerSessionId: $id) { session messages } }"
SEND = ("mutation($input: SendManagerMessageInput!) { sendManagerMessage(input: $input) { accepted managerMessageId "
        "parsedIntent { kind } createdCommunicationIds queuedNodeIds rejectionReason workflowId workflowExecutionId "
        "managerSessionId } }")
REPLAY = ("mutation($input: ReplayCommunicationInput!) { replayCommunication(input: $input) { sourceCommunicationId "
          "workflowExecutionId replayedCommunicationId status } }")
RETRY = ("mutation($input: RetryCommunicationDeliveryInput!) { retryCommunicationDelivery(input: $input) "
         "{ communicationId activeDeliveryAttemptId status } }")
ALLOW = {SEND: "send", REPLAY: "replay", RETRY: "retry"}


def check(cond, what):
    if not cond:
        FAILURES.append(what)
        print(f"FAIL {what}", flush=True)
    return cond


def run_cli(binary, args, env=None):
    p = subprocess.run([str(binary), *map(str, args)], stdin=subprocess.DEVNULL, capture_output=True,
                       env={**ENV, **(env or {})}, cwd=RUN, timeout=60)
    return p.returncode, p.stdout.decode("utf-8", "replace"), p.stderr.decode("utf-8", "replace")


def tree(root, skip=()):
    seen = {}
    for base, dirs, files in os.walk(root):
        dirs[:] = [d for d in dirs if d not in skip]
        for name in sorted(dirs + files):
            path = os.path.join(base, name)
            rel = os.path.relpath(path, root)
            mode = os.lstat(path).st_mode & 0o7777
            seen[rel] = (mode,) if os.path.isdir(path) else (mode, hashlib.sha256(Path(path).read_bytes()).hexdigest())
    return seen


class World:
    """A private store and the offline fixture that parks runs in it."""

    def __init__(self, name):
        self.dir = Path(tempfile.mkdtemp(prefix=name + ".", dir=RUN))
        self.store = self.dir / "store"
        self.store.mkdir(mode=0o700)
        for sub in ("home", "wd"):
            (self.dir / sub).mkdir()
        self.claude = self.dir / "claude"
        self.claude.write_text(f"#!{sys.executable}\n" + (ROOT / "odin/flowrun/tests/claude_fixture.py").read_text())
        self.claude.chmod(0o755)
        prompts = ("left", "right", "true", "false")
        rules = [{"prompt": p, "action": "reply", "text": f"{p}-out"} for p in prompts]
        (self.dir / "home" / "script.json").write_text(json.dumps({"rules": rules}))
        fan = {"items": ["left", "right"], "concurrency": 1,
               "question": {"item": 1, "prompt": "Publish result?", "response": "boolean"}}
        wf = {"format": "noko-local-v1", "id": "t", "entryStepId": "start",
              "nodes": [{"id": "seed", "kind": "literal", "text": "go"}, {"id": "ag", "kind": "agent"},
                        {"id": "cp", "kind": "pass"}],
              "steps": [{"id": "start", "nodeId": "seed"}, {"id": "each", "nodeId": "ag"}, {"id": "end", "nodeId": "cp"}],
              "transitions": [{"fromStepId": "start", "target": {
                  "kind": "fanout", "targetStepId": "each", "joinStepId": "end", "fanoutDecl": fan}}]}
        self.file = self.dir / "wf.json"
        self.file.write_text(json.dumps(wf))
        self.runs = {}

    def session(self, rid):
        code, out, err = run_cli(DEBUG, ["session", "status", rid, "--store", self.store, "--output", "json"])
        check(code == 0, f"session status {rid}: exit {code} {err!r}")
        return json.loads(out)["session"]

    def grant(self):
        return ["--authorize-launch", "--claude", self.claude, "--workdir", self.dir / "wd", "--home", self.dir / "home"]

    def park(self, rid=7):
        code, out, err = run_cli(DEBUG, ["workflow", "run", "--store", self.store, "--run-id", rid, *self.grant(),
                                         self.file])
        check(code == 0, f"park run {rid}: exit {code} {err!r}")
        session = self.session(rid)
        self.runs[rid] = {"R": session["revision"], "W": session["definition"]}
        return self

    def typed(self, binary, action, rid=7, manager="m", env=None, **options):
        args = ["workflow", "manager", action, "--store", self.store, "--run-id", rid, "--manager-session-id", manager]
        if action != "manager-session":
            options.setdefault("workflow", self.runs[rid]["W"])
            options.setdefault("if_revision", self.runs[rid]["R"])
        for key, value in options.items():
            args += ["--" + key.replace("_", "-"), value]
        return run_cli(binary, args, env)

    def input(self, rid=7, **extra):
        return {"workflowId": self.runs[rid]["W"], "workflowExecutionId": str(rid), **extra}

    def db(self):
        return self.store / "noko-manager" / "ledger.db"

    def rows(self, sql):
        con = sqlite3.connect(f"file:{self.db()}?mode=ro", uri=True)
        try:
            return con.execute(sql).fetchall()
        finally:
            con.close()

    def counts(self):
        return tuple(self.rows(f"SELECT count(*) FROM {t}")[0][0] for t in ("publications", "receipts", "inbox"))


class Host(one_shot.Host):
    """One manager host, owned from its launch."""

    def __init__(self, world, binary, allow, rid=7, env=None, revision=None, operand=None):
        tail = ["workflow", "serve", "--manager", operand or rid, "--store", world.store, "--once", "--allow", allow]
        if allow != "read":
            tail += ["--if-revision", revision or world.runs[rid]["R"]]
        tail.append("--legacy")
        super().__init__([str(binary), *map(str, tail)], {**ENV, **(env or {})}, RUN)

    def exchange(self, body, token=None):
        """One request. Returns (status, body text) and leaves the exit status of
        the collected host in exit, None if it did not end in time."""
        status, text = None, ""
        if check(self.port is not None, f"the host did not announce a URL: {self.failure}"):
            answer = self.send(body, token=token, seconds=60.0)
            # An echoed bearer is such a failure too.
            check(answer.failure is None, f"the one-shot host: {answer.failure}")
            status, text = answer.status, answer.text
        self.exit = self.finish()[0]
        return status, text


def contend(writers, bodies):
    """Launches every writer before any is sent to, then posts them at once.
    Each is owned from its launch and all are collected on every path. Returns
    (status, reply text, exit status) of each."""
    hosts = []
    try:
        for launch in writers:
            hosts.append(launch())
        replies = owned.race_threads([lambda host=host, body=body: host.exchange(body)
                                      for host, body in zip(hosts, bodies)],
                                     limit=150, unblock=[host.proc.kill for host in hosts])
    finally:
        for host in hosts:
            host.close()
    return [(status, text, host.exit) for (status, text), host in zip(replies, hosts)]


# A writer that finds the store owner held by the other one is refused with this
# code before any decision (odin/runhost/manager_borrow_darwin.odin). Every
# other refusal of a race is the one of odin/managerpolicy/policy.odin decide().
OWNER_HELD = "SESSION_CONTROL_UNAVAILABLE"


def identical(a, b):
    """Equality that keeps JSON types apart: 1 is not true and 1.0 is not 1."""
    if type(a) is not type(b):
        return False
    if isinstance(a, dict):
        return a.keys() == b.keys() and all(identical(a[key], b[key]) for key in a)
    if isinstance(a, list):
        return len(a) == len(b) and all(map(identical, a, b))
    return a == b


def race_winner(replies, roots, wanted, refusals):
    """The index of the one winner of two racing writers, or None. Both replies
    are complete: HTTP 200 and a host that then exited 0. roots and wanted are
    the mutation field and the whole winning value of each writer. The winner's
    data is exactly that field with that value. The loser has no data but its
    own null field, and exactly one error whose code is in refusals."""
    if len(replies) != 2:
        return None
    winners = []
    for index, (status, text, code) in enumerate(replies):
        if status != 200 or code != 0:
            return None
        try:
            reply = json.loads(text)
        except ValueError:
            return None
        if not isinstance(reply, dict):
            return None
        errors, data = reply.get("errors"), reply.get("data")
        if errors is None:
            if not identical(data, {roots[index]: wanted[index]}):
                return None
            winners.append(index)
        elif (data is not None and not identical(data, {roots[index]: None})) or len(errors) != 1 \
                or errors[0].get("extensions", {}).get("code") not in refusals:
            return None
    return winners[0] if len(winners) == 1 else None


def post(world, binary, document, variables=None, allow=None, statuses=(200,), **host):
    """One authenticated request. Returns the parsed reply and raw text. A
    served request answers 200, granted or refused. statuses names what else a
    request that the engine rejects may answer."""
    h = Host(world, binary, allow or ALLOW.get(document, "read"), **host)
    status, text = h.exchange(json.dumps({"query": document, "variables": variables or {}}))
    check(h.port is None or status in statuses, f"HTTP {status}, wanted {statuses}: {text[:200]!r}")
    # The host then exits cleanly.
    check(h.port is None or h.exit == 0, f"host exit {h.exit}: {text[:200]!r}")
    try:
        return json.loads(text), text
    except ValueError:
        return {}, text


def mutate(world, binary, document, rid=7, env=None, revision=None, **fields):
    return post(world, binary, document, {"input": world.input(rid, **fields)}, rid=rid, env=env, revision=revision)


def data(reply, root):
    return (reply[0].get("data") or {}).get(root)


def failure(reply):
    errors = reply[0].get("errors") or [{}]
    ext = errors[0].get("extensions", {})
    return ext.get("code"), ext.get("communicationId")


def read(world, binary, manager, rid=7, operand=None):
    reply = post(world, binary, QUERY, {"id": manager}, rid=rid, operand=operand)
    check("data" in reply[0], f"read {manager}: {reply[1]!r}")
    return data(reply, "managerSession")


def ids(view):
    return [m["communicationId"] for m in (view or {}).get("messages", [])]


def main_flow():
    w = World("main").park(7).park(8)
    before = tree(w.store)
    # Refusals before any ledger exists change nothing and create nothing.
    for fields, want in (({"actions": [1]}, "INVALID_INPUT"), ({"attachments": {"a": 1}}, "INVALID_INPUT"),
                         ({"workflowId": "0" * 64}, "SESSION_NOT_FOUND"), ({"workflowExecutionId": "8"}, "SESSION_NOT_FOUND"),
                         ({"managerNodeExecId": "ab"}, "INVALID_INPUT")):
        got = mutate(w, DEBUG, SEND, managerSessionId="m", message="x", **fields)
        check(failure(got)[0] == want, f"refusal {fields}: {got[1]!r}")
    stale = mutate(w, SPEED, SEND, revision="1", managerSessionId="m", message="x")
    check(failure(stale)[0] == "IDEMPOTENCY_CONFLICT", f"stale launch {stale[1]!r}")
    check(read(w, DEBUG, "m") is None and read(w, SPEED, None) is None, "an absent claim is null")
    check(read(w, DEBUG, "m", operand="lookup") is None, "an absent lookup is null")
    h = Host(w, DEBUG, "send")
    status, text = h.exchange(json.dumps({"query": SEND, "variables": {"input": w.input()}}), token="0" * 64)
    check(status == 401 and "comm-" not in text, f"wrong token {status} {text!r}")
    check(h.port is None or h.exit == 0, f"wrong token exit {h.exit}")
    check(tree(w.store) == before, "a refused request changed the store")

    send = {"managerSessionId": "m", "idempotencyKey": "k1", "message": 'hello "one" \\ two'}
    for binary in (DEBUG, SPEED):
        got = mutate(w, binary, SEND, **send)
        check(data(got, "sendManagerMessage") == {
            "accepted": True, "managerMessageId": "comm-7-1", "parsedIntent": [], "createdCommunicationIds": ["comm-7-1"],
            "queuedNodeIds": [], "rejectionReason": None, "workflowId": w.runs[7]["W"], "workflowExecutionId": "7",
            "managerSessionId": "m"}, f"send and duplicate {got[1]!r}")
    for binary in (SPEED, DEBUG):
        got = mutate(w, binary, REPLAY, communicationId="comm-7-1", idempotencyKey="r1", managerSessionId="m")
        check(data(got, "replayCommunication") == {
            "sourceCommunicationId": "comm-7-1", "workflowExecutionId": "7", "replayedCommunicationId": "comm-7-2",
            "status": "queued"}, f"replay twice {got[1]!r}")
    two = {"managerSessionId": "m", "idempotencyKey": "k2", "message": "two"}
    for binary, env in ((DRIVER_DEBUG, REFUSE), (SPEED, None)):
        got = mutate(w, binary, SEND, env=env, **two)
        check(failure(got) == ("CONTINUATION_FAILED", "comm-7-3"), f"refused send {got[1]!r}")
    for binary, env in ((DRIVER_SPEED, REFUSE), (DEBUG, None)):
        got = mutate(w, binary, RETRY, env=env, communicationId="comm-7-3", idempotencyKey="t1", reason="again")
        check(failure(got) == ("CONTINUATION_FAILED", "comm-7-4"), f"refused retry {got[1]!r}")
    got = mutate(w, SPEED, RETRY, communicationId="comm-7-3", idempotencyKey="t1", reason="changed")
    check(failure(got)[0] == "IDEMPOTENCY_CONFLICT", f"changed retry {got[1]!r}")
    got = mutate(w, DEBUG, RETRY, communicationId="comm-7-3", idempotencyKey="t9")
    check(failure(got)[0] == "SESSION_NOT_FOUND", f"spent retry {got[1]!r}")
    got = mutate(w, DEBUG, RETRY, communicationId="comm-7-4", idempotencyKey="t2", managerSessionId="other")
    check(failure(got)[0] == "MANAGER_SESSION_MISMATCH", f"claim mismatch {got[1]!r}")
    got = mutate(w, SPEED, RETRY, communicationId="comm-7-4", idempotencyKey="t2")
    check(data(got, "retryCommunicationDelivery") == {
        "communicationId": "comm-7-4", "activeDeliveryAttemptId": "comm-7-5", "status": "queued"}, f"child retry {got[1]!r}")

    check(w.counts() == (5, 5, 3), f"five publications and three inbox rows: {w.counts()}")
    check(w.rows("SELECT publication FROM inbox ORDER BY ord") == [("comm-7-1",), ("comm-7-2",), ("comm-7-5",)], "inbox order")
    check(w.rows("SELECT source, successor FROM publications ORDER BY ord") == [
        ("", ""), ("comm-7-1", ""), ("", "comm-7-4"), ("comm-7-3", "comm-7-5"), ("comm-7-4", "")], "links")
    check(tree(w.store, skip=("noko-manager",)) == {k: v for k, v in before.items() if not k.startswith("noko-manager")},
          "a manager write changed run evidence")

    view = read(w, DEBUG, "m")
    check(view == read(w, SPEED, "m", operand="lookup"), "numeric and lookup reads differ")
    check(ids(view) == [f"comm-7-{i}" for i in range(1, 6)], f"complete history {view}")
    if view:
        messages = view["messages"]
        check([m["createdOrder"] for m in messages] == [1, 2, 3, 4, 5], "order")
        check([m["status"] for m in messages] == ["delivered", "delivered", "failed", "failed", "delivered"], "statuses")
        check(messages[1]["payload"] == {"message": send["message"], "actions": None, "attachments": None,
                                         "managerSessionId": "m", "managerNodeExecId": None}, "copied payload")
        check(messages[4]["payload"]["message"] == "two", "retried payload")
        check(view["session"]["revision"] == w.runs[7]["R"] and view["session"]["terminal"] is False
              and "executions" in view["session"]["unavailableFields"]
              and "fromStepId" in messages[0]["unavailableFields"], "local projection")
    code, out, err = w.typed(DEBUG, "manager-session", limit="2", after_order="2")
    check(code == 0 and [m["communicationId"] for m in json.loads(out)["messages"]] == ["comm-7-3", "comm-7-4"],
          f"typed reader {code} {err!r}")

    # Another run's claim is invisible to a numeric grant and visible to lookup.
    got = mutate(w, DEBUG, SEND, rid=8, managerSessionId="n", message="eight")
    check(data(got, "sendManagerMessage") is not None, f"second run {got[1]!r}")
    check(read(w, DEBUG, "n") is None, "a numeric grant widened")
    check(ids(read(w, SPEED, "n", operand="lookup")) == ["comm-8-1"], "lookup of the second run")
    got = mutate(w, DEBUG, SEND, rid=8, managerSessionId="m", message="x")
    check(failure(got)[0] == "MANAGER_SESSION_MISMATCH", f"claimed elsewhere {got[1]!r}")

    # Documents, variants and denials.
    before = tree(w.store)
    for document, source, want in ((REPLAY, "comm-7-99", "SESSION_NOT_FOUND"),
                                   (REPLAY, "comm-8-1", "SESSION_NOT_FOUND"),
                                   (REPLAY, "comm-7-3", "IDEMPOTENCY_CONFLICT"),
                                   (RETRY, "comm-7-1", "SESSION_NOT_FOUND")):
        got = mutate(w, DEBUG, document, communicationId=source, managerSessionId="m")
        check(failure(got)[0] == want, f"wrong source {source}: {got[1]!r}")
    skipped = ("mutation($input: SendManagerMessageInput!) "
               "{ sendManagerMessage(input: $input) @skip(if: true) { accepted } }")
    got = post(w, DEBUG, skipped, {"input": w.input()}, allow="send")
    check(failure(got)[0] == "INVALID_INPUT", f"skipped root {got[1]!r}")
    for variables in ({"input": 1}, {"input": w.input(message=1)}, {}):
        got = post(w, SPEED, SEND, variables, statuses=(200, 400))
        check("errors" in got[0] and not got[0].get("data"), f"invalid variables {variables}: {got[1]!r}")
    reply = post(w, DEBUG, QUERY, {"id": "m"}, rid=99)
    check("data" in reply[0] and data(reply, "managerSession") is None, f"an absent run is null {reply[1]!r}")
    alias = ('query($m: String = "m") { ...F } fragment F on Query '
             '{ one: managerSession(managerSessionId: $m) { all: messages } }')
    got = post(w, DEBUG, alias)
    check(len((data(got, "one") or {}).get("all", [])) == 5, f"alias fragment default {got[1]!r}")
    for document in (
            "{ a: managerSession { session } b: managerSession { session } }",
            "{ managerSession { nope } }",
            "{ managerSession(managerSessionId: 1) { session } }",
            "mutation { sendManagerMessage(input: {}) { accepted } }",
            "{ managerSession { session } }" + " " * 10000):
        got = post(w, DEBUG, document, statuses=(200, 400))
        check("errors" in got[0] and not got[0].get("data"), f"bad document accepted {got[1][:200]!r}")
    got = mutate(w, DEBUG, SEND, managerSessionId="m", message="x", ifRevision=w.runs[7]["R"])
    check("errors" in got[0], f"wire revision accepted {got[1]!r}")
    got = post(w, DEBUG, SEND, {"input": w.input()}, allow="retry")
    check("errors" in got[0] and not got[0].get("data"), f"scope denial {got[1]!r}")
    check(tree(w.store) == before, "a denied request changed the store")


def identity_flow():
    w = World("identity").park(7)
    one = w.input(idempotencyKey="u1")
    inline = ('mutation { sendManagerMessage(input: {workflowId: "%s", workflowExecutionId: "7", message: null, '
              'actions: [], idempotencyKey: "u2"}) { managerMessageId managerSessionId } }' % w.runs[7]["W"])
    got = post(w, DEBUG, SEND, {"input": one})
    check((data(got, "sendManagerMessage") or {}).get("managerSessionId") == "", f"unnamed send {got[1]!r}")
    got = post(w, SPEED, inline, allow="send")
    check(data(got, "sendManagerMessage") == {"managerMessageId": "comm-7-2", "managerSessionId": ""}, f"inline {got[1]!r}")
    for want in ("comm-7-3", "comm-7-4"):
        got = mutate(w, DEBUG, SEND, message="keyless")
        check((data(got, "sendManagerMessage") or {}).get("managerMessageId") == want, f"keyless repeat {got[1]!r}")
    got = mutate(w, DEBUG, SEND, idempotencyKey="u1", actions=[])
    check(failure(got)[0] == "IDEMPOTENCY_CONFLICT", f"changed presence {got[1]!r}")
    got = mutate(w, DEBUG, REPLAY, communicationId="comm-7-1", managerSessionId="p")
    check(failure(got)[0] == "MANAGER_SESSION_MISMATCH", f"named requeue before claim {got[1]!r}")
    check(read(w, DEBUG, "p") is None, "unclaimed history has no public name")
    got = mutate(w, SPEED, SEND, managerSessionId="p", message="named", attachments=[])
    check((data(got, "sendManagerMessage") or {}).get("managerMessageId") == "comm-7-5", f"adopting send {got[1]!r}")
    got = post(w, DEBUG, SEND, {"input": one})
    check((data(got, "sendManagerMessage") or {}).get("managerMessageId") == "comm-7-1", f"old key after claim {got[1]!r}")
    view = read(w, SPEED, "p", operand="lookup")
    check(ids(view) == [f"comm-7-{i}" for i in range(1, 6)], f"preserved history {view}")
    if view:
        payloads = [m["payload"] for m in view["messages"]]
        check(payloads[0] == {"message": None, "actions": None, "attachments": None, "managerSessionId": None,
                              "managerNodeExecId": None}, "null payload")
        check(payloads[1]["actions"] == [] and payloads[1]["attachments"] is None, "empty array is not null")
        check(payloads[4]["attachments"] == [] and payloads[4]["managerSessionId"] == "p", "named payload")
    code, out, err = w.typed(DEBUG, "manager-session", manager="p")
    check(code == 1 and out == "" and "SESSION_CONTROL_UNAVAILABLE" in err, f"typed null body {code} {out!r} {err!r}")


def command_ledger_flow():
    # Records of the typed command stay readable and keep their own intent.
    w = World("command").park(7)
    code, _, err = w.typed(DEBUG, "send-manager-message", idempotency_key="k1", message="typed")
    check(code == 0, f"typed send {err!r}")
    view = read(w, SPEED, "m")
    check(ids(view) == ["comm-7-1"] and view["messages"][0]["payload"]["message"] == "typed", f"old record {view}")
    got = mutate(w, DEBUG, SEND, managerSessionId="m", idempotencyKey="k1", message="typed")
    check(failure(got)[0] == "IDEMPOTENCY_CONFLICT", f"cross intent {got[1]!r}")
    code, out, _ = w.typed(SPEED, "send-manager-message", idempotency_key="k1", message="typed")
    check(code == 0 and json.loads(out)["duplicate"] is True, "typed duplicate after legacy read")
    code, _, _ = w.typed(DRIVER_DEBUG, "send-manager-message", env=REFUSE, idempotency_key="k2", message="two")
    check(code == 1, "typed refused send")
    code, out, err = w.typed(DEBUG, "retry-communication", idempotency_key="t1", communication_id="comm-7-2")
    check(code == 0, f"retry spelling {err!r}")
    code, out, err = w.typed(SPEED, "retry-communication-delivery", idempotency_key="t1", communication_id="comm-7-2")
    check(code == 0 and json.loads(out)["duplicate"] is True, f"long retry spelling {err!r}")


def fault_flow():
    w = World("fault").park(7)
    for index, stop in enumerate(("before_publish", "after_publish", "before_deliver", "after_deliver")):
        fields = {"managerSessionId": "m", "idempotencyKey": stop, "message": stop}
        host = Host(w, DRIVER_DEBUG if index % 2 else DRIVER_SPEED, "send", env={"NOKO_MANAGER_STOP": stop})
        _, text = host.exchange(json.dumps({"query": SEND, "variables": {"input": w.input(**fields)}}))
        check(host.exit == 70 and "comm-" not in text, f"lost reply {stop}: {host.exit} {text!r}")
        for binary in (DEBUG, SPEED):
            got = mutate(w, binary, SEND, **fields)
            check((data(got, "sendManagerMessage") or {}).get("managerMessageId") == f"comm-7-{index + 1}",
                  f"recovery {stop}: {got[1]!r}")
    check(w.counts() == (4, 4, 4), f"each interrupted send delivered once: {w.counts()}")

    # Two retry writers of one failure leave exactly one child.
    got = mutate(w, DRIVER_DEBUG, SEND, env=REFUSE, managerSessionId="m", message="race")
    check(failure(got) == ("CONTINUATION_FAILED", "comm-7-5"), f"race source {got[1]!r}")
    writers = [lambda binary=binary: Host(w, binary, "retry") for binary in (DEBUG, SPEED)]
    bodies = [json.dumps({"query": RETRY, "variables": {"input": w.input(
        communicationId="comm-7-5", idempotencyKey=f"race{i}")}}) for i in range(2)]
    replies = contend(writers, bodies)
    queued = {"communicationId": "comm-7-5", "activeDeliveryAttemptId": "comm-7-6", "status": "queued"}
    won = race_winner(replies, ["retryCommunicationDelivery"] * 2, [queued] * 2, ("SESSION_NOT_FOUND", OWNER_HELD))
    if not check(won is not None, f"retry race {replies}"):
        return
    check(w.counts() == (6, 6, 5), f"one retry child: {w.counts()}")
    # Asked again, the loser finds the failure spent, whatever refused it before.
    got = mutate(w, DEBUG, RETRY, communicationId="comm-7-5", idempotencyKey=f"race{1 - won}")
    check(failure(got)[0] == "SESSION_NOT_FOUND", f"the losing retry {got[1]!r}")
    check(w.counts() == (6, 6, 5), f"the losing retry wrote nothing: {w.counts()}")

    # A pending publication is never dispatched after the head moved.
    host = Host(w, DRIVER_SPEED, "send", env={"NOKO_MANAGER_STOP": "after_publish"})
    late = {"managerSessionId": "m", "idempotencyKey": "late", "message": "late"}
    host.exchange(json.dumps({"query": SEND, "variables": {"input": w.input(**late)}}))
    check(host.exit == 70, "late stop")
    total = w.counts()
    code, _, err = run_cli(DEBUG, ["workflow", "cancel", "--store", w.store, "--run-id", 7])
    check(code in (0, 1), f"cancel {code} {err!r}")
    check(w.session(7)["terminal"] is not None, "the run did not end")
    for fields in (late, {"managerSessionId": "m", "idempotencyKey": "before_publish", "message": "before_publish"},
                   {"managerSessionId": "m", "message": "new"}):
        got = mutate(w, DEBUG, SEND, **fields)
        check(failure(got)[0] == "SESSION_TERMINAL", f"terminal {fields}: {got[1]!r}")
    got = mutate(w, SPEED, REPLAY, communicationId="comm-7-1")
    check(failure(got)[0] == "SESSION_TERMINAL", f"terminal replay {got[1]!r}")
    check(w.counts() == total, "a terminal request changed the ledger")
    view = read(w, DEBUG, "m")
    check(view is not None and view["session"]["terminal"] is True
          and view["messages"][-1]["status"] == "pending", f"terminal inspection {view}")


def overflow_and_damage_flow():
    w = World("overflow").park(7)
    for index in range(64):
        code, _, err = w.typed(SPEED, "send-manager-message", idempotency_key=f"k{index}", message="x" * 4096)
        check(code == 0, f"bulk send {index} {err!r}")
    check(len(ids(read(w, SPEED, "m"))) == 64, "the bound itself is readable")
    wide = '{ managerSession(managerSessionId: "m") { %s } }'
    got = post(w, DEBUG, wide % "a: messages b: messages")
    check(len((data(got, "managerSession") or {}).get("b", [])) == 64, f"aliased history {got[1][:200]!r}")
    # The bound that refuses may be the engine's (200) or the transport's (500).
    got = post(w, DEBUG, wide % "a: messages b: messages c: messages d: messages e: messages", statuses=(200, 500))
    check("errors" in got[0] and not got[0].get("data"), f"an over-budget response {got[1][:200]!r}")
    code, _, err = w.typed(SPEED, "send-manager-message", idempotency_key="k64", message="x")
    check(code == 0, f"send past the read bound {err!r}")
    got = post(w, DEBUG, QUERY, {"id": "m"})
    check(failure(got)[0] == "SESSION_CONTROL_UNAVAILABLE", f"overflow {got[1][:200]!r}")

    w = World("damage").park(7)
    got = mutate(w, DEBUG, SEND, managerSessionId="m", message="x")
    check(data(got, "sendManagerMessage") is not None, f"seed {got[1]!r}")
    con = sqlite3.connect(w.db(), isolation_level=None)
    con.execute("UPDATE receipts SET request=zeroblob(8)")
    con.close()
    before = tree(w.store)
    for operand in (None, "lookup"):
        got = post(w, DEBUG, QUERY, {"id": "m"}, operand=operand)
        check(failure(got)[0] == "SESSION_CONTROL_UNAVAILABLE", f"unrecoverable payload {got[1]!r}")
        check(str(w.store) not in got[1], "the store path leaked")
    check(tree(w.store) == before, "a damaged ledger was repaired")


def claim_race_flow():
    # Two runs claim one public name at once. Exactly one publication results.
    w = World("claim").park(7).park(8)
    writers = [lambda binary=binary, rid=rid: Host(w, binary, "send", rid=rid)
               for binary, rid in ((DEBUG, 7), (SPEED, 8))]
    bodies = [json.dumps({"query": SEND, "variables": {"input": w.input(rid, managerSessionId="m", message="mine")}})
              for rid in (7, 8)]
    replies = contend(writers, bodies)
    accepted = [{"accepted": True, "managerMessageId": f"comm-{rid}-1", "parsedIntent": [],
                 "createdCommunicationIds": [f"comm-{rid}-1"], "queuedNodeIds": [], "rejectionReason": None,
                 "workflowId": w.runs[rid]["W"], "workflowExecutionId": str(rid), "managerSessionId": "m"}
                for rid in (7, 8)]
    index = race_winner(replies, ["sendManagerMessage"] * 2, accepted, ("MANAGER_SESSION_MISMATCH", OWNER_HELD))
    if not check(index is not None, f"claim race {replies}"):
        return
    won = (7, 8)[index]
    check(w.counts() == (1, 1, 1) and w.rows("SELECT manager, run FROM claims") == [("m", str(won))],
          "one claim and one publication")
    got = mutate(w, DEBUG, SEND, rid=15 - won, managerSessionId="m", message="mine")
    check(failure(got)[0] == "MANAGER_SESSION_MISMATCH", f"the losing run {got[1]!r}")
    check(w.counts() == (1, 1, 1), "the losing run changed the ledger")


def main():
    try:
        for flow in (main_flow, identity_flow, command_ledger_flow, fault_flow, overflow_and_damage_flow,
                     claim_race_flow):
            flow()
    finally:
        one_shot.close_all()
    if FAILURES:
        sys.exit(f"graphql manager acceptance failed: {len(FAILURES)}")
    print("graphql manager acceptance ok")


if __name__ == "__main__":
    main()
