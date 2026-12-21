#!/usr/bin/env python3
"""Real `noko workflow run --stall-seconds N --max-replacements M` process checks.

usage: check.py ABSOLUTE_NOKO ABSOLUTE_DRIVER_NOKO

Drives the actual persistent CLI of one build mode (the caller runs it once for
debug and once for speed) against isolated synthetic local provider processes
(provider.py). Nothing here touches a real provider, a credential, the network,
user data or a terminal. Scratch lives under the Raven run directory.

Three counts are kept independently of the system under test. Launches come
from the provider's own start record, effects from the one marker its effect
action writes, and exits and physical joins from its exit record and from pid
liveness after the run ended. Barriers are marker files with bounded waits.
The driver build supplies exact crash cuts and clock injection only.

Not covered here, and documented as open in docs/migration/noko-run-progress.md:
see UNSUPPORTED below.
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

if len(sys.argv) != 3 or not all(os.path.isabs(a) for a in sys.argv[1:]):
    sys.exit("usage: check.py ABSOLUTE_NOKO ABSOLUTE_DRIVER_NOKO")
BIN, DRIVER = sys.argv[1], sys.argv[2]
ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "odin/runhost"))
from scratch import active_run  # noqa: E402

WORK = Path(os.path.realpath(tempfile.mkdtemp(prefix="run-progress-", dir=active_run() or (ROOT / ".raven").resolve(strict=True))))
CANARY = "canary-7f3a9c"
PROMPT_CANARY = "prompt-canary-52d1e0"
REPLY_CANARY = "reply-canary-9c1e44"
ENV = {"PATH": "/usr/bin:/bin", "NOKO_CANARY_SECRET": CANARY}
PROVIDER = (Path(__file__).resolve().parent / "provider.py").read_text()
BOUND = 60  # seconds, every wait is bounded

# Cases the process lane cannot reach with the real CLI. Each names its reason.
UNSUPPORTED = {
    "local input overflow": "the assembled input limit is below the plan size limit only through a private "
                            "adapter constant, so no CLI-sized plan can cross it",
    "wrong generation, ticket, attempt, sequence on a live successor": "a stopped provider is joined before its "
                            "successor starts, so no real process can emit stale events; the injected cases run "
                            "in test:runhost (evidence_admission_fences_stale_and_gapped_envelopes)",
    "exact crash cuts at image sync, append, receipt, stop confirmation and successor claim": "the fixture driver "
                            "has no barrier inside progress_publish yet; only the existing after_* points exist",
    "nudge claim, delivery, failure, grace and unknown": "a one-shot provider has no bound live session",
    "successful handover": "refused by eligibility, never reachable from the CLI",
    "mid-run clock switch at sleep expiry": "the driver clock is fixed per process by env; boot loss is covered across two processes",
    "legacy stall freeze on an old store": "no CLI form creates a nonzero stall without the monitored flag",
    "transfer between a queued tick and append": "needs two owners racing inside one commit, covered by "
                            "runstore and runhost native tests",
}

failures = []
checked = 0
procs = []


def check(cond, what):
    global checked
    checked += 1
    if not cond:
        failures.append(what)
        print(f"FAIL: {what}", flush=True)
    return cond


def fixture_text(body):
    interpreter = sys.executable
    plain = len(interpreter) < 100 and not any(ch.isspace() for ch in interpreter)
    if plain:
        return f"#!{interpreter}\n{body}"
    if any(ch in interpreter for ch in '"\\$`\n'):
        raise SystemExit("interpreter path cannot be quoted safely for the fixture header")
    return f'#!/bin/sh\n"exec" "{interpreter}" "$0" "$@"\n{body}'


def wait_for(path, timeout=30):
    end = time.monotonic() + timeout
    while time.monotonic() < end:
        if Path(path).exists():
            return True
        time.sleep(0.01)
    return False


def alive(pid):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    return True


def view_of(text):
    try:
        v = json.loads(text)
    except ValueError:
        return {}
    return v if isinstance(v, dict) else {}


def cause(v):
    t = v.get("terminal")
    return t.get("cause") if isinstance(t, dict) else None


class Case:
    n = 0

    def __init__(self, text=None):
        Case.n += 1
        self.dir = WORK / f"case{Case.n:03d}"
        self.dir.mkdir()
        self.rid = Case.n
        self.text = text or f"go {PROMPT_CANARY}"
        self.store = self.dir / "store"
        self.rec = self.dir / "record"
        self.wd = self.dir / "wd"
        self.home = self.dir / "home"
        for d in (self.store, self.rec, self.wd, self.home):
            d.mkdir(mode=0o700)
            os.chmod(d, 0o700)
        bindir = self.dir / "bin"
        bindir.mkdir()
        self.exe = bindir / "claude"
        self.exe.write_text(fixture_text(PROVIDER.replace("__RECORD__", str(self.rec))))
        self.exe.chmod(0o755)
        self.wf = self.dir / "wf.json"
        self.wf.write_text(json.dumps({
            "format": "noko-local-v1", "id": "t", "entryStepId": "start",
            "nodes": [{"id": "seed", "kind": "literal", "text": self.text},
                      {"id": "ag", "kind": "agent"}],
            "steps": [{"id": "start", "nodeId": "seed"}, {"id": "a", "nodeId": "ag"}],
            "transitions": [{"fromStepId": "start", "target": {"kind": "local", "toStepId": "a"}}],
        }))
        self.plan("default", [])

    def plan(self, which, lines):
        (self.rec / f"plan-{which}").write_text("".join(x + "\n" for x in lines))

    def base(self):
        return ["--store", str(self.store), "--run-id", str(self.rid)]

    def grant(self, steps=4, exe=None, budget=True):
        # Resume reads its budget from the journal and refuses --max-steps and --deadline-ms.
        head = ["--max-steps", str(steps), "--deadline-ms", "60000"] if budget else []
        return [*head, "--authorize-launch",
                "--claude", str(exe or self.exe), "--workdir", str(self.wd), "--home", str(self.home),
                "--model", "m-1"]

    def pair(self, stall=3, repl=1):
        return ["--stall-seconds", str(stall), "--max-replacements", str(repl)]

    def run_args(self, stall=3, repl=1, steps=4):
        return ["workflow", "run", *self.base(), *self.grant(steps), *self.pair(stall, repl), str(self.wf)]

    def resume_args(self, exe=None):
        return ["workflow", "resume", *self.base(), *self.grant(exe=exe, budget=False)]

    def launches(self):
        log = self.rec / "launches.log"
        if not log.exists():
            return []
        return [json.loads(x) for x in log.read_text().splitlines() if x.strip()]

    def agent_successes(self, v):
        """Success receipts of the agent step. The literal seed step owns its own success
        receipt, whose output is exactly the seed text, so it is never an agent outcome."""
        literal = str(len(self.text.encode()))
        return [r for r in v.get("receipts", [])
                if r["disposition"] == "success" and not (r.get("output") and r["output"]["size"] == literal)]

    def attempt_of(self, v):
        """Highest agent attempt. The literal seed step holds attempt 1 of its own ticket, so the
        first agent attempt reports 2 and each replacement adds one."""
        try:
            return int(v.get("highest_attempt")) - 1
        except (TypeError, ValueError):
            return None

    def effects(self):
        return sorted(p.name for p in self.rec.glob("effect-*"))

    def exit_time(self, n):
        p = self.rec / f"exit-{n}"
        return float(p.read_text()) if p.exists() else None

    def mark(self, n, label):
        return self.rec / f"mark-{n}-{label}"

    def go(self, n, label):
        (self.rec / f"go-{n}-{label}").write_text("")

    def host_dir(self):
        return self.store / f"h-{self.rid:016x}"


def spawn(c, args, binary=None, env=None):
    p = subprocess.Popen([binary or BIN, *args], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
                         env=env or ENV, start_new_session=True)
    procs.append(p)
    return p


def finish(p, timeout=BOUND):
    try:
        out, err = p.communicate(timeout=timeout)
    except subprocess.TimeoutExpired:
        os.killpg(p.pid, signal.SIGKILL)
        out, err = p.communicate()
        check(False, "a process finished inside its bound")
    return p.returncode, out, err


def run(args, binary=None, env=None, timeout=BOUND):
    return finish(spawn(None, args, binary, env), timeout)


def status(c):
    rc, out, err = run(["workflow", "status", *c.base()])
    return rc, view_of(out), err


def joins_ok(c, label):
    """Every provider is physically gone and a successor never started before its predecessor left."""
    rows = c.launches()
    for row in rows:
        check(not alive(row["pid"]), f"{label}: provider {row['n']} was joined and is not running")
    for row in rows[1:]:
        left = c.exit_time(row["n"] - 1)
        if left is not None:
            check(left <= row["t"], f"{label}: attempt {row['n'] - 1} left before attempt {row['n']} started")
    check(all(r["stdin_lines"] == 1 for r in rows), f"{label}: every launch received exactly one request")
    check(len({r["prompt"] for r in rows}) <= 1, f"{label}: no attempt received substituted input")


def scan_canaries(c, outputs, label):
    """No prompt, reply or ambient secret appears in watchdog storage, reports or logs."""
    blobs = [o.encode() for o in outputs]
    if c.host_dir().is_dir():
        for f in sorted(c.host_dir().rglob("*")):
            if f.is_file() and (f.name == "monitor" or f.name.startswith(("i-", "e-"))):
                blobs.append(f.read_bytes())
    for word in (CANARY, PROMPT_CANARY, REPLY_CANARY):
        check(all(word.encode() not in b for b in blobs), f"{label}: {word} is absent from monitor storage and reports")


def plan_stall_receipt():
    """A turn that shows life, then stays without output past the stall window (2 s) and ends its own
    turn with a terminal receipt inside the drain window (the next 2 s). A stall only opens the drain;
    nothing is signalled until it closes, so a clean stop is a turn that finishes by itself. A turn
    forced down by SIGTERM never proves its effects and stays ambiguous (see the silent shapes)."""
    return ["mark started", "think", "hang 3.0", "result drained"]


# --- rejected before any write ---------------------------------------------------

def case_bad_flags():
    c = Case()
    g = c.grant()
    shapes = {
        "pair after FILE": ["workflow", "run", *c.base(), *g, str(c.wf), *c.pair()],
        "zero stall": ["workflow", "run", *c.base(), *g, *c.pair(0, 1), str(c.wf)],
        "padded stall": ["workflow", "run", *c.base(), *g, "--stall-seconds", "03", "--max-replacements", "1", str(c.wf)],
        "signed replacements": ["workflow", "run", *c.base(), *g, "--stall-seconds", "3", "--max-replacements", "+1", str(c.wf)],
        "huge stall": ["workflow", "run", *c.base(), *g, "--stall-seconds", "18446744073709551616", "--max-replacements", "1", str(c.wf)],
        "huge replacements": ["workflow", "run", *c.base(), *g, "--stall-seconds", "3", "--max-replacements", "1000000", str(c.wf)],
        "lone stall": ["workflow", "run", *c.base(), *g, "--stall-seconds", "3", str(c.wf)],
        "duplicate stall": ["workflow", "run", *c.base(), *g, *c.pair(), "--stall-seconds", "4", str(c.wf)],
        "stall beyond deadline": ["workflow", "run", *c.base(), "--max-steps", "4", "--deadline-ms", "2000",
                                  "--authorize-launch", "--claude", str(c.exe), "--workdir", str(c.wd),
                                  "--home", str(c.home), "--model", "m-1", *c.pair(60, 1), str(c.wf)],
        "no grant": ["workflow", "run", *c.base(), *c.pair(), str(c.wf)],
        "profile mix": ["workflow", "run", *c.base(), *g, "--profile", "claude", str(c.exe), str(c.home),
                        *c.pair(), str(c.wf)],
        "missing provider": ["workflow", "run", *c.base(), *c.grant(exe=c.dir / "absent"), *c.pair(), str(c.wf)],
    }
    for name, args in shapes.items():
        rc, out, err = run(args)
        if name == "missing provider":
            # A grant path is judged at launch, not at parse, so a run is admitted and reported.
            # It must still never launch, never act and never succeed.
            check(rc != 0 and cause(view_of(out)) not in ("succeeded", None),
                  f"bad flags {name}: no success ({rc} {err!r} {cause(view_of(out))})")
            check(not c.launches() and not c.effects(), f"bad flags {name}: zero launches")
            continue
        check(rc != 0 and out == "", f"bad flags {name}: refused with no report ({rc} {err!r})")
        check(not c.launches() and not c.effects(), f"bad flags {name}: zero launches")
        check(not any(c.store.iterdir()), f"bad flags {name}: nothing written to the store")
    rc, out, err = run(shapes["pair after FILE"])
    check((rc, err) == (2, "noko: workflow run: usage\n"), f"pair after FILE is Usage: {rc} {err!r}")


def case_unsupported_shapes():
    c = Case()
    # One agent step is the only monitored shape. A second step is refused before creation.
    wf = json.loads(c.wf.read_text())
    wf["steps"].append({"id": "b", "nodeId": "ag"})
    wf["transitions"].append({"fromStepId": "a", "target": {"kind": "local", "toStepId": "b"}})
    two = c.dir / "two.json"
    two.write_text(json.dumps(wf))
    rc, out, err = run(["workflow", "run", *c.base(), *c.grant(), *c.pair(), str(two)])
    check(rc == 1 and err == "noko: workflow run: unsupported\n" and not c.launches(),
          f"two agent steps are unsupported before admission: {rc} {err!r}")
    check(not any(c.store.iterdir()), "unsupported plan wrote nothing")


# --- one launch, normal and stalled ----------------------------------------------

def case_plain_success_and_legacy():
    c = Case()
    c.plan("default", ["delta " + REPLY_CANARY, "effect", "result ok"])
    rc, out, err = run(c.run_args(3, 1))
    v = view_of(out)
    check(rc == 0 and cause(v) == "succeeded", f"monitored success: {rc} {err!r}")
    check(len(c.launches()) == 1 and len(c.effects()) == 1, "monitored success: one launch, one effect")
    check((c.host_dir() / "monitor").is_file(), "monitored run seals a monitor manifest")
    joins_ok(c, "success")
    scan_canaries(c, [out, err], "success")
    rc2, v2, _ = status(c)
    check(rc2 == 0 and v2.get("digest") == v.get("digest"), "fresh status equals the run report")
    # The same plan without the pair keeps the legacy store: no monitor file.
    d = Case()
    d.plan("default", ["delta ok", "effect", "result ok"])
    rc, out, err = run(["workflow", "run", *d.base(), *d.grant(), str(d.wf)])
    check(rc == 0 and cause(view_of(out)) == "succeeded", f"legacy run unchanged: {rc} {err!r}")
    check(not (d.host_dir() / "monitor").exists() and len(d.launches()) == 1, "legacy run writes no monitor files")


def case_heartbeat_flood_zero_allowance(mode):
    c = Case()
    if mode == "receipt":
        # Heartbeats and thinking never reset the stall; the turn then ends itself in the drain window.
        c.plan("default", ["mark started", "think", "hang 3.0", "result drained"])
    else:
        c.plan("default", ["term silent", "mark started", "hang 30"])
    t0 = time.monotonic()
    rc, out, err = run(c.run_args(2, 0))
    took = time.monotonic() - t0
    v = view_of(out)
    check(took < 25, f"flood {mode}: stall ended the run well before the provider would ({took:.1f}s)")
    check(len(c.launches()) == 1 and not c.effects(), f"flood {mode}: one launch, no effect")
    want = "timeout" if mode == "receipt" else "ambiguous"
    check(cause(v) == want, f"flood {mode}: heartbeats never reset the stall, cause {cause(v)} not {want}")
    check(c.attempt_of(v) == 1 and not c.agent_successes(v),
          f"flood {mode}: no replacement and no success ({v.get('highest_attempt')})")
    joins_ok(c, f"flood {mode}")
    rc2, v2, _ = status(c)
    check(rc2 == 0 and cause(v2) == cause(v) and v2.get("digest") == v.get("digest"), f"flood {mode}: reopen agrees")


def case_output_across_intervals():
    c = Case()
    steps = ["mark started"]
    for _ in range(5):
        steps += ["delta " + REPLY_CANARY, "sleep 1.0"]
    c.plan("default", steps + ["effect", "result done"])
    t0 = time.monotonic()
    p = spawn(c, c.run_args(3, 1))
    check(wait_for(c.mark(1, "started")), "steady output: the provider reached its barrier")
    # The owner holds the store for the whole run, so a concurrent reader is refused as busy and
    # never disturbs it. Ask only once the provider runs, after the owner acquired the store.
    rc, out, err = run(["workflow", "status", *c.base()])
    check(rc != 0 and cause(view_of(out)) is None and "busy" in err,
          f"status while the owner runs is refused as busy: {rc} {err!r}")
    rc, out, err = finish(p)
    took = time.monotonic() - t0
    v = view_of(out)
    check(rc == 0 and cause(v) == "succeeded", f"steady output succeeds past the stall window: {rc} {err!r}")
    check(took > 3.5, f"steady output outlived the stall window ({took:.1f}s)")
    check(len(c.launches()) == 1 and len(c.effects()) == 1 and c.attempt_of(v) == 1,
          f"steady output: one launch, one completion, no replacement ({v.get('highest_attempt')})")
    check(len(c.agent_successes(v)) == 1, "steady output: one accepted agent output")
    rc2, v2, _ = status(c)
    check(rc2 == 0 and v2.get("digest") == v.get("digest") and cause(v2) == "succeeded",
          "steady output: reopen reports the same journal after the run")
    joins_ok(c, "steady output")
    scan_canaries(c, [out, err], "steady output")


# --- replacement ------------------------------------------------------------------

def case_replacement_then_success():
    c = Case()
    c.plan("1", plan_stall_receipt())
    c.plan("2", ["mark started", "delta " + REPLY_CANARY, "effect", "result second"])
    rc, out, err = run(c.run_args(2, 1, steps=5))
    v = view_of(out)
    check(rc == 0 and cause(v) == "succeeded", f"replacement run succeeds: {rc} {err!r} {cause(v)}")
    check(len(c.launches()) == 2, f"exactly two real launches: {len(c.launches())}")
    check(c.effects() == ["effect-2"], f"one effect, from the successor: {c.effects()}")
    check(c.attempt_of(v) == 2, f"successor is attempt two: {v.get('highest_attempt')}")
    wins = c.agent_successes(v)
    check(len(wins) == 1 and wins[0]["output"] and wins[0]["output"]["size"] == str(len("second")),
          f"one accepted output, the successor's and never the drained one: {wins}")
    check(c.exit_time(1) is not None, "the stopped attempt left through its own receipt path")
    joins_ok(c, "replacement")
    scan_canaries(c, [out, err], "replacement")
    before = c.launches()
    rc2, v2, _ = status(c)
    check(rc2 == 0 and v2.get("digest") == v.get("digest"), "reopen reports the same journal")
    rc3, out3, err3 = run(c.resume_args())
    check(c.launches() == before and c.effects() == ["effect-2"], f"resume adds no launch or effect: {rc3} {err3!r}")
    check(cause(view_of(out3)) in (None, "succeeded"), "resume of a terminal run changes no outcome")


def case_stall_again_and_root_limit():
    c = Case()
    c.plan("default", plan_stall_receipt())
    rc, out, err = run(c.run_args(2, 1, steps=5))
    v = view_of(out)
    check(len(c.launches()) == 2 and not c.effects(), f"cap one: two launches, no effect ({len(c.launches())})")
    check(cause(v) == "timeout" and rc == 124, f"cap one: second stall ends the run: {rc} {cause(v)}")
    joins_ok(c, "cap one")
    before = c.launches()
    rc2, v2, _ = status(c)
    run(c.resume_args())
    check(c.launches() == before and cause(v2) == cause(v), "cap one: reopen preserves depletion, no third launch")
    # Root limit one: the literal step and the agent turn already use the whole limit.
    d = Case()
    d.plan("default", plan_stall_receipt())
    rc, out, err = run(d.run_args(2, 1, steps=2))
    v = view_of(out)
    check(len(d.launches()) == 1 and not d.effects() and cause(v) == "timeout",
          f"root limit: one launch and a definite timeout: {len(d.launches())} {cause(v)} {err!r}")
    joins_ok(d, "root limit")
    run(d.resume_args())
    check(len(d.launches()) == 1, "root limit: reopen preserves depletion")


def case_uncertain_outcomes():
    # Silence, kill, partial write and a lost receipt all leave the effect unknown.
    shapes = {
        "silent stop": ["term silent", "mark started", "hang 30"],
        "kill": ["mark started", "exit 9"],
        "partial write": ["mark started", "partial"],
        "no receipt": ["delta " + REPLY_CANARY, "exit 0"],
    }
    for name, plan in shapes.items():
        c = Case()
        c.plan("default", plan)
        rc, out, err = run(c.run_args(2, 3, steps=6))
        v = view_of(out)
        check(len(c.launches()) == 1 and not c.effects(), f"{name}: one launch, no duplicate action ({len(c.launches())})")
        check(cause(v) not in ("succeeded", None) and rc != 0, f"{name}: never reported as success: {rc} {cause(v)}")
        check(not c.agent_successes(v), f"{name}: no success receipt")
        time.sleep(2.5)  # stall time passes; uncertainty stays visible and blocks every retry
        rc2, v2, _ = status(c)
        rc3, out3, _ = run(c.resume_args())
        check(len(c.launches()) == 1, f"{name}: reopen and resume add no launch")
        check(cause(v2) == cause(v) and cause(v2) != "succeeded", f"{name}: uncertainty visible after the stall time")
        joins_ok(c, name)
        scan_canaries(c, [out, err, out3], name)


def case_provider_overflow():
    c = Case()
    c.plan("default", ["term receipt", "refuse"])
    rc, out, err = run(c.run_args(3, 2, steps=6))
    v = view_of(out)
    check(len(c.launches()) == 1 and not c.effects(), f"provider overflow launches once: {len(c.launches())}")
    check(rc != 0 and cause(v) != "succeeded", f"provider overflow is a definite failure: {rc} {cause(v)}")
    before = c.launches()
    run(c.resume_args())
    check(c.launches() == before, "provider overflow never repeats unchanged input")
    joins_ok(c, "overflow")


# --- cancel, deadline, clock ------------------------------------------------------

def case_cancel_during_first_attempt():
    c = Case()
    c.plan("default", ["term receipt", "mark started", "think", "hang 30"])
    p = spawn(c, c.run_args(20, 1, steps=5))
    check(wait_for(c.mark(1, "started")), "cancel: the provider reached its barrier")
    p.send_signal(signal.SIGINT)
    rc, out, err = finish(p)
    check(rc == 130 and cause(view_of(out)) == "cancelled", f"cancel: interrupt ends the run: {rc} {err!r}")
    check(len(c.launches()) == 1 and not c.effects(), "cancel: one launch, no effect")
    joins_ok(c, "cancel")
    run(c.resume_args())
    check(len(c.launches()) == 1, "cancel: reopen cannot run queued work")


def case_busy_cancel():
    c = Case()
    c.plan("default", ["term receipt", "mark started", "think", "hang 30"])
    p = spawn(c, c.run_args(20, 1, steps=5))
    check(wait_for(c.mark(1, "started")), "busy cancel: the provider reached its barrier")
    rc, out, err = run(["workflow", "cancel", *c.base()])
    check(rc in (0, 1), f"busy cancel: the second process answered: {rc} {err!r}")
    rc2, out2, err2 = finish(p)
    check(cause(view_of(out2)) == "cancelled" and rc2 == 130, f"busy cancel: owner ends cancelled: {rc2} {err2!r}")
    check(len(c.launches()) == 1 and not c.effects(), "busy cancel: one launch, no effect")
    joins_ok(c, "busy cancel")


def case_cancel_between_stop_and_successor():
    c = Case()
    c.plan("1", ["term slow:2.0", "mark started", "hang 30"])
    c.plan("2", ["mark started", "effect", "result second"])
    p = spawn(c, c.run_args(2, 1, steps=5))
    check(wait_for(c.mark(1, "term"), BOUND), "cancel after stop: the drain began")
    p.send_signal(signal.SIGINT)
    rc, out, err = finish(p)
    check(rc == 130 and cause(view_of(out)) == "cancelled", f"cancel after stop: cancel wins over replacement: {rc} {err!r}")
    check(len(c.launches()) == 1 and not c.effects(), "cancel after stop: the successor was never consumed")
    joins_ok(c, "cancel after stop")
    run(c.resume_args())
    check(len(c.launches()) == 1, "cancel after stop: reopen cannot run the queued successor")


def case_clock_driver():
    # Deadline equality and clock regression from the first sample after the binding exists.
    for name, extra in (("deadline equality", {"RH_FAKE_NOW": "exact"}), ("clock regression", {"RH_FAKE_NOW": "regress"})):
        c = Case()
        c.plan("default", ["mark started", "effect", "result ok"])
        env = dict(ENV, RH_STORE=str(c.store), RH_RUN_ID=str(c.rid), **extra)
        rc, out, err = run(c.run_args(3, 1), binary=DRIVER, env=env)
        v = view_of(out)
        check(rc != 0 and cause(v) != "succeeded", f"{name}: the run does not succeed: {rc} {cause(v)}")
        check(len(c.launches()) <= 1 and not c.effects(), f"{name}: no effect and at most the first launch")
        joins_ok(c, name)
        before = c.launches()
        run(c.resume_args(), binary=DRIVER, env=env)
        check(c.launches() == before, f"{name}: reopen starts nothing")


def case_boot_loss_across_processes():
    # The driver flips the boot identity for the whole process, so a loss is only
    # observable across two processes: bind under the real boot, then reopen under another.
    c = Case()
    c.plan("default", ["mark started", "delta x", "sleep 1", "effect", "result ok"])
    rc, out, err = run(c.run_args(3, 1), binary=DRIVER, env=dict(ENV, RH_CRASH_POINT="after_dispatch:1"))
    check(rc == 42, f"boot loss: the first owner died at the cut: {rc} {err!r}")
    time.sleep(1.5)
    before = c.launches()
    check(len(before) <= 1, "boot loss: at most one launch before the cut")
    rc2, out2, err2 = run(c.resume_args(), binary=DRIVER, env=dict(ENV, RH_FAKE_BOOT="1"))
    check(rc2 != 0 and cause(view_of(out2)) != "succeeded", f"boot loss: the run does not succeed: {rc2} {cause(view_of(out2))}")
    check(c.launches() == before and not c.effects(), "boot loss: no effect and no launch after the loss")
    rc3, out3, err3 = run(c.resume_args(), binary=DRIVER, env=dict(ENV, RH_FAKE_BOOT="1"))
    check(c.launches() == before and cause(view_of(out3)) != "succeeded", f"boot loss: reopen starts nothing: {rc3} {err3!r}")
    joins_ok(c, "boot loss")


def case_crash_after_dispatch_and_resume():
    c = Case()
    c.plan("default", ["mark started", "delta x", "sleep 1", "effect", "result ok"])
    env = dict(ENV, RH_CRASH_POINT="after_dispatch:1")
    rc, out, err = run(c.run_args(3, 1), binary=DRIVER, env=env)
    check(rc == 42, f"crash after dispatch: the owner died at the cut: {rc} {err!r}")
    time.sleep(1.5)
    before = c.launches()
    check(len(before) <= 1, "crash after dispatch: at most one launch before the cut")
    # Mismatched resume authority is refused, whatever the journal says.
    other = c.dir / "bin" / "other"
    other.write_text(c.exe.read_text())
    other.chmod(0o755)
    rc2, out2, err2 = run(c.resume_args(exe=other))
    check(rc2 != 0 and c.launches() == before, f"mismatched resume grant is refused with no launch: {rc2} {err2!r}")
    rc3, out3, err3 = run(c.resume_args())
    check(len(c.launches()) == len(before) and not c.effects(),
          f"resume of a dispatched attempt does not launch or repeat it: {rc3} {err3!r}")
    check(cause(view_of(out3)) != "succeeded", "resume of a dispatched attempt is never reported as success")
    joins_ok(c, "crash after dispatch")


# --- storage tampering -----------------------------------------------------------

def case_tampered_policy():
    c = Case()
    c.plan("default", ["delta x", "effect", "result ok"])
    rc, out, err = run(c.run_args(3, 1))
    check(rc == 0, f"tamper setup: {rc} {err!r}")
    monitor = c.host_dir() / "monitor"
    good = monitor.read_bytes()
    before = c.launches()
    for name, offset in (("version byte", 8), ("sealed body", 100)):
        bad = bytearray(good)
        bad[offset] ^= 0x01
        monitor.write_bytes(bytes(bad))
        rc, out, err = run(["workflow", "status", *c.base()])
        check(rc != 0 and cause(view_of(out)) is None, f"corrupt policy {name}: status fails closed: {rc} {err!r}")
        rc, out, err = run(c.resume_args())
        check(rc != 0 and c.launches() == before, f"corrupt policy {name}: resume fails closed with no launch")
        rc, out, err = run(["workflow", "cancel", *c.base()])
        check(rc != 0 and c.launches() == before, f"corrupt policy {name}: busy cancel opens fail closed")
    monitor.write_bytes(good)
    rc, v, _ = status(c)
    check(rc == 0 and cause(v) == "succeeded", "restored policy opens again")
    monitor.unlink()
    rc, out, err = run(["workflow", "status", *c.base()])
    check(rc != 0, f"missing policy fails closed: {rc} {err!r}")


def main():
    cases = [
        case_bad_flags, case_unsupported_shapes, case_plain_success_and_legacy,
        lambda: case_heartbeat_flood_zero_allowance("receipt"), lambda: case_heartbeat_flood_zero_allowance("silent"),
        case_output_across_intervals, case_replacement_then_success, case_stall_again_and_root_limit,
        case_uncertain_outcomes, case_provider_overflow, case_cancel_during_first_attempt, case_busy_cancel,
        case_cancel_between_stop_and_successor, case_clock_driver, case_boot_loss_across_processes,
        case_crash_after_dispatch_and_resume,
        case_tampered_policy,
    ]
    try:
        for fn in cases:
            fn()
    finally:
        for p in procs:
            if p.poll() is None:
                try:
                    os.killpg(p.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
                p.wait()
    for name, why in UNSUPPORTED.items():
        print(f"UNSUPPORTED (documented, not claimed): {name}: {why}")
    if failures:
        print(f"run-progress process checks FAILED: {len(failures)} of {checked}", flush=True)
        return 1
    print(f"run-progress process checks passed: {checked} observations in {Case.n} isolated cases, logs {WORK}", flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
