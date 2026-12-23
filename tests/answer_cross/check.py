#!/usr/bin/env python3
"""Cross-channel answer consumption and join recovery (RC2).

Usage: python -B tests/answer_cross/check.py PUBLIC_NOKO DRIVER_NOKO

Both binaries come from the same sources in the same build mode. The driver is
built with -define:RUNHOST_DRIVER=true and supplies the crash cuts. Every case
drives one real parked run in one store through the CLI and through the
authorized loopback GraphQL control host. Launches are counted from the offline
fake's own log. Journal facts are decoded by journal.py. No network beyond
ephemeral loopback, no provider, credential, user data or UI.

A second park in one run is not covered. The closed plan grammar admits one
question per acyclic plan, so no production run can reach it. case_one_park
pins that fact. An earlier question is exercised across two runs of one store.
"""
import hashlib
import json
import os
import re
import select
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

sys.dont_write_bytecode = True
from journal import Bad, bad_histories, decode, joined, judge  # noqa: E402

if len(sys.argv) != 3 or not all(os.path.isabs(a) for a in sys.argv[1:]):
    sys.exit("usage: check.py ABSOLUTE_PUBLIC_NOKO ABSOLUTE_DRIVER_NOKO")
BIN, DRIVER = sys.argv[1:]
ROOT = Path(__file__).resolve().parents[2]
if not os.environ.get("TMPDIR"):
    sys.exit("TMPDIR must name the private run directory")
WORK = Path(tempfile.mkdtemp(prefix="answer-cross.", dir=os.environ["TMPDIR"])).resolve()
NO_HOME = WORK / "no-home"
NO_HOME.mkdir()
ENV = {"PATH": "/usr/bin:/bin", "HOME": str(NO_HOME), "TMPDIR": str(WORK), "TMP": str(WORK), "TEMP": str(WORK)}
PROMPT = "Publish result?"
QUERY = {
    "continue": "mutation($r: String!, $q: String!, $a: Boolean!) "
                "{ workflowContinue(ifRevision: $r, questionId: $q, answer: $a) }",
    "resume": "mutation($r: String!) { workflowResume(ifRevision: $r) }",
}
SEED = ["reserve", "dispatch", "complete"]
PRE_PARK = SEED + SEED + ["reserve"]
PARKED = PRE_PARK + ["park"]
FINISH = ["dispatch", "complete", "reserve", "dispatch", "complete"]

FAILURES = []
CHECKED = [0]
PROCS = []
CASES = []
COUNTS = {}


def check(cond, what):
    CHECKED[0] += 1
    if not cond:
        FAILURES.append(what)
        print(f"FAIL {what}", flush=True)
    return bool(cond)


def other(answer):
    return "false" if answer == "true" else "true"


def tree(root):
    """Names, modes and content digests below root. Links are not followed."""
    seen = {}
    for base, dirs, files in os.walk(root):
        for name in dirs + files:
            path = os.path.join(base, name)
            rel = os.path.relpath(path, root)
            mode = os.lstat(path).st_mode
            if os.path.islink(path):
                seen[rel] = ("link", os.readlink(path))
            elif os.path.isdir(path):
                seen[rel] = ("dir", mode)
            else:
                seen[rel] = ("file", mode, hashlib.sha256(Path(path).read_bytes()).hexdigest())
    return seen


def lit(i, text):
    return {"id": i, "kind": "literal", "text": text}


def fanout(source, worker, join, items, question=True):
    decl = {"items": items, "concurrency": 1}
    if question:
        decl["question"] = {"item": 1, "prompt": PROMPT, "response": "boolean"}
    return {"fromStepId": source, "target": {"kind": "fanout", "targetStepId": worker,
                                             "joinStepId": join, "fanoutDecl": decl}}


def wait_wf():
    return {"format": "noko-local-v1", "id": "t", "entryStepId": "start",
            "nodes": [lit("seed", "go"), {"id": "ag", "kind": "agent"}, {"id": "cp", "kind": "pass"}],
            "steps": [{"id": "start", "nodeId": "seed"}, {"id": "each", "nodeId": "ag"},
                      {"id": "end", "nodeId": "cp"}],
            "transitions": [fanout("start", "each", "end", ["left", "right"])]}


def two_wave_wf(second_question):
    wf = wait_wf()
    wf["steps"] += [{"id": "next", "nodeId": "cp"}, {"id": "again", "nodeId": "ag"}, {"id": "last", "nodeId": "cp"}]
    wf["transitions"] += [{"fromStepId": "end", "target": {"kind": "local", "toStepId": "next"}},
                          fanout("next", "again", "last", ["one", "two"], second_question)]
    return wf


class Host:
    """One `workflow serve --control` process with its announced URL."""

    def __init__(self, binary, tail, crash=None):
        self.token = hashlib.sha256(os.urandom(32)).hexdigest()
        env = dict(ENV, RH_CRASH_POINT=crash) if crash else ENV
        self.proc = subprocess.Popen([binary, *map(str, tail)], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                     stderr=subprocess.PIPE, env=env, cwd=WORK)
        PROCS.append(self.proc)
        self.proc.stdin.write(self.token.encode() + b"\n")
        self.proc.stdin.close()
        ready = select.select([self.proc.stdout], [], [], 20)[0]
        line = self.proc.stdout.readline().decode() if ready else ""
        m = re.fullmatch(r"http://127\.0\.0\.1:([0-9]{1,5})/graphql\n", line)
        self.port = int(m.group(1)) if m else None

    def send(self, body):
        """Send one request and return the raw reply, possibly empty."""
        payload = json.dumps(body).encode()
        head = (f"POST /graphql HTTP/1.1\r\nHost: 127.0.0.1:{self.port}\r\nContent-Type: application/json\r\n"
                f"Content-Length: {len(payload)}\r\nAuthorization: Bearer {self.token}\r\n\r\n").encode()
        chunks = []
        try:
            with socket.create_connection(("127.0.0.1", self.port), timeout=60) as s:
                s.sendall(head + payload)
                while True:
                    chunk = s.recv(65536)
                    if not chunk:
                        break
                    chunks.append(chunk)
        except socket.timeout:
            check(False, "control request timed out")
        except OSError:
            pass
        return b"".join(chunks).decode("utf-8", "replace")

    def finish(self):
        try:
            code = self.proc.wait(timeout=60)
        except subprocess.TimeoutExpired:
            self.proc.kill()
            self.proc.wait()
            check(False, "control host never exited")
            code = None
        out = self.proc.stdout.read() + self.proc.stderr.read()
        self.proc.stdout.close()
        self.proc.stderr.close()
        check(self.token.encode() not in out, "bearer leaked into a host stream")
        return code


def confirmed(reply):
    m = re.search(r'"data"\s*:\s*\{\s*"workflow(?:Resume|Continue)"\s*:\s*"([0-9]+)"\s*\}', reply)
    return m.group(1) if m else None


def refused(reply):
    return reply.startswith("HTTP/1.1 ") and '"errors"' in reply and confirmed(reply) is None


class Case:
    """A fresh private store with run 7 parked at its durable question."""

    def __init__(self, label, rules=None, binary=None, crash=None, parked=True):
        self.label, self.rid = label, 7
        self.dir = Path(tempfile.mkdtemp(prefix=f"case{len(CASES)}.", dir=WORK))
        CASES.append(self)
        for name in ("store", "home", "wd", "other-home"):
            (self.dir / name).mkdir(mode=0o700)
        self.store, self.home, self.wd = self.dir / "store", self.dir / "home", self.dir / "wd"
        self.claude = self.dir / "claude"
        self.claude.write_text(f"#!{sys.executable}\n" + (ROOT / "odin/flowrun/tests/claude_fixture.py").read_text())
        self.claude.chmod(0o755)
        if rules is None:
            rules = [{"prompt": p, "action": "reply", "text": f"{p}-out"} for p in ("left", "right", "true", "false")]
        (self.home / "script.json").write_text(json.dumps({"rules": rules}))
        self.file = self.dir / "wf.json"
        self.file.write_text(json.dumps(wait_wf()))
        r = self.cli(["workflow", "run", *self.base(), *self.grant(), self.file], binary=binary, crash=crash)
        self.q = None
        if parked:
            check(r.returncode == 0, f"{label}: parking run exit {r.returncode} {r.stderr!r}")
            self.q = view(r).get("pending_question")
            check(self.q is not None, f"{label}: the run parked")
            self.check_question(self.q)
        else:
            check(r.returncode == 42, f"{label}: cut run exit {r.returncode} {r.stderr!r}")

    def base(self, rid=None):
        return ["--store", self.store, "--run-id", rid or self.rid]

    def grant(self, home=None):
        return ["--authorize-launch", "--claude", self.claude, "--workdir", self.wd, "--home", home or self.home]

    def cli(self, args, binary=None, crash=None):
        env = dict(ENV, RH_CRASH_POINT=crash) if crash else ENV
        return subprocess.run([binary or BIN, *map(str, args)], capture_output=True, text=True, env=env,
                              cwd=WORK, timeout=60)

    def cont_args(self, q, answer, rev=None, rid=None, home=None, grant=True):
        return ["workflow", "continue", *self.base(rid), "--question-id", q["id"], "--if-revision",
                rev or q["revision"], "--answer", answer, *(self.grant(home) if grant else [])]

    def cont(self, q, answer, binary=None, crash=None, **kw):
        return self.cli(self.cont_args(q, answer, **kw), binary=binary, crash=crash)

    def resume(self, grant=False):
        return self.cli(["workflow", "resume", *self.base(), *(self.grant() if grant else [])])

    def serve(self, allow, revision, question=None, grant=False, home=None, rid=None, binary=None, crash=None):
        tail = ["workflow", "serve", "--control", rid or self.rid, "--store", self.store, "--once", "--allow", allow,
                "--if-revision", revision]
        if question is not None:
            tail += ["--question-id", question]
        if grant:
            tail += self.grant(home)
        host = Host(binary or BIN, tail, crash)
        check(host.port is not None, f"{self.label}: control host announced a URL")
        return host

    def svc_continue(self, q, answer, rev=None, req_rev=None, req_q=None, rid=None, home=None,
                     binary=None, crash=None):
        launch_rev = rev or q["revision"]
        host = self.serve("continue", launch_rev, q["id"], True, home, rid, binary, crash)
        value = {"true": True, "false": False}.get(answer, answer)
        reply = host.send({"query": QUERY["continue"], "variables": {
            "r": req_rev or launch_rev, "q": req_q or q["id"], "a": value}})
        return reply, host.finish()

    def svc_resume(self, revision, grant):
        host = self.serve("resume", revision, grant=grant)
        reply = host.send({"query": QUERY["resume"], "variables": {"r": revision}})
        return reply, host.finish()

    def journal(self, rid=None):
        name = format(rid or self.rid, "016x")
        dirs = [p for p in self.store.iterdir() if p.is_dir() and p.name == name]
        check(len(dirs) == 1, f"{self.label}: journal directory")
        return (dirs[0] / "journal").read_bytes() if dirs else b""

    def records(self, rid=None):
        try:
            return decode(self.journal(rid))
        except Bad as e:
            check(False, f"{self.label}: undecodable journal: {e}")
            return []

    def prompts(self):
        log = self.home / "launches.log"
        if not log.exists():
            return []
        return [json.loads(x)["prompt"] for x in log.read_text().splitlines() if x.strip()]

    def status(self, rid=None):
        r = self.cli(["workflow", "status", *self.base(rid)])
        check(r.returncode == 0, f"{self.label}: status exit {r.returncode} {r.stderr!r}")
        return view(r)

    def revision(self, rid=None):
        r = self.cli(["session", "status", rid or self.rid, "--store", self.store, "--output", "json"])
        check(r.returncode == 0, f"{self.label}: session status exit {r.returncode} {r.stderr!r}")
        return json.loads(r.stdout)["session"]["revision"] if r.returncode == 0 else None

    def settled(self, rid=None, mutation=None):
        """Fresh readers agree with the verified journal and any confirmed result."""
        n = str(len(self.records(rid)) + 1)
        got = self.status(rid)
        check(got.get("revision") == n and str(self.revision(rid)) == n,
              f"{self.label}: revision {got.get('revision')} journal {n}")
        if mutation is not None:
            check(mutation == n, f"{self.label}: confirmed {mutation} journal {n}")
        return got

    def check_question(self, q, rid=None):
        if q is None:
            return
        parks = [r for r in self.records(rid) if r["op"] == "park"]
        if not check(len(parks) == 1, f"{self.label}: one Park record"):
            return
        k, n = parks[0]["key"], parks[0]["revision"]
        check(q == {"id": (k.raw + n.to_bytes(8, "little")).hex(), "revision": str(n),
                    "key": [str(v) for v in (k.serial, k.step, k.wave, k.item, k.attempt)],
                    "prompt": PROMPT, "response": "boolean"}, f"{self.label}: pending view {q}")

    def assert_history(self, answer, outcome, ops, rid=None, prompts=None):
        records = self.records(rid)
        for error in judge(records, self.prompts() if prompts is None else prompts, answer, outcome, ops):
            check(False, f"{self.label}: {error}")
        check(True, "history judged")
        return records

    def assert_finished(self, answer, ops):
        records = self.assert_history(answer, "succeeded", ops)
        got = self.settled()
        text = joined(answer)
        check(got.get("terminal", {}).get("sink") == {"size": str(len(text)),
              "hash": hashlib.sha256(text.encode()).hexdigest()}, f"{self.label}: terminal sink")
        check("pending_question" not in got, f"{self.label}: no question remains")
        check(self.prompts() == ["left", answer], f"{self.label}: launches {self.prompts()}")
        COUNTS["finished"] = COUNTS.get("finished", 0) + 1
        return records

    def snapshot(self):
        return tree(self.store), self.prompts()

    def unchanged(self, before, what):
        check(self.snapshot() == before, f"{self.label}: {what} changed the store or launches")

    def answer_by(self, channel, answer):
        """One valid answer through one channel. Committed history only grows."""
        before = self.records()
        if channel == "cli":
            r = self.cont(self.q, answer)
            check(r.returncode == 0 and r.stderr == "", f"{self.label}: cli answer {r.returncode} {r.stderr!r}")
        else:
            reply, code = self.svc_continue(self.q, answer)
            check(code == 0 and confirmed(reply) is not None, f"{self.label}: service answer {code} {reply!r}")
            self.settled(mutation=confirmed(reply))
        check(self.records()[:len(before)] == before, f"{self.label}: committed prefix changed")


def view(r):
    return json.loads(r.stdout) if r.stdout.startswith("{") else {}


def cli_refused(r, code, verb, what):
    return check((r.returncode, r.stdout, r.stderr) == (1 if code != "usage" else 2, "",
                 f"noko: workflow {verb}: {code}\n"), f"{what}: {r.returncode} {r.stdout!r} {r.stderr!r}")


def case_one_park():
    """A second question cannot be declared, so no run parks twice."""
    for second, ok in ((False, True), (True, False)):
        c = Case(f"one-park-{second}")
        store = c.dir / "two"
        store.mkdir(mode=0o700)
        c.file.write_text(json.dumps(two_wave_wf(second)))
        r = c.cli(["workflow", "run", "--store", store, "--run-id", 9, *c.grant(), c.file])
        if ok:
            check(r.returncode == 0 and "pending_question" in view(r), f"one question, two waves: {r.stderr!r}")
        else:
            cli_refused(r, "invalid_plan", "run", "second question must be rejected")


def case_redisplay(answer):
    for order in (("cli", "svc"), ("svc", "cli")):
        c = Case(f"redisplay-{order[0]}-{answer}")
        before = c.snapshot()
        for channel in order:
            if channel == "cli":
                r = c.resume()
                check(r.returncode == 0 and r.stderr == "" and view(r).get("pending_question") == c.q,
                      f"{c.label}: cli redisplay {r.returncode} {r.stderr!r}")
            else:
                reply, code = c.svc_resume(c.q["revision"], False)
                check(code == 0 and confirmed(reply) == c.q["revision"], f"{c.label}: service redisplay {reply!r}")
            check(c.settled().get("pending_question") == c.q, f"{c.label}: identical pending view")
            c.unchanged(before, f"{channel} redisplay")
        c.assert_history(None, "parked", PARKED)
        c.answer_by(order[0], answer)
        c.assert_finished(answer, PARKED + [f"answer_{answer}"] + FINISH)


def refusals():
    def flip(q):
        return dict(q, id=q["id"][:-1] + ("0" if q["id"][-1] != "0" else "1"))

    def up(q):
        return str(int(q["revision"]) + 1)

    def cli(code, **kw):
        def run(c, answer):
            q = flip(c.q) if kw.get("flip") else c.q
            args = c.cont_args(q, kw.get("literal", answer), rev=up(c.q) if kw.get("stale") else None,
                               home=c.dir / "other-home" if kw.get("foreign") else None,
                               grant=not kw.get("no_grant"))
            cli_refused(c.cli(args), code, "continue", c.label)
        return run

    def svc(**kw):
        def run(c, answer):
            q = flip(c.q) if kw.get("flip") else c.q
            reply, _ = c.svc_continue(
                q, kw.get("literal", answer),
                rev=up(c.q) if kw.get("stale") else None,
                req_rev=up(c.q) if kw.get("mismatch_rev") else None,
                req_q=flip(c.q)["id"] if kw.get("mismatch_q") else None,
                home=c.dir / "other-home" if kw.get("foreign") else None)
            check(refused(reply), f"{c.label}: expected a control error, got {reply!r}")
        return run

    return [
        ("cli-literal", cli("usage", literal="yes")),
        ("svc-non-boolean", svc(literal="yes")),
        ("cli-stale-revision", cli("stale_question", stale=True)),
        ("svc-stale-revision", svc(stale=True)),
        ("svc-request-revision", svc(mismatch_rev=True)),
        ("svc-request-question", svc(mismatch_q=True)),
        ("cli-wrong-key", cli("stale_question", flip=True)),
        ("svc-wrong-key", svc(flip=True)),
        ("cli-foreign-grant", cli("denied", foreign=True)),
        ("svc-foreign-grant", svc(foreign=True)),
        ("cli-no-grant", cli("denied", no_grant=True)),
    ]


def case_refusals(answer):
    for i, (name, attempt) in enumerate(refusals()):
        c = Case(f"refuse-{name}-{answer}")
        before = c.snapshot()
        attempt(c, answer)
        c.unchanged(before, name)
        c.assert_history(None, "parked", PARKED)
        channel = ("cli", "svc")[i % 2]
        c.answer_by(channel, answer)
        c.assert_finished(answer, PARKED + [f"answer_{answer}"] + FINISH)


def case_earlier_question(answer):
    """An answered run's question never reaches a later park in the same store."""
    for channel in ("cli", "svc"):
        c = Case(f"earlier-{channel}-{answer}")
        first = c.q
        c.answer_by("cli", answer)
        c.assert_finished(answer, PARKED + [f"answer_{answer}"] + FINISH)
        r = c.cli(["workflow", "run", *c.base(8), *c.grant(), c.file])
        later = view(r).get("pending_question")
        if not check(later is not None and later["id"] != first["id"], f"{c.label}: later park"):
            continue
        c.check_question(later, 8)
        before = c.snapshot()
        for q, rev in ((first, first["revision"]), (first, later["revision"])):
            if channel == "cli":
                cli_refused(c.cont(q, answer, rev=rev, rid=8), "stale_question", "continue", c.label)
            else:
                reply, _ = c.svc_continue(q, answer, rev=rev, rid=8)
                check(refused(reply), f"{c.label}: earlier question accepted {reply!r}")
            c.unchanged(before, "earlier question")
        r = c.cont(later, answer, rid=8)
        check(r.returncode == 0, f"{c.label}: the new pair wins {r.stderr!r}")
        c.assert_history(answer, "succeeded", PARKED + [f"answer_{answer}"] + FINISH, rid=8,
                         prompts=["left", answer])
        check(c.prompts() == ["left", answer, "left", answer], f"{c.label}: launches {c.prompts()}")


def case_duplicates(answer):
    for first in ("cli", "svc"):
        c = Case(f"duplicate-{first}-{answer}")
        c.answer_by(first, answer)
        c.assert_finished(answer, PARKED + [f"answer_{answer}"] + FINISH)
        before = c.snapshot()
        for value in (answer, answer, other(answer), other(answer)):
            cli_refused(c.cont(c.q, value), "stale_question", "continue", c.label)
            reply, _ = c.svc_continue(c.q, value)
            check(refused(reply), f"{c.label}: service duplicate accepted {reply!r}")
            c.unchanged(before, "duplicate")


def wait_until(predicate, seconds=30):
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        if predicate():
            return True
        time.sleep(0.01)
    return False


def parse_reply(reply):
    """(HTTP status, JSON body) of one complete response. Unparsable parts are empty."""
    head, sep, body = reply.partition("\r\n\r\n")
    m = re.match(r"HTTP/1\.1 ([0-9]{3}) ", head)
    try:
        doc = json.loads(body) if sep else {}
    except ValueError:
        doc = {}
    return int(m.group(1)) if m else None, doc if isinstance(doc, dict) else {}


def judge_cli_winner(c, code, out, err):
    got = json.loads(out) if out.startswith("{") else {}
    check(code == 0 and err == "" and got.get("terminal", {}).get("cause") == "succeeded" and got == c.status(),
          f"{c.label}: cli winner {code} {out!r} {err!r}")


def judge_svc_winner(c, code, reply):
    revision = str(len(c.records()) + 1)
    check(code == 0 and parse_reply(reply) == (200, {"data": {"workflowContinue": revision}}),
          f"{c.label}: service winner {code} {reply!r} want revision {revision}")


def held_case(label, answer):
    """A parked run whose answered worker stays held at gate G."""
    rules = [{"prompt": "left", "action": "reply", "text": "left-out"},
             {"prompt": answer, "action": "gate", "key": "G", "text": f"{answer}-out"}]
    return Case(label, rules=rules)


def stale_retries(c, answer):
    before = c.snapshot()
    cli_refused(c.cont(c.q, answer), "stale_question", "continue", c.label)
    reply, _ = c.svc_continue(c.q, answer)
    check(refused(reply), f"{c.label}: retry after contention {reply!r}")
    c.unchanged(before, "retry after contention")


def case_collision(answer, owner):
    """One chosen channel holds the store at gate G while the other contends."""
    c = held_case(f"collision-{owner}-{answer}", answer)
    if owner == "cli":
        proc = subprocess.Popen([BIN, *map(str, c.cont_args(c.q, answer))], stdout=subprocess.PIPE,
                                stderr=subprocess.PIPE, text=True, env=ENV, cwd=WORK)
        PROCS.append(proc)
    else:
        host = c.serve("continue", c.q["revision"], c.q["id"], True)
        proc = host.proc
        result = {}
        body = {"query": QUERY["continue"],
                "variables": {"r": c.q["revision"], "q": c.q["id"], "a": answer == "true"}}
        thread = threading.Thread(target=lambda: result.update(reply=host.send(body)), daemon=True)
        thread.start()
    try:
        started = check(wait_until((c.home / "launch-G").exists), f"{c.label}: the winner started")
        if not check(started and proc.poll() is None, f"{c.label}: the winner is a live owner"):
            return
        held = c.snapshot()
        if owner == "cli":
            reply, code = c.svc_continue(c.q, answer)
            status, doc = parse_reply(reply)
            errors = doc.get("errors") or []
            codes = [e.get("extensions", {}).get("code") for e in errors]
            check(code == 0 and status == 200 and codes == ["RESOLVER"] and confirmed(reply) is None,
                  f"{c.label}: service contender {code} {reply!r}")
        else:
            cli_refused(c.cont(c.q, answer), "busy_acquire", "continue", c.label)
        check(proc.poll() is None, f"{c.label}: the winner is still held after contention")
        c.unchanged(held, "contention")
    finally:
        (c.home / "release-G").touch()
    if owner == "cli":
        out, err = proc.communicate(timeout=60)
        judge_cli_winner(c, proc.returncode, out, err)
    else:
        thread.join(60)
        judge_svc_winner(c, host.finish(), result.get("reply", ""))
    c.assert_finished(answer, PARKED + [f"answer_{answer}"] + FINISH)
    stale_retries(c, answer)
    key = f"collision-{owner}-owns"
    COUNTS[key] = COUNTS.get(key, 0) + 1


def case_race(answer):
    """Both processes are in flight while the winning fake is held. No preferred winner."""
    c = held_case(f"race-{answer}", answer)
    host = c.serve("continue", c.q["revision"], c.q["id"], True)
    barrier = threading.Barrier(2, timeout=20)
    result = {}

    def send():
        barrier.wait()
        result["reply"] = host.send({"query": QUERY["continue"], "variables": {
            "r": c.q["revision"], "q": c.q["id"], "a": answer == "true"}})

    thread = threading.Thread(target=send, daemon=True)
    thread.start()
    barrier.wait()
    proc = subprocess.Popen([BIN, *map(str, c.cont_args(c.q, answer))], stdout=subprocess.PIPE,
                            stderr=subprocess.PIPE, text=True, env=ENV, cwd=WORK)
    PROCS.append(proc)
    check(wait_until((c.home / "launch-G").exists), f"{c.label}: the winner started")
    # The loser must finish while the winner is still held.
    check(wait_until(lambda: proc.poll() is not None or not thread.is_alive()), f"{c.label}: the loser returned")
    (c.home / "release-G").touch()
    thread.join(60)
    out, err = proc.communicate(timeout=60)
    host_code = host.finish()
    reply = result.get("reply", "")
    cli_won, svc_won = proc.returncode == 0, confirmed(reply) is not None
    check(cli_won != svc_won, f"{c.label}: exactly one winner cli={proc.returncode} {err!r} svc={reply!r}")
    if cli_won:
        judge_cli_winner(c, proc.returncode, out, err)
    if svc_won:
        judge_svc_winner(c, host_code, reply)
    if not cli_won:
        check(proc.returncode == 1 and out == "" and
              re.fullmatch(r"noko: workflow continue: (stale_question|busy[a-z_]*)\n", err) is not None,
              f"{c.label}: cli loser {proc.returncode} {err!r}")
    if not svc_won:
        check(refused(reply), f"{c.label}: service loser {reply!r}")
    COUNTS[f"race-won-{'cli' if cli_won else 'svc'}"] = 1
    c.assert_finished(answer, PARKED + [f"answer_{answer}"] + FINISH)
    stale_retries(c, answer)


def cut_continue(c, channel, answer, point):
    if channel == "cli":
        r = c.cont(c.q, answer, binary=DRIVER, crash=point)
        check(r.returncode == 42, f"{c.label}: cli cut {point} exit {r.returncode} {r.stderr!r}")
    else:
        reply, code = c.svc_continue(c.q, answer, binary=DRIVER, crash=point)
        check(code == 42 and confirmed(reply) is None, f"{c.label}: service cut {point} exit {code} {reply!r}")
    check(c.prompts() == ["left"], f"{c.label}: cut {point} started {c.prompts()}")


def resume_by(c, channel, revision):
    """Granted public resume. Returns the confirmed or observed view."""
    before = c.records()
    code, got = None, None
    if channel == "cli":
        code = c.resume(grant=True).returncode
    else:
        reply, _ = c.svc_resume(revision, True)
        got = confirmed(reply)
        check(got is not None, f"{c.label}: service resume {reply!r}")
    seen = c.settled(mutation=got)
    check(c.records()[:len(before)] == before, f"{c.label}: committed prefix changed")
    return code, seen


def case_cuts(answer):
    for channel, recover in (("cli", "svc"), ("svc", "cli")):
        # Before the first Park. The unissued reservation is replaced, then parked.
        c = Case(f"cut-pre-park-{recover}-{answer}", binary=DRIVER, crash="after_reserve:3", parked=False)
        check("pending_question" not in c.status(), f"{c.label}: no question before Park")
        _, got = resume_by(c, recover, str(len(c.records()) + 1))
        c.q = got.get("pending_question")
        if check(c.q is not None, f"{c.label}: recovery parks"):
            c.check_question(c.q)
            check(c.q["key"][4] == "4", f"{c.label}: replaced attempt {c.q['key']}")
            c.answer_by(channel, answer)
            c.assert_finished(answer, PRE_PARK + ["recover", "park", f"answer_{answer}"] + FINISH)
        # Right after Park. The same question survives reopen.
        c = Case(f"cut-after-park-{channel}-{answer}", binary=DRIVER, crash="after_park", parked=False)
        c.q = c.status().get("pending_question")
        c.check_question(c.q)
        if check(c.q is not None, f"{c.label}: Park survived"):
            c.answer_by(channel, answer)
            c.assert_finished(answer, PARKED + [f"answer_{answer}"] + FINISH)
        # Validated but not yet appended.
        c = Case(f"cut-before-answer-{channel}-{answer}")
        before = c.journal()
        cut_continue(c, channel, answer, "before_answer")
        check(c.journal() == before, f"{c.label}: precommit cut committed")
        check(c.settled().get("pending_question") == c.q, f"{c.label}: still pending")
        c.answer_by(recover, answer)
        c.assert_finished(answer, PARKED + [f"answer_{answer}"] + FINISH)
        # Committed but not dispatched.
        c = Case(f"cut-after-answer-{channel}-{answer}")
        cut_continue(c, channel, answer, "after_answer")
        c.assert_history(answer, "answered", PARKED + [f"answer_{answer}"])
        check("pending_question" not in c.settled(), f"{c.label}: consumed question still pending")
        before = c.snapshot()
        cli_refused(c.cont(c.q, answer), "stale_question", "continue", c.label)
        reply, _ = c.svc_continue(c.q, answer)
        check(refused(reply), f"{c.label}: consumed answer accepted again {reply!r}")
        c.unchanged(before, "resubmission")
        resume_by(c, recover, str(len(c.records()) + 1))
        records = c.assert_finished(answer, PARKED + [f"answer_{answer}", "recover"] + FINISH)
        parks = [r["key"] for r in records if r["op"] == "park"]
        issued = [k for r in records if r["op"] == "recover" for k in r["issued"]]
        check(len(issued) == 1 and len(parks) == 1 and issued[0].raw[:96] == parks[0].raw[:96]
              and issued[0].attempt == parks[0].attempt + 1, f"{c.label}: recovery successor {issued}")


def assert_ambiguous(c, recover, answer, starts):
    revision = str(len(c.records()) + 1)
    code, got = resume_by(c, recover, revision)
    if recover == "cli":
        check(code == 1, f"{c.label}: ambiguous resume exit {code}")
    check(got.get("terminal", {}).get("cause") == "ambiguous", f"{c.label}: {got.get('terminal')}")
    check(c.prompts() == ["left"] + [answer] * starts, f"{c.label}: launches {c.prompts()}")
    c.assert_history(answer, "ambiguous", PARKED + [f"answer_{answer}", "dispatch", "recover"])
    before = c.snapshot()
    r = c.resume(grant=True)
    check(r.returncode == 1 and view(r).get("terminal", {}).get("cause") == "ambiguous", f"{c.label}: settled cli retry")
    reply, _ = c.svc_resume(str(len(c.records()) + 1), True)
    check(refused(reply), f"{c.label}: settled service retry {reply!r}")
    cli_refused(c.cont(c.q, answer), "stale_question", "continue", c.label)
    c.unchanged(before, "retry of a settled ambiguous run")


def case_ambiguous(answer):
    for channel, recover in (("cli", "svc"), ("svc", "cli"), ("cli", "cli"), ("svc", "svc")):
        c = Case(f"cut-after-dispatch-{channel}-{recover}-{answer}")
        cut_continue(c, channel, answer, "after_dispatch")
        assert_ambiguous(c, recover, answer, 0)
    for channel, recover in (("cli", "svc"), ("svc", "cli")):
        rules = [{"prompt": "left", "action": "reply", "text": "left-out"},
                 {"prompt": answer, "action": "gate", "key": "G", "text": f"{answer}-out"}]
        c = Case(f"kill-started-{channel}-{answer}", rules=rules)
        if channel == "cli":
            proc = subprocess.Popen([BIN, *map(str, c.cont_args(c.q, answer))], stdout=subprocess.DEVNULL,
                                    stderr=subprocess.DEVNULL, env=ENV, cwd=WORK)
            PROCS.append(proc)
            thread = None
        else:
            host = c.serve("continue", c.q["revision"], c.q["id"], True)
            proc = host.proc
            body = {"query": QUERY["continue"],
                    "variables": {"r": c.q["revision"], "q": c.q["id"], "a": answer == "true"}}
            thread = threading.Thread(target=host.send, args=(body,), daemon=True)
            thread.start()
        started = check(wait_until((c.home / "launch-G").exists), f"{c.label}: the worker started")
        proc.send_signal(signal.SIGKILL)
        proc.wait(timeout=20)
        # The orphaned fake stays held while the other channel reopens.
        if started:
            assert_ambiguous(c, recover, answer, 1)
        (c.home / "release-G").touch()
        if thread is not None:
            thread.join(60)
            host.finish()


def case_trusted_receipt(answer):
    """A committed receipt is recovered by replay with no second dispatch."""
    for channel, recover in (("cli", "svc"), ("svc", "cli")):
        c = Case(f"receipt-{channel}-{answer}")
        if channel == "cli":
            r = c.cont(c.q, answer, binary=DRIVER, crash="after_receipt_commit")
            check(r.returncode == 42, f"{c.label}: cut exit {r.returncode} {r.stderr!r}")
        else:
            _, code = c.svc_continue(c.q, answer, binary=DRIVER, crash="after_receipt_commit")
            check(code == 42, f"{c.label}: cut exit {code}")
        check(c.prompts() == ["left", answer], f"{c.label}: one start {c.prompts()}")
        resume_by(c, recover, str(len(c.records()) + 1))
        c.assert_finished(answer, PARKED + [f"answer_{answer}"] + FINISH)


def case_oracle(answer):
    """The process oracle rejects each corrupted copy of a real history."""
    c = Case(f"oracle-{answer}")
    # The public build carries no fault control.
    r = c.cont(c.q, answer, crash="before_answer")
    check(r.returncode == 0, f"{c.label}: public build honored a driver cut: {r.returncode} {r.stderr!r}")
    records = c.assert_finished(answer, PARKED + [f"answer_{answer}"] + FINISH)
    if len(records) < 2:
        return
    mutants = bad_histories(records, c.prompts(), answer)
    check(len(mutants) == 7, f"oracle: {len(mutants)} mutants")
    for name, (bad, prompts) in mutants.items():
        check(judge(bad, prompts, answer, "succeeded"), f"oracle accepted {name}")
    image = c.journal()
    for name, data in (("partial", image[:-1]), ("unsealed", image[:-80]),
                       ("tampered", image[:200] + bytes([image[200] ^ 1]) + image[201:])):
        try:
            decode(data)
            check(False, f"oracle decoded a {name} journal")
        except Bad:
            check(True, "refused")


def cleanup():
    for c in CASES:
        (c.home / "release-G").touch()
    for p in PROCS:
        if p.poll() is None:
            p.terminate()
    for p in PROCS:
        try:
            p.wait(timeout=5)
        except subprocess.TimeoutExpired:
            p.kill()
            p.wait(timeout=5)


def main():
    try:
        case_one_park()
        for answer in ("true", "false"):
            case_redisplay(answer)
            case_refusals(answer)
            case_earlier_question(answer)
            case_duplicates(answer)
            case_race(answer)
            for owner in ("cli", "svc"):
                case_collision(answer, owner)
            case_cuts(answer)
            case_ambiguous(answer)
            case_trusted_receipt(answer)
            case_oracle(answer)
    finally:
        cleanup()
    for owner in ("cli", "svc"):
        check(COUNTS.get(f"collision-{owner}-owns") == 2, f"both Booleans ran the {owner} owned collision: {COUNTS}")
    print(f"answer-cross: checked={CHECKED[0]} failures={len(FAILURES)} cases={len(CASES)} {COUNTS}")
    print("answer-cross: NOT COVERED: a second park in one run (one question per acyclic plan)")
    for failure in FAILURES:
        print(f"FAIL {failure}")
    return 1 if FAILURES or CHECKED[0] < 600 else 0


if __name__ == "__main__":
    sys.exit(main())
