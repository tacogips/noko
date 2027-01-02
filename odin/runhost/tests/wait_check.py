#!/usr/bin/env python3
"""Process suite for the durable boolean question (R2-F2 / RC2).

Usage: python wait_check.py ABSOLUTE_PATH_TO_NOKO [ABSOLUTE_PATH_TO_DRIVER_NOKO]

The real binary runs `workflow run`, `status`, `resume`, `continue` and
`cancel` against the offline scripted Claude fixture. Launches are counted
from the fixture's own log, never from the code under test. Journal facts
are read from the committed bytes. The driver binary (same sources, built
with -define:RUNHOST_DRIVER=true) supplies deterministic crash cuts through
RH_CRASH_POINT. No network, provider, credential or user data is used.
"""
import hashlib
import json
import os
import signal
import subprocess
import sys
import tempfile
import time
from pathlib import Path

if len(sys.argv) not in (2, 3) or not all(os.path.isabs(a) for a in sys.argv[1:]):
    sys.exit("usage: wait_check.py ABSOLUTE_PATH_TO_NOKO [ABSOLUTE_PATH_TO_DRIVER_NOKO]")
BIN = sys.argv[1]
DRIVER = sys.argv[2] if len(sys.argv) == 3 else None
ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "odin/runhost"))
from scratch import active_run

WORK = Path(tempfile.mkdtemp(prefix="wait-check-", dir=active_run() or (ROOT / ".raven").resolve(strict=True)))
ENV = {"PATH": "/usr/bin:/bin"}
HEADER_BYTES, FRAME_BYTES = 144, 1088
OP = {"reserve": 0, "dispatch": 1, "progress": 2, "complete": 3, "stop": 4, "poll": 5,
      "recover": 6, "park": 7, "answer_true": 8, "answer_false": 9}
PROMPT = "Publish result?"

failures = []
checked = 0
procs = []


def check(cond, what):
    global checked
    checked += 1
    if not cond:
        failures.append(what)
        print(f"FAIL: {what}", flush=True)


def run(args, timeout=40, binary=None, crash=None):
    env = dict(ENV, RH_CRASH_POINT=crash) if crash else ENV
    return subprocess.run([binary or BIN, *args], capture_output=True, text=True, timeout=timeout, env=env)


def spawn(args):
    p = subprocess.Popen([BIN, *args], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=ENV)
    procs.append(p)
    return p


def finish(p, timeout=40):
    out, err = p.communicate(timeout=timeout)
    return p.returncode, out, err


def wait_for(path, timeout=25):
    deadline = time.time() + timeout
    while time.time() < deadline:
        if Path(path).exists():
            return True
        time.sleep(0.01)
    return False


def view(r):
    return json.loads(r.stdout) if r.stdout.startswith("{") else {}


def err(verb, code):
    return f"noko: workflow {verb}: {code}\n"


def lit(i, text):
    return {"id": i, "kind": "literal", "text": text}


def node(i, kind):
    return {"id": i, "kind": kind}


def step(i, n):
    return {"id": i, "nodeId": n}


def wait_wf(decl=None, worker="agent", items=("left", "right"), conc=1):
    if decl is None:
        decl = {"item": 1, "prompt": PROMPT, "response": "boolean"}
    fan = {"items": list(items), "concurrency": conc}
    if decl is not False:
        fan["question"] = decl
    return {"format": "noko-local-v1", "id": "t", "entryStepId": "start",
            "nodes": [lit("seed", "go"), node("ag", worker), node("cp", "pass")],
            "steps": [step("start", "seed"), step("each", "ag"), step("end", "cp")],
            "transitions": [{"fromStepId": "start", "target": {
                "kind": "fanout", "targetStepId": "each", "joinStepId": "end", "fanoutDecl": fan}}]}


def sink_of(answer):
    text = json.dumps(["left-out", f"{answer}-out"], separators=(",", ":"))
    return {"size": str(len(text)), "hash": hashlib.sha256(text.encode()).hexdigest()}


class Case:
    _next = 0

    def __init__(self, rules=None, wf=None):
        Case._next += 1
        self.dir = WORK / f"case{Case._next}"
        self.dir.mkdir(parents=True)
        self.store = self.dir / "store"
        self.store.mkdir(mode=0o700)
        self.home = self.dir / "home"
        self.home.mkdir()
        self.wd = self.dir / "wd"
        self.wd.mkdir()
        claude = self.dir / "claude"
        fixture = (ROOT / "odin" / "flowrun" / "tests" / "claude_fixture.py").read_text()
        claude.write_text(f"#!{sys.executable}\n" + fixture)
        claude.chmod(0o755)
        self.claude = claude
        rules = rules if rules is not None else [
            {"prompt": "left", "action": "reply", "text": "left-out"},
            {"prompt": "right", "action": "reply", "text": "right-out"},
            {"prompt": "true", "action": "reply", "text": "true-out"},
            {"prompt": "false", "action": "reply", "text": "false-out"},
        ]
        (self.home / "script.json").write_text(json.dumps({"rules": rules}))
        self.file = self.dir / "wf.json"
        self.file.write_text(json.dumps(wf if wf is not None else wait_wf()))

    def grant(self, home=None):
        return ["--authorize-launch", "--claude", str(self.claude),
                "--workdir", str(self.wd), "--home", str(home or self.home)]

    def base(self, rid):
        return ["--store", str(self.store), "--run-id", str(rid)]

    def launches(self):
        log = self.home / "launches.log"
        if not log.exists():
            return []
        return [json.loads(l) for l in log.read_text().splitlines() if l.strip()]

    def prompts(self):
        return [rec["prompt"] for rec in self.launches()]

    def journal_bytes(self):
        dirs = [p for p in self.store.iterdir() if p.is_dir() and not p.name.startswith("h-")]
        if len(dirs) != 1:
            return b""
        return (dirs[0] / "journal").read_bytes()

    def ops(self):
        """The operation tag of every committed record, in order."""
        data = self.journal_bytes()
        names = {v: k for k, v in OP.items()}
        out = []
        pos = HEADER_BYTES
        while pos + FRAME_BYTES <= len(data):
            out.append(names.get(data[pos + 14 + 96], "?"))
            pos += FRAME_BYTES
        return out

    def run(self, rid, **kw):
        return run(["workflow", "run", *self.base(rid), *self.grant(), str(self.file)], **kw)

    def status(self, rid):
        return run(["workflow", "status", *self.base(rid)])

    def resume(self, rid, grant=False, **kw):
        return run(["workflow", "resume", *self.base(rid), *(self.grant() if grant else [])], **kw)

    def cont(self, rid, q, answer, rev=None, grant=True, **kw):
        args = ["workflow", "continue", *self.base(rid), "--question-id", q["id"],
                "--if-revision", str(rev if rev is not None else q["revision"]), "--answer", answer]
        return run([*args, *(self.grant() if grant else [])], **kw)


def pending(r):
    return view(r).get("pending_question")


def session_diff(c, rid, what, q=None):
    """Real `session diff ID ID` against the committed journal: read-only, redacted."""
    old = c.journal_bytes()
    d = run(["session", "diff", str(rid), str(rid), "--store", str(c.store), "--output", "json"])
    check(d.returncode == 0 and d.stderr == "", f"{what}: session diff succeeds: {d.returncode} {d.stderr!r}")
    try:
        body = json.loads(d.stdout)
    except ValueError:
        body = {}
    inner = body.get("diff", {}) if isinstance(body, dict) else {}
    check(inner.get("compatible") is True and inner.get("equal") is True, f"{what}: self diff is compatible and equal: {d.stdout[:200]!r}")
    check(PROMPT not in d.stdout and (q is None or q["id"] not in d.stdout), f"{what}: diff redacts prompt and question id")
    check(c.journal_bytes() == old, f"{what}: diff is read-only")


def session_events(c, rid, what, answer=None):
    old = c.journal_bytes()
    args = ["session", "events", str(rid), "--store", str(c.store)]
    ev = run(args)
    check(ev.returncode == 0 and ev.stderr == "", f"{what}: session events succeeds: {ev.returncode} {ev.stderr!r}")
    try:
        events = json.loads(ev.stdout)["events"]
    except (ValueError, KeyError):
        events = []
    kinds = [x["kind"] for x in events]
    check(kinds == c.ops(), f"{what}: events equal committed ops: {kinds} {c.ops()}")
    check(PROMPT not in ev.stdout, f"{what}: events redact the prompt")
    if "park" in kinds:
        i = kinds.index("park")
        page = run(args + ["--after", events[i]["revision"], "--limit", "1"])
        got = json.loads(page.stdout)["events"] if page.returncode == 0 and page.stdout.startswith("{") else []
        want = kinds[i + 1] if i + 1 < len(kinds) else None
        check((got[0]["kind"] if got else None) == want, f"{what}: events after park: {got} want {want}")
        if answer:
            check(want == f"answer_{answer}", f"{what}: first event after park is the answer: {want}")
    check(c.journal_bytes() == old, f"{what}: events are read-only")


def case_unsupported_forms():
    bad = {
        "parallel": wait_wf(conc=2),
        "item-range": wait_wf({"item": 2, "prompt": PROMPT, "response": "boolean"}),
        "extra-field": wait_wf({"item": 1, "prompt": PROMPT, "response": "boolean", "extra": 1}),
        "missing-field": wait_wf({"item": 1, "prompt": PROMPT}),
        "wrong-type": wait_wf({"item": 1, "prompt": PROMPT, "response": "string"}),
        "empty-prompt": wait_wf({"item": 1, "prompt": " ", "response": "boolean"}),
        "non-ascii-prompt": wait_wf({"item": 1, "prompt": "café", "response": "boolean"}),
        "long-prompt": wait_wf({"item": 1, "prompt": "x" * 129, "response": "boolean"}),
        "string-item": wait_wf({"item": "1", "prompt": PROMPT, "response": "boolean"}),
        "pass-worker": wait_wf(worker="pass"),
    }
    for name, wf in bad.items():
        c = Case(wf=wf)
        r = c.run(61)
        check((r.returncode, r.stdout, r.stderr) == (1, "", err("run", "invalid_plan")),
              f"unsupported {name} rejected before launch: {r.returncode} {r.stderr!r}")
        check(not c.launches() and not any(c.store.iterdir()), f"unsupported {name} leaves no launch or store")
    c = Case()
    r = run(["workflow", "run", *c.grant(), str(c.file)])
    check(r.returncode != 0 and not c.launches(), f"plain run rejects the extension: {r.returncode} {r.stderr!r}")
    # Without the member nothing changes: no question field, normal success.
    c = Case(wf=wait_wf(decl=False))
    r = c.run(62)
    check(r.returncode == 0 and "pending_question" not in r.stdout and view(r)["terminal"]["cause"] == "succeeded"
          and c.prompts() == ["left", "right"], f"plain serial fanout is unchanged: {r.returncode} {r.stderr!r}")


def case_answer(answer, rid):
    c = Case()
    r = c.run(rid)
    v = view(r)
    q = v.get("pending_question")
    check(r.returncode == 0 and q is not None and v.get("terminal") is None and c.prompts() == ["left"],
          f"{answer}: run parks after the accepted sibling: {r.returncode} {r.stderr!r} {r.stdout[:200]!r}")
    if q is None:
        return
    check(set(q) == {"id", "revision", "key", "prompt", "response"} and q["prompt"] == PROMPT
          and q["response"] == "boolean" and len(q["id"]) == 224 and q["revision"].isdigit()
          and len(q["key"]) == 5, f"{answer}: question fields: {q}")
    check(c.ops()[-1] == "park" and c.ops().count("park") == 1, f"{answer}: one Park is the last record: {c.ops()}")
    c.file.unlink()  # the sealed source, not FILE, decides everything after create
    before = c.journal_bytes()
    st = c.status(rid)
    check(st.returncode == 0 and pending(st) == q, f"{answer}: status shows the same question: {st.stdout[:200]!r}")
    for n in range(2):
        rs = c.resume(rid)
        check(rs.returncode == 0 and pending(rs) == q and rs.stderr == "",
              f"{answer}: empty resume {n} redisplays without a grant: {rs.returncode} {rs.stderr!r}")
    rs = c.resume(rid, grant=True)
    check(rs.returncode == 0 and pending(rs) == q, f"{answer}: granted resume only redisplays: {rs.returncode}")
    check(c.journal_bytes() == before and c.prompts() == ["left"], f"{answer}: redisplay commits and launches nothing")
    session_diff(c, rid, f"{answer}: parked", q)
    session_events(c, rid, f"{answer}: parked")

    def refuse(r, code, want, what):
        check((r.returncode, r.stdout, r.stderr) == (code, "", want), f"{answer}: {what}: {r.returncode} {r.stdout!r} {r.stderr!r}")
        check(c.journal_bytes() == before and c.prompts() == ["left"], f"{answer}: {what} changes nothing")

    flipped = dict(q, id=q["id"][:-1] + ("0" if q["id"][-1] != "0" else "1"))
    refuse(c.cont(rid, flipped, answer), 1, err("continue", "stale_question"), "foreign question id")
    refuse(c.cont(rid, q, answer, rev=int(q["revision"]) + 1), 1, err("continue", "stale_question"), "stale revision")
    refuse(c.cont(rid, q, answer, grant=False), 1, err("continue", "denied"), "missing grant")
    (c.dir / "other-home").mkdir()
    refuse(run(["workflow", "continue", *c.base(rid), "--question-id", q["id"], "--if-revision", q["revision"],
                "--answer", answer, *c.grant(home=c.dir / "other-home")]), 1, err("continue", "denied"), "changed grant")
    refuse(run(["workflow", "continue", *c.base(rid), "--question-id", q["id"], "--if-revision", q["revision"],
                "--answer", "yes", *c.grant()]), 2, err("continue", "usage"), "invalid answer")
    refuse(run(["workflow", "continue", *c.base(rid), "--question-id", q["id"], "--if-revision", q["revision"],
                "--answer", answer, "--answer", answer, *c.grant()]), 2, err("continue", "usage"), "duplicate option")
    refuse(run(["workflow", "continue", *c.base(rid), "--question-id", "abc", "--if-revision", q["revision"],
                "--answer", answer, *c.grant()]), 2, err("continue", "usage"), "malformed question id")
    refuse(run(["workflow", "continue", *c.base(rid), "--question-id", q["id"], "--if-revision", "99999999999999999999",
                "--answer", answer, *c.grant()]), 2, err("continue", "usage"), "overflowing revision")
    wrong = run(["workflow", "continue", "--store", str(c.store), "--run-id", str(rid + 1), "--question-id", q["id"],
                 "--if-revision", q["revision"], "--answer", answer, *c.grant()])
    check(wrong.returncode != 0 and wrong.stdout == "" and c.journal_bytes() == before and c.prompts() == ["left"],
          f"{answer}: wrong run changes nothing: {wrong.returncode} {wrong.stderr!r}")
    # The exact answer consumes once and the real worker sees exactly it.
    ok = c.cont(rid, q, answer)
    fv = view(ok)
    check(ok.returncode == 0 and ok.stderr == "" and fv.get("terminal", {}).get("cause") == "succeeded"
          and "pending_question" not in fv, f"{answer}: continue completes the run: {ok.returncode} {ok.stderr!r}")
    check(fv.get("terminal", {}).get("sink") == sink_of(answer), f"{answer}: ordered join bytes: {fv.get('terminal')}")
    check(c.prompts() == ["left", answer], f"{answer}: the worker input is exactly the answer: {c.prompts()}")
    ops = c.ops()
    tag = f"answer_{answer}"
    check(ops.count("park") == 1 and ops.count(tag) == 1 and ops.count("answer_true") + ops.count("answer_false") == 1,
          f"{answer}: one Park and one answer: {ops}")
    check(ops.index("park") < ops.index(tag) < len(ops) - 1, f"{answer}: order Park, answer, later work: {ops}")
    done = c.journal_bytes()
    session_diff(c, rid, f"{answer}: answered", q)
    res = run(["session", "result", str(rid), "--store", str(c.store)])
    check(res.returncode == 0 and res.stderr == "" and res.stdout == json.dumps(["left-out", f"{answer}-out"], separators=(",", ":")),
          f"{answer}: exact root result: {res.returncode} {res.stderr!r} {res.stdout!r}")
    session_events(c, rid, f"{answer}: answered", answer)
    again =c.cont(rid, q, answer)
    check((again.returncode, again.stdout, again.stderr) == (1, "", err("continue", "stale_question")),
          f"{answer}: retry after completion is stale: {again.returncode} {again.stderr!r}")
    other = c.cont(rid, q, "false" if answer == "true" else "true")
    check(other.returncode == 1 and other.stderr == err("continue", "stale_question"), f"{answer}: opposite answer is stale")
    check(c.prompts() == ["left", answer] and c.journal_bytes() == done, f"{answer}: retries add no effect or record")
    rs = c.resume(rid, grant=True)
    check(rs.returncode == 0 and c.prompts() == ["left", answer], f"{answer}: terminal resume launches nothing")


def case_race(first, second, rid):
    c = Case()
    q = pending(c.run(rid))
    check(q is not None, f"race {first}/{second}: run parks")
    if q is None:
        return
    p1 = spawn(["workflow", "continue", *c.base(rid), "--question-id", q["id"], "--if-revision", q["revision"],
                "--answer", first, *c.grant()])
    p2 = spawn(["workflow", "continue", *c.base(rid), "--question-id", q["id"], "--if-revision", q["revision"],
                "--answer", second, *c.grant()])
    r1, r2 = finish(p1), finish(p2)
    wins = [r for r in (r1, r2) if r[0] == 0]
    losers = [r for r in (r1, r2) if r[0] != 0]
    check(len(wins) == 1 and len(losers) == 1, f"race {first}/{second}: one winner: {r1[0]} {r2[0]}")
    if losers:
        check(losers[0][1] == "" and (losers[0][2] == err("continue", "stale_question") or "busy" in losers[0][2]),
              f"race {first}/{second}: loser is stale or busy: {losers[0][2]!r}")
    ops = c.ops()
    check(ops.count("answer_true") + ops.count("answer_false") == 1 and ops.count("dispatch") == 4
          and len(c.launches()) == 2, f"race {first}/{second}: one answer, one right start: {ops} {c.prompts()}")


def case_cancel():
    c = Case()
    q = pending(c.run(71))
    check(q is not None, "cancel: run parks")
    if q is None:
        return
    r = run(["workflow", "cancel", *c.base(71)])
    check(r.returncode == 0 and view(r).get("terminal", {}).get("cause") == "cancelled" and "pending_question" not in r.stdout,
          f"cancel while pending is terminal: {r.returncode} {r.stderr!r}")
    session_diff(c, 71, "cancelled after park", q)
    session_events(c, 71, "cancelled after park")
    r = c.cont(71, q, "true")
    check((r.returncode, r.stdout, r.stderr) == (1, "", err("continue", "stale_question")) and c.prompts() == ["left"],
          f"answer after cancel is stale and launches nothing: {r.returncode} {r.stderr!r}")


def case_crash_cuts():
    if DRIVER is None:
        check(False, "driver build supplied for crash cuts")
        return
    # Before Park: the unissued reservation is replaced and then parked.
    c = Case()
    r = c.run(81, binary=DRIVER, crash="after_reserve:3")
    check(r.returncode == 42 and c.prompts() == ["left"], f"cut after the third Reserve: {r.returncode}")
    st = c.status(81)
    check(st.returncode == 0 and pending(st) is None and c.ops()[-1] == "reserve", "no question exists before Park")
    rs = c.resume(81, grant=True)
    q = pending(rs)
    check(rs.returncode == 0 and q is not None and c.prompts() == ["left"] and c.ops().count("park") == 1,
          f"recovery parks the replacement: {rs.returncode} {rs.stderr!r}")
    ok = c.cont(81, q, "true") if q else None
    check(ok is not None and ok.returncode == 0 and c.prompts() == ["left", "true"], "answer after a pre-park takeover runs once")
    # After Park: the same question survives process loss and reopen.
    c = Case()
    r = c.run(82, binary=DRIVER, crash="after_park")
    check(r.returncode == 42, f"cut after Park: {r.returncode}")
    q = pending(c.status(82))
    check(q is not None and pending(c.resume(82)) == q and c.prompts() == ["left"], "Park survives process loss unchanged")
    ok = c.cont(82, q, "false") if q else None
    check(ok is not None and ok.returncode == 0 and c.prompts() == ["left", "false"], "answer after a post-park crash runs once")
    # After the answer commit: no question remains and a granted resume delivers the input.
    c = Case()
    q = pending(c.run(83))
    r = c.cont(83, q, "true", binary=DRIVER, crash="after_answer") if q else None
    check(r is not None and r.returncode == 42 and c.prompts() == ["left"], "cut after the answer commit starts nothing")
    st = c.status(83)
    check(st.returncode == 0 and pending(st) is None and c.ops()[-1] == "answer_true", "the answer is durable, not pending")
    stale = c.cont(83, q, "true") if q else None
    check(stale is not None and stale.stderr == err("continue", "stale_question"), "the consumed question cannot be consumed again")
    rs = c.resume(83, grant=True)
    check(rs.returncode == 0 and c.prompts() == ["left", "true"] and view(rs)["terminal"]["sink"] == sink_of("true"),
          f"granted resume delivers the committed answer once: {rs.returncode} {rs.stderr!r}")
    # After the Dispatch commit: ambiguous, never retried.
    c = Case()
    q = pending(c.run(84))
    r = c.cont(84, q, "true", binary=DRIVER, crash="after_dispatch") if q else None
    check(r is not None and r.returncode == 42 and c.prompts() == ["left"], "cut after Dispatch commit starts nothing yet")
    rs = c.resume(84, grant=True)
    check(rs.returncode != 0 and view(rs).get("terminal", {}).get("cause") == "ambiguous" and c.prompts() == ["left"],
          f"unissued-but-dispatched work is uncertain and never retried: {rs.returncode} {rs.stderr!r}")
    # After the physical start the owner is killed.
    c = Case(rules=[{"prompt": "left", "action": "reply", "text": "left-out"},
                    {"prompt": "true", "action": "gate", "key": "G", "text": "true-out"}])
    q = pending(c.run(85))
    p = spawn(["workflow", "continue", *c.base(85), "--question-id", q["id"], "--if-revision", q["revision"],
               "--answer", "true", *c.grant()]) if q else None
    if p is not None:
        check(wait_for(c.home / "launch-G"), "kill case: the worker really started")
        p.send_signal(signal.SIGKILL)
        finish(p)
        rs = c.resume(85, grant=True)
        check(rs.returncode != 0 and view(rs).get("terminal", {}).get("cause") == "ambiguous" and c.prompts() == ["left", "true"],
              f"killed owner leaves one uncertain start and no retry: {rs.returncode} {rs.stderr!r}")
        (c.home / "release-G").touch()


def cleanup():
    for case in WORK.iterdir():
        home = case / "home"
        if home.is_dir():
            (home / "release-G").touch()
    for p in procs:
        if p.poll() is None:
            p.terminate()
    for p in procs:
        try:
            p.wait(timeout=5)
        except subprocess.TimeoutExpired:
            p.kill()
            p.wait(timeout=5)


def main():
    try:
        case_unsupported_forms()
        case_answer("true", 11)
        case_answer("false", 12)
        case_race("true", "false", 21)
        case_race("true", "true", 22)
        case_cancel()
        case_crash_cuts()
    finally:
        cleanup()
    print(f"checked={checked} failures={len(failures)}")
    for f in failures:
        print(f"FAIL: {f}")
    return 1 if failures or checked == 0 else 0


if __name__ == "__main__":
    sys.exit(main())
