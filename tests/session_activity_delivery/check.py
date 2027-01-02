#!/usr/bin/env python3
"""Integrated acceptance of the four local read and delivery modes in one CLI.

    .raven/raven builds run -- python -B tests/session_activity_delivery/check.py NOKO DRIVER [NOKO DRIVER ...]

Each pair is a freshly built `noko` and its MANAGER_DRIVER build, which adds
only the injected delivery refusal. Every store, run and provider is synthetic
and private under RAVEN_RUN_DIR. Requests go to the real one-shot loopback
hosts. The process and store helpers are those of the session views
acceptance. Stdlib only.
"""
import importlib.util
import json
from pathlib import Path
import sqlite3
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
SPEC = importlib.util.spec_from_file_location("views_check", ROOT / "tests" / "graphql_session_views" / "check.py")
views = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(views)
check, cli, tree, parse, token = views.check, views.cli, views.tree, views.parse, views.token

DIRECTORY_USAGE = "usage: noko workflow serve --session-directory --store ROOT --once\n"
ACTIVITY_USAGE = "usage: noko workflow serve --session-activity N --store ROOT --once --allow health|progress\n"
LOOP_USAGE = "usage: noko workflow serve --loop-views DEFINITION ID@REV [ID@REV ...] --store ROOT --once\n"
MANAGER_USAGE = ("usage: noko workflow serve --manager ID --store ROOT --once --allow read|send|replay|retry "
                 "[--if-revision R]\n")
CATALOG_USAGE = ("usage: noko workflow serve --catalog [--once] [--read] [--source] [--author] [--delete] "
                 "[--allow-dependency ID ...]\n")
UNAVAILABLE = [
    "parentSessionId", "workflowId", "previousStatus", "failureKind", "currentStep", "currentStage",
    "newExecutionCount", "effectiveStepBudget", "gateVisitCounts", "activeBackend", "createdAt", "updatedAt",
]
NOT_FOUND = '{"data":null,"errors":[{"message":"Session not found","extensions":{"code":"SESSION_NOT_FOUND"}}]}'
INVALID_LOOP = ('{"data":null,"errors":[{"message":"Invalid loop view argument",'
                '"extensions":{"code":"INVALID_INPUT"}}]}')


def error_code(body):
    try:
        return json.loads(body)["errors"][0]["extensions"]["code"]
    except (ValueError, KeyError, IndexError, TypeError):
        return None


def serve(binary, store, mode, send):
    """One authenticated request to a one-shot host. Returns (status, body)."""
    tail = ["workflow", "serve", *map(str, mode)]
    host = views.Host(binary, store, 0, "", token(), tail=tail)
    if not check(host.port is not None, f"no announced URL for {mode}: {host.line!r}"):
        host.finish(5)
        return None, ""
    reply = send(host)
    code, _, _ = host.finish()
    check(code in (0, 1), f"{mode}: exit {code}")
    return parse(reply)


def post(document, variables=None):
    body = {"query": document}
    if variables is not None:
        body["variables"] = variables
    return lambda host: host.post(body=json.dumps(body))


def routing(binary, fx):
    store = fx.store("routing-untouched")
    cases = [
        (["--session-directory"], DIRECTORY_USAGE),
        (["--session-directory", "--catalog"], DIRECTORY_USAGE),
        (["--session-activity", "--catalog"], ACTIVITY_USAGE),
        (["--loop-views", "--catalog"], LOOP_USAGE),
        (["--manager", "--catalog"], MANAGER_USAGE),
        (["--catalog", "--manager"], CATALOG_USAGE),
        (["--catalog", "--session-activity"], CATALOG_USAGE),
    ]
    for tail, wanted in cases:
        code, out, err = cli(binary, ["workflow", "serve", *tail])
        check((code, out, err) == (2, "", wanted), f"route {tail}: {code} {out!r} {err!r}")
    check(list(store.iterdir()) == [], "routing touched a store")


def session_reads(binary, fx):
    store, rid = fx.monitored()
    before = tree(store)
    code, out, err = cli(binary, ["session", "list", "--store", store])
    check(code == 0 and err == "", f"session list: {code} {err!r}")
    rows = json.loads(out) if code == 0 else None
    status, body = serve(binary, store, ["--session-directory", "--store", store, "--once"],
                         post("{ workflowSessions { sessionId workflowId status } }"))
    check(status == 200 and json.loads(body)["data"]["workflowSessions"] == rows, f"directory parity: {body} {rows}")

    def health(run_id, document, requested=None):
        mode = ["--session-activity", run_id, "--store", store, "--once", "--allow", "health"]
        return serve(binary, store, mode, post(document, {"id": str(requested or run_id)}))

    status, body = health(rid, "query($id: String!) { sessionHealth(sessionId: $id) "
                               "{ sessionId progress { sessionId status terminal } } }")
    typed = (json.loads(body).get("data") or {}).get("sessionHealth") if status == 200 else None
    check(typed == {"sessionId": str(rid), "progress": {"sessionId": str(rid), "status": "succeeded",
                                                        "terminal": "succeeded"}}, f"typed health: {body}")
    status, body = health(rid, "query($id: String!) { sessionHealth(sessionId: $id) }")
    bare = (json.loads(body).get("data") or {}).get("sessionHealth") if status == 200 else None
    check(bool(bare) and len(bare["progress"]) == 18 and all(bare["progress"][k] is None for k in UNAVAILABLE),
          f"bare health: {body}")
    for key in UNAVAILABLE:
        _, body = health(rid, "query($id: String!) { sessionHealth(sessionId: $id) { progress { %s } } }" % key)
        check(error_code(body) == "VALIDATION", f"typed {key}: {body}")
    for document in ("query($id: String!) { sessionHealth(sessionId: $id) }",
                     "query($id: String!) { sessionHealth(sessionId: $id) { sessionId } }"):
        status, body = health(99, document)
        check(status == 200 and body == NOT_FOUND, f"absent run: {status} {body}")
        _, body = health(rid, document, requested=99)
        check(error_code(body) == "FORBIDDEN", f"ungranted run: {body}")

    mode = ["--session-views", rid, "--store", store, "--once", "--allow", "progress"]
    _, body = serve(binary, store, mode, post("{ sessionProgress { code view { status } } }"))
    check(error_code(body) == "UNKNOWN_FIELD", f"views profile widened: {body}")
    mode = ["--session-activity", rid, "--store", store, "--once", "--allow", "progress"]
    status, body = serve(binary, store, mode, post("{ sessionProgress { code view { sessionId status createdAt } } }"))
    check(status == 200 and json.loads(body)["data"]["sessionProgress"] ==
          {"code": "OK", "view": {"sessionId": str(rid), "status": "succeeded", "createdAt": None}},
          f"compatibility progress: {body}")
    check(tree(store) == before, "a read changed the store")

    loop = ["--loop-views", "0" * 64, "2@1", "--store", store, "--once"]
    _, body = serve(binary, store, loop, post("{ loopSessions(limit: 0) { sessionId } }"))
    check(body == INVALID_LOOP, f"loop invalid input: {body}")
    _, body = serve(binary, store, loop, post('{ loopEvidence(sessionId: "3") { sessionId } }'))
    check(error_code(body) == "FORBIDDEN", f"loop ungranted run: {body}")
    check(tree(store) == before, "a refused loop request changed the store")


class Manager:
    """One synthetic parked run made by the real CLI."""

    def __init__(self, fx, binary, driver):
        self.binary, self.driver = binary, driver
        self.dir = Path(tempfile.mkdtemp(prefix="manager.", dir=fx.dir))
        self.store, home, wd = self.dir / "store", self.dir / "home", self.dir / "wd"
        for path in (self.store, home, wd):
            path.mkdir(mode=0o700)
        claude = self.dir / "claude"
        claude.write_text(views.fixture_text((ROOT / "odin/flowrun/tests/claude_fixture.py").read_text()))
        claude.chmod(0o755)
        rules = [{"prompt": p, "action": "reply", "text": f"{p}-out"} for p in ("left", "right", "true", "false")]
        (home / "script.json").write_text(json.dumps({"rules": rules}))
        fan = {"items": ["left", "right"], "concurrency": 1,
               "question": {"item": 1, "prompt": "Publish result?", "response": "boolean"}}
        wf = self.dir / "wf.json"
        wf.write_text(json.dumps({
            "format": "noko-local-v1", "id": "t", "entryStepId": "start",
            "nodes": [{"id": "seed", "kind": "literal", "text": "go"}, {"id": "ag", "kind": "agent"},
                      {"id": "cp", "kind": "pass"}],
            "steps": [{"id": "start", "nodeId": "seed"}, {"id": "each", "nodeId": "ag"}, {"id": "end", "nodeId": "cp"}],
            "transitions": [{"fromStepId": "start", "target": {
                "kind": "fanout", "targetStepId": "each", "joinStepId": "end", "fanoutDecl": fan}}]}))
        code, _, err = cli(binary, ["workflow", "run", "--store", self.store, "--run-id", 7, "--authorize-launch",
                                    "--claude", claude, "--workdir", wd, "--home", home, wf])
        check(code == 0, f"park: {code} {err!r}")
        session = self.status()
        self.revision, self.definition = session["revision"], session["definition"]

    def status(self):
        code, out, err = cli(self.binary, ["session", "status", 7, "--store", self.store, "--output", "json"])
        check(code == 0, f"session status: {code} {err!r}")
        return json.loads(out)["session"]

    def command(self, action, *options):
        return ["workflow", "manager", action, "--store", self.store, "--run-id", 7, "--manager-session-id", "m",
                "--workflow", self.definition, "--if-revision", self.revision, *options]

    def rows(self):
        con = sqlite3.connect(f"file:{self.store / 'noko-manager' / 'ledger.db'}?mode=ro", uri=True)
        try:
            return [con.execute(f"SELECT * FROM {t} ORDER BY 1, 2, 3").fetchall()
                    for t in ("claims", "publications", "receipts", "inbox")]
        finally:
            con.close()

    def mutate(self, allow, root, kind, fields, **extra):
        value = {"workflowId": self.definition, "workflowExecutionId": "7", "managerSessionId": "m",
                 "ifRevision": self.revision, **extra}
        mode = ["--manager", 7, "--store", self.store, "--once", "--allow", allow, "--if-revision", self.revision]
        document = f"mutation($i: {kind}!) {{ r: {root}(input: $i) {{ {fields} }} }}"
        return serve(self.binary, self.store, mode, post(document, {"i": value}))


def delivery(binary, driver, fx):
    empty = fx.store("manager-null")
    mode = ["--manager", 7, "--store", empty, "--once", "--allow", "read"]
    for document in ("{ managerSession { revision } }",
                     "{ managerSession(managerSessionId: null, afterOrder: null, limit: null) { revision } }"):
        status, body = serve(binary, empty, mode, post(document))
        check(status == 200 and json.loads(body) == {"data": {"managerSession": None}}, f"null session: {body}")
    check(list(empty.iterdir()) == [], "a null manager read touched the store")

    world = Manager(fx, binary, driver)
    send = ("send", "sendManagerMessage", "SendManagerMessageInput",
            "accepted managerMessageId workflowId workflowExecutionId managerSessionId parsedIntent { kind } "
            "createdCommunicationIds queuedNodeIds rejectionReason")
    status, body = world.mutate(*send, idempotencyKey="s1", message="hello", managerNodeExecId=None,
                                attachmentRevision=None)
    check(status == 200 and json.loads(body)["data"]["r"] == {
        "accepted": True, "managerMessageId": "comm-7-1", "workflowId": world.definition, "workflowExecutionId": "7",
        "managerSessionId": "m", "parsedIntent": [], "createdCommunicationIds": ["comm-7-1"], "queuedNodeIds": [],
        "rejectionReason": None}, f"live send: {body}")
    replay = ("replay", "replayCommunication", "ReplayCommunicationInput",
              "sourceCommunicationId workflowExecutionId replayedCommunicationId status")
    status, body = world.mutate(*replay, idempotencyKey="r1", communicationId="comm-7-1", reason=None)
    check(status == 200 and json.loads(body)["data"]["r"] == {
        "sourceCommunicationId": "comm-7-1", "workflowExecutionId": "7", "replayedCommunicationId": "comm-7-2",
        "status": "delivered"}, f"live replay: {body}")
    refused = subprocess.run([str(driver), *map(str, world.command(
        "send-manager-message", "--idempotency-key", "s2", "--message", "two"))],
        stdin=subprocess.DEVNULL, capture_output=True, env={**views.ENV, "NOKO_MANAGER_REFUSE": "1"},
        cwd=views.RUN, timeout=60)
    check(refused.returncode == 1 and b"CONTINUATION_FAILED comm-7-3" in refused.stderr, f"refusal: {refused.stderr!r}")
    retry = ("retry", "retryCommunicationDelivery", "RetryCommunicationDeliveryInput",
             "communicationId activeDeliveryAttemptId status")
    status, body = world.mutate(*retry, idempotencyKey="t1", communicationId="comm-7-3")
    check(status == 200 and json.loads(body)["data"]["r"] == {
        "communicationId": "comm-7-3", "activeDeliveryAttemptId": "comm-7-4", "status": "delivered"},
        f"live retry: {body}")

    code, _, err = cli(binary, ["workflow", "cancel", "--store", world.store, "--run-id", 7])
    check(code in (0, 1), f"cancel: {code} {err!r}")
    check(world.status()["terminal"] is not None, "the run did not end")
    before = world.rows()
    repeats = [
        (send, {"idempotencyKey": "s1", "message": "hello"}),
        (send, {"idempotencyKey": "s1", "message": "changed"}),
        (replay, {"idempotencyKey": "r1", "communicationId": "comm-7-1"}),
        (retry, {"idempotencyKey": "t1", "communicationId": "comm-7-3"}),
    ]
    for launch, extra in repeats:
        _, body = world.mutate(*launch, **extra)
        check(error_code(body) == "SESSION_TERMINAL" and "comm-7-" not in body, f"terminal {launch[1]}: {body}")
    check(world.rows() == before, "a terminal repeat changed the ledger")
    code, out, err = cli(binary, world.command("send-manager-message", "--idempotency-key", "s1", "--message", "hello"))
    receipt = json.loads(out) if code == 0 else {}
    check(receipt.get("managerMessageId") == "comm-7-1" and receipt.get("duplicate") is True,
          f"command receipt: {code} {out!r} {err!r}")
    check(world.rows() == before, "the command receipt lookup changed the ledger")


def suite(binary, driver):
    print(f"== {binary.parent.name}/{binary.name}", flush=True)
    fx = views.Fixtures(binary)
    routing(binary, fx)
    session_reads(binary, fx)
    delivery(binary, driver, fx)


def main():
    paths = sys.argv[1:]
    if not paths or len(paths) % 2:
        sys.exit("usage: check.py NOKO DRIVER [NOKO DRIVER ...]")
    try:
        for binary, driver in zip(paths[::2], paths[1::2]):
            suite(Path(binary).resolve(), Path(driver).resolve())
        for secret, text in views.LEAKS:
            check(secret not in text, "a bearer token reached a response or log")
    finally:
        print(f"checked={views.CHECKED[0]} failures={len(views.FAILURES)} scratch={views.RUN}", flush=True)
    if views.FAILURES:
        print("FAILED:", *views.FAILURES, sep="\n  ")
        return 1
    print("session activity and delivery acceptance ok")
    return 0


if __name__ == "__main__":
    sys.exit(main())
