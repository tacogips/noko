#!/usr/bin/env python3
"""Production CLI fixtures for odin/runhost (`noko workflow run --store ...`).

Usage: python check.py ABSOLUTE_PATH_TO_NOKO

The real binary runs against the existing offline scripted Claude fixture
(odin/flowrun/tests/claude_fixture.py): no network, no provider, no
credential. Every expectation is an independent oracle: launch records
written by the fixture, SHA-256 values computed here, journal sizes, and
exact exit/stdout/stderr tuples. Synchronization is by rendezvous files
(launch-KEY / release-KEY) and journal growth, never by sleep-as-evidence;
a bounded poll only waits for an observable the case names.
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

if len(sys.argv) not in (2, 3) or not os.path.isabs(sys.argv[1]):
    sys.exit("usage: check.py ABSOLUTE_PATH_TO_NOKO [ABSOLUTE_PATH_TO_CRASH_DRIVER]")
BIN = sys.argv[1]
DRIVER = sys.argv[2] if len(sys.argv) == 3 else ""
ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "odin/runhost"))
from scratch import active_run
WORK = Path(tempfile.mkdtemp(prefix="runhost-check-", dir=active_run() or (ROOT / ".raven").resolve(strict=True)))
ENV = {"PATH": "/usr/bin:/bin"}

failures = []
checked = 0
procs = []


def check(cond, what):
    global checked
    checked += 1
    if not cond:
        failures.append(what)
        print(f"FAIL: {what}", flush=True)


def run(args, timeout=30):
    return subprocess.run([BIN, *args], capture_output=True, text=True,
                          timeout=timeout, env=ENV)


def spawn(args):
    p = subprocess.Popen([BIN, *args], stdout=subprocess.PIPE,
                         stderr=subprocess.PIPE, text=True, env=ENV)
    procs.append(p)
    return p


def run_bin(binary, args, extra_env=None, timeout=30):
    env = {**ENV, **(extra_env or {})}
    return subprocess.run([binary, *args], capture_output=True, text=True,
                          timeout=timeout, env=env)


def wait_for(path, timeout=25):
    deadline = time.time() + timeout
    while time.time() < deadline:
        if Path(path).exists():
            return True
        time.sleep(0.01)
    return False


def launch_pid(home, key, timeout=25):
    path = Path(home) / f"launch-{key}"
    deadline = time.time() + timeout
    while time.time() < deadline:
        text = path.read_text().strip() if path.exists() else ""
        if text:
            try:
                return int(text)
            except ValueError:
                pass
        time.sleep(0.01)
    raise AssertionError(f"launch-{key} never published a pid")


def pid_gone(pid, timeout=15):
    deadline = time.time() + timeout
    while time.time() < deadline:
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            return True
        except PermissionError:
            return False
        time.sleep(0.02)
    return False


def finish(p, timeout=30):
    out, err = p.communicate(timeout=timeout)
    return p.returncode, out, err


def cleanup():
    for case in WORK.iterdir():
        if case.is_dir():
            home = case / "home"
            if home.is_dir():
                for release in home.glob("release-*"):
                    release.touch(exist_ok=True)
    for p in procs:
        if p.poll() is None:
            try:
                p.terminate()
            except ProcessLookupError:
                pass
    for p in procs:
        try:
            p.wait(timeout=5)
        except subprocess.TimeoutExpired:
            p.kill()
            p.wait(timeout=5)
    # Reap gated fixture children whose parent was killed.
    for launch in WORK.glob("*/home/launch-*"):
        try:
            pid = int(launch.read_text().strip())
            os.kill(pid, signal.SIGTERM)
        except (ValueError, ProcessLookupError, PermissionError, OSError):
            pass
    time.sleep(0.3)
    for launch in WORK.glob("*/home/launch-*"):
        try:
            pid = int(launch.read_text().strip())
            if not pid_gone(pid, timeout=2):
                os.kill(pid, signal.SIGKILL)
        except (ValueError, ProcessLookupError, PermissionError, OSError):
            pass


def lit(i, text):
    return {"id": i, "kind": "literal", "text": text}


def node(i, kind):
    return {"id": i, "kind": kind}


def step(i, n):
    return {"id": i, "nodeId": n}


def local(src, dst, **extra):
    return {"fromStepId": src, "target": {"kind": "local", "toStepId": dst, **extra}}


def fanout(src, worker, join, items, conc):
    return {"fromStepId": src, "target": {"kind": "fanout", "targetStepId": worker,
                                           "joinStepId": join,
                                           "fanoutDecl": {"items": items, "concurrency": conc}}}


def wf(nodes, steps, transitions, entry="start"):
    return {"format": "noko-local-v1", "id": "t", "entryStepId": entry,
            "nodes": nodes, "steps": steps, "transitions": transitions}


LITERAL_FANOUT = wf(
    [lit("seed", "go"), node("copy", "pass")],
    [step("start", "seed"), step("each", "copy"), step("end", "copy")],
    [fanout("start", "each", "end", ["left", "right"], 2)],
)

CHAIN = wf(
    [lit("askn", "ask"), node("ag", "agent"), node("cp", "pass"), lit("halt", "stop")],
    [step("start", "askn"), step("a", "ag"), step("end", "cp"), step("stop", "halt")],
    [local("start", "a"), local("a", "end", equals="green"),
     local("a", "stop", otherwise=True), local("stop", "end")],
)

AGENT_FANOUT = wf(
    [lit("seed", "go"), node("ag", "agent"), node("cp", "pass")],
    [step("start", "seed"), step("each", "ag"), step("end", "cp")],
    [fanout("start", "each", "end", ["left", "right"], 2)],
)


def sha(data):
    return hashlib.sha256(data).hexdigest()


class Case:
    _next = 0

    def __init__(self):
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

    def script(self, rules):
        (self.home / "script.json").write_text(json.dumps({"rules": rules}))

    def grant(self):
        return ["--authorize-launch", "--claude", str(self.claude),
                "--workdir", str(self.wd), "--home", str(self.home)]

    def write_wf(self, obj, name="wf.json"):
        p = self.dir / name
        p.write_text(json.dumps(obj))
        return p

    def launches(self):
        log = self.home / "launches.log"
        if not log.exists():
            return []
        return [json.loads(l) for l in log.read_text().splitlines() if l.strip()]

    def view(self, out_text):
        return json.loads(out_text)


def err(verb, code):
    return f"noko: workflow {verb}: {code}\n"


def main():
    try:
        run_cases()
    finally:
        cleanup()
    print(f"checked={checked} failures={len(failures)}")
    if failures:
        for f in failures:
            print(f"FAIL: {f}")
        return 1
    return 0


def run_cases():
    # ---- help / usage goldens (no store touched) -------------------------
    c = Case()
    r = run(["workflow", "run", "--help"])
    check((r.returncode, r.stdout, r.stderr) == (0, "usage: noko workflow run [--max-steps N] [--deadline-ms N] [--authorize-launch --claude PATH --workdir DIR --home DIR [--model NAME]] FILE\n", ""),
          f"standalone run --help unchanged: {r.returncode} {r.stdout!r} {r.stderr!r}")
    r = run(["workflow", "run", "--store", "--help"])
    durable_help = (
        "usage: noko workflow run --store ROOT --run-id ID [--pause-uncertain] [--max-steps N] [--deadline-ms N] [GRANT] FILE\n"
        "       noko workflow run --store ROOT --run-id ID --catalog-snapshot TOKEN [--max-steps N] [--deadline-ms N] GMAIL_GRANT\n"
        "GMAIL_GRANT: --authorize-launch --connector-grant gmail.collect@ACCOUNT or gmail.resume@ACCOUNT\n"
        "Draft: --authorize-launch --connector-grant gmail.draft_create@ACCOUNT --connector-apply ID --connector-confirm DIGEST\n"
    )
    check((r.returncode, r.stdout, r.stderr) == (0, durable_help, ""),
          f"durable run --store --help: {r.returncode} {r.stdout!r} {r.stderr!r}")
    r = run(["workflow", "status", "--help"])
    check((r.returncode, r.stdout) == (0, "usage: noko workflow status --store ROOT --run-id ID\n"),
          f"status --help: {r.returncode} {r.stdout!r}")
    r = run(["workflow", "status", "--store", str(c.store), "--run-id", "01"])
    check((r.returncode, r.stderr) == (2, err("status", "usage")),
          f"leading-zero run-id usage: {r.returncode} {r.stderr!r}")
    r = run(["workflow", "resume", "--store", str(c.store), "--run-id", "1", "--max-steps", "3"])
    check((r.returncode, r.stderr) == (2, err("resume", "usage")),
          f"resume budget override usage: {r.returncode} {r.stderr!r}")
    check(not (c.store / "owner.lock").exists(), "usage errors touch no store")
    r = run(["workflow", "status", "--store", str(c.store), "--run-id", "404"])
    check((r.returncode, r.stderr) == (1, err("status", "missing_read")),
          f"missing run blocks lookup: {r.returncode} {r.stderr!r}")

    # ---- A: standalone preserved + durable literal fanout ----------------
    f = c.write_wf(LITERAL_FANOUT)
    r = run(["workflow", "run", str(f)])
    check((r.returncode, r.stdout, r.stderr) == (0, '["left","right"]\n', ""),
          f"standalone fanout unchanged: {r.returncode} {r.stdout!r}")
    r = run(["workflow", "run", "--store", str(c.store), "--run-id", "7", str(f)])
    check(r.returncode == 0 and r.stderr == "", f"durable literal run: {r.returncode} {r.stderr!r}")
    v = c.view(r.stdout) if r.returncode == 0 else {}
    check(v.get("terminal", {}).get("cause") == "succeeded", f"literal terminal: {v.get('terminal')}")
    check(v.get("definition") == sha(f.read_bytes()), "literal definition binds exact bytes")
    check(v.get("terminal", {}).get("sink", {}).get("hash") == sha(b'["left","right"]'),
          "literal fanout sink is the ordered join")
    check(len(v.get("receipts", [])) == 4 and all(x["disposition"] == "success" for x in v.get("receipts", [])),
          "literal receipts all success")
    r2 = run(["workflow", "status", "--store", str(c.store), "--run-id", "7"])
    check(r2.returncode == 0 and r2.stdout == r.stdout, "status returns the identical frozen view")
    # Cancel after success: the frozen succeeded view is returned
    # unchanged (exit 1, never a confirmed cancellation).
    rcx = run(["workflow", "cancel", "--store", str(c.store), "--run-id", "7"])
    check(rcx.returncode == 1 and rcx.stdout == r.stdout and rcx.stderr == "",
          f"cancel after success returns the identical succeeded view: {rcx.returncode} {rcx.stderr!r}")
    # Edit the original file: resume still uses the pinned definition.
    orig_hash = sha(f.read_bytes())
    f.write_text(json.dumps(CHAIN))
    r3 = run(["workflow", "resume", "--store", str(c.store), "--run-id", "7"])
    check(r3.returncode == 0 and c.view(r3.stdout).get("definition") == orig_hash,
          "resume after file edit keeps pinned definition")
    # ID reuse is refused forever (with the original literal definition).
    f.write_text(json.dumps(LITERAL_FANOUT))
    r4 = run(["workflow", "run", "--store", str(c.store), "--run-id", "7", str(f)])
    check(r4.returncode == 1 and "stale" in r4.stderr, f"run-id reuse refused: {r4.returncode} {r4.stderr!r}")
    check(not (c.store / ("h-%016x" % 7) / "cancel").exists(), "no cancel marker from reuse refusal")

    # ---- A: admission denials before any launch ------------------------
    c2 = Case()
    c2.script([{"prompt": "ask", "action": "reply", "text": "green"}])
    fa = c2.write_wf(CHAIN)
    r = run(["workflow", "run", "--store", str(c2.store), "--run-id", "1", str(fa)])
    check((r.returncode, r.stderr) == (1, err("run", "denied")),
          f"agent plan without grant denied: {r.returncode} {r.stderr!r}")
    check(c2.launches() == [], "denied agent plan launches nothing")
    fl = c2.write_wf(LITERAL_FANOUT, "lit.json")
    r = run(["workflow", "run", "--store", str(c2.store), "--run-id", "2", *c2.grant(), str(fl)])
    check((r.returncode, r.stderr) == (1, err("run", "denied")),
          f"unnecessary grant on agent-free plan denied: {r.returncode} {r.stderr!r}")
    bad = c2.dir / "bad.json"
    bad.write_text("{not json")
    r = run(["workflow", "run", "--store", str(c2.store), "--run-id", "3", str(bad)])
    check((r.returncode, r.stderr) == (1, err("run", "invalid_json")),
          f"malformed durable input: {r.returncode} {r.stderr!r}")
    check(c2.launches() == [], "admission failures launch nothing")
    # Malformed untaken edge and unsupported question node are refused
    # at admission, before any reservation or launch.
    wf_bad_edge = wf(
        [lit("askn", "ask"), node("ag", "agent"), node("cp", "pass")],
        [step("start", "askn"), step("a", "ag"), step("end", "cp")],
        [local("start", "a"), local("a", "end", equals="green"),
         local("a", "nowhere", otherwise=True)],
    )
    fb = c2.write_wf(wf_bad_edge, "badedge.json")
    r = run(["workflow", "run", "--store", str(c2.store), "--run-id", "4", *c2.grant(), str(fb)])
    check((r.returncode, r.stderr) == (1, err("run", "invalid_plan")),
          f"malformed untaken edge refused: {r.returncode} {r.stderr!r}")
    check(c2.launches() == [] and not (c2.store / ("h-%016x" % 4)).exists(),
          "malformed untaken edge reserves and launches nothing")
    wf_question = wf(
        [lit("seed", "go"), node("qq", "question"), node("cp", "pass")],
        [step("start", "seed"), step("q", "qq"), step("end", "cp")],
        [local("start", "q"), local("q", "end")],
    )
    fq = c2.write_wf(wf_question, "question.json")
    r = run(["workflow", "run", "--store", str(c2.store), "--run-id", "5", str(fq)])
    check((r.returncode, r.stderr) == (1, err("run", "invalid_plan")),
          f"unsupported question node refused: {r.returncode} {r.stderr!r}")
    check(c2.launches() == [] and not (c2.store / ("h-%016x" % 5)).exists(),
          "unsupported question reserves and launches nothing")

    # ---- A: both agent branch arms through the durable journal ----------
    for run_id, reply, sink in ((11, "green", b"green"), (12, "blue", b"stop")):
        cc = Case()
        cc.script([{"prompt": "ask", "action": "reply", "text": reply}])
        ff = cc.write_wf(CHAIN)
        r = run(["workflow", "run", "--store", str(cc.store), "--run-id", str(run_id), *cc.grant(), str(ff)])
        check(r.returncode == 0, f"agent arm {reply}: exit {r.returncode} {r.stderr!r}")
        v = cc.view(r.stdout) if r.returncode == 0 else {}
        check(v.get("terminal", {}).get("sink", {}).get("hash") == sha(sink),
              f"agent arm {reply} sink")
        check(len(cc.launches()) == 1, f"agent arm {reply} exactly one launch")
        r2 = run(["workflow", "resume", "--store", str(cc.store), "--run-id", str(run_id), *cc.grant()])
        check(r2.returncode == 0 and r2.stdout == r.stdout and len(cc.launches()) == 1,
              f"terminal resume of {reply} relaunches nothing")

    # grant mismatch on a live (nonterminal) resume cannot replace work:
    # use the gated crash case below before recovery completes.

    # ---- D: ordered fanout, reverse completion -------------------------
    c3 = Case()
    c3.script([
        {"prompt": "left", "action": "gate", "key": "L", "text": "left-out"},
        {"prompt": "right", "action": "gate", "key": "R", "text": "right-out"},
    ])
    ff3 = c3.write_wf(AGENT_FANOUT)
    journal = c3.store / ("0000000000000003") / "journal"
    p = spawn(["workflow", "run", "--store", str(c3.store), "--run-id", "3", *c3.grant(), str(ff3)])
    check(wait_for(c3.home / "launch-L") and wait_for(c3.home / "launch-R"),
          "fanout width two overlaps both children")
    size_before = journal.stat().st_size if journal.exists() else 0
    (c3.home / "release-R").touch()
    # Rendezvous: the journal grows once the right sibling settles.
    deadline = time.time() + 20
    grew = False
    while time.time() < deadline:
        if journal.exists() and journal.stat().st_size > size_before:
            grew = True
            break
        time.sleep(0.01)
    check(grew, "right sibling settles first (journal grows)")
    check(p.poll() is None, "run still blocked on left sibling after right settles")
    (c3.home / "release-L").touch()
    code, out, serr = finish(p)
    check(code == 0, f"fanout completes: {code} {serr!r}")
    v = c3.view(out) if code == 0 else {}
    check(v.get("terminal", {}).get("sink", {}).get("hash") == sha(b'["left-out","right-out"]'),
          f"fanout join preserves authored order: {v.get('terminal')}")
    check(len(c3.launches()) == 2, "fanout launched each item once")

    # A committed completion must report publication failure while joining
    # the still-running sibling, without dispatching any further work.
    cc = Case()
    cc.script([
        {"prompt": "left", "action": "gate", "key": "L", "text": "left-out"},
        {"prompt": "right", "action": "gate", "key": "R", "text": "right-out"},
    ])
    queued_fanout = wf(
        [lit("seed", "go"), node("ag", "agent"), node("cp", "pass")],
        [step("start", "seed"), step("each", "ag"), step("end", "cp")],
        [fanout("start", "each", "end", ["left", "right", "queued"], 2)],
    )
    ff = cc.write_wf(queued_fanout)
    p = spawn(["workflow", "run", "--store", str(cc.store), "--run-id", "172", *cc.grant(), str(ff)])
    check(wait_for(cc.home / "launch-L") and wait_for(cc.home / "launch-R"),
          "publication failure fixture launches both siblings")
    left_pid = launch_pid(cc.home, "L")
    host = cc.store / ("h-%016x" % 172)
    receipt = host / "receipt"
    # The running host holds the journal lock. Its published receipt records
    # the last committed revision without opening a competing store reader.
    receipt_bytes = receipt.read_bytes()
    before_revision = int.from_bytes(receipt_bytes[240:248], "little")
    check(len(receipt_bytes) >= 248 and before_revision > 0,
          "read published revision before completion")
    receipt.unlink()
    receipt.mkdir()
    (cc.home / "release-R").touch()
    code, out, serr = finish(p)
    check((code, out, serr) == (1, "", err("run", "io_acknowledge")),
          f"completion publication failure is reported: {code} {out!r} {serr!r}")
    check(pid_gone(left_pid) and len(cc.launches()) == 2,
          "publication failure joins live sibling without further launches")
    status = run(["workflow", "status", "--store", str(cc.store), "--run-id", "172"])
    view = cc.view(status.stdout) if status.returncode == 0 else {}
    check(status.returncode == 0 and before_revision > 0
          and int(view.get("revision", "0")) == before_revision + 1
          and view.get("used") == "3" and len(view.get("active", [])) == 1
          and any(x.get("phase") == "dispatched" for x in view.get("active", []))
          and any(x.get("disposition") == "success" for x in view.get("receipts", [])),
          f"committed completion and dispatched sibling remain readable: {view} {status.stderr!r}")
    session = run(["session", "status", "172", "--store", str(cc.store)])
    check(session.returncode == 1 and session.stdout == "" and "unavailable" in session.stderr
          and not list(host.glob("t-*")), "failed completion leaves no usable receipt or staging file")

    # ---- C/B: crash after dispatch -> ambiguous, never relaunched -------
    c4 = Case()
    c4.script([{"prompt": "ask", "action": "gate", "key": "K", "text": "green"}])
    ff4 = c4.write_wf(CHAIN)
    p = spawn(["workflow", "run", "--store", str(c4.store), "--run-id", "5", *c4.grant(), str(ff4)])
    check(wait_for(c4.home / "launch-K"), "crash case reaches the gated agent")
    child_pid = launch_pid(c4.home, "K")
    p.send_signal(signal.SIGKILL)
    p.wait(timeout=10)
    (c4.home / "release-K").touch()
    check(pid_gone(child_pid), "orphaned fixture child exits after release")
    r = run(["workflow", "status", "--store", str(c4.store), "--run-id", "5"])
    check(r.returncode == 0, f"status after crash: {r.returncode} {r.stderr!r}")
    v = c4.view(r.stdout) if r.returncode == 0 else {}
    act = v.get("active", [])
    check(len(act) == 1 and act[0]["phase"] == "dispatched",
          f"crash after dispatch leaves dispatched active: {act}")
    # A resume with an explicitly mismatched grant is denied outright:
    # it must not mutate the journal even though safety-only recovery is
    # available. Only a grant-free resume may take the safety-only path.
    wrong = ["--authorize-launch", "--claude", str(c4.claude), "--workdir", str(c4.wd),
             "--home", str(c4.home), "--model", "other-model"]
    r = run(["workflow", "resume", "--store", str(c4.store), "--run-id", "5", *wrong])
    check((r.returncode, r.stderr) == (1, err("resume", "denied")),
          f"mismatched grant resume denied: {r.returncode} {r.stderr!r}")
    check(len(c4.launches()) == 1, "denied resume launches nothing")
    r_post = run(["workflow", "status", "--store", str(c4.store), "--run-id", "5"])
    v_post = c4.view(r_post.stdout) if r_post.stdout.startswith("{") else {}
    check(v_post.get("revision") == v.get("revision") and
          len(v_post.get("active", [])) == 1 and v_post["active"][0]["phase"] == "dispatched",
          f"denied resume left the journal unchanged: {v_post.get('revision')} vs {v.get('revision')}")
    # Grant-free safety-only recovery: the dispatched entry guarantees
    # the Ambiguous freeze, so this resume settles uncertain instead of
    # relaunching: zero new starts.
    r = run(["workflow", "resume", "--store", str(c4.store), "--run-id", "5"])
    check(len(c4.launches()) == 1, "safety-only recovery launches nothing")
    v = c4.view(r.stdout) if r.stdout.startswith("{") else {}
    check(v.get("terminal", {}).get("cause") in ("ambiguous", "cancelled", "timeout"),
          f"crash recovery freezes terminal: {v.get('terminal')}")
    term = v.get("terminal", {})
    check(term.get("cause") == "ambiguous" and len(term.get("uncertain", [])) == 1,
          f"dispatched crash is ambiguous with one uncertain key: {term}")
    r2 = run(["workflow", "status", "--store", str(c4.store), "--run-id", "5"])
    check(r2.returncode == 0 and r2.stdout == r.stdout, "ambiguous terminal is frozen across reopen")
    check(len(c4.launches()) == 1, "no relaunch after ambiguous freeze")

    # ---- E: busy cancel marker races gated success ----------------------
    c5 = Case()
    c5.script([{"prompt": "ask", "action": "gate", "key": "C", "text": "green"}])
    ff5 = c5.write_wf(CHAIN)
    p = spawn(["workflow", "run", "--store", str(c5.store), "--run-id", "6", *c5.grant(), str(ff5)])
    check(wait_for(c5.home / "launch-C"), "cancel case reaches the gated agent")
    r = run(["workflow", "status", "--store", str(c5.store), "--run-id", "6"])
    check(r.returncode == 1 and "busy" in r.stderr, f"busy status refused: {r.returncode} {r.stderr!r}")
    r = run(["workflow", "cancel", "--store", str(c5.store), "--run-id", "6"], timeout=30)
    # Either defined race outcome: still-busy pending (exit 1, requested
    # JSON) or, when the coordinator froze cancelled and released the lock
    # inside the retry window, a confirmed cancelled view (exit 0).
    pending = (r.returncode, r.stdout) == (1, '{"cancel":"requested"}\n')
    confirmed = (r.returncode == 0 and r.stdout.startswith("{")
                 and c5.view(r.stdout).get("terminal", {}).get("cause") == "cancelled")
    check(pending or confirmed,
          f"busy cancel outcome is pending or confirmed-cancelled: {r.returncode} {r.stdout[:120]!r} {r.stderr!r}")
    marker = c5.store / ("h-%016x" % 6) / "cancel"
    check(marker.exists() and marker.stat().st_size == 0, "cancel marker placed under h dir")
    (c5.home / "release-C").touch()
    code, out, serr = finish(p)
    check(code == 130, f"gated run exits cancelled: {code} {serr!r}")
    v = c5.view(out) if out.startswith("{") else {}
    check(v.get("terminal", {}).get("cause") == "cancelled",
          f"cancel wins at the settlement boundary: {v.get('terminal')}")
    check(len(c5.launches()) == 1, "cancel case launched once")
    frozen = out
    if confirmed:
        check(r.stdout == frozen, "confirmed cancel view equals the frozen terminal view")
    r = run(["workflow", "cancel", "--store", str(c5.store), "--run-id", "6"])
    check(r.returncode == 0 and r.stdout == frozen,
          f"confirmed cancel is idempotent on terminal: {r.returncode} {r.stderr!r}")

    # ---- E: SIGINT to the owning process --------------------------------
    c6 = Case()
    c6.script([{"prompt": "ask", "action": "gate", "key": "S", "text": "green"}])
    ff6 = c6.write_wf(CHAIN)
    p = spawn(["workflow", "run", "--store", str(c6.store), "--run-id", "8", *c6.grant(), str(ff6)])
    check(wait_for(c6.home / "launch-S"), "signal case reaches the gated agent")
    p.send_signal(signal.SIGINT)
    (c6.home / "release-S").touch()
    code, out, serr = finish(p)
    check(code == 130, f"SIGINT run exits cancelled: {code} {serr!r}")
    v = c6.view(out) if out.startswith("{") else {}
    check(v.get("terminal", {}).get("cause") == "cancelled", "SIGINT freezes cancelled terminal")

    # ---- E: deterministic pending cancel while the owner cannot ----
    # observe the marker (SIGSTOP freezes the owner process, so the
    # 50x20ms retry window expires with the lock still held).
    c6b = Case()
    c6b.script([{"prompt": "ask", "action": "gate", "key": "P", "text": "green"}])
    ff6b = c6b.write_wf(CHAIN)
    p = spawn(["workflow", "run", "--store", str(c6b.store), "--run-id", "9", *c6b.grant(), str(ff6b)])
    check(wait_for(c6b.home / "launch-P"), "pending-cancel case reaches the gated agent")
    p.send_signal(signal.SIGSTOP)
    r = run(["workflow", "cancel", "--store", str(c6b.store), "--run-id", "9"], timeout=30)
    check((r.returncode, r.stdout, r.stderr) == (1, '{"cancel":"requested"}\n', ""),
          f"pending cancel times out unconfirmed: {r.returncode} {r.stdout!r} {r.stderr!r}")
    p.send_signal(signal.SIGCONT)
    (c6b.home / "release-P").touch()
    code, out, serr = finish(p)
    v = c6b.view(out) if out.startswith("{") else {}
    check(code == 130 and v.get("terminal", {}).get("cause") == "cancelled"
          and len(v.get("terminal", {}).get("uncertain", [])) == 1,
          f"stopped owner observes the marker after resume: {code} {v.get('terminal')} {serr!r}")

    # ---- E/F2: busy-cancel marker alias/ACL bypass attempts ------------
    # With the owner stopped, a case-aliased or ACL-carrying marker
    # must be refused with policy_stage, never accepted as requested.
    c6c = Case()
    c6c.script([{"prompt": "ask", "action": "gate", "key": "A", "text": "green"}])
    ff6c = c6c.write_wf(CHAIN)
    p = spawn(["workflow", "run", "--store", str(c6c.store), "--run-id", "13", *c6c.grant(), str(ff6c)])
    check(wait_for(c6c.home / "launch-A"), "marker-policy case reaches the gated agent")
    p.send_signal(signal.SIGSTOP)
    h13 = c6c.store / ("h-%016x" % 13)
    alias = h13 / "CANCEL"
    alias.write_bytes(b"")
    os.chmod(str(alias), 0o600)
    if (h13 / "cancel").exists():
        r = run(["workflow", "cancel", "--store", str(c6c.store), "--run-id", "13"], timeout=30)
        check(r.returncode == 1 and r.stdout == "" and "policy_stage" in r.stderr,
              f"case-aliased cancel marker refused: {r.returncode} {r.stdout[:80]!r} {r.stderr!r}")
    alias.unlink()
    r = run(["workflow", "cancel", "--store", str(c6c.store), "--run-id", "13"], timeout=30)
    check((r.returncode, r.stdout) == (1, '{"cancel":"requested"}\n'),
          f"genuine marker placed while owner stopped: {r.returncode} {r.stdout[:80]!r} {r.stderr!r}")
    marker13 = h13 / "cancel"
    acl = subprocess.run(["/bin/chmod", "+a", "everyone deny read", str(marker13)],
                         capture_output=True, text=True)
    if acl.returncode == 0:
        r = run(["workflow", "cancel", "--store", str(c6c.store), "--run-id", "13"], timeout=30)
        check(r.returncode == 1 and r.stdout == "" and "policy_stage" in r.stderr,
              f"ACL-carrying cancel marker refused: {r.returncode} {r.stdout[:80]!r} {r.stderr!r}")
        subprocess.run(["/bin/chmod", "-a", "everyone deny read", str(marker13)], capture_output=True)
    p.send_signal(signal.SIGCONT)
    (c6c.home / "release-A").touch()
    code, out, serr = finish(p)
    check(code == 130, f"marker-policy run still cancels after resume: {code} {serr!r}")

    # ---- F: nonrenewable deadline ---------------------------------------
    c7 = Case()
    c7.script([{"prompt": "ask", "action": "gate", "key": "T", "text": "green"}])
    ff7 = c7.write_wf(CHAIN)
    p = spawn(["workflow", "run", "--store", str(c7.store), "--run-id", "10",
               "--deadline-ms", "4000", *c7.grant(), str(ff7)])
    check(wait_for(c7.home / "launch-T"), "deadline case reaches the gated agent")
    child_pid = launch_pid(c7.home, "T")
    code, out, serr = finish(p, timeout=30)
    check(code == 124, f"expired run exits timeout: {code} {serr!r}")
    v = c7.view(out) if out.startswith("{") else {}
    check(v.get("terminal", {}).get("cause") == "timeout",
          f"expiry freezes timeout: {v.get('terminal')}")
    check(pid_gone(child_pid), "timeout drain joins the gated child")
    check(len(c7.launches()) == 1, "deadline case launched once")

    # ---- E/Finding 1: cancel at settlement, two dispatched agents -------
    # The requested Complete briefly carries agent bytes, but the
    # canonical record becomes Stop(Cancel) with both outputs zeroed.
    # Staging must not run: the run commits Cancelled (130) with both
    # keys uncertain, never bad_result_stage / internal_validate (1).
    c8 = Case()
    c8.script([
        {"prompt": "left", "action": "gate", "key": "L", "text": "left-out"},
        {"prompt": "right", "action": "gate", "key": "R", "text": "right-out"},
    ])
    ff8 = c8.write_wf(AGENT_FANOUT)
    p = spawn(["workflow", "run", "--store", str(c8.store), "--run-id", "30", *c8.grant(), str(ff8)])
    check(wait_for(c8.home / "launch-L") and wait_for(c8.home / "launch-R"),
          "cancel-at-settlement fanout launches both children")
    r = run(["workflow", "cancel", "--store", str(c8.store), "--run-id", "30"], timeout=30)
    pending = (r.returncode, r.stdout) == (1, '{"cancel":"requested"}\n')
    confirmed = (r.returncode == 0 and r.stdout.startswith("{")
                 and c8.view(r.stdout).get("terminal", {}).get("cause") == "cancelled")
    check(pending or confirmed,
          f"fanout cancel outcome pending or confirmed: {r.returncode} {r.stdout[:120]!r} {r.stderr!r}")
    (c8.home / "release-L").touch()
    (c8.home / "release-R").touch()
    code, out, serr = finish(p)
    check(code == 130, f"two-agent cancel-at-settlement exits 130: {code} {serr!r}")
    check("bad_result_stage" not in serr and "internal_validate" not in serr,
          f"two-agent cancel-at-settlement is not a staging crash: {serr!r}")
    v = c8.view(out) if out.startswith("{") else {}
    term = v.get("terminal", {})
    check(term.get("cause") == "cancelled" and len(term.get("uncertain", [])) == 2,
          f"two dispatched keys freeze uncertain on cancel: {term}")
    check(len(c8.launches()) == 2, "fanout cancel launched each child once")
    r = run(["workflow", "resume", "--store", str(c8.store), "--run-id", "30"])
    check(len(c8.launches()) == 2, "terminal fanout resume relaunches nothing")

    # ---- F: host privacy bindings are enforced on reopen -----------------
    c9 = Case()
    f9 = c9.write_wf(LITERAL_FANOUT)
    r = run(["workflow", "run", "--store", str(c9.store), "--run-id", "41", str(f9)])
    check(r.returncode == 0, f"privacy fixture run succeeds: {r.returncode} {r.stderr!r}")
    hdir = c9.store / ("h-%016x" % 41)
    os.chmod(hdir, 0o755)
    r = run(["workflow", "status", "--store", str(c9.store), "--run-id", "41"])
    check(r.returncode == 1 and "policy" in r.stderr,
          f"0755 host directory refused on reopen: {r.returncode} {r.stderr!r}")
    os.chmod(hdir, 0o700)
    r = run(["workflow", "status", "--store", str(c9.store), "--run-id", "41"])
    check(r.returncode == 0 and r.stdout.startswith("{"),
          f"restored 0700 host directory reopens: {r.returncode} {r.stderr!r}")
    # Extended ACL on the binding file must also refuse.
    binding = hdir / "binding"
    acl = subprocess.run(["/bin/chmod", "+a", "everyone deny read", str(binding)],
                         capture_output=True, text=True)
    if acl.returncode == 0:
        r = run(["workflow", "status", "--store", str(c9.store), "--run-id", "41"])
        check(r.returncode == 1 and "policy" in r.stderr,
              f"extended ACL on binding refused: {r.returncode} {r.stderr!r}")
        subprocess.run(["/bin/chmod", "-a", "everyone deny read", str(binding)], capture_output=True)
        r = run(["workflow", "status", "--store", str(c9.store), "--run-id", "41"])
        check(r.returncode == 0, f"ACL removed binding reopens: {r.returncode} {r.stderr!r}")
    # Case-aliased store root spelling (APFS) is refused by F_GETPATH
    # exact-spelling comparison at the root itself.
    alias_dir = c9.dir / "storealias"
    alias_dir.mkdir(mode=0o700)
    aliased = str(alias_dir).replace("storealias", "STOREALIAS")
    if aliased != str(alias_dir):
        r = run(["workflow", "run", "--store", aliased, "--run-id", "42", str(f9)])
        check(r.returncode == 1 and "policy" in r.stderr,
              f"case-aliased store root refused: {r.returncode} {r.stderr!r}")

    # ---- A: exact launch record (argv/env/cwd/stdin) ----------------------
    c10 = Case()
    c10.script([{"prompt": "ask", "action": "reply", "text": "green"}])
    ff10 = c10.write_wf(CHAIN)
    r = run(["workflow", "run", "--store", str(c10.store), "--run-id", "51", *c10.grant(), str(ff10)])
    check(r.returncode == 0, f"launch-record run succeeds: {r.returncode} {r.stderr!r}")
    recs = c10.launches()
    check(len(recs) == 1, "launch-record case launched exactly once")
    if recs:
        rec = recs[0]
        want_argv = ["-p", "--input-format", "stream-json", "--output-format", "stream-json",
                     "--verbose", "--include-partial-messages",
                     "--permission-mode", "bypassPermissions", "--disable-slash-commands",
                     "--strict-mcp-config", "--mcp-config", '{"mcpServers":{}}',
                     "--no-session-persistence"]
        check(rec.get("argv") == want_argv, f"launch argv is the exact pinned argv: {rec.get('argv')!r}")
        extras = {"LC_CTYPE", "__CF_USER_TEXT_ENCODING", "__PYVENV_LAUNCHER__",
                  "PYTHONUTF8", "PYTHONCOERCELOCALE"}
        env = {k: v for k, v in rec.get("env", {}).items() if k not in extras}
        check(env == {"HOME": str(c10.home), "PATH": "/usr/bin:/bin"},
              f"launch env is exactly the scoped HOME/PATH: {env!r}")
        check(os.path.realpath(rec.get("cwd", "")) == os.path.realpath(str(c10.wd)),
              f"launch cwd is the grant workdir: {rec.get('cwd')!r}")
        want_stdin = ('{"type":"user","message":{"role":"user","content":[{"type":"text","text":'
                      + json.dumps("ask", ensure_ascii=False) + "}]}}\n")
        check(rec.get("stdin") == want_stdin, f"launch stdin is the exact pinned frame: {rec.get('stdin')!r}")
        check(rec.get("prompt") == "ask", f"launch prompt is the exact step input: {rec.get('prompt')!r}")
        check(isinstance(rec.get("pid"), int) and rec.get("pid") > 0, "launch pid recorded")

    # ---- C: lost and bad-protocol agent replies freeze uncertain ----------
    for label, rule in (("lost", {"prompt": "ask", "action": "exit", "code": 93}),
                        ("bad-protocol", {"prompt": "ask", "action": "garbage"})):
        cc = Case()
        cc.script([rule])
        ff = cc.write_wf(CHAIN)
        r = run(["workflow", "run", "--store", str(cc.store), "--run-id", "52", *cc.grant(), str(ff)])
        v = cc.view(r.stdout) if r.stdout.startswith("{") else {}
        term = v.get("terminal", {})
        check(r.returncode == 1 and term.get("cause") == "ambiguous"
              and len(term.get("uncertain", [])) == 1,
              f"{label} reply freezes ambiguous with one uncertain key: {r.returncode} {term} {r.stderr!r}")
        check(len(cc.launches()) == 1, f"{label} reply launched exactly once")
        r2 = run(["workflow", "resume", "--store", str(cc.store), "--run-id", "52", *cc.grant()])
        check(len(cc.launches()) == 1 and r2.returncode == 1 and r2.stdout == r.stdout,
              f"{label} terminal never relaunches on resume (resume exit 1 for ambiguous)")

    # ---- C/G: cleanup failure (child ignores SIGTERM) under deadline ------
    c11 = Case()
    c11.script([{"prompt": "ask", "action": "ignore_term", "key": "I"}])
    ff11 = c11.write_wf(CHAIN)
    p = spawn(["workflow", "run", "--store", str(c11.store), "--run-id", "53",
               "--deadline-ms", "3000", *c11.grant(), str(ff11)])
    check(wait_for(c11.home / "launch-I"), "ignore-term case reaches the gated ignore-term child")
    child_pid = launch_pid(c11.home, "I")
    code, out, serr = finish(p, timeout=40)
    v = c11.view(out) if out.startswith("{") else {}
    check(code == 124 and v.get("terminal", {}).get("cause") == "timeout",
          f"ignore-term child still times out: {code} {v.get('terminal')} {serr!r}")
    check(pid_gone(child_pid), "ignore-term child is joined/killed by drain")

    # ---- E: SIGTERM and SIGHUP freeze cancelled like SIGINT ---------------
    for sig, label in ((signal.SIGTERM, "SIGTERM"), (signal.SIGHUP, "SIGHUP")):
        cc = Case()
        cc.script([{"prompt": "ask", "action": "gate", "key": "S", "text": "green"}])
        ff = cc.write_wf(CHAIN)
        p = spawn(["workflow", "run", "--store", str(cc.store), "--run-id", "54", *cc.grant(), str(ff)])
        check(wait_for(cc.home / "launch-S"), f"{label} case reaches the gated agent")
        p.send_signal(sig)
        (cc.home / "release-S").touch()
        code, out, serr = finish(p)
        v = cc.view(out) if out.startswith("{") else {}
        check(code == 130 and v.get("terminal", {}).get("cause") == "cancelled",
              f"{label} freezes cancelled: {code} {v.get('terminal')} {serr!r}")

    # ---- E: duplicate busy-cancel markers stay one identical marker -------
    c12 = Case()
    c12.script([{"prompt": "ask", "action": "gate", "key": "D", "text": "green"}])
    ff12 = c12.write_wf(CHAIN)
    p = spawn(["workflow", "run", "--store", str(c12.store), "--run-id", "55", *c12.grant(), str(ff12)])
    check(wait_for(c12.home / "launch-D"), "duplicate-cancel case reaches the gated agent")
    for _ in range(2):
        run(["workflow", "cancel", "--store", str(c12.store), "--run-id", "55"], timeout=30)
    marker = c12.store / ("h-%016x" % 55) / "cancel"
    st = marker.stat() if marker.exists() else None
    check(st is not None and st.st_size == 0 and (st.st_mode & 0o777) == 0o600,
          f"duplicate cancels leave one identical 0600 empty marker: {st}")
    (c12.home / "release-D").touch()
    code, out, serr = finish(p)
    check(code == 130, f"duplicate-cancel run exits cancelled: {code} {serr!r}")

    # ---- E: crash after marker placement, observed on takeover ------------
    c13 = Case()
    c13.script([{"prompt": "ask", "action": "gate", "key": "M", "text": "green"}])
    ff13 = c13.write_wf(CHAIN)
    p = spawn(["workflow", "run", "--store", str(c13.store), "--run-id", "56", *c13.grant(), str(ff13)])
    check(wait_for(c13.home / "launch-M"), "crash-after-marker case reaches the gated agent")
    child_pid = launch_pid(c13.home, "M")
    run(["workflow", "cancel", "--store", str(c13.store), "--run-id", "56"], timeout=30)
    check((c13.store / ("h-%016x" % 56) / "cancel").exists(), "marker placed before owner crash")
    p.send_signal(signal.SIGKILL)
    p.wait(timeout=10)
    (c13.home / "release-M").touch()
    check(pid_gone(child_pid), "crash-after-marker orphan exits after release")
    r = run(["workflow", "resume", "--store", str(c13.store), "--run-id", "56"])
    v = c13.view(r.stdout) if r.stdout.startswith("{") else {}
    term = v.get("terminal", {})
    check(r.returncode == 130 and term.get("cause") == "cancelled"
          and len(term.get("uncertain", [])) == 1,
          f"takeover observes crash-after-marker as cancelled: {r.returncode} {term} {r.stderr!r}")
    check(len(c13.launches()) == 1, "crash-after-marker takeover launches nothing new")

    # ---- D: width-1 crash after child 0 commits, resume keeps only it -----
    wf_w1 = wf([lit("seed", "go"), node("ag", "agent"), node("cp", "pass")],
               [step("start", "seed"), step("each", "ag"), step("end", "cp")],
               [fanout("start", "each", "end", ["left", "right"], 1)])
    c14 = Case()
    c14.script([
        {"prompt": "left", "action": "gate", "key": "L", "text": "left-out"},
        {"prompt": "right", "action": "gate", "key": "R", "text": "right-out"},
    ])
    ff14 = c14.write_wf(wf_w1)
    journal14 = c14.store / ("%016x" % 57) / "journal"
    p = spawn(["workflow", "run", "--store", str(c14.store), "--run-id", "57", *c14.grant(), str(ff14)])
    check(wait_for(c14.home / "launch-L"), "width-1 fanout launches child 0 first")
    size_before = journal14.stat().st_size if journal14.exists() else 0
    (c14.home / "release-L").touch()
    grew = False
    deadline = time.time() + 20
    while time.time() < deadline:
        if journal14.exists() and journal14.stat().st_size > size_before:
            grew = True
            break
        time.sleep(0.01)
    check(grew, "width-1 child 0 settles (journal grows)")
    check(wait_for(c14.home / "launch-R"), "width-1 fanout then launches child 1")
    child_pid = launch_pid(c14.home, "R")
    p.send_signal(signal.SIGKILL)
    p.wait(timeout=10)
    (c14.home / "release-R").touch()
    check(pid_gone(child_pid), "width-1 orphan child 1 exits after release")
    r = run(["workflow", "resume", "--store", str(c14.store), "--run-id", "57"])
    v = c14.view(r.stdout) if r.stdout.startswith("{") else {}
    term = v.get("terminal", {})
    receipts = v.get("receipts", [])
    check(term.get("cause") == "ambiguous" and len(term.get("uncertain", [])) == 1
          and term["uncertain"][0][-2] == "1",
          f"width-1 dispatched sibling is the only uncertain key: {term}")
    check(any(x["disposition"] == "success" and x["key"][-2] == "0" for x in receipts),
          f"width-1 child 0 receipt retained: {receipts}")
    check(len(c14.launches()) == 2, "width-1 resume relaunches nothing")

    # ---- D: faster failure races a held sibling ---------------------------
    c15 = Case()
    c15.script([
        {"prompt": "left", "action": "gate", "key": "L", "text": "left-out"},
        {"prompt": "right", "action": "gate_exit", "key": "R", "code": 93},
    ])
    ff15 = c15.write_wf(AGENT_FANOUT)
    journal15 = c15.store / ("%016x" % 58) / "journal"
    p = spawn(["workflow", "run", "--store", str(c15.store), "--run-id", "58", *c15.grant(), str(ff15)])
    check(wait_for(c15.home / "launch-L"), "failure-race case launches held sibling")
    check(wait_for(c15.home / "launch-R"), "failure-race case launches failing sibling")
    # Both dispatches are recorded before sampling, so later growth is the failure.
    size_before = journal15.stat().st_size if journal15.exists() else 0
    (c15.home / "release-R").touch()
    grew = False
    deadline = time.time() + 20
    while time.time() < deadline:
        if journal15.exists() and journal15.stat().st_size > size_before:
            grew = True
            break
        time.sleep(0.01)
    check(grew, "faster failure settles first (journal grows)")
    (c15.home / "release-L").touch()
    code, out, serr = finish(p)
    v = c15.view(out) if out.startswith("{") else {}
    term = v.get("terminal", {})
    check(code == 1 and term.get("cause") == "ambiguous" and len(term.get("uncertain", [])) == 2,
          f"faster failure freezes both dispatched keys uncertain: {code} {term} {serr!r}")
    check(sorted(k[-2:-1] for k in term.get("uncertain", [])) == [["0"], ["1"]]
          and term.get("decisive", [])[-2:-1] == ["1"],
          f"both indexed keys are uncertain and the right-hand failure is decisive: {term}")

    # ---- D: repeated equal items keep distinct indexed receipts -----------
    wf_eq = wf([lit("seed", "go"), node("ag", "agent"), node("cp", "pass")],
               [step("start", "seed"), step("each", "ag"), step("end", "cp")],
               [fanout("start", "each", "end", ["same", "same"], 2)])
    c16 = Case()
    c16.script([{"prompt": "same", "action": "reply", "text": "same-out"}])
    ff16 = c16.write_wf(wf_eq)
    r = run(["workflow", "run", "--store", str(c16.store), "--run-id", "59", *c16.grant(), str(ff16)])
    v = c16.view(r.stdout) if r.returncode == 0 else {}
    check(r.returncode == 0 and v.get("terminal", {}).get("sink", {}).get("hash") == sha(b'["same-out","same-out"]'),
          f"repeated equal items join in order: {r.returncode} {r.stderr!r}")
    check(len(c16.launches()) == 2, "repeated equal items launch twice (distinct keys)")

    # ---- D: eight items admitted, ninth declaration refused ----------------
    items8 = [f"i{i}" for i in range(8)]
    wf8 = wf([lit("seed", "go"), node("cp", "pass")],
             [step("start", "seed"), step("each", "cp"), step("end", "cp")],
             [fanout("start", "each", "end", items8, 2)])
    c17 = Case()
    f17 = c17.write_wf(wf8)
    r = run(["workflow", "run", "--store", str(c17.store), "--run-id", "60", str(f17)])
    import json as _json
    want8 = _json.dumps(items8, separators=(",", ":")).encode()
    check(r.returncode == 0 and sha(want8) == (c17.view(r.stdout).get("terminal", {}).get("sink", {}).get("hash") or ""),
          f"eight-item fanout joins all items: {r.returncode} {r.stderr!r}")
    wf9 = wf([lit("seed", "go"), node("cp", "pass")],
             [step("start", "seed"), step("each", "cp"), step("end", "cp")],
             [fanout("start", "each", "end", items8 + ["i8"], 2)])
    f17b = c17.write_wf(wf9, "wf9.json")
    r = run(["workflow", "run", "--store", str(c17.store), "--run-id", "61", str(f17b)])
    check(r.returncode == 1 and not (c17.store / ("h-%016x" % 61)).exists(),
          f"ninth fanout item refused before any durable reservation: {r.returncode} {r.stderr!r}")

    # ---- F/RC1: a third launch reads no prior run's payloads ----------
    # Corrupting run 41's pinned source must not affect a fresh run in
    # the same store (zero prior payload reads), and a retained
    # reservation whose journal was removed still refuses ID reuse.
    src41 = c9.store / ("h-%016x" % 41) / "source"
    src41_bytes = src41.read_bytes()
    bad41 = bytearray(src41_bytes)
    bad41[min(40, len(bad41) - 1)] ^= 0xFF
    src41.write_bytes(bytes(bad41))
    r = run(["workflow", "run", "--store", str(c9.store), "--run-id", "86", str(f9)])
    check(r.returncode == 0 and c9.view(r.stdout).get("terminal", {}).get("cause") == "succeeded",
          f"third launch unaffected by corrupt prior source: {r.returncode} {r.stderr!r}")
    r = run(["workflow", "status", "--store", str(c9.store), "--run-id", "41"])
    check(r.returncode == 1 and "structural" in r.stdout,
          f"corrupt prior source itself reports structural: {r.returncode} {r.stdout[:120]!r}")
    src41.write_bytes(src41_bytes)
    r = run(["workflow", "run", "--store", str(c9.store), "--run-id", "88", str(f9)])
    check(r.returncode == 0, f"retention fixture run succeeds: {r.returncode} {r.stderr!r}")
    import shutil as _shutil
    _shutil.rmtree(str(c9.store / ("%016x" % 88)))
    r = run(["workflow", "run", "--store", str(c9.store), "--run-id", "88", str(f9)])
    check(r.returncode == 1 and "stale" in r.stderr,
          f"retained reservation refuses ID reuse after journal removal: {r.returncode} {r.stderr!r}")
    r = run(["workflow", "status", "--store", str(c9.store), "--run-id", "86"])
    check(r.returncode == 0, f"neighbouring run still reopens clean: {r.returncode} {r.stderr!r}")

    # ---- F: storage negatives on reopen ------------------------------------
    # (a) corrupt selected frame -> structural evidence, restore -> frozen view
    store_journal = c9.store / ("%016x" % 41) / "journal"
    original = store_journal.read_bytes()
    corrupted = bytearray(original)
    corrupted[min(300, len(corrupted) - 1)] ^= 0xFF
    store_journal.write_bytes(bytes(corrupted))
    r = run(["workflow", "status", "--store", str(c9.store), "--run-id", "41"])
    check(r.returncode == 1 and ("structural" in r.stdout or "corrupt" in r.stderr or "policy" in r.stderr),
          f"corrupt journal frame refused with structural evidence: {r.returncode} {r.stdout[:160]!r} {r.stderr!r}")
    store_journal.write_bytes(original)
    r = run(["workflow", "status", "--store", str(c9.store), "--run-id", "41"])
    check(r.returncode == 0, f"restored journal reopens clean: {r.returncode} {r.stderr!r}")
    # (b) swapped same-length result blobs -> bad result, restore -> ok
    c18 = Case()
    c18.script([
        {"prompt": "left", "action": "reply", "text": "aa-out"},
        {"prompt": "right", "action": "reply", "text": "bb-out"},
    ])
    ff18 = c18.write_wf(AGENT_FANOUT)
    r = run(["workflow", "run", "--store", str(c18.store), "--run-id", "62", *c18.grant(), str(ff18)])
    check(r.returncode == 0, f"blob-swap fixture run succeeds: {r.returncode} {r.stderr!r}")
    blobs = sorted((c18.store / ("h-%016x" % 62)).glob("r-*"))
    check(len(blobs) == 2, f"fanout staged two result blobs: {blobs}")
    if len(blobs) == 2:
        b0, b1 = blobs[0].read_bytes(), blobs[1].read_bytes()
        if len(b0) == len(b1):
            blobs[0].write_bytes(b1)
            blobs[1].write_bytes(b0)
            r = run(["workflow", "status", "--store", str(c18.store), "--run-id", "62"])
            check(r.returncode == 1 and ("bad_result" in r.stderr or "structural" in r.stdout),
                  f"swapped result blobs refused: {r.returncode} {r.stderr!r} {r.stdout[:120]!r}")
            blobs[0].write_bytes(b0)
            blobs[1].write_bytes(b1)
            r = run(["workflow", "status", "--store", str(c18.store), "--run-id", "62"])
            check(r.returncode == 0, f"restored blobs reopen clean: {r.returncode} {r.stderr!r}")
            # Missing blob: structural fallback over the terminal summary.
            blobs[0].rename(str(blobs[0]) + ".saved")
            r = run(["workflow", "status", "--store", str(c18.store), "--run-id", "62"])
            sv = c18.view(r.stdout) if r.stdout.startswith("{") else {}
            check(r.returncode == 1 and sv.get("verification") == "structural"
                  and (sv.get("terminal") or {}).get("cause") == "succeeded"
                  and "missing_result" in r.stderr,
                  f"missing result blob reports terminal structural fallback: {r.returncode} {r.stdout[:160]!r} {r.stderr!r}")
            (str(blobs[0]) + ".saved") and Path(str(blobs[0]) + ".saved").rename(str(blobs[0]))
            r = run(["workflow", "status", "--store", str(c18.store), "--run-id", "62"])
            check(r.returncode == 0, f"restored missing blob reopens clean: {r.returncode} {r.stderr!r}")
    # (b2) non-terminal structural fallback: corrupt pinned source on a
    # live dispatched run reports terminal:null, never a zeroed object.
    c18b = Case()
    c18b.script([{"prompt": "ask", "action": "gate", "key": "N", "text": "green"}])
    ff18b = c18b.write_wf(CHAIN)
    p = spawn(["workflow", "run", "--store", str(c18b.store), "--run-id", "67", *c18b.grant(), str(ff18b)])
    check(wait_for(c18b.home / "launch-N"), "nonterminal-structural case reaches the gated agent")
    child_pid = launch_pid(c18b.home, "N")
    p.send_signal(signal.SIGKILL)
    p.wait(timeout=10)
    (c18b.home / "release-N").touch()
    check(pid_gone(child_pid), "nonterminal-structural orphan exits after release")
    src67 = c18b.store / ("h-%016x" % 67) / "source"
    src67_bytes = src67.read_bytes()
    bad67 = bytearray(src67_bytes)
    bad67[min(60, len(bad67) - 1)] ^= 0xFF
    src67.write_bytes(bytes(bad67))
    r = run(["workflow", "status", "--store", str(c18b.store), "--run-id", "67"])
    sv = c18b.view(r.stdout) if r.stdout.startswith("{") else {}
    check(r.returncode == 1 and sv.get("verification") == "structural"
          and sv.get("terminal") is None and '"terminal":null' in r.stdout,
          f"nonterminal structural fallback emits null terminal: {r.returncode} {r.stdout[:200]!r} {r.stderr!r}")
    src67.write_bytes(src67_bytes)
    r = run(["workflow", "status", "--store", str(c18b.store), "--run-id", "67"])
    v67 = c18b.view(r.stdout) if r.stdout.startswith("{") else {}
    check(r.returncode == 0 and len(v67.get("active", [])) == 1
          and v67["active"][0]["phase"] == "dispatched",
          f"restored source reopens the live dispatched run: {r.returncode} {v67.get('active')} {r.stderr!r}")
    # (c) symlinked host directory name refused
    link_store = c.store
    target = c.dir / "elsewhere"
    target.mkdir(exist_ok=True)
    try:
        os.symlink(str(target), str(link_store / ("h-%016x" % 777)))
        r = run(["workflow", "status", "--store", str(link_store), "--run-id", "777"])
        check(r.returncode == 1 and "policy" in r.stderr,
              f"symlinked host directory refused with policy: {r.returncode} {r.stderr!r}")
    finally:
        linkp = link_store / ("h-%016x" % 777)
        if linkp.is_symlink():
            linkp.unlink()
    # (d) FIFO marker after terminal has no effect
    fifo_dir = c9.store / ("h-%016x" % 41)
    fifo_path = fifo_dir / "cancel"
    if not fifo_path.exists():
        os.mkfifo(str(fifo_path), 0o600)
        r = run(["workflow", "status", "--store", str(c9.store), "--run-id", "41"])
        check(r.returncode == 0, f"FIFO marker after terminal is inert: {r.returncode} {r.stderr!r}")
        fifo_path.unlink()
    # (e) hardlinked binding (source bytes under binding name) refused, no stdout
    c19 = Case()
    f19 = c19.write_wf(LITERAL_FANOUT)
    r = run(["workflow", "run", "--store", str(c19.store), "--run-id", "63", str(f19)])
    check(r.returncode == 0, f"hardlink fixture run succeeds: {r.returncode} {r.stderr!r}")
    h19 = c19.store / ("h-%016x" % 63)
    (h19 / "binding").unlink()
    os.link(str(h19 / "source"), str(h19 / "binding"))
    r = run(["workflow", "status", "--store", str(c19.store), "--run-id", "63"])
    check(r.returncode == 1 and r.stdout == "",
          f"hardlinked/forged binding refused with no view: {r.returncode} {r.stdout[:80]!r} {r.stderr!r}")

    # ---- F: batch budget below fanout width -------------------------------
    # Whole-batch affordability: with max-steps 2 the seed consumes the
    # only affordable ticket and the width-2 batch is never reserved;
    # with 3 both items commit but no ticket remains for the join.
    for ms, want_used, want_receipts in (("1", 1, 1), ("2", 1, 1), ("3", 3, 3)):
        cc = Case()
        ff = cc.write_wf(LITERAL_FANOUT)
        r = run(["workflow", "run", "--store", str(cc.store), "--run-id", "64",
                 "--max-steps", ms, str(ff)])
        v = cc.view(r.stdout) if r.stdout.startswith("{") else {}
        check(r.returncode == 1 and v.get("terminal", {}).get("cause") == "step_limit"
              and v.get("used") == str(want_used) and len(v.get("receipts", [])) == want_receipts,
              f"batch budget max-steps={ms}: used={v.get('used')} receipts={len(v.get('receipts', []))} "
              f"term={v.get('terminal')} rc={r.returncode} {r.stderr!r}")
    r = run(["workflow", "run", "--store", str(c9.store), "--run-id", "65",
             "--max-steps", "257", str(f9)])
    check((r.returncode, r.stderr) == (2, err("run", "usage")),
          f"257-step budget refused as usage: {r.returncode} {r.stderr!r}")

    # ---- F: 256 charges exhaust at the batch boundary ----------------------
    rounds = 42
    big_nodes = [lit("seed", "go"), node("w", "pass"), node("j", "pass")]
    big_steps = [step("s0", "seed")]
    big_tr = []
    for ri in range(rounds):
        src = "s0" if ri == 0 else f"j{ri - 1}"
        big_steps.append(step(f"w{ri}", "w"))
        big_steps.append(step(f"j{ri}", "j"))
        big_tr.append(fanout(src, f"w{ri}", f"j{ri}", [f"i{k}" for k in range(8)], 2))
    big_wf = wf(big_nodes, big_steps, big_tr, entry="s0")
    c20 = Case()
    f20 = c20.write_wf(big_wf)
    r = run(["workflow", "run", "--store", str(c20.store), "--run-id", "66", str(f20)], timeout=300)
    v = c20.view(r.stdout) if r.stdout.startswith("{") else {}
    check(r.returncode == 1 and v.get("terminal", {}).get("cause") == "step_limit"
          and v.get("used") == "255" and len(v.get("receipts", [])) == 255,
          f"256-charge run stops at 255 with step_limit (batch of 2 unaffordable): "
          f"rc={r.returncode} used={v.get('used')} term={v.get('terminal')} {r.stderr!r}")

    # ---- F: EPIPE on stdout is a write failure, never a rerun --------------
    rfd, wfd = os.pipe()
    os.close(rfd)
    p = subprocess.Popen([BIN, "workflow", "status", "--store", str(c9.store), "--run-id", "41"],
                         stdout=wfd, stderr=subprocess.PIPE, text=True, env=ENV)
    os.close(wfd)
    _, serr = p.communicate(timeout=30)
    check(p.returncode == 1 and "write_failed" in serr,
          f"EPIPE on stdout reported once as write_failed: rc={p.returncode} {serr!r}")

    # ---- B/C: crash-driver cuts at create/Reserve/Dispatch/result-sync ----
    if DRIVER:
        def crash_case(point, run_id, wf_obj, script_rules=None, use_grant=False):
            cc = Case()
            if script_rules is not None:
                cc.script(script_rules)
            ff = cc.write_wf(wf_obj)
            args = ["run", "--store", str(cc.store), "--run-id", str(run_id)]
            if use_grant:
                args += cc.grant()
            args.append(str(ff))
            r = run_bin(DRIVER, args, {"RH_CRASH_POINT": point})
            check(r.returncode == 42, f"crash driver stops at {point}: rc={r.returncode} {r.stderr!r}")
            return cc

        def status_view(cc, rid):
            r = run(["workflow", "status", "--store", str(cc.store), "--run-id", str(rid)])
            return r, (cc.view(r.stdout) if r.stdout.startswith("{") else {})

        # after create: revision 1, nothing charged, resume completes
        cc = crash_case("after_create", 70, LITERAL_FANOUT)
        receipt = cc.store / "h-0000000000000046" / "receipt"
        earlier_receipt = receipt.read_bytes()
        r, v = status_view(cc, 70)
        check(r.returncode == 0 and v.get("revision") == "1" and v.get("used") == "0"
              and v.get("active") == [] and v.get("terminal") is None,
              f"crash after create leaves bare revision 1: {v} {r.stderr!r}")
        initial_session = run(["session", "status", "70", "--store", str(cc.store)])
        check(initial_session.returncode == 0,
              f"original receipt is accepted at revision 1: {initial_session.stderr!r}")
        r = run(["workflow", "resume", "--store", str(cc.store), "--run-id", "70"])
        v = cc.view(r.stdout) if r.stdout.startswith("{") else {}
        check(r.returncode == 0 and v.get("terminal", {}).get("cause") == "succeeded",
              f"resume after create crash completes: {r.returncode} {r.stderr!r}")

        # The public session view is bound to the committed workflow head.
        session_args = ["session", "status", "70", "--store", str(cc.store)]
        status_args = ["workflow", "status", "--store", str(cc.store), "--run-id", "70"]
        def storage_image():
            paths = [cc.store, *sorted(cc.store.rglob("*"))]
            return [(str(p.relative_to(cc.store)), p.lstat().st_mode,
                     p.lstat().st_ino, p.lstat().st_mtime_ns,
                     os.readlink(p) if p.is_symlink() else
                     p.read_bytes() if p.is_file() else None) for p in paths]

        before = storage_image()
        status = run(status_args)
        session_json = run(session_args + ["--output", "json"])
        session_text = run(session_args)
        view = cc.view(status.stdout) if status.returncode == 0 else {}
        projection = json.loads(session_json.stdout).get("session", {}) if session_json.returncode == 0 else {}
        check(status.returncode == session_json.returncode == session_text.returncode == 0
              and not status.stderr and not session_json.stderr and not session_text.stderr
              and projection.get("sessionId") == "70"
              and all(projection.get(k) == view.get(k) for k in ("revision", "digest", "definition", "terminal"))
              and all(str(projection.get(k)) in session_text.stdout for k in ("sessionId", "revision", "digest"))
              and storage_image() == before,
              f"matching session and workflow head are read-only: {projection} {view}")
        saved_receipt = receipt.read_bytes()
        valid_target = cc.dir / "valid-receipt"
        valid_target.write_bytes(saved_receipt)
        valid_target.chmod(0o600)
        for case in ("missing", "corrupt", "symlink", "unsafe mode", "earlier"):
            receipt.unlink()
            if case == "corrupt":
                receipt.write_bytes(saved_receipt[:-1] + bytes([saved_receipt[-1] ^ 1]))
            elif case == "symlink":
                receipt.symlink_to(valid_target)
            elif case == "unsafe mode":
                receipt.write_bytes(saved_receipt)
                receipt.chmod(0o644)
            elif case == "earlier":
                receipt.write_bytes(earlier_receipt)
                receipt.chmod(0o600)
            before = storage_image()
            for output in ([], ["--output", "json"]):
                rejected = run(session_args + output)
                check((rejected.returncode, rejected.stdout, rejected.stderr) ==
                      (1, "", "noko session: error: confirmed receipt unavailable\n"),
                      f"{case} receipt rejected: {rejected.returncode} {rejected.stderr!r}")
            current = run(status_args)
            check(current.returncode == 0 and current.stdout == status.stdout and not current.stderr
                  and storage_image() == before, f"{case} receipt leaves workflow head and storage unchanged")
            if receipt.is_symlink() or receipt.exists():
                receipt.unlink()
            receipt.write_bytes(saved_receipt)
            receipt.chmod(0o600)

        # R4-F2: terminal reopen repairs an absent or stale earlier receipt.
        # Run 70 is terminal here with its current receipt in place.
        current_bytes = receipt.read_bytes()
        cc70 = cc
        launches_before = len(cc70.launches())
        for case in ("stale", "missing"):
            receipt.unlink()
            if case == "stale":
                receipt.write_bytes(earlier_receipt)
                receipt.chmod(0o600)
            gap = run(session_args)
            check((gap.returncode, gap.stdout) == (1, ""), f"{case} terminal receipt is unavailable before repair")
            r = run(["workflow", "resume", "--store", str(cc70.store), "--run-id", "70"])
            check(r.returncode == 0 and receipt.read_bytes() == current_bytes,
                  f"{case} terminal resume republishes the receipt: {r.returncode} {r.stderr!r}")
            fixed = run(session_args)
            check(fixed.returncode == 0 and not fixed.stderr, f"{case} repaired receipt confirms session: {fixed.stderr!r}")
            stat = receipt.stat()
            again = run(["workflow", "resume", "--store", str(cc70.store), "--run-id", "70"])
            stat2 = receipt.stat()
            check(again.returncode == 0 and again.stdout == r.stdout
                  and (stat.st_ino, stat.st_mtime_ns) == (stat2.st_ino, stat2.st_mtime_ns)
                  and receipt.read_bytes() == current_bytes, f"{case} repeat repair writes nothing")
            check(len(cc70.launches()) == launches_before, f"{case} repair adds no launch")
        receipt.unlink()
        receipt.write_bytes(earlier_receipt)
        receipt.chmod(0o600)
        cancel = run(["workflow", "cancel", "--store", str(cc70.store), "--run-id", "70"])
        check(cancel.returncode == 1 and receipt.read_bytes() == current_bytes
              and run(session_args).returncode == 0, f"terminal cancel repairs stale receipt: {cancel.returncode} {cancel.stderr!r}")
        foreign = bytearray(current_bytes)
        foreign[len(foreign) // 2] ^= 1
        receipt.write_bytes(bytes(foreign))
        r = run(["workflow", "resume", "--store", str(cc70.store), "--run-id", "70"])
        check(r.returncode == 1 and r.stdout == "" and receipt.read_bytes() == bytes(foreign)
              and not list(receipt.parent.glob("t-*")) and run(session_args).returncode == 1,
              f"corrupt terminal receipt is rejected and preserved: {r.returncode} {r.stderr!r}")
        receipt.write_bytes(current_bytes)

        # Untrusted objects at the destination are never repaired or replaced,
        # even when their bytes are a valid earlier prefix.
        prefix_target = cc70.dir / "prefix-target"
        prefix_target.write_bytes(earlier_receipt)
        prefix_target.chmod(0o600)
        for case in ("symlink", "hard link", "unsafe mode", "directory"):
            receipt.unlink()
            if case == "symlink":
                receipt.symlink_to(prefix_target)
            elif case == "hard link":
                os.link(prefix_target, receipt)
            elif case == "unsafe mode":
                receipt.write_bytes(earlier_receipt)
                receipt.chmod(0o644)
            else:
                receipt.mkdir()
                (receipt / "inner").write_bytes(b"keep")
            before = storage_image()
            target_before = prefix_target.read_bytes()
            for verb in ("resume", "cancel"):
                r = run(["workflow", verb, "--store", str(cc70.store), "--run-id", "70"])
                check(r.returncode == 1 and r.stdout == "" and storage_image() == before
                      and prefix_target.read_bytes() == target_before
                      and not list(receipt.parent.glob("t-*")),
                      f"{case} receipt blocks terminal {verb} repair untouched: {r.returncode} {r.stderr!r}")
            check(run(session_args).returncode == 1, f"{case} receipt keeps session unavailable")
            if receipt.is_dir() and not receipt.is_symlink():
                (receipt / "inner").unlink()
                receipt.rmdir()
            else:
                receipt.unlink()
            if case == "hard link":
                prefix_target.unlink()
                prefix_target.write_bytes(earlier_receipt)
                prefix_target.chmod(0o600)
            receipt.write_bytes(current_bytes)
            receipt.chmod(0o600)
        check(len(cc70.launches()) == launches_before, "rejected repairs add no launch")

        # Content only image of a store, used where timestamps may legally move.
        def tree_image(store, skip=()):
            image = {}
            for p in [store, *sorted(store.rglob("*"))]:
                rel = str(p.relative_to(store))
                if rel in skip:
                    continue
                if p.is_symlink():
                    image[rel] = ("link", os.readlink(p))
                elif p.is_file():
                    image[rel] = ("file", p.lstat().st_mode, p.read_bytes())
                else:
                    image[rel] = ("dir", p.lstat().st_mode)
            return image

        # Forge a receipt with a valid checksum so only content is judged.
        def forge(data, revision=None, chain=None, run_id=None, binding_bit=None, terminal=None):
            b = bytearray(data)
            if binding_bit is not None:
                b[8 + binding_bit] ^= 1
            if revision is not None:
                b[240:248] = revision.to_bytes(8, "little")
            if chain is not None:
                b[248:280] = chain
            if run_id is not None:
                b[280:288] = run_id.to_bytes(8, "little")
            if terminal is not None:
                b[288:733] = terminal
            b[733:] = hashlib.sha256(bytes(b[:733])).digest()
            return bytes(b)

        cur_rev = int.from_bytes(current_bytes[240:248], "little")
        old_rev = int.from_bytes(earlier_receipt[240:248], "little")
        cur_run = int.from_bytes(current_bytes[280:288], "little")
        flip_chain = bytearray(earlier_receipt[248:280])
        flip_chain[0] ^= 1
        diverged = bytearray(current_bytes[248:280])
        diverged[0] ^= 1
        false_term = bytearray(current_bytes[288:733])
        false_term[72:80] = (cur_rev - 1).to_bytes(8, "little")
        check(len(current_bytes) == 765 and 1 <= old_rev < cur_rev and cur_rev >= 3,
              f"forgery inputs: length {len(current_bytes)} revisions {old_rev} {cur_rev}")
        forged = {
            "empty": b"",
            "truncated by one": current_bytes[:-1],
            "truncated header": current_bytes[:100],
            "extended": current_bytes + b"\0",
            "foreign binding": forge(current_bytes, binding_bit=100),
            "foreign run id": forge(current_bytes, run_id=cur_run + 1),
            "zero revision": forge(earlier_receipt, revision=0),
            "future revision": forge(current_bytes, revision=cur_rev + 1),
            "same revision divergent": forge(current_bytes, chain=bytes(diverged)),
            "false terminal": forge(current_bytes, revision=cur_rev - 1, terminal=bytes(false_term)),
            "wrong prefix chain": forge(earlier_receipt, chain=bytes(flip_chain)),
            "wrong prefix revision": forge(current_bytes, revision=old_rev),
        }
        for case, bad in forged.items():
            receipt.unlink()
            receipt.write_bytes(bad)
            receipt.chmod(0o600)
            before = tree_image(cc70.store)
            for verb in ("resume", "cancel"):
                r = run(["workflow", verb, "--store", str(cc70.store), "--run-id", "70"])
                check(r.returncode == 1 and r.stdout == "" and r.stderr.startswith(f"noko: workflow {verb}: ")
                      and tree_image(cc70.store) == before and receipt.read_bytes() == bad
                      and not list(receipt.parent.glob("t-*")),
                      f"{case} receipt rejects terminal {verb} and is preserved: {r.returncode} {r.stderr!r}")
            gap = run(session_args)
            check((gap.returncode, gap.stdout) == (1, ""), f"{case} receipt keeps session unavailable")
            check(len(cc70.launches()) == launches_before, f"{case} rejection adds no launch")
        receipt.unlink()
        receipt.write_bytes(current_bytes)
        receipt.chmod(0o600)

        # Terminal heads of each kind. Save an earlier receipt at the crash,
        # finish the run and save the frozen view, receipt, journal and launches.
        def terminal_case(label, rid, point, wf_obj, rules, use_grant, finisher):
            tc = crash_case(point, rid, wf_obj, rules, use_grant)
            rpath = tc.store / ("h-%016x" % rid) / "receipt"
            early = rpath.read_bytes() if rpath.exists() else None
            grant = tc.grant() if use_grant else []
            fin = run(["workflow", finisher, "--store", str(tc.store), "--run-id", str(rid), *grant])
            sv = run(["workflow", "status", "--store", str(tc.store), "--run-id", str(rid)])
            frozen = sv.stdout
            cause = tc.view(frozen).get("terminal", {}).get("cause") if frozen.startswith("{") else None
            final = rpath.read_bytes()
            check(sv.returncode == 0 and fin.returncode in (0, 1, 130) and final != early and len(final) == 765,
                  f"{label} terminal fixture: {fin.returncode} {fin.stderr!r}")
            image = tree_image(tc.store, skip=("h-%016x/receipt" % rid,))
            used_launches = tc.launches()
            for how in ("earlier", "missing"):
                for verb in ("resume", "cancel"):
                    if rpath.exists() or rpath.is_symlink():
                        rpath.unlink()
                    if how == "earlier" and early is not None:
                        rpath.write_bytes(early)
                        rpath.chmod(0o600)
                    elif how == "earlier":
                        continue
                    vgrant = grant if verb == "resume" else []
                    r = run(["workflow", verb, "--store", str(tc.store), "--run-id", str(rid), *vgrant])
                    if verb == "resume":
                        want_rc = {"succeeded": 0, "cancelled": 130, "timeout": 124}.get(cause, 1)
                    else:
                        want_rc = 0 if cause == "cancelled" else 1
                    check((r.returncode, r.stdout, r.stderr) == (want_rc, frozen, "")
                          and rpath.read_bytes() == final
                          and tree_image(tc.store, skip=("h-%016x/receipt" % rid,)) == image
                          and tc.launches() == used_launches and not list(rpath.parent.glob("t-*")),
                          f"{label} {how} {verb} repairs and returns the frozen view: {r.returncode} {r.stderr!r}")
                    check(run(["session", "status", str(rid), "--store", str(tc.store)]).returncode == 0,
                          f"{label} {how} {verb} confirms the session")
                    st1 = rpath.stat()
                    r2 = run(["workflow", verb, "--store", str(tc.store), "--run-id", str(rid), *vgrant])
                    st2 = rpath.stat()
                    check((r2.returncode, r2.stdout) == (r.returncode, r.stdout)
                          and (st1.st_ino, st1.st_mtime_ns) == (st2.st_ino, st2.st_mtime_ns)
                          and rpath.read_bytes() == final and tc.launches() == used_launches,
                          f"{label} {how} {verb} repeat writes and launches nothing")
            return tc, rpath, final, frozen, cause

        green = [{"prompt": "ask", "action": "reply", "text": "green"}]
        _, _, _, _, cause = terminal_case("success", 201, "after_create", LITERAL_FANOUT, None, False, "resume")
        check(cause == "succeeded", f"success head cause: {cause}")
        _, _, _, _, cause = terminal_case("cancelled", 202, "after_create", LITERAL_FANOUT, None, False, "cancel")
        check(cause == "cancelled", f"cancelled head cause: {cause}")
        _, _, _, _, cause = terminal_case("ambiguous", 203, "after_dispatch", LITERAL_FANOUT, None, False, "resume")
        check(cause == "ambiguous", f"ambiguous head cause: {cause}")
        tc, _, _, _, cause = terminal_case("dispatched agent", 204, "after_result_sync", CHAIN, green, True, "resume")
        check(cause == "ambiguous" and len(tc.launches()) == 1,
              f"dispatched agent ambiguous head launched once: {cause} {tc.launches()}")

        # Terminal repair failure reports no view, then retry heals untouched.
        tc, rpath, final, frozen, _ = terminal_case("obstruction base", 205, "after_create", LITERAL_FANOUT, None, False, "resume")
        for verb in ("resume", "cancel"):
            rpath.unlink()
            rpath.mkdir()
            (rpath / "inner").write_bytes(b"keep")
            used_launches = tc.launches()
            before = tree_image(tc.store)
            r = run(["workflow", verb, "--store", str(tc.store), "--run-id", "205"])
            check(r.returncode == 1 and r.stdout == "" and r.stderr.startswith(f"noko: workflow {verb}: ")
                  and tree_image(tc.store) == before and not list(rpath.parent.glob("t-*")),
                  f"terminal {verb} repair failure reports no view: {r.returncode} {r.stderr!r}")
            check(run(["session", "status", "205", "--store", str(tc.store)]).returncode == 1,
                  f"terminal {verb} failure keeps session unavailable")
            (rpath / "inner").unlink()
            rpath.rmdir()
            r = run(["workflow", verb, "--store", str(tc.store), "--run-id", "205"])
            check(r.stdout == frozen and r.returncode == (0 if verb == "resume" else 1) and r.stderr == ""
                  and rpath.read_bytes() == final and tc.launches() == used_launches
                  and run(["session", "status", "205", "--store", str(tc.store)]).returncode == 0,
                  f"terminal {verb} retry heals without execution: {r.returncode} {r.stderr!r}")

        # Idle repair at before_initial_receipt, ahead of any append.
        def initial_case(rid, wf_obj, rules, use_grant):
            ic = crash_case("before_initial_receipt", rid, wf_obj, rules, use_grant)
            ipath = ic.store / ("h-%016x" % rid) / "receipt"
            sr, sv = status_view(ic, rid)
            check(not ipath.exists() and sr.returncode == 0 and sv.get("revision") == "1"
                  and sv.get("used") == "0" and sv.get("active") == [] and ic.launches() == [],
                  f"initial crash {rid} is revision one, unused, unlaunched and receiptless: {sv}")
            check(run(["session", "status", str(rid), "--store", str(ic.store)]).returncode == 1,
                  f"initial crash {rid} session unavailable before repair")
            return ic, ipath

        # Grant refusal changes nothing, including the missing receipt.
        ic, ipath = initial_case(301, CHAIN, green, True)
        before = tree_image(ic.store)
        wrong = ic.grant() + ["--model", "other-model"]
        for label, grant in (("absent", []), ("mismatched", wrong)):
            r = run(["workflow", "resume", "--store", str(ic.store), "--run-id", "301", *grant])
            check((r.returncode, r.stdout, r.stderr) == (1, "", err("resume", "denied"))
                  and tree_image(ic.store) == before and not ipath.exists() and ic.launches() == [],
                  f"{label} grant leaves the initial storage untouched: {r.returncode} {r.stderr!r}")
        r = run(["workflow", "resume", "--store", str(ic.store), "--run-id", "301", *ic.grant()])
        v = ic.view(r.stdout) if r.stdout.startswith("{") else {}
        check(r.returncode == 0 and v.get("terminal", {}).get("cause") == "succeeded" and ipath.exists()
              and len(ic.launches()) == 1
              and run(["session", "status", "301", "--store", str(ic.store)]).returncode == 0,
              f"granted resume publishes the initial receipt and launches once: {r.returncode} {r.stderr!r}")

        # Cancel at revision one repairs through the cancelled commit, no launch.
        ic, ipath = initial_case(302, LITERAL_FANOUT, None, False)
        r = run(["workflow", "cancel", "--store", str(ic.store), "--run-id", "302"])
        v = ic.view(r.stdout) if r.stdout.startswith("{") else {}
        check(r.returncode == 0 and v.get("terminal", {}).get("cause") == "cancelled" and ipath.exists()
              and ic.launches() == []
              and run(["session", "status", "302", "--store", str(ic.store)]).returncode == 0,
              f"cancel at revision one publishes a receipt without launch: {r.returncode} {r.stderr!r}")

        # Obstructed idle resume stops at revision one before any append and
        # retry heals it by normal completion.
        ic, ipath = initial_case(303, LITERAL_FANOUT, None, False)
        ipath.mkdir()
        (ipath / "inner").write_bytes(b"keep")
        before = tree_image(ic.store)
        r = run(["workflow", "resume", "--store", str(ic.store), "--run-id", "303"])
        sr, sv = status_view(ic, 303)
        check((r.returncode, r.stdout, r.stderr) == (1, "", err("resume", "io_acknowledge"))
              and sr.returncode == 0 and sv.get("revision") == "1" and sv.get("used") == "0"
              and sv.get("active") == [] and sv.get("terminal") is None
              and ic.launches() == [] and not list(ipath.parent.glob("t-*"))
              and tree_image(ic.store) == before,
              f"obstructed idle resume stops before any append: {r.returncode} {r.stderr!r} {sv.get('revision')}")
        check(run(["session", "status", "303", "--store", str(ic.store)]).returncode == 1,
              "obstructed idle resume keeps session unavailable")
        (ipath / "inner").unlink()
        ipath.rmdir()
        r = run(["workflow", "resume", "--store", str(ic.store), "--run-id", "303"])
        v = ic.view(r.stdout) if r.stdout.startswith("{") else {}
        check(r.returncode == 0 and v.get("terminal", {}).get("cause") == "succeeded" and ipath.exists()
              and run(["session", "status", "303", "--store", str(ic.store)]).returncode == 0,
              f"idle resume retry after obstruction removal heals: {r.returncode} {r.stderr!r}")

        # Obstructed cancel commits the cancelled revision two before the
        # publication fails. Retry heals that same head without new work.
        ic, ipath = initial_case(304, LITERAL_FANOUT, None, False)
        ipath.mkdir()
        (ipath / "inner").write_bytes(b"keep")
        r = run(["workflow", "cancel", "--store", str(ic.store), "--run-id", "304"])
        sr, sv = status_view(ic, 304)
        frozen = sr.stdout
        check((r.returncode, r.stdout, r.stderr) == (1, "", err("cancel", "io_acknowledge"))
              and sr.returncode == 0 and sv.get("revision") == "2" and sv.get("used") == "0"
              and sv.get("active") == [] and sv.get("terminal", {}).get("cause") == "cancelled"
              and ic.launches() == [] and not list(ipath.parent.glob("t-*"))
              and (ipath / "inner").read_bytes() == b"keep",
              f"obstructed cancel commits revision two without receipt: {r.returncode} {r.stderr!r} {sv.get('revision')}")
        again_r, again = status_view(ic, 304)
        check(again_r.stdout == frozen and again == sv,
              "obstructed cancel head is immutable on re-read")
        check(run(["session", "status", "304", "--store", str(ic.store)]).returncode == 1,
              "obstructed cancel keeps session unavailable")
        (ipath / "inner").unlink()
        ipath.rmdir()
        receipt_key = "h-%016x/receipt" % 304
        image = {k: x for k, x in tree_image(ic.store).items() if k != receipt_key}
        r = run(["workflow", "cancel", "--store", str(ic.store), "--run-id", "304"])
        sr, sv = status_view(ic, 304)
        check(r.returncode == 0 and r.stdout == frozen and r.stderr == "" and ipath.is_file()
              and sv.get("revision") == "2" and sv.get("used") == "0" and ic.launches() == []
              and tree_image(ic.store, skip=(receipt_key,)) == image
              and run(["session", "status", "304", "--store", str(ic.store)]).returncode == 0,
              f"cancel retry heals the same revision without execution: {r.returncode} {r.stderr!r}")
        stat = ipath.stat()
        healed = ipath.read_bytes()
        r = run(["workflow", "cancel", "--store", str(ic.store), "--run-id", "304"])
        after = ipath.stat()
        check(r.returncode == 0 and r.stdout == frozen and ipath.read_bytes() == healed
              and (after.st_ino, after.st_mtime_ns) == (stat.st_ino, stat.st_mtime_ns),
              "repeated cancel leaves the healed receipt stable")

        # An initial publication failure leaves revision one without a receipt.
        cc = crash_case("before_initial_receipt", 90, LITERAL_FANOUT)
        receipt90 = cc.store / ("h-%016x" % 90) / "receipt"
        check(not receipt90.exists(), "initial publication crash leaves no receipt")
        r = run(["workflow", "resume", "--store", str(cc.store), "--run-id", "90"])
        v = cc.view(r.stdout) if r.stdout.startswith("{") else {}
        check(r.returncode == 0 and v.get("terminal", {}).get("cause") == "succeeded"
              and run(["session", "status", "90", "--store", str(cc.store)]).returncode == 0,
              f"idle recovery publishes the missing receipt: {r.returncode} {r.stderr!r}")

        # after Reserve: reserved entry persisted; resume replaces and completes
        cc = crash_case("after_reserve", 71, LITERAL_FANOUT)
        r, v = status_view(cc, 71)
        act = v.get("active", [])
        check(r.returncode == 0 and len(act) == 1 and act[0]["phase"] == "reserved"
              and v.get("used") == "1",
              f"crash after Reserve persists the reservation: {act} used={v.get('used')}")
        r = run(["workflow", "resume", "--store", str(cc.store), "--run-id", "71"])
        v = cc.view(r.stdout) if r.stdout.startswith("{") else {}
        check(r.returncode == 0 and v.get("terminal", {}).get("cause") == "succeeded"
              and v.get("used") == "4",
              f"resume after Reserve crash completes without extra charge: {v.get('used')} {r.stderr!r}")

        # A real rename failure during committed recovery retains the new head.
        cc = crash_case("after_reserve", 171, LITERAL_FANOUT)
        host = cc.store / ("h-%016x" % 171)
        receipt = host / "receipt"
        receipt.unlink()
        receipt.mkdir()
        before_r, before = status_view(cc, 171)
        r = run(["workflow", "resume", "--store", str(cc.store), "--run-id", "171"])
        check((r.returncode, r.stdout, r.stderr) == (1, "", err("resume", "io_acknowledge")),
              f"recovery receipt rename failure is reported: {r.returncode} {r.stdout!r} {r.stderr!r}")
        after_r, after = status_view(cc, 171)
        check(before_r.returncode == 0 and after_r.returncode == 0
              and int(after.get("revision", "0")) == int(before.get("revision", "0")) + 1
              and after.get("used") == before.get("used") == "1"
              and all(x.get("phase") != "dispatched" for x in after.get("active", [])),
              f"recovery commits once without dispatch or charge: {before} -> {after}")
        check(not list(host.glob("t-*")), "failed recovery removes receipt staging file")
        session = run(["session", "status", "171", "--store", str(cc.store)])
        check(session.returncode == 1 and session.stdout == "" and "unavailable" in session.stderr,
              f"obstructed recovery receipt is unavailable: {session.returncode} {session.stderr!r}")
        receipt.rmdir()
        r = run(["workflow", "resume", "--store", str(cc.store), "--run-id", "171"])
        v = cc.view(r.stdout) if r.stdout.startswith("{") else {}
        check(r.returncode == 0 and v.get("used") == "4"
              and v.get("terminal", {}).get("cause") == "succeeded",
              f"recovery resumes without a second charge: {v} {r.stderr!r}")
        session = run(["session", "status", "171", "--store", str(cc.store)])
        check(session.returncode == 0, f"resumed recovery publishes receipt: {session.stderr!r}")

        # after Dispatch (literal): dispatched freezes ambiguous on resume
        cc = crash_case("after_dispatch", 72, LITERAL_FANOUT)
        r, v = status_view(cc, 72)
        act = v.get("active", [])
        check(r.returncode == 0 and len(act) == 1 and act[0]["phase"] == "dispatched",
              f"crash after Dispatch persists dispatched entry: {act}")
        r = run(["workflow", "resume", "--store", str(cc.store), "--run-id", "72"])
        v = cc.view(r.stdout) if r.stdout.startswith("{") else {}
        check(r.returncode == 1 and v.get("terminal", {}).get("cause") == "ambiguous"
              and len(v.get("terminal", {}).get("uncertain", [])) == 1,
              f"dispatched crash freezes ambiguous on resume: {v.get('terminal')}")

        # after result sync (agent): blob staged, journal still dispatched;
        # resume freezes ambiguous with zero relaunch
        cc = crash_case("after_result_sync", 73, CHAIN,
                        [{"prompt": "ask", "action": "reply", "text": "green"}], use_grant=True)
        blobs = list((cc.store / ("h-%016x" % 73)).glob("r-*"))
        check(len(blobs) == 1 and blobs[0].read_bytes() == b"green",
              f"crash after result sync leaves the staged blob: {blobs}")
        r, v = status_view(cc, 73)
        act = v.get("active", [])
        check(len(act) == 1 and act[0]["phase"] == "dispatched",
              f"crash after result sync leaves journal dispatched: {act}")
        check(len(cc.launches()) == 1, "result-sync crash launched exactly once")
        r = run(["workflow", "resume", "--store", str(cc.store), "--run-id", "73", *cc.grant()])
        v = cc.view(r.stdout) if r.stdout.startswith("{") else {}
        check(v.get("terminal", {}).get("cause") == "ambiguous"
              and len(v.get("terminal", {}).get("uncertain", [])) == 1
              and len(cc.launches()) == 1,
              f"result-sync crash freezes ambiguous, zero relaunch: {v.get('terminal')}")

        # after receipt commit (agent): receipt persisted; resume finishes
        # the route with no relaunch
        cc = crash_case("after_receipt_commit:2", 74, CHAIN,
                        [{"prompt": "ask", "action": "reply", "text": "green"}], use_grant=True)
        check(len(cc.launches()) == 1, "receipt-commit crash launched exactly once")
        r = run(["workflow", "resume", "--store", str(cc.store), "--run-id", "74", *cc.grant()])
        v = cc.view(r.stdout) if r.stdout.startswith("{") else {}
        check(r.returncode == 0 and v.get("terminal", {}).get("cause") == "succeeded"
              and len(cc.launches()) == 1,
              f"resume after receipt-commit crash finishes without relaunch: {r.returncode} {r.stderr!r}")
        check(any(x["disposition"] == "success" for x in v.get("receipts", [])),
              "agent receipt survives the crash at receipt commit")

        # width-1 crash after child 0 commits and child 1 reserves:
        # resume executes only child 1 and completes the ordered join.
        wf_w1_agent = wf([lit("seed", "go"), node("ag", "agent"), node("cp", "pass")],
                         [step("start", "seed"), step("each", "ag"), step("end", "cp")],
                         [fanout("start", "each", "end", ["left", "right"], 1)])
        cc = crash_case("after_reserve:3", 83, wf_w1_agent,
                        [{"prompt": "left", "action": "reply", "text": "left-out"},
                         {"prompt": "right", "action": "reply", "text": "right-out"}],
                        use_grant=True)
        check([x.get("prompt") for x in cc.launches()] == ["left"],
              f"width-1 crash after child 0 commits launched only child 0: {cc.launches()}")
        r, v = status_view(cc, 83)
        act = v.get("active", [])
        check(len(act) == 1 and act[0]["phase"] == "reserved" and act[0]["key"][-2] == "1",
              f"width-1 crash leaves child 1 reserved: {act}")
        check(any(x["disposition"] == "success" and x["key"][-2] == "0" for x in v.get("receipts", [])),
              f"width-1 child 0 receipt retained at crash: {v.get('receipts')}")
        r = run(["workflow", "resume", "--store", str(cc.store), "--run-id", "83", *cc.grant()])
        v = cc.view(r.stdout) if r.stdout.startswith("{") else {}
        check(r.returncode == 0 and v.get("terminal", {}).get("cause") == "succeeded"
              and v.get("terminal", {}).get("sink", {}).get("hash") == sha(b'["left-out","right-out"]'),
              f"width-1 resume completes the ordered join: {r.returncode} {v.get('terminal')} {r.stderr!r}")
        check([x.get("prompt") for x in cc.launches()] == ["left", "right"],
              f"width-1 resume launched only child 1 (child 0 never relaunched): {cc.launches()}")

        # restart with stale/duplicate reply injection into deliver():
        # crash after Reserve, then resume under the driver with every
        # envelope field mutated before the genuine delivery.
        cc = crash_case("after_reserve", 84, CHAIN,
                        [{"prompt": "ask", "action": "reply", "text": "green"}], use_grant=True)
        check(len(cc.launches()) == 0, "inject-after-reserve crash launched nothing yet")
        r = run_bin(DRIVER, ["resume", "--store", str(cc.store), "--run-id", "84", *cc.grant()],
                    {"RH_INJECT_REPLY": "1"})
        v = cc.view(r.stdout) if r.stdout.startswith("{") else {}
        check(r.returncode == 0 and v.get("terminal", {}).get("cause") == "succeeded"
              and len(cc.launches()) == 1,
              f"restart resume with injected stale replies settles genuine reply: {r.returncode} {r.stderr!r}")

        # cancel before Dispatch: the reserved ticket is Unlaunched,
        # never Uncertain, with no uncertain keys.
        cc = crash_case("after_reserve", 85, LITERAL_FANOUT)
        r = run(["workflow", "cancel", "--store", str(cc.store), "--run-id", "85"])
        v = cc.view(r.stdout) if r.stdout.startswith("{") else {}
        term = v.get("terminal", {})
        check(r.returncode == 0 and term.get("cause") == "cancelled"
              and term.get("uncertain", []) == []
              and any(x["disposition"] == "unlaunched" for x in v.get("receipts", [])),
              f"cancel before Dispatch freezes Unlaunched with no uncertain keys: {r.returncode} {term} {v.get('receipts')} {r.stderr!r}")

        # ---- F: boot change, clock regression, exact expiry on takeover ----
        def takeover_case(env_extra, label, want_cause, want_rc):
            cc = crash_case("after_dispatch", 75, LITERAL_FANOUT)
            env = {"RH_STORE": str(cc.store), "RH_RUN_ID": "75", **env_extra}
            r = run_bin(DRIVER, ["resume", "--store", str(cc.store), "--run-id", "75"], env)
            v = cc.view(r.stdout) if r.stdout.startswith("{") else {}
            term = v.get("terminal", {})
            check(r.returncode == want_rc and term.get("cause") == want_cause
                  and len(term.get("uncertain", [])) == 1,
                  f"{label}: rc={r.returncode} term={term} {r.stderr!r}")

        takeover_case({"RH_FAKE_BOOT": "1"}, "boot change on takeover freezes timeout", "timeout", 124)
        takeover_case({"RH_FAKE_NOW": "regress"}, "clock regression on takeover freezes timeout", "timeout", 124)

        # exact expiry at a Reserved entry: remaining hits zero at
        # now == start+deadline, so recovery freezes timeout with the
        # reservation charge retained and nothing dispatched
        cc = crash_case("after_reserve", 76, LITERAL_FANOUT)
        env = {"RH_STORE": str(cc.store), "RH_RUN_ID": "76", "RH_FAKE_NOW": "exact"}
        r = run_bin(DRIVER, ["resume", "--store", str(cc.store), "--run-id", "76"], env)
        v = cc.view(r.stdout) if r.stdout.startswith("{") else {}
        check(r.returncode == 124 and v.get("terminal", {}).get("cause") == "timeout"
              and v.get("used") == "1",
              f"exact expiry on takeover freezes timeout, charge retained: rc={r.returncode} "
              f"used={v.get('used')} term={v.get('terminal')} {r.stderr!r}")
    else:
        check(False, "crash driver path supplied to tests/check.py as argv[2]")

    # ---- B: competing resumes race for one owner ---------------------------
    # Both resumes are spawned against the same reserved crash state.
    # Exactly one ownership acquisition wins; the loser either sees
    # Busy immediately or the already-terminal frozen view. Either
    # way the reservation is replaced once, charged once, and the
    # final state is the single succeeded terminal.
    if DRIVER:
        cc = crash_case("after_reserve", 80, LITERAL_FANOUT)
        p1 = spawn(["workflow", "resume", "--store", str(cc.store), "--run-id", "80"])
        p2 = spawn(["workflow", "resume", "--store", str(cc.store), "--run-id", "80"])
        c1, o1, e1 = finish(p1)
        c2, o2, e2 = finish(p2)
        results = [(c1, o1, e1), (c2, o2, e2)]
        wins = [r for r in results if r[0] == 0 and r[1].startswith("{")]
        losses_ok = all(r[0] == 0 or (r[0] == 1 and "busy" in r[2]) for r in results)
        check(len(wins) >= 1 and losses_ok,
              f"competing resumes resolve to one owner: {[(r[0], r[2].strip()) for r in results]}")
        r, v = status_view(cc, 80)
        check(v.get("terminal", {}).get("cause") == "succeeded" and v.get("used") == "4",
              f"competing resumes charge the reservation once: used={v.get('used')} term={v.get('terminal')}")

    # ---- G: exec/start failure is never certified as no-effect -------------
    # The spawn machinery starts but the executable cannot run: the
    # outcome is unverified, so the key freezes Uncertain (never a
    # synthetic Internal/no-effect claim) and is never retried.
    c21 = Case()
    c21.script([{"prompt": "ask", "action": "reply", "text": "green"}])
    ff21 = c21.write_wf(CHAIN)
    missing_grant = ["--authorize-launch", "--claude", "/nonexistent-runhost-claude-xyz",
                     "--workdir", str(c21.wd), "--home", str(c21.home)]
    r = run(["workflow", "run", "--store", str(c21.store), "--run-id", "81", *missing_grant, str(ff21)])
    v = c21.view(r.stdout) if r.stdout.startswith("{") else {}
    check(r.returncode == 1 and v.get("terminal", {}).get("cause") == "ambiguous"
          and len(v.get("terminal", {}).get("uncertain", [])) == 1,
          f"exec failure freezes uncertain, never certified no-effect: rc={r.returncode} term={v.get('terminal')} {r.stderr!r}")
    check(c21.launches() == [], "worker-start failure launched no child")
    r2 = run(["workflow", "resume", "--store", str(c21.store), "--run-id", "81"])
    check(r2.returncode == 1 and c21.launches() == [],
          f"uncertain terminal never retries the failed start: rc={r2.returncode} {r2.stderr!r}")


if __name__ == "__main__":
    sys.exit(main())
