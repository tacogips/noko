#!/usr/bin/env python3
"""Acceptance for the manager and session commands of `noko graphql` and `noko gql`.

    .raven/raven builds run -- python -B tests/graphql_session_manager/e2e.py \
        NOKO_DEBUG NOKO_SPEED DRIVER_DEBUG DRIVER_SPEED

Every command is a real local process over synthetic parked runs that the real
CLI made with the offline scripted fixture. The driver executables add only the
refused-delivery and interrupted-publication hooks. SQLite is opened from Python
only to observe a synthetic ledger. Standard library only.
"""
import fcntl
import hashlib
import json
import os
from pathlib import Path
import signal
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
RUN = Path(os.path.realpath(tempfile.mkdtemp(prefix="graphql-session-manager.", dir=run_dir(ROOT))))
(RUN / "no-home").mkdir()
ENV = {"PATH": "/usr/bin:/bin", "HOME": str(RUN / "no-home"), "TMPDIR": str(RUN), "TMP": str(RUN), "TEMP": str(RUN)}
FAILURES = []
CHECKED = [0]
REFUSE = {"NOKO_MANAGER_REFUSE": "1"}
USAGE = ("usage: noko graphql <manager-session|send-manager-message|replay-communication|retry-communication|"
         "retry-communication-delivery> [options]\n")
REQUEUE_OPTIONS = ("--workflow --execution --communication-id --reason --idempotency-key --manager-session-id "
                   "--output --store")
HELP = {
    "manager-session": (" <manager-session-id>", "--output --store"),
    "send-manager-message": ("", "--workflow --execution --message --message-file --actions --attachments "
                             "--idempotency-key --manager-session-id --manager-node-exec-id --output --store"),
    "replay-communication": ("", REQUEUE_OPTIONS),
    "retry-communication": ("", REQUEUE_OPTIONS),
    "retry-communication-delivery": ("", REQUEUE_OPTIONS),
}
QUERY = "query($id: String) { managerSession(managerSessionId: $id) { session messages } }"


def check(cond, what):
    CHECKED[0] += 1
    if not cond:
        FAILURES.append(what)
        print(f"FAIL {what}", flush=True)
    return cond


def run_cli(binary, args, env=None):
    p = subprocess.run([str(binary), *map(str, args)], stdin=subprocess.DEVNULL, capture_output=True,
                       env={**ENV, **(env or {})}, cwd=RUN, timeout=60)
    return p.returncode, p.stdout.decode("utf-8", "replace"), p.stderr.decode("utf-8", "replace")


def refusal(code):
    return (1, "", f"{code}:Manager control refused\n")


def failed(line):
    return (1, "", line + "\n")


def compact(value):
    return json.dumps(value, separators=(",", ":"), ensure_ascii=False) + "\n"


def tree(root, skip=()):
    seen = {}
    for base, dirs, files in os.walk(root):
        dirs[:] = [d for d in dirs if d not in skip]
        for name in sorted(dirs + files):
            path = os.path.join(base, name)
            rel = os.path.relpath(path, root)
            mode = os.lstat(path).st_mode & 0o7777
            if os.path.islink(path):
                seen[rel] = ("link", os.readlink(path))
            elif os.path.isdir(path):
                seen[rel] = (mode,)
            else:
                seen[rel] = (mode, hashlib.sha256(Path(path).read_bytes()).hexdigest())
    return seen


class World:
    """A private HOME whose canonical session directory holds parked runs."""

    def __init__(self, name, binary, driver, waves=False):
        self.binary, self.driver = binary, driver
        self.dir = Path(tempfile.mkdtemp(prefix=name + ".", dir=RUN))
        self.home = self.dir / "home"
        self.store = self.home / ".noko" / "nokoapp" / "sessions"
        self.store.mkdir(parents=True)
        os.chmod(self.store, 0o700)
        for sub in ("provider", "wd"):
            (self.dir / sub).mkdir()
        self.claude = self.dir / "claude"
        fixture = (ROOT / "odin/flowrun/tests/claude_fixture.py").read_text()
        self.claude.write_text(f"#!{sys.executable}\n" + (owned.FIXTURE_PRELUDE if waves else "") + fixture)
        self.claude.chmod(0o755)
        rules = [{"prompt": p, "action": "reply", "text": f"{p}-out"}
                 for p in ("left", "right", "true", "false", "one", "two") if p != "one" or not waves]
        if waves:
            rules.append({"prompt": "one", "action": "stall", "key": "second-wave"})
        (self.dir / "provider" / "script.json").write_text(json.dumps({"rules": rules}))
        fan = {"items": ["left", "right"], "concurrency": 1,
               "question": {"item": 1, "prompt": "Publish result?", "response": "boolean"}}
        wf = {"format": "noko-local-v1", "id": "t", "entryStepId": "start",
              "nodes": [{"id": "seed", "kind": "literal", "text": "go"}, {"id": "ag", "kind": "agent"},
                        {"id": "cp", "kind": "pass"}],
              "steps": [{"id": "start", "nodeId": "seed"}, {"id": "each", "nodeId": "ag"}, {"id": "end", "nodeId": "cp"}],
              "transitions": [{"fromStepId": "start", "target": {
                  "kind": "fanout", "targetStepId": "each", "joinStepId": "end", "fanoutDecl": fan}}]}
        if waves:
            wf["steps"] += [{"id": "next", "nodeId": "cp"}, {"id": "again", "nodeId": "ag"},
                            {"id": "last", "nodeId": "cp"}]
            wf["transitions"] += [{"fromStepId": "end", "target": {"kind": "local", "toStepId": "next"}},
                                  {"fromStepId": "next", "target": {
                                      "kind": "fanout", "targetStepId": "again", "joinStepId": "last",
                                      "fanoutDecl": {"items": ["one", "two"], "concurrency": 1}}}]
        self.file = self.dir / "wf.json"
        self.file.write_text(json.dumps(wf))
        self.runs = {}

    def grant(self):
        return ["--authorize-launch", "--claude", self.claude, "--workdir", self.dir / "wd",
                "--home", self.dir / "provider"]

    def session(self, rid):
        code, out, err = run_cli(self.binary, ["session", "status", rid, "--store", self.store, "--output", "json"])
        check(code == 0, f"session status {rid}: exit {code} {err!r}")
        return json.loads(out)["session"]

    def park(self, rid):
        code, out, err = run_cli(self.binary, ["workflow", "run", "--store", self.store, "--run-id", rid,
                                               *self.grant(), self.file])
        check(code == 0, f"park run {rid}: exit {code} {err!r}")
        session = self.session(rid)
        self.runs[rid] = {"W": session["definition"], "R": session["revision"],
                          "q": json.loads(out)["pending_question"]["id"]}
        return self

    def advance(self, rid):
        previous = self.runs[rid]["R"]
        argv = [self.binary, "workflow", "continue", "--store", self.store, "--run-id", rid,
                "--question-id", self.runs[rid]["q"], "--if-revision", previous,
                "--answer", "true", *self.grant()]
        provider = self.dir / "provider"
        worker = None
        with subprocess.Popen(list(map(str, argv)), start_new_session=True, env={**ENV, "HOME": str(self.home)},
                              stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL) as owner:
            try:
                worker = int(owned.wait_marker(provider / "launch-second-wave", owner, limit=30))
                if worker <= 1:
                    raise ValueError("second wave recorded an invalid PID")
            finally:
                if owner.poll() is None:
                    owner.kill()
                try:
                    if worker is not None and worker > 1:
                        try:
                            os.kill(worker, signal.SIGKILL)
                        except ProcessLookupError:
                            pass
                finally:
                    # Also covers a worker that had not yet written its PID.
                    (provider / "closed").touch()
                    owner.wait(timeout=30)
                    owned.wait_unlocked(provider, limit=10)
        moved = self.session(rid)
        check(int(moved["revision"]) > int(previous) and moved["terminal"] is None,
              f"advance run {rid} did not leave a moved nonterminal head")

    def gql(self, action, *args, prefix="graphql", driver=False, env=None):
        """One command over the default store of this HOME."""
        return run_cli(self.driver if driver else self.binary, [prefix, action, *args],
                       {"HOME": str(self.home), **(env or {})})

    def target(self, rid=7):
        return ["--workflow", self.runs[rid]["W"], "--execution", str(rid)]

    def send(self, *args, rid=7, **kw):
        return self.gql("send-manager-message", *self.target(rid), *args, **kw)

    def view(self, manager, **kw):
        code, out, err = self.gql("manager-session", manager, **kw)
        check(code == 0 and err == "", f"read {manager}: {code} {err!r}")
        return json.loads(out) if code == 0 else {"session": {}, "messages": []}

    def rows(self, sql):
        con = sqlite3.connect(f"file:{self.store / 'noko-manager' / 'ledger.db'}?mode=ro", uri=True)
        try:
            return con.execute(sql).fetchall()
        finally:
            con.close()

    def counts(self):
        return tuple(self.rows(f"SELECT count(*) FROM {t}")[0][0] for t in ("publications", "receipts", "inbox"))


def served_read(world, manager):
    """The same query through the real one-shot loopback host of the product.
    Its body counts only behind an HTTP 200 and a clean exit of the host."""
    host = one_shot.Host([str(world.binary), "workflow", "serve", "--manager", "lookup", "--store", str(world.store),
                          "--once", "--allow", "read", "--legacy"], ENV, RUN)
    answer = host.send(json.dumps({"query": QUERY, "variables": {"id": manager}}), seconds=30.0)
    code = host.finish()[0]
    if not check(answer.failure is None and answer.status == 200 and code == 0,
                 f"the served read: status {answer.status} exit {code} {answer.failure}"):
        return ""
    return answer.text


def grammar(binary):
    home = {"HOME": str(RUN / "absent-home")}
    for prefix in ("graphql", "gql"):
        for action, (target, options) in HELP.items():
            want = (0, f"Usage: noko {prefix} {action}{target} [options]\nOptions: {options}\n", "")
            for flag in ("-h", "--help"):
                got = run_cli(binary, [prefix, action, flag, "ignored"], home)
                check(got == want, f"help {prefix} {action}: {got}")
        for action, wanted in (("send-manager-message", "a persisted session id"), ("retry-communication", "a target"),
                               ("retry-communication-delivery", "a target")):
            want = (1, compact({"command": action, "error": f"graphql {action} requires {wanted}", "exitCode": 1,
                                "scope": "graphql"}), "")
            got = run_cli(binary, [prefix, action], home)
            check(got == want, f"missing target {prefix} {action}: {got}")
    send = ["send-manager-message", "--workflow", "w", "--execution", "7", "--message", "x"]
    refused = [
        ["manager-session"], ["replay-communication"],
        *[[action, "--store", "/x"] for action in HELP],
        ["manager-session", "m", "extra"], ["manager-session", "-m"], ["manager-session", "m", "--output", "jsonl"],
        ["manager-session", "m", "--session-store", "/x"], ["manager-session", "m", "--store"],
        ["manager-session", "m", "--store", ""], ["manager-session", "m", "--store", "relative"],
        ["manager-session", "m", "--store", "--output"], ["manager-session", "m", "--store", "/x", "--store", "/x"],
        send + ["extra"], send + ["--message-file", "f"], send + ["--include-children", "x"], send + ["--message", "y"],
        ["replay-communication", "c", "--workflow", "w", "--execution", "7", "--communication-id", "c"],
        ["retry-communication", "c", "--workflow", "w"],
    ]
    for tail in refused:
        for prefix in ("graphql", "gql"):
            got = run_cli(binary, [prefix, *tail], home)
            check(got == (2, "", USAGE), f"usage {prefix} {tail}: {got}")
    check(not (RUN / "absent-home").exists(), "a refused command created a profile")


def main_flow(w):
    w.park(7).park(8)
    before = tree(w.store)
    for action in ("manager-session",):
        for manager in ("m", "missing-session"):
            got = w.gql(action, manager)
            check(got == failed("SESSION_NOT_FOUND:Session not found"), f"absent {manager}: {got}")
    check(w.gql("manager-session", "a b") == refusal("INVALID_INPUT"), "invalid manager id")
    bad_json = w.dir / "bad.json"
    bad_json.write_text('[{"secret":1}]')
    newline = w.dir / "newline.txt"
    newline.write_text("two\nlines")
    message = ["--message", "x"]
    for tail, want in (
            (["--workflow", "0" * 64, "--execution", "7", *message], refusal("SESSION_NOT_FOUND")),
            (["--workflow", w.runs[7]["W"], "--execution", "99", *message], refusal("SESSION_NOT_FOUND")),
            (["--workflow", w.runs[7]["W"], "--execution", "missing-exec", *message], refusal("SESSION_NOT_FOUND")),
            ([*w.target(), *message, "--actions", "[1]"], refusal("INVALID_INPUT")),
            ([*w.target(), *message, "--attachments", f"@{bad_json}"], refusal("INVALID_INPUT")),
            ([*w.target(), *message, "--actions", "["], failed("invalid --actions")),
            ([*w.target(), *message, "--attachments", "@/nonexistent/secret"], failed("cannot read --attachments")),
            ([*w.target(), "--message-file", "/nonexistent/secret"], failed("cannot read message file")),
            ([*w.target(), "--message-file", newline], refusal("INVALID_INPUT")),
            ([*w.target(), *message, "--manager-node-exec-id", "ab"], refusal("INVALID_INPUT"))):
        got = w.gql("send-manager-message", *tail)
        check(got == want, f"refused send {tail[4:]}: {got}")
    check(tree(w.store) == before, "a refused request changed the store")

    text = 'hello "one" \\ two é'
    keyed = ["--manager-session-id", "m", "--idempotency-key", "k1", "--message", text]
    receipt = {"accepted": True, "managerMessageId": "comm-7-1", "parsedIntent": [],
               "createdCommunicationIds": ["comm-7-1"], "queuedNodeIds": [], "rejectionReason": None,
               "workflowId": w.runs[7]["W"], "workflowExecutionId": "7", "managerSessionId": "m"}
    check(w.send(*keyed) == (0, compact(receipt), ""), "fresh send")
    reordered = [*keyed, "--execution", "7", "--output", "json", "--workflow", w.runs[7]["W"]]
    check(w.gql("send-manager-message", *reordered, prefix="gql") == (0, compact(receipt), ""), "duplicate send")
    got = w.send("--manager-session-id", "m", "--idempotency-key", "k1", "--message", "changed")
    check(got == refusal("IDEMPOTENCY_CONFLICT"), f"changed intent {got}")
    body = w.dir / "message.txt"
    body.write_text("from file é")
    empty = w.dir / "empty.json"
    empty.write_text("[ ]")
    code, out, err = w.send("--message-file", body, "--actions", "[]", "--attachments", f"@{empty}")
    check(code == 0 and json.loads(out)["managerMessageId"] == "comm-7-2", f"file send {code} {err!r}")
    code, out, err = w.send("--message", "--dashed", "--output", "text")
    lines = [f"{k}: {compact(v)}" for k, v in {**receipt, "managerMessageId": "comm-7-3",
                                               "createdCommunicationIds": ["comm-7-3"], "managerSessionId": ""}.items()]
    check((code, out, err) == (0, "".join(lines), ""), f"text send {code} {out!r} {err!r}")

    view = w.view("m")
    check(list(view) == ["session", "messages"], f"selected keys {list(view)}")
    check(list(view["session"]) == ["sessionId", "workflowId", "revision", "terminal", "unavailableFields"]
          and view["session"]["sessionId"] == "7" and view["session"]["revision"] == w.runs[7]["R"], "session")
    check([m["communicationId"] for m in view["messages"]] == ["comm-7-1", "comm-7-2", "comm-7-3"], "history")
    check([m["payload"]["message"] for m in view["messages"]] == [text, "from file é", "--dashed"], "payloads")
    check(view["messages"][1]["payload"]["actions"] == [] and view["messages"][0]["payload"]["actions"] is None,
          "empty array presence")
    code, out, err = w.gql("manager-session", "--output", "text", "m", prefix="gql")
    check((code, out, err) == (0, f"session: {compact(view['session'])}messages: {compact(view['messages'])}", ""),
          f"text read {code} {out!r}")
    _, out, _ = w.gql("manager-session", "m")
    check(served_read(w, "m").rstrip() == '{"data":{"managerSession":' + out[:-1] + "}}",
          "the command differs from the served query")

    code, out, err = w.send("--manager-session-id", "n", "--message", "eight", rid=8)
    check(code == 0, f"second owner {err!r}")
    check([m["communicationId"] for m in w.view("n")["messages"]] == ["comm-8-1"], "second owner history")
    check(len(w.view("m")["messages"]) == 3, "a read crossed owners")
    got = w.send("--manager-session-id", "n", "--message", "x")
    check(got == refusal("MANAGER_SESSION_MISMATCH"), f"claimed elsewhere {got}")
    got = w.send("--manager-session-id", "other", "--message", "x")
    check(got == refusal("MANAGER_SESSION_MISMATCH"), f"claim mismatch {got}")

    replay = ["--communication-id", "comm-7-1", "--idempotency-key", "r1", *w.target()]
    want = (0, compact({"sourceCommunicationId": "comm-7-1", "workflowExecutionId": "7",
                        "replayedCommunicationId": "comm-7-4", "status": "queued"}), "")
    check(w.gql("replay-communication", *replay) == want, "replay")
    positional = [*w.target(), "--idempotency-key", "r1", "comm-7-1"]
    check(w.gql("replay-communication", *positional, prefix="gql") == want, "duplicate replay after restart")

    # A refused delivery stays failed and is spent by exactly one retry.
    two = ["--manager-session-id", "m", "--idempotency-key", "k2", "--message", "two"]
    for env in (REFUSE, None):
        got = w.send(*two, driver=True, env=env)
        check(got == refusal("CONTINUATION_FAILED"), f"refused send {got}")
    source = w.view("m")["messages"][-1]
    check((source["communicationId"], source["status"]) == ("comm-7-5", "failed"), f"failed source {source}")
    for action, args in (("replay-communication", ["comm-7-5"]), ("retry-communication", ["comm-7-1"])):
        got = w.gql(action, *args, *w.target())
        want_code = "IDEMPOTENCY_CONFLICT" if action.startswith("replay") else "SESSION_NOT_FOUND"
        check(got == refusal(want_code), f"wrong source {action}: {got}")
    for source_id in ("comm-7-99", "comm-8-1"):
        got = w.gql("replay-communication", source_id, *w.target())
        check(got == refusal("SESSION_NOT_FOUND"), f"foreign source {source_id}: {got}")
    retried = ["comm-7-5", *w.target(), "--idempotency-key", "t1", "--reason", "again"]
    want = (0, compact({"communicationId": "comm-7-5", "activeDeliveryAttemptId": "comm-7-6", "status": "queued"}), "")
    check(w.gql("retry-communication", *retried) == want, "retry")
    check(w.gql("retry-communication-delivery", *retried, prefix="gql") == want, "duplicate retry")
    got = w.gql("retry-communication", "comm-7-5", *w.target(), "--idempotency-key", "t1", "--reason", "changed")
    check(got == refusal("IDEMPOTENCY_CONFLICT"), f"changed retry {got}")
    got = w.gql("retry-communication-delivery", "comm-7-5", *w.target(), "--idempotency-key", "t2")
    check(got == refusal("SESSION_NOT_FOUND"), f"spent retry {got}")

    check(w.counts() == (7, 7, 6), f"publications, receipts and inbox {w.counts()}")
    check(w.rows("SELECT publication FROM inbox ORDER BY rowid") ==
          [(f"comm-{i}",) for i in ("7-1", "7-2", "7-3", "8-1", "7-4", "7-6")], "inbox order")
    check(w.rows("SELECT manager, ord, publication FROM inbox ORDER BY manager, ord") ==
          [("m", i, f"comm-7-{i}") for i in (1, 2, 3, 4, 6)] + [("n", 1, "comm-8-1")],
          "per-manager inbox order")
    check(tree(w.store, skip=("noko-manager",)) == {k: v for k, v in before.items()
                                                    if not k.startswith("noko-manager")},
          "a manager command changed run evidence")

    # Unkeyed repeats are distinct publications.
    for want_id in ("comm-7-7", "comm-7-8"):
        code, out, _ = w.send("--message", "again")
        check(code == 0 and json.loads(out)["managerMessageId"] == want_id, f"keyless repeat {out!r}")


def store_flow(w):
    w.park(7)
    code, _, err = w.send("--manager-session-id", "m", "--message", "x")
    check(code == 0, f"seed {err!r}")
    found = w.gql("manager-session", "m")
    check(found[0] == 0, f"default store {found}")
    nowhere = {"HOME": str(RUN / "absent-home"), "XDG_CONFIG_HOME": "relative"}
    explicit = run_cli(w.binary, ["graphql", "manager-session", "--store", w.store, "m"], nowhere)
    check(explicit == found, f"an explicit store consulted the profile: {explicit}")

    empty = w.dir / "empty-home"
    empty.mkdir()
    got = w.gql("manager-session", "m", env={"HOME": str(empty)})
    check(got == failed("local session store is unavailable") and tree(empty) == {}, f"absent directory {got}")

    linked = w.dir / "linked-home"
    (linked / ".noko" / "nokoapp").mkdir(parents=True)
    os.symlink(w.store, linked / ".noko" / "nokoapp" / "sessions")
    got = w.gql("manager-session", "m", env={"HOME": str(linked)})
    check(got == failed("local session store is unavailable"), f"symlinked directory {got}")
    os.chmod(w.store, 0o755)
    got = w.gql("manager-session", "m")
    check(got == failed("local session store is unavailable"), f"shared directory {got}")
    os.chmod(w.store, 0o700)

    config = w.dir / "xdg" / "noko" / "config.toml"
    config.parent.mkdir(parents=True)
    env = {"XDG_CONFIG_HOME": str(w.dir / "xdg")}
    default = w.store / "runtime-message-log.sqlite"
    for database, want in ((default, found),
                           (w.store / "sibling.sqlite", failed("configured database has no local run root")),
                           (w.dir / "other.sqlite", failed("configured database has no local run root"))):
        config.write_text(f"[paths]\ndatabase = {json.dumps(str(database))}\n")
        config.chmod(0o600)
        got = w.gql("manager-session", "m", env=env)
        check(got == want, f"database {database.name}: {got}")
    explicit = w.gql("manager-session", "m", "--store", str(w.store), env=env)
    check(explicit == found, f"an explicit store lost precedence: {explicit}")
    config.chmod(0o644)
    got = w.gql("manager-session", "m", env=env)
    check(got == failed("invalid configuration"), f"shared config {got}")

    unsafe = w.dir / "unsafe"
    os.symlink(w.store, unsafe)
    before = tree(w.store)
    for root in (unsafe, w.dir / "no-store"):
        got = w.gql("manager-session", "m", "--store", str(root))
        check(got == refusal("SESSION_CONTROL_UNAVAILABLE"), f"unsafe root read {got}")
        got = w.send("--message", "x", "--store", str(root))
        check(got == refusal("SESSION_CONTROL_UNAVAILABLE"), f"unsafe root write {got}")
    with open(w.store / "owner.lock", "rb") as holder:
        fcntl.flock(holder, fcntl.LOCK_EX)
        got = w.send("--message", "x")
        check(got == refusal("SESSION_CONTROL_UNAVAILABLE"), f"busy store {got}")
    check(tree(w.store) == before and not (w.dir / "no-store").exists(), "a refused store was changed")


def interrupted_flow(w):
    w.park(7)
    for index, stop in enumerate(("before_publish", "after_publish", "before_deliver", "after_deliver")):
        fields = ["--manager-session-id", "m", "--idempotency-key", stop, "--message", stop]
        code, out, _ = w.send(*fields, driver=True, env={"NOKO_MANAGER_STOP": stop})
        check((code, out) == (70, ""), f"lost reply {stop}: {code} {out!r}")
        code, out, err = w.send(*fields)
        check(code == 0 and json.loads(out)["managerMessageId"] == f"comm-7-{index + 1}",
              f"recovery {stop}: {code} {err!r}")
    check(w.counts() == (4, 4, 4), f"each interrupted send delivered once {w.counts()}")

    late = ["--manager-session-id", "m", "--idempotency-key", "late", "--message", "late"]
    old = w.target()
    code, _, _ = w.send(*late, driver=True, env={"NOKO_MANAGER_STOP": "after_publish"})
    check(code == 70, "pending stop")
    w.advance(7)
    got = w.gql("send-manager-message", *old, *late)
    check(got == refusal("SESSION_CONTROL_UNAVAILABLE"), f"a pending publication crossed a moved head {got}")

    total = w.counts()
    code, _, err = run_cli(w.binary, ["workflow", "cancel", "--store", w.store, "--run-id", 7])
    check(code in (0, 1) and w.session(7)["terminal"] is not None, f"cancel {code} {err!r}")
    for got in (w.send("--manager-session-id", "m", "--message", "new"),
                w.gql("replay-communication", "comm-7-1", *w.target())):
        check(got == refusal("SESSION_TERMINAL"), f"terminal {got}")
    check(w.counts() == total, "a terminal request changed the ledger")
    check(w.view("m")["session"]["terminal"] is True, "terminal inspection")


def bounds_flow(w, other):
    """Bounded and non-UTF-8 input files, an explicit null and two separate roots."""
    w.park(7)
    other.park(7)
    limit = 8192  # graphmanagercli.INPUT_BYTES
    long_text = w.dir / "long.txt"
    long_text.write_text("a" * (limit + 1))
    long_array = w.dir / "long.json"
    long_array.write_text("[" + " " * limit + "]")
    binary = w.dir / "binary.txt"
    binary.write_bytes(b"secret\xff\xfe")
    before = tree(w.store)
    for tail, want in (
            (["--message-file", long_text], failed("cannot read message file")),
            (["--message", "x", "--actions", f"@{long_array}"], failed("cannot read --actions")),
            (["--message", "x", "--attachments", f"@{long_array}"], failed("cannot read --attachments")),
            (["--message-file", binary], refusal("INVALID_INPUT"))):
        got = w.send(*tail)
        check(got == want, f"bounded input {tail[0]}: {got}")
    check(tree(w.store) == before, "a refused input changed the store")

    code, _, err = w.send("--manager-session-id", "m", "--message", "x", "--actions", "null", "--attachments", "null")
    check(code == 0, f"null arrays {err!r}")
    messages = w.view("m")["messages"]
    check([(x["payload"].get("actions"), x["payload"].get("attachments")) for x in messages] == [(None, None)],
          "null arrays became present")

    untouched = tree(other.store)
    got = other.gql("manager-session", "m")
    check(got == failed("SESSION_NOT_FOUND:Session not found"), f"a read crossed roots {got}")
    check(other.gql("manager-session", "m", "--store", str(w.store)) == w.gql("manager-session", "m"),
          "an explicit root was not selected over the default one")
    check(tree(other.store) == untouched, "a read changed the other root")


def snapshot_routes(w):
    """The already wired explicit-store snapshot commands, unchanged."""
    w.park(7)
    seen = set()
    for prefix in ("graphql", "gql"):
        for action in ("session", "inspect-session", "workflow-session"):
            for mode in ([], ["--output", "json"], ["--output", "jsonl"]):
                code, out, err = run_cli(w.binary, [prefix, action, 7, "--store", w.store, *mode])
                check(code == 0 and err == "", f"snapshot {prefix} {action}: {code} {err!r}")
                seen.add(out)
            code, out, err = run_cli(w.binary, [prefix, action, 7, "--store", w.store, "--output", "text"])
            check(code == 0 and out.startswith('parentSessionId: null\nrootSessionId: "7"\nsessionId: "7"\n'),
                  f"snapshot text {out!r}")
            for store, run, error in ((w.store, 99, "SESSION_NOT_FOUND"),
                                      (w.dir / "no-store", 7, "SESSION_STORE_ERROR")):
                got = run_cli(w.binary, [prefix, action, run, "--store", store])
                want = ('{"data":null,"errors":[{"message":"workflowSession failed","extensions":{"code":"%s"}}]}\n'
                        % error)
                check(got == (1, want, ""), f"snapshot refusal {got}")
    check(len(seen) == 1 and seen.pop().startswith('{"parentSessionId":null,"rootSessionId":"7","sessionId":"7",'),
          "snapshot spellings differ")


def main():
    research_seed = os.environ.get("NOKO_MANAGER_RESEARCH_SEED", "")
    if not os.path.isabs(research_seed):
        sys.exit("NOKO_MANAGER_RESEARCH_SEED must name the checked research fixture executable")
    try:
        for product, driver in ((DEBUG, DRIVER_DEBUG), (SPEED, DRIVER_SPEED)):
            grammar(product)
            main_flow(World("main", product, driver))
            store_flow(World("store", product, driver))
            interrupted_flow(World("interrupted", product, driver, waves=True))
            snapshot_routes(World("snapshot", product, driver))
            bounds_flow(World("bounds", product, driver), World("other", product, driver))
            private = tempfile.mkdtemp(prefix="tool-run-turn.", dir=RUN)
            subprocess.run([sys.executable, "-B", ROOT / "tests/research/check.py", product, product,
                            research_seed, private, "tool_run_turn"], env=ENV, check=True, timeout=240)
    finally:
        one_shot.close_all()
    if FAILURES:
        print("\nFAILED:", *FAILURES, sep="\n  ")
        sys.exit(1)
    print(f"graphql session manager acceptance ok: {CHECKED[0]} checks")


if __name__ == "__main__":
    main()
