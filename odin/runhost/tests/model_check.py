#!/usr/bin/env python3
"""Process fixtures for in-place model selection (`noko workflow model ...`).

Usage: python model_check.py ABSOLUTE_PATH_TO_NOKO

The real binary runs against the offline scripted Claude fixture
(odin/flowrun/tests/claude_fixture.py): no network, no provider, no
credential. The fixture records the exact argv of every launch, so the
model each child actually received is observed independently of the code
under test. Synchronization uses the fixture's rendezvous files and the
journal, never sleeps as evidence.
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
    sys.exit("usage: model_check.py ABSOLUTE_PATH_TO_NOKO [ABSOLUTE_PATH_TO_DRIVER_NOKO]")
BIN = sys.argv[1]
# Same sources built with -define:RUNHOST_DRIVER=true: deterministic crash cuts
# selected by RH_CRASH_POINT. Never used for the ordinary cases.
DRIVER = sys.argv[2] if len(sys.argv) == 3 else None
ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "odin/runhost"))
from scratch import active_run

WORK = Path(tempfile.mkdtemp(prefix="model-check-", dir=active_run() or (ROOT / ".raven").resolve(strict=True)))
ENV = {"PATH": "/usr/bin:/bin"}
BASE, ALT = "fixture-switch", "fixture-switch-alt"

failures = []
checked = 0
procs = []


def check(cond, what):
    global checked
    checked += 1
    if not cond:
        failures.append(what)
        print(f"FAIL: {what}", flush=True)


def run(args, timeout=30, binary=None, crash=None):
    env = dict(ENV, RH_CRASH_POINT=crash) if crash else ENV
    return subprocess.run([binary or BIN, *args], capture_output=True, text=True, timeout=timeout, env=env)


def spawn(args):
    p = subprocess.Popen([BIN, *args], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=ENV)
    procs.append(p)
    return p


def finish(p, timeout=30):
    out, err = p.communicate(timeout=timeout)
    return p.returncode, out, err


def wait_for(path, timeout=25):
    deadline = time.time() + timeout
    while time.time() < deadline:
        if Path(path).exists():
            return True
        time.sleep(0.01)
    return False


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


# start -> a -> b -> end : two ordinary agent steps in sequence.
TWO = wf(
    [lit("askn", "ask"), node("ag", "agent"), node("cp", "pass")],
    [step("start", "askn"), step("a", "ag"), step("b", "ag"), step("end", "cp")],
    [local("start", "a"), local("a", "b"), local("b", "end")],
)

# One worker step dispatched repeatedly, one item at a time.
SERIAL_FANOUT = wf(
    [lit("seed", "go"), node("ag", "agent"), node("cp", "pass")],
    [step("start", "seed"), step("each", "ag"), step("end", "cp")],
    [fanout("start", "each", "end", ["left", "right"], 1)],
)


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

    def grant(self, model=BASE, alt=ALT):
        g = ["--authorize-launch", "--claude", str(self.claude),
             "--workdir", str(self.wd), "--home", str(self.home)]
        if model:
            g += ["--model", model]
        if alt:
            g += ["--allow-model", alt]
        return g

    def write_wf(self, obj, name="wf.json"):
        p = self.dir / name
        p.write_text(json.dumps(obj))
        return p

    def launches(self):
        log = self.home / "launches.log"
        if not log.exists():
            return []
        return [json.loads(l) for l in log.read_text().splitlines() if l.strip()]

    def models(self):
        """The model each launched child actually received, in launch order."""
        out = []
        for rec in self.launches():
            argv = rec["argv"]
            out.append(argv[argv.index("--model") + 1] if "--model" in argv else None)
        return out

    def host(self, run_id):
        return self.store / ("h-%016x" % run_id)

    def hist_bytes(self, run_id):
        return (self.host(run_id) / "models.hist").read_bytes()

    def base(self, run_id):
        return ["--store", str(self.store), "--run-id", str(run_id)]

    def inspect(self, run_id):
        r = run(["workflow", "model", "inspect", *self.base(run_id)])
        return r, (json.loads(r.stdout) if r.stdout.startswith("{") else {})

    def set(self, run_id, rev, steps, model, **kw):
        args = ["workflow", "model", "set", *self.base(run_id), "--if-revision", str(rev)]
        for s in steps:
            args += ["--step", s]
        args += ["--model", model]
        r = run(args, **kw)
        return r, (json.loads(r.stdout) if r.stdout.startswith("{") else {})


def err(verb, code):
    return f"noko: workflow {verb}: {code}\n"


def effects(view, rev):
    row = view["requests"][rev - 1]
    return {e["step"]: e for e in row["effects"]}


def case_live_switch():
    """Switch one step while the owner holds the run and a sibling is in flight."""
    c = Case()
    c.script([
        {"prompt": "ask", "action": "gate", "key": "A", "text": "second"},
        {"prompt": "second", "action": "gate", "key": "B", "text": "done"},
    ])
    f = c.write_wf(TWO)
    p = spawn(["workflow", "run", *c.base(7), *c.grant(), str(f)])
    check(wait_for(c.home / "launch-A"), "step a launches")
    check(c.models() == [BASE], f"in-flight step a runs the sealed base: {c.models()}")
    r, v = c.inspect(7)
    check(r.returncode == 0 and v.get("model_revision") == "0" and v.get("base") == BASE
          and v.get("alternate") == ALT, f"inspect works while owner holds the run: {r.returncode} {r.stderr!r}")
    steps = {s["step"]: s for s in v.get("steps", [])}
    check(set(steps) == {"a", "b"} and steps["a"]["desired"] == BASE and steps["b"]["desired"] == BASE
          and steps["a"]["last_dispatched"] == BASE and steps["b"]["last_dispatched"] is None,
          f"inspect reports desired and last dispatched models: {steps}")
    # Live external request while the owner is blocked on the child.
    r, v = c.set(7, 0, ["b"], ALT)
    check(r.returncode == 0 and v.get("result", {}).get("outcome") == "appended"
          and v["result"]["revision"] == "1", f"live set accepted: {r.returncode} {r.stderr!r} {r.stdout[:200]!r}")
    check(effects(v, 1)["b"]["effect"] == "pending" and effects(v, 1)["b"]["old"] == BASE
          and effects(v, 1)["b"]["new"] == ALT, "request is pending with old/new audit")
    steps = {s["step"]: s for s in v["steps"]}
    check(steps["b"]["desired"] == ALT and steps["a"]["desired"] == BASE,
          "only the selected step's desired model changed")
    # A request for the in-flight step cannot alter the running child.
    r, v = c.set(7, 1, ["a"], ALT)
    check(r.returncode == 0 and effects(v, 2)["a"]["effect"] == "pending",
          f"in-flight request is pending, not dispatched: {r.stdout[:200]!r}")
    check(c.models() == [BASE], "in-flight child still has the old model")
    (c.home / "release-A").touch()
    check(wait_for(c.home / "launch-B"), "step b launches")
    check(c.models() == [BASE, ALT], f"next dispatch uses the new model, a kept the old: {c.models()}")
    # Arguments other than the model are identical between the two launches.
    la = c.launches()
    strip = lambda argv: [x for i, x in enumerate(argv) if x != "--model" and (i == 0 or argv[i - 1] != "--model")]
    check(strip(la[0]["argv"]) == strip(la[1]["argv"]), "all non-model argv unchanged")
    check(la[0]["cwd"] == la[1]["cwd"] and la[0]["env"].get("HOME") == la[1]["env"].get("HOME"),
          "working directory and home unchanged")
    try:
        sent = json.loads(la[1]["stdin"])
        sent_text = [b["text"] for b in sent["message"]["content"] if b.get("type") == "text"]
    except (ValueError, KeyError, TypeError):
        sent, sent_text = None, None
    check(sent is not None and sent.get("type") == "user" and sent_text == ["second"],
          f"exact context carried by the verified output: {la[1]['stdin']!r}")
    (c.home / "release-B").touch()
    code, out, serr = finish(p)
    view = json.loads(out) if out.startswith("{") else {}
    check(code == 0 and view.get("terminal", {}).get("cause") == "succeeded", f"run succeeds: {code} {serr!r}")
    check(len(c.launches()) == 2, "each step started exactly once")
    r, v = c.inspect(7)
    steps = {s["step"]: s for s in v.get("steps", [])}
    check(v.get("terminal") is True and effects(v, 1)["b"]["effect"] == "dispatched"
          and effects(v, 2)["a"]["effect"] == "unused", f"effects at terminal: {v.get('requests')}")
    check(steps["b"]["last_dispatched"] == ALT and steps["a"]["last_dispatched"] == BASE,
          "last dispatched models are reported per step")
    # Terminal requests are refused without any mutation.
    before = c.hist_bytes(7)
    r, v = c.set(7, 2, ["b"], BASE)
    check((r.returncode, r.stdout, r.stderr) == (1, "", err("model set", "terminal")),
          f"terminal set refused: {r.returncode} {r.stderr!r}")
    check(c.hist_bytes(7) == before, "terminal refusal leaves history byte-identical")
    # Resume of a terminal run keeps the same history and starts nothing.
    r = run(["workflow", "resume", *c.base(7), *c.grant()])
    check(r.returncode == 0 and len(c.launches()) == 2, f"terminal resume starts nothing: {r.returncode} {r.stderr!r}")
    check(c.hist_bytes(7) == before, "history survives reopen")


def case_serial_fanout():
    """The same worker step dispatches again: item two takes the new model."""
    c = Case()
    c.script([
        {"prompt": "left", "action": "gate", "key": "L", "text": "left-out"},
        {"prompt": "right", "action": "gate", "key": "R", "text": "right-out"},
    ])
    f = c.write_wf(SERIAL_FANOUT)
    p = spawn(["workflow", "run", *c.base(3), *c.grant(), str(f)])
    check(wait_for(c.home / "launch-L"), "first item launches")
    r, v = c.set(3, 0, ["each"], ALT)
    check(r.returncode == 0 and effects(v, 1)["each"]["effect"] == "pending", f"fanout set pending: {r.stdout[:160]!r}")
    check(c.models() == [BASE], "first item keeps the old model")
    (c.home / "release-L").touch()
    check(wait_for(c.home / "launch-R"), "second item launches")
    check(c.models() == [BASE, ALT], f"second item uses the new model: {c.models()}")
    (c.home / "release-R").touch()
    code, out, serr = finish(p)
    check(code == 0, f"fanout run succeeds: {code} {serr!r}")
    r, v = c.inspect(3)
    check(effects(v, 1)["each"]["effect"] == "dispatched", "fanout request reported dispatched")


def case_refusals():
    c = Case()
    c.script([{"prompt": "ask", "action": "gate", "key": "A", "text": "second"},
              {"prompt": "second", "action": "reply", "text": "done"}])
    f = c.write_wf(TWO)
    p = spawn(["workflow", "run", *c.base(1), *c.grant(), str(f)])
    check(wait_for(c.home / "launch-A"), "refusal case reaches the gated step")
    base_args = ["workflow", "model", "set", *c.base(1)]

    def refuse(args, code, want, what):
        before = c.hist_bytes(1)
        r = run(args)
        check((r.returncode, r.stdout, r.stderr) == (code, "", want), f"{what}: {r.returncode} {r.stdout!r} {r.stderr!r}")
        check(c.hist_bytes(1) == before, f"{what}: history unchanged")

    refuse([*base_args, "--if-revision", "0", "--step", "b", "--model", "other-model"], 1,
           err("model set", "unauthorized_model"), "unauthorized model")
    refuse([*base_args, "--if-revision", "0", "--step", "nope", "--model", ALT], 1,
           err("model set", "unknown_step"), "unknown step")
    refuse([*base_args, "--if-revision", "0", "--step", "start", "--model", ALT], 1,
           err("model set", "not_agent_step"), "non-agent step")
    refuse([*base_args, "--if-revision", "1", "--step", "b", "--model", ALT], 1,
           err("model set", "future_revision"), "future revision")
    refuse([*base_args, "--if-revision", "0", "--step", "b", "--model", BASE], 1,
           err("model set", "no_change"), "all no-op set")
    refuse([*base_args, "--if-revision", "0", "--step", "b", "--step", "b", "--model", ALT], 2,
           err("model set", "usage"), "duplicate step")
    refuse([*base_args, "--if-revision", "0", "--model", ALT], 2, err("model set", "usage"), "no step")
    refuse([*base_args, "--if-revision", "0", "--step", "b", "--model", ALT, "--path", "/x"], 2,
           err("model set", "usage"), "extra option")
    many = []
    for i in range(129):
        many += ["--step", f"s{i}"]
    refuse([*base_args, "--if-revision", "0", *many, "--model", ALT], 2, err("model set", "usage"), "oversized set")
    # Accept one, then exercise retry idempotence and stale conflicts.
    r, v = c.set(1, 0, ["b"], ALT)
    check(r.returncode == 0 and v["result"]["outcome"] == "appended", "first set accepted")
    first = r.stdout
    saved = c.hist_bytes(1)
    r, v = c.set(1, 0, ["b"], ALT)
    check(r.returncode == 0 and v["result"]["outcome"] == "duplicate" and v["result"]["revision"] == "1",
          f"identical retry returns the original result: {r.stdout[:200]!r}")
    check(c.hist_bytes(1) == saved, "retry changes nothing")
    r, v = c.set(1, 1, ["b"], BASE)
    check(r.returncode == 0 and v["result"]["revision"] == "2", "second request advances the revision")
    # Retry of request 1 after an intervening request is still the original.
    r, v = c.set(1, 0, ["b"], ALT)
    check(r.returncode == 0 and v["result"]["outcome"] == "duplicate" and v["result"]["revision"] == "1",
          "retry after intervening request returns the original result")
    refuse([*base_args, "--if-revision", "0", "--step", "b", "--step", "a", "--model", ALT], 1,
           err("model set", "stale_revision"), "conflicting stale request")
    (c.home / "release-A").touch()
    code, out, serr = finish(p)
    check(code == 0, f"refusal-case run completes: {code} {serr!r}")
    # b was dispatched after request 2 restored the base model.
    check(c.models() == [BASE, BASE], f"net desired base reaches the child: {c.models()}")
    r, v = c.inspect(1)
    check(effects(v, 1)["b"]["effect"] == "superseded" and effects(v, 2)["b"]["effect"] == "dispatched",
          f"superseded and dispatched effects: {v.get('requests')}")


def case_unsealed_and_help():
    c = Case()
    c.script([{"prompt": "ask", "action": "reply", "text": "second"},
              {"prompt": "second", "action": "reply", "text": "done"}])
    f = c.write_wf(TWO)
    r = run(["workflow", "run", *c.base(2), *c.grant(model=BASE, alt=None), str(f)])
    check(r.returncode == 0, f"ordinary run unchanged: {r.returncode} {r.stderr!r}")
    r = run(["workflow", "model", "set", *c.base(2), "--if-revision", "0", "--step", "a", "--model", ALT])
    check((r.returncode, r.stdout, r.stderr) == (1, "", err("model set", "model_switch_unavailable")),
          f"unsealed run is never switchable: {r.returncode} {r.stderr!r}")
    r = run(["workflow", "model", "inspect", *c.base(2)])
    check((r.returncode, r.stderr) == (1, err("model inspect", "model_switch_unavailable")), "unsealed inspect refused")
    for verb in ("inspect", "set"):
        r = run(["workflow", "model", verb, "--help"])
        check(r.returncode == 0 and r.stderr == "" and r.stdout.startswith(f"usage: noko workflow model {verb} ")
              and "example:" in r.stdout, f"{verb} --help prints syntax and examples")
    r = run(["workflow", "model", "inspect", "--store", str(c.store), "--run-id", "404"])
    check(r.returncode == 1 and r.stdout == "", f"missing run refused: {r.stderr!r}")
    r = run(["workflow", "model"])
    check((r.returncode, r.stderr) == (2, err("model", "usage")), "bare model verb is usage")


def case_races():
    c = Case()
    c.script([{"prompt": "ask", "action": "gate", "key": "A", "text": "second"},
              {"prompt": "second", "action": "reply", "text": "done"}])
    f = c.write_wf(TWO)
    p = spawn(["workflow", "run", *c.base(4), *c.grant(), str(f)])
    check(wait_for(c.home / "launch-A"), "race case reaches the gated step")

    def args(steps):
        a = ["workflow", "model", "set", *c.base(4), "--if-revision", "0"]
        for s in steps:
            a += ["--step", s]
        return a + ["--model", ALT]

    group = [subprocess.Popen([BIN, *args(s)], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=ENV)
             for s in (["b"], ["b"], ["b"], ["a"], ["a"], ["a", "b"])]
    results = [(g.communicate(timeout=60), g.returncode) for g in group]
    ok = [(o, rc) for (o, e), rc in results if rc == 0]
    outcomes = [json.loads(o)["result"]["outcome"] for o, rc in ok]
    check(outcomes.count("appended") == 1, f"exactly one racing set wins: {outcomes}")
    check(len(ok) + sum(1 for (o, e), rc in results if rc == 1 and ("stale_revision" in e or "busy" in e)) == len(results),
          f"others are duplicates or stale/busy refusals: {[(rc, e) for (o, e), rc in results if rc]}")
    r, v = c.inspect(4)
    check(v.get("model_revision") == "1", f"one history row after the race: {v.get('model_revision')}")
    (c.home / "release-A").touch()
    code, out, serr = finish(p)
    check(code == 0 and len(c.launches()) == 2, f"race-case run completes with single starts: {code} {serr!r}")


def case_restart_and_authority():
    c = Case()
    c.script([{"prompt": "ask", "action": "gate", "key": "A", "text": "second"}])
    f = c.write_wf(TWO)
    p = spawn(["workflow", "run", *c.base(5), *c.grant(), str(f)])
    check(wait_for(c.home / "launch-A"), "restart case reaches the gated step")
    r, v = c.set(5, 0, ["b"], ALT)
    check(r.returncode == 0, "request accepted before the crash")
    before = c.hist_bytes(5)
    p.send_signal(signal.SIGKILL)
    p.wait(timeout=10)
    (c.home / "release-A").touch()
    # The request survives owner death and is inspectable without the owner.
    r, v = c.inspect(5)
    check(r.returncode == 0 and v.get("model_revision") == "1", "request persists across owner death")
    base = ["workflow", "resume", *c.base(5)]
    # Fresh authority is required: every omission or change is denied.
    for what, extra in (
        ("no alternate", c.grant(alt=None)),
        ("wrong alternate", c.grant(alt="other-model")),
        ("swapped models", c.grant(model=ALT, alt=BASE)),
        ("no model", c.grant(model=None, alt=None)),
    ):
        r = run([*base, *extra])
        check((r.returncode, r.stdout, r.stderr) == (1, "", err("resume", "denied")), f"resume {what}: {r.returncode} {r.stderr!r}")
    other = Case()
    r = run([*base, *other.grant()])
    check((r.returncode, r.stderr) == (1, err("resume", "denied")), "resume with a different launcher is denied")
    check(len(c.launches()) == 1, "denied resumes launch nothing")
    check(c.hist_bytes(5) == before, "denied resumes leave the history untouched")
    # The same grant is accepted; the unreceipted dispatch is never relaunched.
    r = run([*base, *c.grant()])
    view = json.loads(r.stdout) if r.stdout.startswith("{") else {}
    check(view.get("terminal", {}).get("cause") == "ambiguous", f"unreceipted dispatch stays uncertain: {r.stdout[:200]!r} {r.stderr!r}")
    check(len(c.launches()) == 1, "resume never relaunches the ambiguous step")
    r, v = c.inspect(5)
    check(v.get("model_revision") == "1" and v.get("terminal") is True and effects(v, 1)["b"]["effect"] == "unused",
          f"history and pending/unused effect survive recovery: {v.get('requests')}")
    # Tampered storage fails closed.
    hist = c.host(5) / "models.hist"
    data = bytearray(hist.read_bytes())
    data[-1] ^= 1
    hist.write_bytes(bytes(data))
    r = run(["workflow", "model", "inspect", *c.base(5)])
    check(r.returncode == 1 and r.stdout == "", f"corrupt history refused: {r.stderr!r}")
    manifest = c.host(5) / "model-manifest"
    mdata = bytearray(manifest.read_bytes())
    mdata[20] ^= 1
    manifest.write_bytes(bytes(mdata))
    r = run(["workflow", "status", *c.base(5)])
    check(r.returncode == 1 and r.stdout == "", f"drifted manifest refused even for status: {r.stderr!r}")


REPLIES = [{"prompt": "ask", "action": "reply", "text": "second"},
           {"prompt": "second", "action": "reply", "text": "done"}]


def crashed_owner(point, run_id):
    """Crash the owner at the last `point` hit before any child starts.

    Hit numbers are not assumed: occurrence N = 1, 2, ... is tried on fresh
    stores and the largest N that still ends at the cut (exit 42) with no child
    launched is the cut taken by the agent step itself.
    """
    best = None
    for n in range(1, 6):
        c = Case()
        c.script(REPLIES)
        f = c.write_wf(TWO)
        r = run(["workflow", "run", *c.base(run_id), *c.grant(), str(f)], binary=DRIVER, crash=f"{point}:{n}")
        if r.returncode == 42 and not c.launches():
            best = (c, n)
        else:
            break
    return best


def case_crash_cuts():
    """Deterministic cuts around the history rename, Reserve and Dispatch."""
    if DRIVER is None:
        check(False, "driver build supplied for crash cuts")
        return
    # Cut before / after the models.hist rename while the owner is live.
    for cut, run_id, want_rev in (("history_before_rename", 21, "0"), ("history_after_rename", 22, "1")):
        c = Case()
        c.script([{"prompt": "ask", "action": "gate", "key": "A", "text": "second"},
                  {"prompt": "second", "action": "reply", "text": "done"}])
        f = c.write_wf(TWO)
        p = spawn(["workflow", "run", *c.base(run_id), *c.grant(), str(f)])
        check(wait_for(c.home / "launch-A"), f"{cut}: owner reaches the gated step")
        before = c.hist_bytes(run_id)
        r, _ = c.set(run_id, 0, ["b"], ALT, binary=DRIVER, crash=cut)
        check(r.returncode == 42, f"{cut}: requester dies at the cut: {r.returncode}")
        r, v = c.inspect(run_id)
        check(r.returncode == 0 and v.get("model_revision") == want_rev,
              f"{cut}: exactly the old or the new image is visible: {v.get('model_revision')} {r.stderr!r}")
        if want_rev == "0":
            check(c.hist_bytes(run_id) == before, f"{cut}: published history unchanged")
        # The identical retry converges whichever side of the cut it died on.
        r, v = c.set(run_id, 0, ["b"], ALT)
        want_outcome = "appended" if want_rev == "0" else "duplicate"
        check(r.returncode == 0 and v["result"]["outcome"] == want_outcome and v["result"]["revision"] == "1",
              f"{cut}: retry is {want_outcome}: {r.stdout[:160]!r} {r.stderr!r}")
        (c.home / "release-A").touch()
        code, out, serr = finish(p)
        check(code == 0 and c.models() == [BASE, ALT], f"{cut}: next dispatch uses the new model: {c.models()} {serr!r}")
        r, v = c.inspect(run_id)
        check(v.get("model_revision") == "1" and effects(v, 1)["b"]["effect"] == "dispatched",
              f"{cut}: one request, dispatched once: {v.get('requests')}")

    # Owner dies after Reserve of the first agent step, before its Dispatch.
    got = crashed_owner("after_reserve", 23)
    check(got is not None, "after_reserve cut found before the first child")
    if got:
        c, n = got
        before = c.hist_bytes(23)
        r, v = c.set(23, 0, ["a"], ALT)
        check(r.returncode == 0 and effects(v, 1)["a"]["effect"] == "pending",
              f"request on a reserved, undispatched step is pending: {r.stdout[:200]!r} {r.stderr!r}")
        check(c.launches() == [], "no child while the owner is dead")
        r = run(["workflow", "resume", *c.base(23), *c.grant()])
        view = json.loads(r.stdout) if r.stdout.startswith("{") else {}
        check(r.returncode == 0 and view.get("terminal", {}).get("cause") == "succeeded",
              f"resume finishes the run: {r.returncode} {r.stderr!r}")
        check(c.models() == [ALT, BASE], f"persisted switch reaches the resumed child's argv: {c.models()}")
        after = c.hist_bytes(23)
        r, v = c.inspect(23)
        check(effects(v, 1)["a"]["effect"] == "dispatched" and v.get("model_revision") == "1",
              f"effect is dispatched after resume: {v.get('requests')}")
        r = run(["workflow", "resume", *c.base(23), *c.grant()])
        check(r.returncode == 0 and len(c.launches()) == 2 and c.hist_bytes(23) == after,
              "second reopen repeats no work and keeps the history")
        check(c.hist_bytes(23) != before, "history grew exactly by the request")

    # Dispatch gap: Dispatch is durable, the child never started.
    got = crashed_owner("after_dispatch", 24)
    check(got is not None, "after_dispatch cut found before the first child")
    if got:
        c, n = got
        r, v = c.set(24, 0, ["a"], ALT)
        check(r.returncode == 0 and effects(v, 1)["a"]["effect"] == "pending",
              f"request after the durable Dispatch cannot affect it: {r.stdout[:200]!r}")
        r = run(["workflow", "resume", *c.base(24), *c.grant()])
        view = json.loads(r.stdout) if r.stdout.startswith("{") else {}
        check(view.get("terminal", {}).get("cause") == "ambiguous" and c.launches() == [],
              f"dispatch gap is ambiguous and never relaunched: {r.stdout[:200]!r} {r.stderr!r}")
        r, v = c.inspect(24)
        check(v.get("terminal") is True and effects(v, 1)["a"]["effect"] == "unused",
              f"the request is reported unused, never silently applied: {v.get('requests')}")
        before = c.hist_bytes(24)
        r, v = c.set(24, 1, ["b"], ALT)
        check((r.returncode, r.stderr) == (1, err("model set", "terminal")) and c.hist_bytes(24) == before,
              "terminal run refuses further requests without mutation")


def case_cancel_and_failure():
    """Cancellation and a failed child leave the history and effects intact."""
    c = Case()
    c.script([{"prompt": "ask", "action": "gate", "key": "C", "text": "second"},
              {"prompt": "second", "action": "reply", "text": "done"}])
    f = c.write_wf(TWO)
    p = spawn(["workflow", "run", *c.base(31), *c.grant(), str(f)])
    check(wait_for(c.home / "launch-C"), "cancel case reaches the gated step")
    r, v = c.set(31, 0, ["b"], ALT)
    check(r.returncode == 0, "request accepted before cancellation")
    run(["workflow", "cancel", *c.base(31)])
    (c.home / "release-C").touch()
    code, out, serr = finish(p)
    view = json.loads(out) if out.startswith("{") else {}
    check(code == 130 and view.get("terminal", {}).get("cause") == "cancelled", f"run cancelled: {code} {serr!r}")
    check(c.models() == [BASE], f"cancelled run never dispatches the switched step: {c.models()}")
    r, v = c.inspect(31)
    check(v.get("terminal") is True and v.get("model_revision") == "1" and effects(v, 1)["b"]["effect"] == "unused",
          f"cancelled run keeps history, request unused: {v.get('requests')}")
    before = c.hist_bytes(31)
    r, v = c.set(31, 1, ["b"], BASE)
    check((r.returncode, r.stderr) == (1, err("model set", "terminal")) and c.hist_bytes(31) == before,
          "cancelled run refuses requests without mutation")

    c = Case()
    c.script([{"prompt": "ask", "action": "gate_exit", "key": "F", "code": 7},
              {"prompt": "second", "action": "reply", "text": "done"}])
    f = c.write_wf(TWO)
    p = spawn(["workflow", "run", *c.base(32), *c.grant(), str(f)])
    check(wait_for(c.home / "launch-F"), "failure case reaches the gated step")
    r, v = c.set(32, 0, ["b"], ALT)
    check(r.returncode == 0, "request accepted before the child fails")
    (c.home / "release-F").touch()
    code, out, serr = finish(p)
    view = json.loads(out) if out.startswith("{") else {}
    check(code != 0 and view.get("terminal", {}).get("cause") not in (None, "succeeded"),
          f"failed child fails the run: {code} {view.get('terminal')} {serr!r}")
    check(len(c.launches()) == 1, "failed run starts no further child")
    r, v = c.inspect(32)
    check(v.get("terminal") is True and v.get("model_revision") == "1" and effects(v, 1)["b"]["effect"] == "unused",
          f"failed run keeps history, request unused: {v.get('requests')}")
    resumed = run(["workflow", "resume", *c.base(32), *c.grant()])
    check(len(c.launches()) == 1, f"resume of a failed run repeats no work: {resumed.returncode} {resumed.stderr!r}")


def case_hostile_model_tokens():
    """Arbitrary model strings never reach a command line or the history."""
    c = Case()
    c.script([{"prompt": "ask", "action": "gate", "key": "H", "text": "second"},
              {"prompt": "second", "action": "reply", "text": "done"}])
    f = c.write_wf(TWO)
    p = spawn(["workflow", "run", *c.base(41), *c.grant(), str(f)])
    check(wait_for(c.home / "launch-H"), "hostile-token case reaches the gated step")
    # A token no driver can carry is a usage error. A well formed one, however
    # hostile, parses and is then refused because it is not one of the two
    # sealed names of this run (noko-custom-models.md, section 1).
    malformed = ["", "-x", "--model", "a b", "a\nb", "é", "m" * 257]
    ungranted = ["a;b", "$(id)", "a`id`", "a/b", "../b", "." + BASE, "m" * 129]
    before = c.hist_bytes(41)
    cases = [(tok, 2, "usage") for tok in malformed] + [(tok, 1, "unauthorized_model") for tok in ungranted]
    for tok, code, why in cases:
        r = run(["workflow", "model", "set", *c.base(41), "--if-revision", "0", "--step", "b", "--model", tok])
        check(r.returncode == code and r.stdout == "" and r.stderr == err("model set", why),
              f"set refuses hostile token {tok!r}: {r.returncode} {r.stderr!r}")
    check(c.hist_bytes(41) == before, "hostile tokens leave the history untouched")
    # A hostile alternate at run time creates no run and starts no child.
    for tok in ("a b", "a\tb", "a\x7fb", "é", "m" * 257):
        d = Case()
        d.script(REPLIES)
        g = d.write_wf(TWO)
        r = run(["workflow", "run", *d.base(42), *d.grant(alt=tok), str(g)])
        check(r.returncode != 0 and r.stdout == "" and not d.launches() and not d.host(42).exists(),
              f"run refuses hostile alternate {tok!r}: {r.returncode} {r.stderr!r}")
    # Nothing hostile changed any child: both steps still run the sealed base.
    (c.home / "release-H").touch()
    code, out, serr = finish(p)
    check(code == 0 and c.models() == [BASE, BASE], f"hostile requests change no child: {code} {c.models()} {serr!r}")


def cleanup():
    for case in WORK.iterdir():
        home = case / "home"
        if home.is_dir():
            for key in ("A", "B", "L", "R", "C", "F", "H"):
                (home / f"release-{key}").touch()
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
        for fn in (case_unsealed_and_help, case_live_switch, case_serial_fanout, case_refusals,
                   case_races, case_restart_and_authority, case_crash_cuts, case_cancel_and_failure,
                   case_hostile_model_tokens):
            fn()
    finally:
        cleanup()
    print(f"checked={checked} failures={len(failures)}")
    for f in failures:
        print(f"FAIL: {f}")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
