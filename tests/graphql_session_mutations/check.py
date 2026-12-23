#!/usr/bin/env python3
"""Acceptance for the public session mutations of `noko workflow serve --control`.

    .raven/raven builds run -- python -B tests/graphql_session_mutations/check.py BINARY [BINARY ...]

Each BINARY is a freshly built `noko` (the gate passes a checked and an
optimized build). Typed runs are created by `serve --execute-workflow` over
fresh private Hako SQLite stores in RAVEN_RUN_DIR. Every mutation goes through
the authenticated ephemeral loopback interface and every transition is read
back by fresh CLI processes. The only launched program is the offline scripted
Claude fixture, whose own log counts launches. Stdlib only.
"""
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import select
import socket
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
from noko_simulation import run_dir  # noqa: E402

if not os.environ.get("RAVEN_RUN_DIR"):
    sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
if len(sys.argv) < 2 or not all(os.path.isabs(a) for a in sys.argv[1:]):
    sys.exit("usage: check.py ABSOLUTE_PATH_TO_NOKO [...]")
RUN = Path(os.path.realpath(tempfile.mkdtemp(prefix="graphql-session-mutations.", dir=run_dir(ROOT))))
HOME = RUN / "no-home"
HOME.mkdir()
ENV = {"PATH": "/usr/bin:/bin", "HOME": str(HOME), "TMPDIR": str(RUN), "TMP": str(RUN), "TEMP": str(RUN)}
PROMPT = "Publish result?"
WORKFLOW = "wf-1"
NAME = "session-fixture"
CANCELLED_HINT = "session {} is cancelled and cannot be resumed; rerun from a step with noko workflow rerun"
ALREADY = "session is already {}; the continuation input was not delivered"
PAYLOAD = ("{ result { accepted status diagnostics } sessionId status "
           "lineage { sessionId parentSessionId rootSessionId entryMode sourceStepId } }")
RESULT = "{ accepted status diagnostics }"
FAILURES = []
CHECKED = [0]
LEAKS = []
CASES = [0]


def check(cond, what):
    CHECKED[0] += 1
    if not cond:
        FAILURES.append(what)
        print(f"FAIL {what}", flush=True)
    return bool(cond)


def tree(root):
    seen = {}
    for base, dirs, files in os.walk(root):
        for name in sorted(dirs + files):
            path = os.path.join(base, name)
            rel = os.path.relpath(path, root)
            if os.path.islink(path):
                seen[rel] = ("link", os.readlink(path))
            elif os.path.isdir(path):
                seen[rel] = ("dir", os.lstat(path).st_mode & 0o7777)
            else:
                seen[rel] = ("file", os.lstat(path).st_mode & 0o7777, hashlib.sha256(Path(path).read_bytes()).hexdigest())
    return seen


def lit(i, text):
    return {"id": i, "kind": "literal", "text": text}


def local(src, dst):
    return {"fromStepId": src, "target": {"kind": "local", "toStepId": dst}}


def workflow(nodes, steps, transitions):
    return {"format": "noko-local-v1", "id": "t", "entryStepId": "start", "nodes": nodes, "steps": steps,
            "transitions": transitions}


def parked_workflow():
    fan = {"items": ["left", "right"], "concurrency": 1, "question": {"item": 1, "prompt": PROMPT, "response": "boolean"}}
    return workflow([lit("seed", "go"), {"id": "ag", "kind": "agent"}, {"id": "cp", "kind": "pass"}],
                    [{"id": "start", "nodeId": "seed"}, {"id": "each", "nodeId": "ag"}, {"id": "end", "nodeId": "cp"}],
                    [{"fromStepId": "start", "target": {"kind": "fanout", "targetStepId": "each", "joinStepId": "end",
                                                        "fanoutDecl": fan}}])


AGENT = workflow([lit("seed", "ask"), {"id": "ag", "kind": "agent"}, {"id": "cp", "kind": "pass"}],
                 [{"id": "start", "nodeId": "seed"}, {"id": "a", "nodeId": "ag"}, {"id": "end", "nodeId": "cp"}],
                 [local("start", "a"), local("a", "end")])


class Host:
    """One serve process with its announced URL."""

    def __init__(self, binary, tail):
        self.token = hashlib.sha256(os.urandom(32)).hexdigest()
        self.proc = subprocess.Popen([str(binary), *map(str, tail)], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                     stderr=subprocess.PIPE, env=ENV, cwd=RUN)
        self.proc.stdin.write(self.token.encode() + b"\n")
        self.proc.stdin.close()
        ready = select.select([self.proc.stdout], [], [], 20)[0]
        self.line = self.proc.stdout.readline().decode() if ready else ""
        match = re.fullmatch(r"http://127\.0\.0\.1:([0-9]{1,5})/graphql\n", self.line)
        self.port = int(match.group(1)) if match else None

    def post(self, body, token=None):
        body = body.encode()
        head = [b"POST /graphql HTTP/1.1", f"Host: 127.0.0.1:{self.port}".encode(), b"Content-Type: application/json",
                f"Content-Length: {len(body)}".encode(), f"Authorization: Bearer {token or self.token}".encode()]
        chunks = []
        with socket.create_connection(("127.0.0.1", self.port), timeout=60) as s:
            try:
                s.sendall(b"\r\n".join(head) + b"\r\n\r\n" + body)
                while chunk := s.recv(65536):
                    chunks.append(chunk)
            except OSError:
                pass
        return b"".join(chunks)

    def finish(self, timeout=60):
        try:
            code = self.proc.wait(timeout=timeout)
        except subprocess.TimeoutExpired:
            self.proc.kill()
            self.proc.wait()
            code = None
        out = self.proc.stdout.read().decode("utf-8", "replace")
        err = self.proc.stderr.read().decode("utf-8", "replace")
        self.proc.stdout.close()
        self.proc.stderr.close()
        LEAKS.append((self.token, self.line + out + err))
        return code, out, err


def exchange(host, body, token=None):
    """One request, then reap the host. Returns (status, body text)."""
    if not check(host.port is not None, f"no announced URL: {host.line!r}"):
        host.finish(5)
        return None, ""
    reply = host.post(body, token=token)
    code, _, _ = host.finish()
    check(code is not None, "the one-shot host never exited")
    head, _, text = reply.partition(b"\r\n\r\n")
    match = re.match(rb"HTTP/1\.[01] (\d{3}) ", head)
    text = text.decode("utf-8", "replace")
    LEAKS.append((host.token, text))
    return (int(match.group(1)) if match else None), text


class Case:
    """A private store holding one typed run bound to WORKFLOW."""

    def __init__(self, binary, definition, run_id=1):
        CASES[0] += 1
        self.binary, self.rid = binary, str(run_id)
        self.dir = Path(tempfile.mkdtemp(prefix=f"case{CASES[0]}.", dir=RUN))
        self.store, self.src, self.home, self.wd = (self.dir / n for n in ("store", "src", "home", "wd"))
        for path in (self.store, self.src, self.home, self.wd):
            path.mkdir(mode=0o700)
            os.chmod(path, 0o700)
        self.claude = self.dir / "claude"
        self.claude.write_text(f"#!{sys.executable}\n" + (ROOT / "odin/flowrun/tests/claude_fixture.py").read_text())
        self.claude.chmod(0o755)
        rules = [{"prompt": p, "action": "reply", "text": f"{p}-out"} for p in ("left", "right", "true", "false", "ask")]
        (self.home / "script.json").write_text(json.dumps({"rules": rules}))
        source = self.src / "wf.json"
        source.write_text(json.dumps(definition))
        source.chmod(0o600)
        grant = self.grant() if any(n["kind"] == "agent" for n in definition["nodes"]) else []
        host = Host(binary, ["workflow", "serve", "--execute-workflow", self.rid, "--workflow-name", NAME,
                             "--workflow-id", WORKFLOW, "--store", self.store, "--once", *grant, source])
        exchange(host, json.dumps({"query": f'mutation {{ executeWorkflow(input: {{workflowName: "{NAME}"}}) {{ sessionId status }} }}'}))
        check(self.session() is not None, f"case{CASES[0]}: the typed run was not created")

    def grant(self, home=None):
        return ["--authorize-launch", "--claude", self.claude, "--workdir", self.wd, "--home", home or self.home]

    def cli(self, args):
        p = subprocess.run([str(self.binary), *map(str, args)], capture_output=True, env=ENV, cwd=RUN, timeout=60,
                           stdin=subprocess.DEVNULL)
        return p.returncode, p.stdout.decode("utf-8", "replace"), p.stderr.decode("utf-8", "replace")

    def session(self, rid=None):
        code, out, _ = self.cli(["session", "status", rid or self.rid, "--store", self.store, "--output", "json"])
        return json.loads(out)["session"] if code == 0 else None

    def revision(self, rid=None):
        state = self.session(rid)
        return state["revision"] if state else "1"

    def cause(self, rid=None):
        state = self.session(rid)
        return (state.get("terminal") or {}).get("cause") if state else "unreadable"

    def question(self):
        code, out, _ = self.cli(["workflow", "status", "--store", self.store, "--run-id", self.rid])
        return (json.loads(out).get("pending_question") or {}) if code == 0 and out.startswith("{") else {}

    def launches(self):
        log = self.home / "launches.log"
        return [json.loads(x)["prompt"] for x in log.read_text().splitlines() if x.strip()] if log.exists() else []

    def serve(self, allow, revision=None, workflow_id=WORKFLOW, question=None, grant=False, rid=None, home=None):
        rid = rid or self.rid
        tail = ["workflow", "serve", "--control", rid, "--store", self.store, "--once", "--allow", allow,
                "--if-revision", revision or self.revision(rid), "--workflow-id", workflow_id]
        if question is not None:
            tail += ["--question-id", question]
        if grant:
            tail += self.grant(home)
        return Host(self.binary, tail)


def document(field, rid="1", workflow_id=WORKFLOW, extra="", options="", selection=None):
    selection = selection or (RESULT if field == "continueSession" else PAYLOAD)
    return json.dumps({"query": f'mutation {{ {field}(input: {{workflowId: "{workflow_id}", sessionId: "{rid}"{extra}}}{options}) {selection} }}'})


def continuation(value, rid="1", workflow_id=WORKFLOW):
    query = ("mutation($i: ContinueSessionInput!) { ...F } "
             "fragment F on Mutation { continueSession(input: $i) { accepted status diagnostics } }")
    return json.dumps({"query": query, "variables": {"i": {"workflowId": workflow_id, "sessionId": rid, "input": value}}})


def payload(rid, accepted, status, session, diagnostics=(), parent=None, root=None):
    return {"result": {"accepted": accepted, "status": status, "diagnostics": list(diagnostics)},
            "sessionId": rid, "status": session,
            "lineage": {"sessionId": rid, "parentSessionId": parent, "rootSessionId": root or rid,
                        "entryMode": "resume", "sourceStepId": None}}


def control(accepted, status, diagnostics=()):
    return {"accepted": accepted, "status": status, "diagnostics": list(diagnostics)}


def answered(reply, field, want, what):
    status, text = reply
    try:
        body = json.loads(text)
    except ValueError:
        body = {}
    check(status == 200 and body == {"data": {field: want}}, f"{what}: {status} {text}")


def refused(case, reply, code, what, before, launches):
    status, text = reply
    try:
        body = json.loads(text)
    except ValueError:
        body = {}
    errors = body.get("errors") or [{}]
    check(body.get("data") is None and errors[0].get("extensions", {}).get("code") == code, f"{what}: {status} {text}")
    check(str(RUN) not in text, f"{what}: a path leaked")
    check(tree(case.store) == before, f"{what}: the store changed")
    check(case.launches() == launches, f"{what}: launches changed")
    check(not (case.store / "h-0000000000000001" / "cancel").exists(), f"{what}: a marker was left")


def discovery(binary):
    case = Case(binary, workflow([lit("seed", "go"), {"id": "cp", "kind": "pass"}],
                                 [{"id": "start", "nodeId": "seed"}, {"id": "end", "nodeId": "cp"}], [local("start", "end")]))
    code, out, err = case.cli(["workflow", "serve", "--control", "--help"])
    check(code == 0 and err == "" and "--allow stopSession" in out and "workflowCancel" in out, "help lists both forms")
    base = ["workflow", "serve", "--control", "1", "--store", case.store, "--once", "--allow", "stopSession",
            "--if-revision", "1", "--workflow-id", WORKFLOW]
    bad = [base[:-2], base + ["--authorize-launch"], base[:-1] + ["bad id"], base + ["--question-id", "q"],
           base[:8] + ["cancel"] + base[9:], base[:8] + ["continueSession"] + base[9:] + ["--question-id"]]
    before = tree(case.store)
    for argv in bad:
        code, out, _ = case.cli(argv)
        check(code == 2 and out == "", f"invalid form exit {code}: {argv[2:]}")
    check(tree(case.store) == before, "invalid forms changed the store")

    # A completed run answers without a write, at the current revision only.
    revision = case.revision()
    for field, body, want in (
            ("resumeSession", document("resumeSession"), payload("1", True, "completed", "completed")),
            ("continueSession", continuation({}), control(True, "completed"))):
        before = tree(case.store)
        for _ in range(2):
            answered(exchange(case.serve(field), body), field, want, f"completed {field}")
        check(tree(case.store) == before, f"completed {field}: the store changed")
    # Snapshot before each request, so a write by the refused request is seen.
    before = tree(case.store)
    refused(case, exchange(case.serve("stopSession"), document("stopSession")), "SESSION_NOT_RUNNING",
            "stop of a completed run", before, [])
    stale = str(int(revision) + 1)
    before = tree(case.store)
    refused(case, exchange(case.serve("resumeSession", stale), document("resumeSession")), "SESSION_CONTROL_UNAVAILABLE",
            "stale revision", before, [])


def refusals(binary):
    case = Case(binary, parked_workflow())
    question = case.question().get("id", "")
    check(bool(question), "the typed run parked at a question")
    before, launches = tree(case.store), case.launches()
    stale = str(int(case.revision()) + 1)
    foreign = question[:-1] + ("0" if question[-1:] != "0" else "1")
    probes = [
        ("wrong sealed workflow", case.serve("stopSession", workflow_id="wf-2"), document("stopSession", workflow_id="wf-2"), "SESSION_NOT_RUNNING"),
        ("wrong sealed workflow resume", case.serve("resumeSession", workflow_id="wf-2"), document("resumeSession", workflow_id="wf-2"), "SESSION_CONTROL_UNAVAILABLE"),
        ("foreign request workflow", case.serve("stopSession"), document("stopSession", workflow_id="wf-2"), "SESSION_NOT_RUNNING"),
        ("foreign request session", case.serve("resumeSession"), document("resumeSession", rid="2"), "SESSION_CONTROL_UNAVAILABLE"),
        ("missing run", case.serve("stopSession", "1", rid="99"), document("stopSession", rid="99"), "SESSION_NOT_RUNNING"),
        ("missing run resume", case.serve("resumeSession", "1", rid="99"), document("resumeSession", rid="99"), "SESSION_CONTROL_UNAVAILABLE"),
        ("stale stop", case.serve("stopSession", stale), document("stopSession"), "SESSION_CONTROL_UNAVAILABLE"),
        ("reason", case.serve("stopSession"), document("stopSession", extra=', reason: ""'), "UNSUPPORTED_OVERRIDE"),
        ("manager", case.serve("resumeSession"), document("resumeSession", extra=', managerSessionId: "m"'), "UNSUPPORTED_OVERRIDE"),
        ("acknowledgement", case.serve("resumeSession"),
         document("resumeSession", options=', options: {acknowledgeInterruptedExecutions: ["e"]}'), "UNSUPPORTED_OVERRIDE"),
        ("arbitrary input", case.serve("continueSession"), continuation({"text": "hello"}), "CONTINUATION_UNSUPPORTED"),
        ("answer without question", case.serve("continueSession"), continuation({"answer": True}), "CONTINUATION_UNSUPPORTED"),
        ("empty with question", case.serve("continueSession", question=question, grant=True), continuation({}), "CONTINUATION_UNSUPPORTED"),
        ("wrong question", case.serve("continueSession", question=foreign, grant=True), continuation({"answer": True}), "SESSION_CONTROL_UNAVAILABLE"),
        ("wrong grant", case.serve("continueSession", question=question, grant=True, home=case.dir / "elsewhere"),
         continuation({"answer": True}), "SESSION_CONTROL_UNAVAILABLE"),
    ]
    for name, host, body, code in probes:
        refused(case, exchange(host, body), code, name, before, launches)
    for name, body in (("alias", json.dumps({"query": f'mutation {{ a: stopSession(input: {{workflowId: "{WORKFLOW}", sessionId: "1"}}) {{ status }} }}'})),
                       ("other root", document("resumeSession")), ("legacy root", json.dumps({"query": 'mutation { workflowCancel(ifRevision: "1") }'}))):
        status, text = exchange(case.serve("stopSession"), body)
        check('"errors"' in text and '"data":{' not in text, f"{name}: {status} {text}")
        check(tree(case.store) == before, f"{name}: the store changed")
    status, text = exchange(case.serve("stopSession"), document("stopSession"), token="f" * 64)
    check(status == 401 and tree(case.store) == before, f"bad bearer: {status} {text}")

    # A busy owner is never bypassed and no cancel marker is left.
    with open(case.store / "owner.lock", "r+b") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        refused(case, exchange(case.serve("stopSession"), document("stopSession")), "EXECUTION_FAILED", "busy stop", before, launches)
    check(tree(case.store) == before, "busy stop changed the store afterwards")

    # A damaged receipt is never read as success.
    receipt = case.store / "h-0000000000000001" / "receipt"
    revision = case.revision()
    data = bytearray(receipt.read_bytes())
    data[len(data) // 2] ^= 1
    receipt.write_bytes(bytes(data))
    damaged = tree(case.store)
    refused(case, exchange(case.serve("stopSession", revision), document("stopSession")), "EXECUTION_READ_FAILED",
            "damaged stop", damaged, launches)
    refused(case, exchange(case.serve("resumeSession", revision), document("resumeSession")), "SESSION_CONTROL_UNAVAILABLE",
            "damaged resume", damaged, launches)


def transitions(binary):
    # Parked resume and empty continue redisplay without a change or a launch.
    case = Case(binary, parked_workflow())
    before, launches, revision = tree(case.store), case.launches(), case.revision()
    for grant in (False, True):
        answered(exchange(case.serve("resumeSession", grant=grant), document("resumeSession")), "resumeSession",
                 payload("1", True, "found", "running"), f"parked resume grant={grant}")
    answered(exchange(case.serve("continueSession"), continuation({})), "continueSession", control(True, "found"), "parked empty continue")
    check(tree(case.store) == before and case.launches() == launches and case.revision() == revision, "redisplay changed state")

    # Stop, then reopen and replay.
    answered(exchange(case.serve("stopSession"), document("stopSession")), "stopSession",
             payload("1", True, "found", "cancelled"), "stop")
    check(case.cause() == "cancelled" and int(case.revision()) > int(revision), "stop is durable")
    check(case.launches() == launches, "stop launched work")
    stopped = tree(case.store)
    hint = CANCELLED_HINT.format(1)
    refused(case, exchange(case.serve("stopSession"), document("stopSession")), "SESSION_NOT_RUNNING", "stop replay", stopped, launches)
    refused(case, exchange(case.serve("stopSession", revision), document("stopSession")), "SESSION_CONTROL_UNAVAILABLE",
            "stop replay at the old revision", stopped, launches)
    answered(exchange(case.serve("resumeSession"), document("resumeSession")), "resumeSession",
             payload("1", False, "cancelled", "cancelled", [hint]), "cancelled resume")
    answered(exchange(case.serve("continueSession"), continuation({})), "continueSession",
             control(False, "cancelled", [hint]), "cancelled empty continue")
    answered(exchange(case.serve("resumeSession"), document("resumeSession", selection="{ status }")), "resumeSession",
             {"status": "cancelled"}, "status only selection")
    check(tree(case.store) == stopped, "cancelled replies changed the store")

    # Both Boolean answers, then replay at the old and current revisions.
    for answer in (True, False):
        case = Case(binary, parked_workflow())
        pending = case.question()
        question, revision = pending.get("id", ""), pending.get("revision", "1")
        answered(exchange(case.serve("continueSession", revision, question=question, grant=True), continuation({"answer": answer})),
                 "continueSession", control(True, "found"), f"answer {answer}")
        check(case.launches() == ["left", "true" if answer else "false"], f"answer {answer} launches {case.launches()}")
        check(case.cause() == "succeeded" and not case.question(), f"answer {answer} consumed the question and completed")
        done, launches = tree(case.store), case.launches()
        refused(case, exchange(case.serve("continueSession", revision, question=question, grant=True), continuation({"answer": answer})),
                "SESSION_CONTROL_UNAVAILABLE", f"answer {answer} replay old", done, launches)
        answered(exchange(case.serve("continueSession", question=question, grant=True), continuation({"answer": not answer})),
                 "continueSession", control(False, "completed", [ALREADY.format("completed")]), f"answer {answer} replay current")
        check(tree(case.store) == done and case.launches() == launches, f"answer {answer} replay changed state")

    # A derived child reports its verified parent and root.
    case = Case(binary, AGENT)
    revision = case.revision()
    host = Host(binary, ["workflow", "serve", "--rerun-session", "--workflow-id", WORKFLOW, "--once", "--allow", "rerun",
                         "--if-revision", revision, "--store", case.store, "--run-id", "2", "--from-run", "1",
                         "--from-step", "end", *case.grant()])
    exchange(host, json.dumps({"query": f'mutation {{ rerunSession(input: {{workflowId: "{WORKFLOW}", sessionId: "1", stepId: "end"}}) {{ sessionId status }} }}'}))
    check(case.session("2") is not None, "the typed rerun created the child")
    answered(exchange(case.serve("resumeSession", rid="2"), document("resumeSession", rid="2")), "resumeSession",
             payload("2", True, "completed", "completed", parent="1", root="1"), "derived lineage")

    # The legacy workflow verbs keep their scalar replies.
    case = Case(binary, parked_workflow())
    revision = case.revision()
    host = Host(binary, ["workflow", "serve", "--control", "1", "--store", case.store, "--once", "--allow", "resume",
                         "--if-revision", revision])
    status, text = exchange(host, json.dumps({"query": f'mutation {{ workflowResume(ifRevision: "{revision}") }}'}))
    check(status == 200 and re.search(rf'"workflowResume":"{revision}"', text) is not None, f"legacy resume: {text}")


for binary in sys.argv[1:]:
    discovery(binary)
    refusals(binary)
    transitions(binary)

for token, data in LEAKS:
    check(token not in data, "a token leaked into a host stream or reply")
    check(PROMPT not in data, "the question prompt leaked into a host stream or reply")
check(CHECKED[0] > 150, f"too few checks ran: {CHECKED[0]}")
if FAILURES:
    print(f"\n{len(FAILURES)} of {CHECKED[0]} checks failed", flush=True)
    sys.exit(1)
print(f"graphql-session-mutations acceptance ok: {CHECKED[0]} checks over {CASES[0]} stores")
