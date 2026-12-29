"""Acceptance of `noko routine` on real binaries over synthetic fixtures.

Usage: python check.py NOKO FAULT_NOKO

NOKO is a shipped-shape build. FAULT_NOKO is built with
-define:ROUTINE_FAULTS=true. All state lives in one private run directory
under the per-user temporary directory, removed at exit. Nothing is
scheduled, launched or sent. Loopback requests stay on 127.0.0.1.
"""
import atexit
import copy
import hashlib
import json
import os
import re
import shutil
import signal
import socket
import sqlite3
import subprocess
import sys
import tempfile
import time
from datetime import datetime, timezone
from pathlib import Path

NOKO = os.path.abspath(sys.argv[1])
FAULTY = os.path.abspath(sys.argv[2])
REPO = Path(__file__).resolve().parents[2]
sys.path.append(str(REPO / "tests"))
import owned  # noqa: E402


def private_run_dir():
    """A private run directory under the AGENTS build layout.

    Custody refuses a store below a directory that others can write. The build
    root is therefore derived under the per-user temporary directory, as the
    event store gate does. Only the returned directory is removed.
    """
    def output(args, env=None):
        return subprocess.run(args, check=True, env=env, cwd=REPO, stdout=subprocess.PIPE,
                              stdin=subprocess.DEVNULL, timeout=60).stdout.decode().strip()

    user_tmp = output(["getconf", "DARWIN_USER_TEMP_DIR"])
    env = dict(os.environ, ODIN_BUILD_ROOT=os.path.join(os.path.realpath(user_tmp), "odin"))
    root = output([sys.executable, "-B", str(REPO / "scripts" / "odin_paths.py")], env)
    path = Path(tempfile.mkdtemp(prefix="run.", dir=root)).resolve()
    atexit.register(shutil.rmtree, path, True)
    return path


RUN = private_run_dir()


def require(condition, message):
    if not condition:
        sys.exit(f"routine check failed: {message}")


def private(path):
    path.mkdir(mode=0o700)
    os.chmod(path, 0o700)
    return path


CONFIG, CATALOG, PROJECT, HOME, CWD = (private(RUN / n) for n in ("config", "catalog", "project", "home", "cwd"))
ENV = {
    "PATH": "/usr/bin:/bin", "HOME": str(HOME), "TMPDIR": str(RUN),
    "NOKO_CATALOG_CONFIG": str(CONFIG), "NOKO_CATALOG_STORE": str(CATALOG), "NOKO_CATALOG_PROJECT": str(PROJECT),
}
WORKFLOW = ('{"format":"noko-local-v1","id":"example","entryStepId":"s",'
            '"nodes":[{"id":"n","kind":"literal","text":"a"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}')
for name, body in (("first.json", WORKFLOW), ("second.json", WORKFLOW.replace('"text":"a"', '"text":"b"'))):
    (PROJECT / name).write_text(body)
    os.chmod(PROJECT / name, 0o600)


def run(args, binary=NOKO, extra=None, cwd=CWD):
    env = dict(ENV, **(extra or {}))
    p = subprocess.run([binary, *args], capture_output=True, env=env, cwd=cwd, timeout=60, stdin=subprocess.DEVNULL)
    return p.returncode, p.stdout.decode(), p.stderr.decode()


def key(n):
    return f"{n:032x}"


def catalog(*args):
    code, out, err = run(["workflow", "catalog", *args], cwd=PROJECT)
    require(code == 0, f"catalog {args[0]} exit {code} {err!r}")
    return out


catalog("init")
HEAD = json.loads(catalog("import", "example", "first.json", "--request", key(1), "--reason", "synthetic"))["snapshots"][0]
CATALOG_BEFORE = catalog("list")


def new_root(name):
    return str(private(RUN / name))


def ok(root, *args, binary=NOKO, extra=None):
    code, out, err = run(["routine", *args, "--routine-store", root], binary, extra)
    require(code == 0 and err == "", f"{args[0]} exit {code} {err!r}")
    return json.loads(out)


def refused(root, klass, *args, binary=NOKO, extra=None):
    code, out, err = run(["routine", *args, "--routine-store", root], binary, extra)
    require(code == 1 and out == "" and err == f"noko: routine: {klass}\n", f"{args[0]} wanted {klass}: {code} {out!r} {err!r}")


def usage(*args):
    code, out, err = run(["routine", *args])
    require(code == 2 and out == "" and err == "noko: routine: usage: noko routine --help\n",
            f"usage wanted for {args[:2]}: {code} {err!r}")


def rows(root):
    """Durable state read independently of the product."""
    path = os.path.join(root, "routines.db")
    if not os.path.exists(path):
        return ([], [])
    db = sqlite3.connect(path, timeout=10)
    try:
        return (db.execute("SELECT id, owner, workflow, status, deleted, revision, body FROM routines ORDER BY id").fetchall(),
                db.execute("SELECT owner, request_id, command, result FROM receipts ORDER BY request_id").fetchall())
    finally:
        db.close()


def create_args(name="parity", request=2, token=None, extra=("--every", "30m"), task="synthetic task"):
    return ("create", "--name", name, "--task", task, "--workflow", "example",
            "--catalog-token", token or HEAD, "--request-id", key(request), *extra)


def edit(verb, rid, request, revision, *extra):
    return (verb, rid, *extra, "--request-id", key(request), "--expected-revision", str(revision))


def utc_ms(text):
    require(re.fullmatch(r"\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{3}Z", text) is not None, f"time text {text!r}")
    return round(datetime.strptime(text, "%Y-%m-%dT%H:%M:%S.%fZ").replace(tzinfo=timezone.utc).timestamp() * 1000)


# 1. Lifecycle compared field by field through reopen. Every command is a new process.
ROOT = new_root("lifecycle")
made = ok(ROOT, *create_args())
RID = made["id"]
require(re.fullmatch(r"[0-9a-f]{32}", RID) is not None, "generated ID")
require(made == {
    "id": RID, "name": "parity", "task": "synthetic task", "workflow": "example",
    "schedule": "*/30 * * * *", "every": "30m", "completionCriteria": None, "status": "active",
    "overlapPolicy": None, "queueCap": None, "concurrencyCap": None, "createdAt": made["createdAt"],
    "updatedAt": made["createdAt"], "completedAt": None, "completionNote": None, "revision": "1", "deleted": False,
}, f"created record {made}")
utc_ms(made["createdAt"])
require(ok(ROOT, "inspect", RID) == made, "inspect after reopen")
require(ok(ROOT, "list", "--status", "active", "--workflow", "example") == {"routines": [made]}, "filtered list")
require(ok(ROOT, "list", "--status", "disabled") == {"routines": []}, "disabled filter")

disabled = ok(ROOT, *edit("disable", RID, 3, 1))
require(disabled == dict(made, status="disabled", revision="2", updatedAt=disabled["updatedAt"]), "disabled record")
active = ok(ROOT, "set-status", RID, "active", "--request-id", key(4), "--expected-revision", "2")
require(active == dict(made, revision="3", updatedAt=active["updatedAt"]), "reactivated record")
queued = ok(ROOT, *edit("set-overlap-policy", RID, 5, 3, "--policy", "queue", "--queue-cap", "2"))
require(queued == dict(active, overlapPolicy="queue", queueCap=2, revision="4", updatedAt=queued["updatedAt"]), "queue set")
cleared = ok(ROOT, "set-overlap-policy", RID, "--clear", "--request-id", key(6), "--expected-revision", "4")
require(cleared == dict(active, revision="5", updatedAt=cleared["updatedAt"]), "queue cleared")

before = rows(ROOT)
simulated = ok(ROOT, "inspect", RID, "--active", "0", "--queued", "0")
decision = simulated.pop("simulation")
require(simulated == cleared, "simulation keeps the record")
anchor = utc_ms(active["updatedAt"])
due = (anchor // 1800000 + 1) * 1800000
if time.time() * 1000 < due - 2000:
    require(decision == {"decision": "ineligible", "active": 0, "queued": 0}, f"before due {decision}")
require(rows(ROOT) == before, "simulation wrote nothing")

completed = ok(ROOT, *edit("complete", RID, 7, 5, "--note", "done"))
require(completed == dict(cleared, status="completed", revision="6", updatedAt=completed["updatedAt"],
                          completedAt=completed["updatedAt"], completionNote="done"), "completed record")
require(ok(ROOT, "inspect", RID) == completed, "completed read back")
terminal = rows(ROOT)
refused(ROOT, "transition", "set-status", RID, "active", "--request-id", key(8), "--expected-revision", "6")
refused(ROOT, "transition", *edit("complete", RID, 9, 6))
refused(ROOT, "transition", *edit("set-overlap-policy", RID, 10, 6, "--policy", "skip"))
refused(ROOT, "stale", *edit("delete", RID, 11, 5))
require(rows(ROOT) == terminal, "refusals changed nothing")
deleted = ok(ROOT, *edit("delete", RID, 12, 6))
require(deleted == dict(completed, revision="7", updatedAt=deleted["updatedAt"], deleted=True), "deleted record")
refused(ROOT, "missing", "inspect", RID)
refused(ROOT, "missing", "set-status", RID, "active", "--request-id", key(13), "--expected-revision", "7")
require(ok(ROOT, "list") == {"routines": []}, "tombstone hidden")

# 2. Receipts: an exact retry returns the original after later edits and deletion.
after = rows(ROOT)
require(ok(ROOT, *create_args()) == made, "create retry")
require(ok(ROOT, *edit("disable", RID, 3, 1)) == disabled, "disable retry")
require(ok(ROOT, *edit("delete", RID, 12, 6)) == deleted, "delete retry")
refused(ROOT, "request-conflict", *create_args(name="other"))
refused(ROOT, "request-conflict", *edit("disable", RID, 3, 2))
require(rows(ROOT) == after, "retries changed nothing")

# 3. Usage is rejected before any store access and never echoes the input.
SECRET = "canary-unknown-value"
never = new_root("never")
for args in (
    ("create", "--routine-store", never, f"--{SECRET}=x"),
    ("inspect", RID, "--routine-store", never, "--bogus", SECRET),
    ("list", "--routine-store", never, "--limit", "0"),
    ("list", "--routine-store", never, "--limit", "1001"),
    (*create_args(extra=("--every", "30m", "--schedule", "*/30 * * * *")), "--routine-store", never),
    (*create_args(extra=("--every", "7m")), "--routine-store", never),
    (*create_args(extra=("--every", "30m", "--queue-cap", "1")), "--routine-store", never),
    (*create_args(extra=("--every", "30m", "--policy", "queue", "--queue-cap", "0")), "--routine-store", never),
    (*create_args(extra=("--every", "30m", "--policy", "queue", "--queue-cap", "4294967296")), "--routine-store", never),
    (*create_args(extra=("--every", "30m", "--policy", "replace")), "--routine-store", never),
    ("set-overlap-policy", RID, "--routine-store", never, "--request-id", key(20), "--expected-revision", "1", "--clear", "--policy", "skip"),
):
    usage(*args)
require(os.listdir(never) == [], "usage errors touched the store")
refused(never, "missing-store", "list")
require(os.listdir(never) == [], "a reader created a store")
require(ok(ROOT, "list", "--limit", "1") == {"routines": []} and ok(ROOT, "list", "--limit", "1000") == {"routines": []},
        "limit edges")

# Help is offline. Serve flags are refused before stdin, a bind or the store.
for args, head in ((("--help",), "usage: noko routine create "), (("serve", "--help"), "usage: noko routine serve ")):
    code, out, err = run(["routine", *args])
    require(code == 0 and err == "" and out.startswith(head), f"help {args}: {code} {out[:80]!r} {err!r}")
served = ("serve", "--routine-store", never, "--once")
for args in (
    ("serve",),
    ("serve", "--routine-store", never, "--read"),
    served,
    ("serve", "--routine-store", "relative", "--once", "--read"),
    (*served, "--once", "--read"),
    (*served, "--read", f"--{SECRET}"),
    (*served, "--read", "--mutate", "delete"),
    (*served, "--read", "--request-id", key(21)),
    (*served, "--mutate", "list", "--request-id", key(21)),
    (*served, "--mutate", "delete", "--request-id", key(21), "--target", RID),
    (*served, "--mutate", "delete", "--target", RID, "--expected-revision", "1"),
    (*served, "--mutate", "create", "--request-id", key(21), "--workflow", "example", "--catalog-token", HEAD, "--target", RID),
):
    code, out, err = run(["routine", *args])
    require(code == 2 and out == "" and err.startswith("usage: noko routine serve ") and SECRET not in err,
            f"serve usage wanted for {args[3:6]}: {code} {err!r}")
require(os.listdir(never) == [], "serve usage or help touched the store")

# 4. Catalog authority: a wrong authority and a changed head refuse.
GATE = new_root("gate")
authority, ident, sequence = HEAD.split("/")
wrong = ("0" if authority[0] != "0" else "1") + authority[1:]
refused(GATE, "unapproved", *create_args(request=30, token=f"{wrong}/{ident}/{sequence}"))
require(rows(GATE) == ([], []), "wrong authority wrote")
kept = ok(GATE, *create_args(request=31, extra=("--schedule", "*/30 * * * *", "--policy", "concurrent", "--concurrency-cap", "4294967295", "--criteria", "c")))
require(kept["concurrencyCap"] == 4294967295 and kept["completionCriteria"] == "c" and kept["every"] == "30m", "cap edge")
off = ok(GATE, *edit("disable", kept["id"], 32, 1))
require(catalog("list") == CATALOG_BEFORE, "routine operations changed the catalog")
NEW_HEAD = json.loads(catalog("update", "example", "second.json", "--expected", HEAD,
                              "--request", key(2), "--reason", "synthetic"))["snapshots"][0]
held = rows(GATE)
refused(GATE, "unapproved", *create_args(request=33))
refused(GATE, "unapproved", "set-status", kept["id"], "active", "--request-id", key(34), "--expected-revision", "2")
require(rows(GATE) == held, "changed head wrote")
require(ok(GATE, *create_args(request=31, extra=("--schedule", "*/30 * * * *", "--policy", "concurrent", "--concurrency-cap", "4294967295", "--criteria", "c"))) == kept,
        "a receipt answers before the live head")
OLD_HEAD, HEAD = HEAD, NEW_HEAD
CATALOG_BEFORE = catalog("list")

# 5. Root custody.
loose = new_root("loose")
os.chmod(loose, 0o755)
refused(loose, "unsafe", *create_args(request=40))
require(os.listdir(loose) == [], "loose root written")
linked = str(RUN / "linked")
os.symlink(GATE, linked)
refused(linked, "unsafe", "list")

# 6. Receipt failure rolls back, then crash cuts before and after commit.
CUT = new_root("cut")
base = ok(CUT, *create_args(request=50))
start = rows(CUT)
done = edit("complete", base["id"], 51, 1, "--note", "cut")
code, out, err = run(["routine", *done, "--routine-store", CUT], FAULTY, {"NOKO_ROUTINE_FAULT": "fail-receipt"})
require(code == 1 and out == "" and err == "noko: routine: storage\n", f"receipt failure {code} {err!r}")
require(rows(CUT) == start, "receipt failure left a partial write")
code, out, err = run(["routine", *done, "--routine-store", CUT], FAULTY, {"NOKO_ROUTINE_FAULT": "exit-before-commit"})
require(code == 91 and out == "", f"before commit cut {code} {err!r}")
require(rows(CUT) == start, "uncommitted write survived")
code, out, err = run(["routine", *done, "--routine-store", CUT], FAULTY, {"NOKO_ROUTINE_FAULT": "exit-after-commit"})
require(code == 92 and out == "", f"after commit cut {code} {err!r}")
committed = rows(CUT)
require(committed[0][0][5] == 2 and len(committed[1]) == 2, "committed write lost with its reply")
refused(CUT, "request-conflict", *edit("complete", base["id"], 51, 1, "--note", "altered"))
recovered = ok(CUT, *done)
require(recovered["revision"] == "2" and recovered["completionNote"] == "cut", "exact retry after a lost reply")
require(rows(CUT) == committed, "recovery wrote again")

# A lost output never reverses a commit.
PIPE = new_root("pipe")
read_end, write_end = os.pipe()
os.close(read_end)
try:
    lost = subprocess.run([NOKO, "routine", *create_args(request=55), "--routine-store", PIPE], stdout=write_end,
                          stderr=subprocess.PIPE, stdin=subprocess.DEVNULL, env=ENV, cwd=CWD, timeout=60)
finally:
    os.close(write_end)
require(lost.returncode == 1, f"closed output exit {lost.returncode}")
stored = rows(PIPE)
require(len(stored[0]) == 1 and len(stored[1]) == 1, "commit lost with its output")
require(ok(PIPE, *create_args(request=55))["id"] == stored[0][0][0], "retry after lost output")
require(rows(PIPE) == stored, "retry after lost output wrote again")


# 7. Separate processes race behind an external write lock.
def race(root, commands):
    db = sqlite3.connect(os.path.join(root, "routines.db"), timeout=10, isolation_level=None)
    db.execute("BEGIN EXCLUSIVE")
    procs = [subprocess.Popen([NOKO, "routine", *c, "--routine-store", root], stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE, stdin=subprocess.DEVNULL, env=ENV, cwd=CWD) for c in commands]
    time.sleep(1.0)
    require(all(p.poll() is None for p in procs), "a writer did not wait for the lock")
    db.execute("COMMIT")
    db.close()
    results = []
    for p in procs:
        out, err = p.communicate(timeout=60)
        results.append((p.returncode, out.decode(), err.decode()))
    return results


RACE = new_root("race")
one = ok(RACE, *create_args(request=60))
results = race(RACE, [edit("complete", one["id"], 61, 1, "--note", "a"), edit("complete", one["id"], 62, 1, "--note", "b")])
require(sorted(r[0] for r in results) == [0, 1], f"distinct writers {results}")
require([r[2] for r in results if r[0] == 1] == ["noko: routine: stale\n"], f"loser class {results}")
require(rows(RACE)[0][0][5] == 2 and len(rows(RACE)[1]) == 2, "one committed write")
two = ok(RACE, *create_args(name="second", request=63))
same = edit("disable", two["id"], 64, 1)
results = race(RACE, [same, same])
require([r[0] for r in results] == [0, 0] and results[0][1] == results[1][1], f"duplicate delivery {results}")
require(len(rows(RACE)[1]) == 4, "duplicate delivery stored one receipt")


# 8. One authenticated loopback request for each root, in the legacy wire shape.
class Host:
    def __init__(self, root, tail, cred=None, binary=NOKO, extra=None):
        """cred is (owner, scope). None sends the bare token line of the local owner."""
        self.token = hashlib.sha256(os.urandom(32)).hexdigest()
        record = f"{self.token}\n" if cred is None else f"noko-routine-credential-v1\n{self.token}\n{cred[0]}\n{cred[1]}\n"
        self.proc = subprocess.Popen([binary, "routine", "serve", "--routine-store", root, "--once", *tail],
                                     stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                     env=dict(ENV, **(extra or {})), cwd=CWD)
        owned.reap_at_exit(self.proc)

        def announce(process):
            process.stdin.write(record.encode())
            process.stdin.close()
            process.stdin = None
            self.line = owned.read_line(process.stdout).decode("utf-8", "replace")
            match = re.fullmatch(r"http://127\.0\.0\.1:([0-9]{1,5})/graphql\n", self.line)
            require(match is not None, f"no URL from serve {tail[:2]}: {self.line!r}")
            self.port = int(match.group(1))

        owned.started(self.proc, announce)

    def post(self, query, token=None, variables=None, operation=None, auth=True):
        request = {"query": query}
        if variables is not None:
            request["variables"] = variables
        if operation is not None:
            request["operationName"] = operation
        body = json.dumps(request).encode()
        bearer = f"Authorization: Bearer {token or self.token}\r\n" if auth else ""
        head = (f"POST /graphql HTTP/1.1\r\nHost: 127.0.0.1:{self.port}\r\nContent-Type: application/json\r\n"
                f"Content-Length: {len(body)}\r\n{bearer}\r\n").encode()
        chunks = []
        with socket.create_connection(("127.0.0.1", self.port), timeout=60) as sock:
            sock.sendall(head + body)
            while True:
                try:
                    chunk = sock.recv(65536)
                except ConnectionResetError:
                    break
                if not chunk:
                    break
                chunks.append(chunk)
        reply = b"".join(chunks)
        head_text, _, payload = reply.partition(b"\r\n\r\n")
        match = re.match(rb"HTTP/1\.[01] (\d{3}) ", head_text)
        require(match is not None, "no HTTP status")
        require(self.token.encode() not in reply, "token echoed")
        return int(match.group(1)), payload.decode()

    def close(self):
        ended = owned.settle(self.proc, 70)
        require(not ended.timed_out, "serve did not stop")
        require(not ended.errors, f"serve cleanup {ended.errors}")
        require(self.token.encode() not in ended.out + ended.err, "token printed")
        return ended.code


def ask(root, tail, query, cred=None, binary=NOKO, extra=None, **request):
    host = Host(root, tail, cred, binary, extra)
    status, payload = host.post(query, **request)
    code = host.close()
    return status, payload, code


FIELDS = ("routineId name instruction task schedule timezone workflowName completionCriteria status createdAt "
          "updatedAt completedAt completionNote lastRunAt runCount sourceId bindingId deactivateWorkflowOnCompletion "
          "overlapPolicy maxQueuedRuns maxConcurrentRuns botId revision deleted every")
ERRORS = "errors { code message }"
DIAGNOSTICS = ["Recorded locally. It fires only while noko events serve runs with this routine store."]
INPUTS = {
    "createRoutine": "CreateRoutineInput", "setRoutineStatus": "SetRoutineStatusInput",
    "setRoutineOverlapPolicy": "SetRoutineOverlapPolicyInput", "completeRoutine": "CompleteRoutineInput",
    "deleteRoutine": "DeleteRoutineInput",
}


def projected(record, instruction=None, zone=None, bot=None):
    """The GraphQL Routine expected for a CLI record plus the metadata the CLI does not print."""
    rid = record["id"]
    return {
        "routineId": rid, "name": record["name"], "instruction": instruction, "task": record["task"],
        "schedule": record["schedule"], "timezone": zone, "workflowName": record["workflow"],
        "completionCriteria": record["completionCriteria"], "status": record["status"].upper(),
        "createdAt": record["createdAt"], "updatedAt": record["updatedAt"], "completedAt": record["completedAt"],
        "completionNote": record["completionNote"], "lastRunAt": None, "runCount": 0,
        "sourceId": f"{rid}-cron", "bindingId": f"{rid}-binding", "deactivateWorkflowOnCompletion": False,
        "overlapPolicy": record["overlapPolicy"], "maxQueuedRuns": record["queueCap"],
        "maxConcurrentRuns": record["concurrencyCap"], "botId": bot, "revision": record["revision"],
        "deleted": record["deleted"], "every": record["every"],
    }


def document(field, selection=FIELDS):
    return (f"mutation Edit($input: {INPUTS[field]}!) {{ {field}(input: $input) "
            f"{{ accepted routine {{ {selection} }} diagnostics {ERRORS} }} }}")


def writes(verb, request, extra=()):
    return ("--mutate", verb, "--request-id", key(request), *extra)


def bound(rid, revision):
    return ("--target", rid, "--expected-revision", str(revision))


def creates(request, token=None):
    return writes("create", request, ("--workflow", "example", "--catalog-token", token or HEAD))


def mutate(root, verb, request, field, value, extra=(), cred=None):
    tail = writes(verb, request, extra)
    status, payload, code = ask(root, tail, document(field), cred, variables={"input": value}, operation="Edit")
    require(status == 200 and code == 0, f"{field} {status} {code} {payload}")
    data = json.loads(payload)
    require("errors" not in data, f"{field} errors {payload}")
    answer = data["data"][field]
    require(answer["accepted"] is True and answer["diagnostics"] == DIAGNOSTICS and answer["errors"] == [],
            f"{field} envelope {payload}")
    return answer["routine"]


def query_one(root, rid, cred=None, tail=()):
    query = f"query One($id: String!) {{ routine(routineId: $id) {{ routine {{ {FIELDS} }} {ERRORS} }} }}"
    status, payload, code = ask(root, ("--read", *tail), query, cred, variables={"id": rid}, operation="One")
    require(status == 200 and code == 0, f"routine query {status} {code} {payload}")
    data = json.loads(payload)
    require("errors" not in data and data["data"]["routine"]["errors"] == [], f"routine query errors {payload}")
    return data["data"]["routine"]["routine"]


def query_list(root, selector=None, cred=None):
    query = f"query Many($filter: RoutineFilter) {{ routines(filter: $filter) {{ routines {{ {FIELDS} }} {ERRORS} }} }}"
    status, payload, code = ask(root, ("--read",), query, cred,
                                variables={} if selector is None else {"filter": selector}, operation="Many")
    require(status == 200 and code == 0, f"routines query {status} {code} {payload}")
    data = json.loads(payload)
    require("errors" not in data and data["data"]["routines"]["errors"] == [], f"routines query errors {payload}")
    return data["data"]["routines"]["routines"]


def custody(root):
    return rows(root), sorted(os.listdir(root)), catalog("list")


def refusal(root, tail, query, code_name, reason, cred=None, **request):
    """A typed refusal answers the fixed envelope and changes nothing."""
    before = custody(root)
    status, payload, _ = ask(root, tail, query, cred, **request)
    want = {"errors": [{"message": "Routine request refused", "extensions": {"code": code_name, "reason": reason}}]}
    require(status == 200 and payload.startswith("{") and json.loads(payload) == want,
            f"wanted {code_name}/{reason} for {query[:90]}: {status} {payload[:300]}")
    require(custody(root) == before, f"refusal changed state: {query[:90]}")


def rejected(root, tail, query, cred=None, **request):
    """The engine refuses the document. No data is answered and nothing changes."""
    before = custody(root)
    _, payload, _ = ask(root, tail, query, cred, **request)
    reply = json.loads(payload) if payload.startswith("{") else {}
    require(reply.get("errors") and not reply.get("data"), f"engine refusal wanted for {query[:90]}: {payload[:300]}")
    require(custody(root) == before, f"engine refusal changed state: {query[:90]}")


def extensions(payload):
    return json.loads(payload)["errors"][0]["extensions"]


WEB = new_root("web")
seed = ok(WEB, *create_args(name="from-cli", request=70))
sid = seed["id"]
BOT = "bot-" + os.urandom(6).hex()
NAME = "web-" + os.urandom(6).hex()
META = {"instruction": "do it quietly", "zone": "UTC", "bot": BOT}
NEW = {"name": NAME, "task": "synthetic task", "workflowName": "example", "every": "30m",
       "instruction": META["instruction"], "timezone": "UTC", "botId": BOT,
       "completionCriteria": "all green", "deactivateWorkflowOnCompletion": False}
FROM_HEAD = ("--workflow", "example", "--catalog-token", HEAD)
made_web = mutate(WEB, "create", 71, "createRoutine", NEW, FROM_HEAD)
wid = made_web["routineId"]
require(made_web["revision"] == "1" and made_web["status"] == "ACTIVE" and made_web["name"] == NAME
        and made_web["botId"] == BOT and made_web["completionCriteria"] == "all green", "created over HTTP")
utc_ms(made_web["createdAt"])
require(made_web["updatedAt"] == made_web["createdAt"], "created times")
require(projected(ok(WEB, "inspect", wid), **META) == made_web, "CLI reads the GraphQL write")
require(query_one(WEB, wid) == made_web, "metadata survives a reopen")
require(query_one(WEB, sid) == projected(seed), "GraphQL reads the CLI write")
require(query_one(WEB, wid, tail=("--target", wid)) == made_web, "targeted read")

value = mutate(WEB, "disable", 72, "setRoutineStatus", {"routineId": wid, "status": "DISABLED"}, bound(wid, 1))
require(value["status"] == "DISABLED" and value["revision"] == "2" and value["botId"] == BOT, "disable root")
require(query_list(WEB, {"status": "DISABLED", "workflowName": "example"}) == [value], "disabled filter")
require(query_list(WEB, {"status": "COMPLETED"}) == [], "completed filter")
require(query_list(WEB, {"status": "ACTIVE"}) == [projected(seed)], "active filter")
require(query_list(WEB, {"workflowName": "absent"}) == [], "workflow filter")
value = mutate(WEB, "set-status", 73, "setRoutineStatus", {"routineId": wid, "status": "ACTIVE"}, bound(wid, 2))
require(value["status"] == "ACTIVE" and value["revision"] == "3", "set-status root")
value = mutate(WEB, "set-overlap-policy", 74, "setRoutineOverlapPolicy",
               {"routineId": wid, "overlapPolicy": "queue", "maxQueuedRuns": 2}, bound(wid, 3))
require(value["overlapPolicy"] == "queue" and value["maxQueuedRuns"] == 2 and value["maxConcurrentRuns"] is None,
        "queue overlap root")
value = mutate(WEB, "set-overlap-policy", 75, "setRoutineOverlapPolicy",
               {"routineId": wid, "overlapPolicy": "concurrent", "maxConcurrentRuns": 2147483647}, bound(wid, 4))
require(value["overlapPolicy"] == "concurrent" and value["maxConcurrentRuns"] == 2147483647
        and value["maxQueuedRuns"] is None, "concurrent cap edge")
value = mutate(WEB, "set-overlap-policy", 76, "setRoutineOverlapPolicy", {"routineId": wid}, bound(wid, 5))
require(value["overlapPolicy"] is None and value["maxConcurrentRuns"] is None and value["revision"] == "6", "clear")
require(value == projected(ok(WEB, "inspect", wid), **META), "clear cross read")
value = mutate(WEB, "complete", 77, "completeRoutine", {"routineId": wid, "note": "web done"}, bound(wid, 6))
require(value["status"] == "COMPLETED" and value["completionNote"] == "web done"
        and value["completedAt"] == value["updatedAt"] and value["revision"] == "7", "complete root")
require(utc_ms(value["updatedAt"]) >= utc_ms(value["createdAt"]), "completion time order")
require(projected(ok(WEB, "inspect", wid), **META) == value and query_one(WEB, wid) == value, "completion cross read")

listed = [projected(r, **(META if r["id"] == wid else {})) for r in ok(WEB, "list")["routines"]]
require(query_list(WEB) == listed and len(listed) == 2, "routines query")
require(query_list(WEB, {"limit": 1}) == listed[:1], "routines limit")
status, payload, code = ask(WEB, ("--read",), f'{{ routine(routineId: "{sid}", active: "0", queued: "0") '
                            '{ routine { simulation { decision active queued } } } }')
require(status == 200 and code == 0
        and json.loads(payload)["data"]["routine"]["routine"]["simulation"]["decision"] in ("ineligible", "start"),
        f"simulation {payload}")

gone = mutate(WEB, "delete", 78, "deleteRoutine", {"routineId": wid}, bound(wid, 7))
require(gone["deleted"] is True and gone["revision"] == "8", "delete root")
held = rows(WEB)
require(mutate(WEB, "delete", 78, "deleteRoutine", {"routineId": wid}, bound(wid, 7)) == gone,
        "retry over HTTP after deletion")
require(mutate(WEB, "create", 71, "createRoutine", NEW, FROM_HEAD) == made_web, "create retry over HTTP")
require(rows(WEB) == held, "HTTP retries wrote again")
refusal(WEB, creates(71), document("createRoutine"), "INVALID_ROUTINE", "request-conflict",
        variables={"input": dict(NEW, botId=BOT + "x")})
refused(WEB, "missing", "inspect", wid)

# Literal arguments, without variables or an operation name.
LIT = new_root("literal")
status, payload, code = ask(LIT, creates(79), (
    'mutation { createRoutine(input: {name: "lit", task: "t", workflowName: "example", schedule: "*/30 * * * *", '
    'overlapPolicy: queue, maxQueuedRuns: 7}) { accepted routine { routineId maxQueuedRuns every } } }'))
made_lit = json.loads(payload)["data"]["createRoutine"]["routine"]
require(code == 0 and made_lit["maxQueuedRuns"] == 7 and made_lit["every"] == "30m", f"literal create {payload}")
lid = made_lit["routineId"]
status, payload, code = ask(LIT, writes("disable", 80, bound(lid, 1)),
                            f'mutation {{ setRoutineStatus(input: {{routineId: "{lid}", status: DISABLED}}) '
                            '{ accepted routine { status } } }')
require(code == 0 and json.loads(payload)["data"]["setRoutineStatus"]["routine"]["status"] == "DISABLED",
        f"literal status {payload}")


def legacy(root, tail, field, query, **request):
    """An unnamed document in the legacy client style. Returns the one root value."""
    status, payload, code = ask(root, tail, query, **request)
    data = json.loads(payload)
    require(status == 200 and code == 0 and "errors" not in data, f"legacy {field} {status} {code} {payload}")
    return data["data"][field]


# Legacy documents bind $id inside a literal input and send no operationName.
BY_ID = {"id": lid}
answer = legacy(LIT, writes("set-overlap-policy", 81, bound(lid, 2)), "setRoutineOverlapPolicy",
                'mutation ($id: String!) { setRoutineOverlapPolicy(input: {routineId: $id, overlapPolicy: queue, '
                'maxQueuedRuns: 2}) { routine { overlapPolicy maxQueuedRuns } } }', variables=BY_ID)
require(answer == {"routine": {"overlapPolicy": "queue", "maxQueuedRuns": 2}}, f"legacy overlap {answer}")
answer = legacy(LIT, writes("complete", 82, bound(lid, 3)), "completeRoutine",
                'mutation ($id: String!) { completeRoutine(input: {routineId: $id, note: "Fixture done"}) '
                '{ routine { status completionNote runCount lastRunAt } } }', variables=BY_ID)
require(answer == {"routine": {"status": "COMPLETED", "completionNote": "Fixture done", "runCount": 0,
                               "lastRunAt": None}}, f"legacy complete {answer}")

# The legacy SDL Routine fields alone, without any local extension.
LEGACY = ("routineId name instruction task schedule timezone workflowName completionCriteria status createdAt "
          "updatedAt completedAt completionNote lastRunAt runCount sourceId bindingId deactivateWorkflowOnCompletion "
          "overlapPolicy maxQueuedRuns maxConcurrentRuns botId").split()
full = projected(ok(LIT, "inspect", lid))
want = {name: full[name] for name in LEGACY}
answer = legacy(LIT, ("--read",), "routine",
                f'query ($id: String!) {{ routine(routineId: $id) {{ routine {{ {" ".join(LEGACY)} }} {ERRORS} }} }}',
                variables=BY_ID)
require(answer == {"routine": want, "errors": []}, f"legacy routine {answer}")
answer = legacy(LIT, ("--read",), "routines",
                f'{{ routines(filter: {{status: COMPLETED, workflowName: "example", limit: 1}}) '
                f'{{ routines {{ {" ".join(LEGACY)} }} {ERRORS} }} }}')
require(answer == {"routines": [want], "errors": []}, f"legacy routines {answer}")
answer = legacy(LIT, writes("delete", 83, bound(lid, 4)), "deleteRoutine",
                'mutation ($id: String!) { deleteRoutine(input: {routineId: $id}) { accepted } }', variables=BY_ID)
require(answer == {"accepted": True} and rows(LIT)[0][0][4] == 1, f"legacy delete {answer}")

# 9. Refusals over HTTP dispatch nothing.
frozen = rows(WEB)
grant = writes("delete", 90, bound(sid, 1))
DROP = {"input": {"routineId": sid}}
drop = document("deleteRoutine", "routineId")
for spoiled in ({"token": "f" * 64}, {"auth": False}):
    for who in (None, ("root", "admin")):
        status, payload, _ = ask(WEB, grant, drop, who, variables=DROP, **spoiled)
        require(status == 401 and '"data"' not in payload, f"bad identity {status} {payload}")
        require(rows(WEB) == frozen, "unauthenticated request wrote")
refusal(WEB, grant, drop, "FORBIDDEN", "scope", ("local", "read"), variables=DROP)
refusal(WEB, grant, drop, "FORBIDDEN", "grant", variables={"input": {"routineId": wid}})
refusal(WEB, ("--read", "--target", wid), f'{{ routine(routineId: "{sid}") {{ routine {{ routineId }} }} }}',
        "FORBIDDEN", "grant")
refusal(WEB, ("--read", "--target", sid), "{ routines { routines { routineId } } }", "FORBIDDEN", "grant")
refusal(WEB, writes("disable", 91, bound(sid, 1)), document("setRoutineStatus", "routineId"), "FORBIDDEN", "grant",
        variables={"input": {"routineId": sid, "status": "ACTIVE"}})
refusal(WEB, creates(92), document("createRoutine", "routineId"), "FORBIDDEN", "grant",
        variables={"input": dict(NEW, workflowName="other")})
for hidden in ("routineStoreRoot", "eventRoot"):
    refusal(WEB, creates(93), document("createRoutine", "routineId"), "INVALID_ROUTINE", "server-managed-store",
            variables={"input": dict(NEW, **{hidden: WEB})})
refusal(WEB, grant, drop, "INVALID_ROUTINE", "server-managed-store",
        variables={"input": {"routineId": sid, "routineStoreRoot": WEB}})
refusal(WEB, grant, f'mutation Edit($input: DeleteRoutineInput = {{routineId: "{sid}", routineStoreRoot: "/x"}}) '
        '{ deleteRoutine(input: $input) { accepted } }', "INVALID_ROUTINE", "server-managed-store")
refusal(WEB, ("--read",), f'{{ routine(routineId: "{sid}", routineStoreRoot: "/x") {{ routine {{ routineId }} }} }}',
        "INVALID_ROUTINE", "server-managed-store")
refusal(WEB, ("--read",), '{ routines(filter: {routineStoreRoot: "/x"}) { routines { routineId } } }',
        "INVALID_ROUTINE", "server-managed-store")
for bad_filter in ({"limit": 0}, {"limit": 1001}, {"workflowName": ""}):
    refusal(WEB, ("--read",), "query($filter: RoutineFilter) { routines(filter: $filter) { routines { routineId } } }",
            "INVALID_ROUTINE", "invalid", variables={"filter": bad_filter})
for counts in ('active: "0"', 'active: "4294967296", queued: "0"', 'active: "-1", queued: "0"'):
    refusal(WEB, ("--read",), f'{{ routine(routineId: "{sid}", {counts}) {{ routine {{ routineId }} }} }}',
            "INVALID_ROUTINE", "invalid")
for bad in ({"timezone": "Asia/Tokyo"}, {"botId": " "}, {"schedule": "*/30 * * * *"}, {"every": "7m"}, {"every": "1h"},
            {"maxQueuedRuns": 1}, {"overlapPolicy": "queue", "maxQueuedRuns": 0},
            {"overlapPolicy": "queue", "maxQueuedRuns": -1}, {"deactivateWorkflowOnCompletion": True}):
    refusal(WEB, creates(94), document("createRoutine", "routineId"), "INVALID_ROUTINE", "invalid",
            variables={"input": dict(NEW, **bad)})
refusal(WEB, writes("delete", 95, bound(sid, 2)), drop, "INVALID_ROUTINE", "stale", variables=DROP)
refusal(WEB, writes("delete", 96, bound(wid, 8)), drop, "INVALID_ROUTINE", "missing",
        variables={"input": {"routineId": wid}})
refusal(WEB, creates(97, OLD_HEAD), document("createRoutine", "routineId"), "INVALID_ROUTINE", "unapproved",
        variables={"input": NEW})

one_delete = f'deleteRoutine(input: {{routineId: "{sid}"}}) {{ accepted }}'
create_doc = document("createRoutine", "routineId")
for tail, query, request in (
    (("--read",), drop, {"variables": DROP}),
    (grant, document("completeRoutine", "routineId"), {"variables": DROP}),
    (grant, f"mutation {{ a: {one_delete} b: {one_delete} }}", {}),
    (grant, f"mutation {{ a: {one_delete} }}", {}),
    (grant, f"mutation {{ {one_delete} {one_delete.replace(') {', ') @skip(if: true) {')} }}", {}),
    (("--read",), f'{{ routine(routineId: "{sid}") {{ routine {{ routineId }} }} '
                  'routines @skip(if: true) { routines { routineId } } }', {}),
    (("--read",), "{ routines { routines { x: routineId } } }", {}),
    (grant, f'mutation {{ deleteRoutine(routineId: "{sid}") {{ accepted }} }}', {}),
    (grant, document("deleteRoutine", "nothing"), {"variables": DROP}),
    (grant, drop, {"variables": DROP, "operation": "Other"}),
    (grant, f"{drop} mutation Two {{ {one_delete} }}", {"variables": DROP, "operation": "Edit"}),
    (grant, drop, {"variables": "nope"}),
    (grant, drop, {"variables": {"input": 5}}),
    (grant, drop, {"variables": {}}),
    (grant, drop, {"variables": {"input": {"routineId": sid, "revision": "1"}}}),
    (writes("set-status", 98, bound(sid, 1)), document("setRoutineStatus", "routineId"),
     {"variables": {"input": {"routineId": sid, "status": "PAUSED"}}}),
    (creates(99), create_doc, {"variables": {"input": dict(NEW, overlapPolicy="replace")}}),
    (creates(99), create_doc, {"variables": {"input": dict(NEW, maxQueuedRuns="2")}}),
    (creates(99), create_doc, {"variables": {"input": dict(NEW, overlapPolicy="queue", maxQueuedRuns=2147483648)}}),
):
    rejected(WEB, tail, query, **request)
require(rows(WEB) == frozen, "a refusal wrote")
# The same grant still performs the valid request.
require(mutate(WEB, "delete", 90, "deleteRoutine", {"routineId": sid}, bound(sid, 1))["deleted"] is True,
        "valid retry after refusals")

# A credential that is not exactly one of the two forms never listens.
closed = custody(WEB)
TOKEN = "ab" * 32
for record in ("", TOKEN, TOKEN.upper() + "\n", TOKEN + "\n\n",
               f"noko-routine-credential-v1\n{TOKEN}\nalice\nroot\n",
               f"noko-routine-credential-v1\n{TOKEN}\n\nadmin\n",
               f"noko-routine-credential-v1\n{TOKEN}\nalice\nadmin\nextra\n",
               f"noko-routine-credential-v1\n{TOKEN}\nalice\n"):
    p = subprocess.run([NOKO, "routine", "serve", "--routine-store", WEB, "--once", "--read"], input=record.encode(),
                       capture_output=True, env=ENV, cwd=CWD, timeout=60)
    require(p.returncode == 1 and p.stdout == b"" and TOKEN.encode() not in p.stderr, f"credential {record[-12:]!r} {p}")
require(custody(WEB) == closed, "a refused credential changed state")

# 10. Owner isolation: two authenticated owners share one request ID.
ISO = new_root("isolation")
ALICE, BOB, ADMIN, READER = ("alice", "operate"), ("bob", "operate"), ("root", "admin"), ("alice", "read")
made_by = {}
for who in (ALICE, BOB):
    made_by[who] = mutate(ISO, "create", 200, "createRoutine", dict(NEW, name=who[0] + "-routine"), FROM_HEAD, who)
require(made_by[ALICE]["routineId"] != made_by[BOB]["routineId"], "shared request ID collided")
require(sorted(r[1] for r in rows(ISO)[0]) == ["alice", "bob"], "stored owners")
# The viewer's row sorts after the foreign row, so a limit applied before the owner filter would lose it.
foreign, viewer = sorted((ALICE, BOB), key=lambda who: made_by[who]["routineId"])
require(query_list(ISO, {"limit": 1}, viewer) == [made_by[viewer]], "limit one with a foreign ID sorting first")
require(query_list(ISO, None, foreign) == [made_by[foreign]], "owner list")
require(query_list(ISO, None, ADMIN) == sorted(made_by.values(), key=lambda r: r["routineId"]), "admin list")
require(ok(ISO, "list") == {"routines": []}, "the local owner sees foreign rows")
aid = made_by[ALICE]["routineId"]
refused(ISO, "missing", "inspect", aid)
ONE = f'{{ routine(routineId: "{aid}") {{ routine {{ routineId }} }} }}'
TARGET = {"input": {"routineId": aid}}
refusal(ISO, ("--read",), ONE, "INVALID_ROUTINE", "missing", BOB)
refusal(ISO, writes("delete", 201, bound(aid, 1)), drop, "INVALID_ROUTINE", "missing", BOB, variables=TARGET)
refusal(ISO, writes("delete", 201, bound(aid, 1)), drop, "FORBIDDEN", "scope", READER, variables=TARGET)
refusal(ISO, creates(202), create_doc, "FORBIDDEN", "scope", READER, variables={"input": NEW})
require(query_one(ISO, aid, READER) == made_by[ALICE] and query_one(ISO, aid, ADMIN) == made_by[ALICE],
        "permitted reads")
touched = mutate(ISO, "disable", 203, "setRoutineStatus", {"routineId": aid, "status": "DISABLED"}, bound(aid, 1), ADMIN)
require(touched["status"] == "DISABLED" and query_one(ISO, aid, ALICE) == touched, "explicit admin access")
# Reactivation reads the foreign row again before catalog admission, so the
# Admin authority has to reach that read too.
revived = mutate(ISO, "set-status", 205, "setRoutineStatus", {"routineId": aid, "status": "ACTIVE"}, bound(aid, 2), ADMIN)
require(revived["status"] == "ACTIVE" and revived["revision"] == "3" and query_one(ISO, aid, ALICE) == revived,
        "admin reactivation of a foreign row")
require(sorted(r[1] for r in rows(ISO)[0]) == ["alice", "bob"], "an admin edit moved ownership")
removed = mutate(ISO, "delete", 204, "deleteRoutine", {"routineId": aid}, bound(aid, 3), ALICE)
require(removed["deleted"] is True, "owner delete after refusals")
# Bob cannot replay Alice's receipt.
refusal(ISO, writes("delete", 204, bound(aid, 3)), drop, "INVALID_ROUTINE", "missing", BOB, variables=TARGET)

# 11. A cap above the GraphQL Int range is refused before a write, never truncated.
for policy, flag, field in (("queue", "--queue-cap", "maxQueuedRuns"),
                            ("concurrent", "--concurrency-cap", "maxConcurrentRuns")):
    WIDE = new_root("wide-" + policy)
    big = ok(WIDE, *create_args(request=210, extra=("--every", "30m", "--policy", policy, flag, "4294967295")))
    bid = big["id"]
    refusal(WIDE, ("--read",), f'{{ routine(routineId: "{bid}") {{ routine {{ routineId }} }} }}',
            "ROUTINE_IO_FAILURE", "range")
    refusal(WIDE, ("--read",), "{ routines { routines { routineId } } }", "ROUTINE_IO_FAILURE", "range")
    refusal(WIDE, writes("disable", 211, bound(bid, 1)), document("setRoutineStatus", "routineId"),
            "ROUTINE_IO_FAILURE", "range", variables={"input": {"routineId": bid, "status": "DISABLED"}})
    lowered = mutate(WIDE, "set-overlap-policy", 212, "setRoutineOverlapPolicy",
                     {"routineId": bid, "overlapPolicy": policy, field: 3}, bound(bid, 1))
    require(lowered[field] == 3 and ok(WIDE, "inspect", bid)["revision"] == "2", "cap lowered")

# 11b. A failed release of the catalog admission after a commit is neither a
# success nor a refusal. Each release happens once, a stuck owner keeps the
# roots, and the same request replays the one commit.
LATE = new_root("late")
TRACES = {
    "fail-finish": ("selection", "owner", "roots"),
    "fail-close": ("selection", "owner", "owner", "roots"),
    "stuck-close": ("selection", "owner", "owner", "owner"),
    # The owner is consumed by the failed release, so it is not tried again.
    "fail-cleanup": ("selection", "owner", "roots"),
    "fail-roots": ("selection", "owner", "roots"),
}
for number, (fault, released) in enumerate(TRACES.items()):
    create = create_args(request=56 + number)
    code, out, err = run(["routine", *create, "--routine-store", LATE], FAULTY, {"NOKO_ROUTINE_FAULT": fault})
    trace = "".join(f"routine release {what}\n" for what in released)
    require(code == 1 and out == "" and err == trace + "noko: routine: committed-unreleased\n",
            f"{fault}: {code} {out!r} {err!r}")
    one = rows(LATE)
    require(len(one[0]) == number + 1 and len(one[1]) == number + 1, f"{fault}: not one commit")
    replayed = ok(LATE, *create, binary=FAULTY, extra={"NOKO_ROUTINE_FAULT": fault})
    require(rows(LATE) == one and replayed["id"] in [row[0] for row in one[0]], f"{fault}: replay wrote again")

def replay_refusal(status, reply, before, after, routine_id):
    """Identify the first broken condition of a committed replay."""
    if status != 200:
        return "status"
    if not isinstance(reply, dict) or "errors" in reply:
        return "errors"
    data = reply.get("data")
    change = data.get("setRoutineStatus") if isinstance(data, dict) else None
    if not isinstance(change, dict) or change.get("accepted") is not True:
        return "accepted"
    routine = change.get("routine")
    if not isinstance(routine, dict):
        return "routine"
    if not isinstance(routine.get("routineId"), str) or routine["routineId"] != routine_id:
        return "identity"
    if before != after:
        return "rows"
    return None


def check_replay_refusals(reply, snapshot, routine_id, other_id):
    for fault in ("wrong", "missing", "numeric", "missing routine", "null routine",
                  "false accepted", "numeric accepted", "errors", "status", "rows"):
        changed, after, status = copy.deepcopy(reply), snapshot, 200
        change = changed["data"]["setRoutineStatus"]
        expected = "identity"
        if fault == "wrong":
            change["routine"]["routineId"] = other_id
        elif fault == "missing":
            del change["routine"]["routineId"]
        elif fault == "numeric":
            change["routine"]["routineId"] = 1
        elif fault == "missing routine":
            del change["routine"]
            expected = "routine"
        elif fault == "null routine":
            change["routine"] = None
            expected = "routine"
        elif fault.endswith("accepted"):
            change["accepted"] = False if fault == "false accepted" else 1
            expected = "accepted"
        elif fault == "errors":
            changed["errors"] = []
            expected = fault
        elif fault == "status":
            status = 500
            expected = fault
        elif fault == "rows":
            after = ([], snapshot[1])
            expected = fault
        if fault in ("wrong", "missing"):
            require(status == 200 and "errors" not in changed and after == snapshot,
                    f"{fault}: old replay assertion must accept the same reply")
        require(replay_refusal(status, changed, snapshot, after, routine_id) == expected,
                f"{fault}: replay must refuse on {expected}")
    require(replay_refusal(200, reply, snapshot, snapshot, routine_id) is None, "untouched replay refused")


# The same release under the loopback host.
for number, fault in enumerate(("fail-close", "fail-cleanup", "fail-roots")):
    first = 70 + 3 * number
    paused = ok(LATE, *create_args(request=first))
    ok(LATE, *edit("disable", paused["id"], first + 1, 1))
    tail = writes("set-status", first + 2, bound(paused["id"], 2))
    wanted = {"input": {"routineId": paused["id"], "status": "ACTIVE"}}
    injected = {"NOKO_ROUTINE_FAULT": fault}
    activate = document("setRoutineStatus", "routineId")
    status, payload, _ = ask(LATE, tail, activate, binary=FAULTY, extra=injected, variables=wanted)
    require(extensions(payload) == {"code": "ROUTINE_IO_FAILURE", "reason": "committed-unreleased"},
            f"{fault}: late release over HTTP {payload}")
    rid = paused["id"]
    committed = ok(LATE, "inspect", rid)
    require(committed["id"] == rid and committed["revision"] == "3" and committed["status"].upper() == "ACTIVE",
            f"{fault}: the active revision 3 commit is kept")
    once = rows(LATE)
    status, payload, _ = ask(LATE, tail, activate, binary=FAULTY, extra=injected, variables=wanted)
    reply = json.loads(payload)
    refusal_reason = replay_refusal(status, reply, once, rows(LATE), wanted["input"]["routineId"])
    require(refusal_reason is None, f"{fault}: replay refused on {refusal_reason}, HTTP {status} {payload}")
    require(ok(LATE, "inspect", rid) == committed, f"{fault}: replay changed the committed routine")
    other = next(row[0] for row in once[0] if row[0] != rid)
    check_replay_refusals(reply, once, rid, other)
    print(f"{fault}: unchanged routine replay accepted and altered reply refused on identity")


# A due routine is not reported eligible when its admission cannot be released.
DUE = new_root("due")
soon = ok(DUE, *create_args(request=63, extra=("--every", "1m")))
due = (utc_ms(soon["updatedAt"]) // 60000 + 1) * 60000
time.sleep(max(0.0, due / 1000 - time.time()) + 1.0)
probe = ("inspect", soon["id"], "--active", "0", "--queued", "0")
require(ok(DUE, *probe)["simulation"]["decision"] == "start", "the routine is due")
for fault in TRACES:
    code, out, err = run(["routine", *probe, "--routine-store", DUE], FAULTY, {"NOKO_ROUTINE_FAULT": fault})
    require(code == 0 and json.loads(out)["simulation"]["decision"] == "ineligible"
            and err == "".join(f"routine release {what}\n" for what in TRACES[fault]), f"{fault}: {code} {out!r} {err!r}")


# 12. Trigger rollback and lock contention over HTTP, then a valid retry.
HURT = new_root("hurt")
hid = ok(HURT, *create_args(request=220))["id"]
END = {"input": {"routineId": hid, "note": "after fault"}}
finish = document("completeRoutine", "routineId completionNote")
intact = custody(HURT)
status, payload, _ = ask(HURT, writes("complete", 221, bound(hid, 1)), finish, binary=FAULTY,
                         extra={"NOKO_ROUTINE_FAULT": "fail-receipt"}, variables=END)
require(extensions(payload) == {"code": "ROUTINE_IO_FAILURE", "reason": "storage"}, f"trigger did not fire {payload}")
require("ROUTINE_PRIVATE_DETAIL" not in payload and custody(HURT) == intact, "trigger detail or partial write")
lock = sqlite3.connect(os.path.join(HURT, "routines.db"), timeout=10, isolation_level=None)
lock.execute("BEGIN EXCLUSIVE")
# A request refused at admission never reaches the locked store. A dispatch
# would answer busy instead of the admission reason.
GONE = {"input": {"routineId": hid}}
for tail, query, cred, values, code_name, reason in (
    (writes("delete", 223, bound(hid, 1)), drop, ("local", "read"), GONE, "FORBIDDEN", "scope"),
    (writes("delete", 223, bound("0" * 32, 1)), drop, None, GONE, "FORBIDDEN", "grant"),
    (writes("delete", 223, bound(hid, 1)), drop, None, {"input": {"routineId": hid, "routineStoreRoot": HURT}},
     "INVALID_ROUTINE", "server-managed-store"),
    (("--read", "--target", "0" * 32), f'{{ routine(routineId: "{hid}") {{ routine {{ routineId }} }} }}', None, None,
     "FORBIDDEN", "grant"),
):
    status, payload, _ = ask(HURT, tail, query, cred, variables=values)
    require(extensions(payload) == {"code": code_name, "reason": reason}, f"refusal reached the store: {payload}")
status, payload, _ = ask(HURT, writes("complete", 221, bound(hid, 1)), finish, variables=END)
lock.execute("COMMIT")
lock.close()
require(extensions(payload) == {"code": "ROUTINE_UNAVAILABLE", "reason": "busy"}, f"lock contention {payload}")
require(custody(HURT) == intact, "a busy request wrote")
done_hurt = mutate(HURT, "complete", 221, "completeRoutine", END["input"], bound(hid, 1))
require(done_hurt["completionNote"] == "after fault", "retry after rollback and contention")

# Cancellation of an idle host exits by signal status and changes nothing.
still = rows(HURT)
for sig, want in ((signal.SIGTERM, 143), (signal.SIGINT, 130)):
    host = Host(HURT, writes("delete", 222, bound(hid, 2)))
    host.proc.send_signal(sig)
    code = host.close()
    require(code == want, f"signal {sig} exit {code}")
    require(rows(HURT) == still, "cancelled host wrote")

# 13. An oversized projection returns no partial data and commits nothing.
BIG = new_root("big")
for n in range(20):
    big_row = ok(BIG, *create_args(name=f"big{n}", request=100 + n, task="y" * 4096))
status, payload, _ = ask(BIG, ("--read",), "{ routines { routines { task } } }")
require(len(payload) <= 65536 and "yyyyyyyy" not in payload and '"errors"' in payload,
        f"response overflow {status} {len(payload)}")

# Aliases are refused before projection, so the oversized write uses escaped
# text instead. Each control byte takes six response bytes. The stored task and
# criteria fit a reply. The same edit with a long note does not.
ESC = new_root("escaped")
CONTROL = "\x01" * 4096
huge = ok(ESC, *create_args(request=240, task=CONTROL, extra=("--every", "30m", "--criteria", CONTROL)))
hugeid = huge["id"]
require(query_one(ESC, hugeid) == projected(huge), "a large record that fits is answered")
before = custody(ESC)
tail = writes("complete", 241, bound(hugeid, 1))
status, payload, _ = ask(ESC, tail, document("completeRoutine"),
                         variables={"input": {"routineId": hugeid, "note": CONTROL}})
reply = json.loads(payload)
require(len(payload) <= 65536 and reply.get("errors") and not reply.get("data"),
        f"mutation overflow {status} {len(payload)}")
require(custody(ESC) == before, "an unanswerable mutation committed")
value = mutate(ESC, "complete", 241, "completeRoutine", {"routineId": hugeid, "note": "short"}, bound(hugeid, 1))
require(value["completionNote"] == "short" and value["revision"] == "2", "the same grant with a short note")

# 14. A row whose columns disagree with its body is corrupt. It is refused and
# never repaired, and Admin does not invent an owner for an unowned row.
for column, value, cred in (("status", 1, None), ("owner", "", ("root", "admin"))):
    BAD = new_root("corrupt-" + column)
    bad_id = ok(BAD, *create_args(request=250))["id"]
    db = sqlite3.connect(os.path.join(BAD, "routines.db"), timeout=10)
    db.execute(f"UPDATE routines SET {column}=?", (value,))
    db.commit()
    db.close()
    if cred is None:
        refused(BAD, "corrupt", "inspect", bad_id)
    refusal(BAD, ("--read",), f'{{ routine(routineId: "{bad_id}") {{ routine {{ routineId }} }} }}',
            "ROUTINE_IO_FAILURE", "corrupt", cred)
    refusal(BAD, writes("delete", 251, bound(bad_id, 1)), drop, "ROUTINE_IO_FAILURE", "corrupt", cred,
            variables={"input": {"routineId": bad_id}})

require(catalog("list") == CATALOG_BEFORE, "serving changed the catalog")
require(os.listdir(HOME) == [] and os.listdir(CWD) == [], "routine work wrote HOME or the working directory")
print("routine acceptance passed")

# Independent owner approval and the private direct CLI protocol.
from bound import approve as approve_routine, run as run_bound_cases  # noqa: E402

bound_root = new_root("bound-web")
bound_row = ok(bound_root, *create_args(request=400, token=NEW_HEAD,
                                      extra=("--every", "30m", "--deactivate-workflow-on-completion")))
bound_id = bound_row["id"]
approve_routine(PROJECT, CONFIG, CATALOG, Path(bound_root), bound_id, 1, key(401), NEW_HEAD)
grant_identity = (CONFIG / "routine-deactivation.grant").stat().st_ino
require(query_one(bound_root, bound_id)["deactivateWorkflowOnCompletion"] is True, "read opted intent")
bound_variables = {"input": {"routineId": bound_id}}
bound_query = document("completeRoutine", "routineId")
for cred, reason in ((None, "unapproved"), (("root", "admin"), "unapproved"), (("bob", "operate"), "missing")):
    refusal(bound_root, writes("complete", 401, bound(bound_id, 1)), bound_query, "INVALID_ROUTINE", reason,
            cred, variables=bound_variables)
require((CONFIG / "routine-deactivation.grant").stat().st_ino == grant_identity, "GraphQL consulted owner approval")
previous_tmp = os.environ.get("TMPDIR")
try:
    os.environ["TMPDIR"] = str(RUN)
    run_bound_cases(NOKO, FAULTY)
finally:
    if previous_tmp is None:
        os.environ.pop("TMPDIR", None)
    else:
        os.environ["TMPDIR"] = previous_tmp
