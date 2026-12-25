#!/usr/bin/env python3
"""RC3 and RC5 progress across owner loss, on real processes.

usage: check.py ABSOLUTE_NOKO ABSOLUTE_DRIVER_NOKO

Runs the actual CLI and the offline provider of tests/run_progress. A first
owner (the RUNHOST_DRIVER build) stops at an armed point and waits on a private
pipe. The harness then moves its scripted clock, cancels, or lets it die. A
second owner reopens the same store. Launches, effects and pids come from the
provider records, never from the system under test.

An armed point that is never reached fails the case. Harness teardown kills
leftover providers. That cleanup is not counted as a coordinator join.
"""
import importlib.util
import json
import os
import select
import signal
import subprocess
import sys
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("run_progress_check", HERE.parent / "run_progress" / "check.py")
rp = importlib.util.module_from_spec(spec)
spec.loader.exec_module(rp)  # reads the same two binary arguments
check, cause, run, view_of, alive = rp.check, rp.cause, rp.run, rp.view_of, rp.alive
BIN, DRIVER, ENV = rp.BIN, rp.DRIVER, rp.ENV

FRAME = 128
BOUND = 60
ONE_SHOT = ["delta " + rp.REPLY_CANARY, "effect", "result ok"]


class Owner:
    """A driver owner with armed rows. Each row is (point, op, occurrence)."""

    def __init__(self, c, args, arms=(), clock=None, binary=None, extra=None):
        event_read, event_write = os.pipe()
        reply_read, reply_write = os.pipe()
        env = dict(ENV, RH_STORE=str(c.store), RH_RUN_ID=str(c.rid), RH_CUT=f"{event_write},{reply_read}",
                   RH_CUT_ARM=";".join(f"{p}/{o}/{n}" for p, o, n in arms), **(extra or {}))
        if clock:
            env["RH_CLOCK"] = clock
        self.p = subprocess.Popen([binary or DRIVER, *args], stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                  text=True, env=env, start_new_session=True, pass_fds=(event_write, reply_read))
        rp.procs.append(self.p)
        os.close(event_write)
        os.close(reply_read)
        self.events, self.replies = event_read, reply_write

    def _frame(self):
        data = b""
        end = time.monotonic() + BOUND
        while len(data) < FRAME:
            left = end - time.monotonic()
            if left <= 0 or not select.select([self.events], [], [], left)[0]:
                return data
            part = os.read(self.events, FRAME - len(data))
            if not part:
                return data
            data += part
        return data

    def ready(self, point, op, occur, label):
        data = self._frame()
        f = data.decode("ascii", "replace").split()
        ok = (len(data) == FRAME and data.endswith(b"\n") and len(f) == 7 and f[0] == "ready"
              and f[1] == str(self.p.pid) and f[2:5] == [point, op, str(occur)])
        if not check(ok, f"{label}: ready frame for {point}/{op}/{occur}, got {data!r}"):
            return None
        return {"point": point, "op": op, "occur": occur, "attempt": int(f[5]), "revision": int(f[6])}

    def reply(self, event, verb="go", wall="-", elapsed="-", valid="1", boot="0"):
        text = f"{verb} {event['point']} {event['op']} {event['occur']} {wall} {elapsed} {valid} {boot}"
        os.write(self.replies, text.encode().ljust(FRAME - 1) + b"\n")

    def finish(self, label):
        rc, out, err = rp.finish(self.p, BOUND)
        check(self._frame() == b"", f"{label}: no unexpected control event")
        os.close(self.events)
        os.close(self.replies)
        check(rc != 45, f"{label}: the control protocol was accepted")
        return rc, out, err


def wait_mark(c, path, label):
    """Block on directory change events until the provider writes its mark."""
    fd = os.open(str(c.rec), os.O_RDONLY)
    queue = select.kqueue()
    try:
        watch = select.kevent(fd, filter=select.KQ_FILTER_VNODE, flags=select.KQ_EV_ADD | select.KQ_EV_CLEAR,
                              fflags=select.KQ_NOTE_WRITE)
        queue.control([watch], 0)
        end = time.monotonic() + 30
        while not path.exists():
            left = end - time.monotonic()
            if left <= 0:
                break
            queue.control(None, 1, left)
    finally:
        queue.close()
        os.close(fd)
    return check(path.exists(), f"{label}: provider mark {path.name}")


def selected_bytes(c):
    """Every stored byte of the run, read before any reopen can repair it."""
    out = {}
    for base in (c.host_dir(), c.store / f"{c.rid:016x}"):
        if base.is_dir():
            for f in sorted(base.rglob("*")):
                if f.is_file():
                    out[str(f.relative_to(c.store))] = f.read_bytes()
    return out


def reap(c):
    """Harness teardown only."""
    for row in c.launches():
        if alive(row["pid"]):
            try:
                os.kill(row["pid"], signal.SIGKILL)
            except ProcessLookupError:
                pass


def new_case(plan=None):
    c = rp.Case()
    c.plan("default", plan or ONE_SHOT)
    return c


def reopen(c, label, launches, succeeds, orphan=False):
    """Owner two: status, mismatched authority, resume, then repeat both.

    An orphan is a child the dead owner never joined. It stays unresolved
    through owner two and no join is claimed for it."""
    before = len(c.launches())
    rc, v, err = rp.status(c)
    check(rc == 0, f"{label}: fresh status opens the store: {rc} {err!r}")
    check(len(c.launches()) == before, f"{label}: status launches nothing")
    other = c.dir / "bin" / "other"
    other.write_text(c.exe.read_text())
    other.chmod(0o755)
    if cause(v) is None:
        rc, _, err = run(c.resume_args(exe=other))
        check(rc != 0 and len(c.launches()) == before, f"{label}: mismatched authority cannot launch: {rc} {err!r}")
    rc, _, err = run(c.resume_args())
    _, v2, _ = rp.status(c)
    check(len(c.launches()) == launches, f"{label}: launches after resume {len(c.launches())}, want {launches}"
          f" (before {before}, exit {rc}, {err!r}, {cause(v2)})")
    if succeeds:
        check(cause(v2) == "succeeded", f"{label}: resume succeeds: {cause(v2)} {err!r}")
        check(len(c.agent_successes(v2)) == 1, f"{label}: one winning agent output")
    else:
        check(cause(v2) not in (None, "succeeded"), f"{label}: resume ends unsuccessfully: {cause(v2)} {err!r}")
    run(c.resume_args())
    _, v3, _ = rp.status(c)
    check(len(c.launches()) == launches, f"{label}: repeated reopen adds no launch")
    check(v2.get("digest") == v3.get("digest") and cause(v2) == cause(v3), f"{label}: repeated reopen is stable")
    rp.scan_canaries(c, [err, json.dumps(v2), json.dumps(v3)], label)
    if orphan:
        reap(c)
        _, v4, _ = rp.status(c)
        check(v4.get("digest") == v3.get("digest"), f"{label}: the orphan published nothing")
    else:
        rp.joins_ok(c, label)


def die_at(arm, label, plan=None, args=None, before=None, mark=None):
    """Run the first owner to one armed row and kill it there."""
    c = new_case(plan)
    if before:
        before(c)
    o = Owner(c, args(c) if args else c.run_args(20, 1), [arm])
    event = o.ready(*arm, label)
    if event:
        if mark:
            wait_mark(c, mark(c), label)
        o.reply(event, "die")
    rc, _, err = o.finish(label)
    check(rc == 42, f"{label}: the owner died at the cut: {rc} {err!r}")
    return c, event


def go_through(arm, label):
    """The control: the same armed row continues and the run succeeds."""
    c = new_case()
    o = Owner(c, c.run_args(20, 1), [arm])
    event = o.ready(*arm, label)
    if event:
        o.reply(event)
    rc, out, err = o.finish(label)
    check(rc == 0 and cause(view_of(out)) == "succeeded", f"{label} control: succeeds: {rc} {err!r}")
    check(len(c.launches()) == 1 and len(c.effects()) == 1, f"{label} control: one launch, one effect")


# --- initial claim publication cuts ------------------------------------------------

# Dispatch occurrence 1 is the literal seed step. Occurrence 2 is the agent claim.
# Only the agent claim writes a new engine image.
BEFORE_APPEND = [("cut_before_publish", "dispatch", 2), ("cut_image_written", "dispatch", 1),
                 ("cut_image_synced", "dispatch", 1), ("cut_evidence_written", "dispatch", 2),
                 ("cut_evidence_synced", "dispatch", 2), ("cut_after_publish", "dispatch", 2),
                 ("cut_before_append", "dispatch", 2)]
AFTER_APPEND = [("cut_after_append", "dispatch", 2), ("cut_before_receipt", "dispatch", 2),
                ("cut_after_receipt", "dispatch", 2)]


def case_initial_claim_cuts():
    for arm in BEFORE_APPEND:
        label = f"initial {arm[0]}"
        go_through(arm, label)
        c, event = die_at(arm, label)
        check(not c.launches() and not c.effects(), f"{label}: zero launches at death")
        stored = selected_bytes(c)
        _, v, _ = rp.status(c)
        check(event and v.get("revision") == str(event["revision"] - 1), f"{label}: previous head only {v.get('revision')}")
        after = selected_bytes(c)
        check(all(after.get(k) == b for k, b in stored.items() if "/e-" in k or "/i-" in k),
              f"{label}: status repairs no image or evidence")
        reopen(c, label, 1, True)
        check(len(c.effects()) == 1, f"{label}: one effect after the fresh claim")
    for arm in AFTER_APPEND:
        label = f"initial {arm[0]}"
        go_through(arm, label)
        c, event = die_at(arm, label)
        check(not c.launches(), f"{label}: zero launches at death")
        stored = selected_bytes(c)
        _, v, _ = rp.status(c)
        check(event and v.get("revision") == str(event["revision"]), f"{label}: the new head survives {v.get('revision')}")
        reopen(c, label, 0, False)
        if arm[0] == "cut_before_receipt":
            key = next((k for k in stored if k.endswith("/receipt")), None)
            check(key and selected_bytes(c).get(key) != stored[key], f"{label}: the missing host receipt was repaired")


def case_complete_cut():
    for point in ("cut_after_append", "cut_before_receipt", "cut_after_receipt"):
        label = f"complete {point}"
        c, _ = die_at((point, "complete", 2), label)
        check(len(c.launches()) == 1 and len(c.effects()) == 1, f"{label}: one launch and effect at death")
        reopen(c, label, 1, True)
        check(len(c.effects()) == 1, f"{label}: one durable result")
        go_through((point, "complete", 2), label)
    # Before the Complete append the Dispatch has no settlement, so it stays unresolved.
    for point in ("cut_before_publish", "cut_evidence_written", "cut_evidence_synced", "cut_after_publish",
                  "cut_before_append"):
        label = f"complete {point}"
        go_through((point, "complete", 2), label)
        c, _ = die_at((point, "complete", 2), label)
        check(len(c.launches()) == 1 and len(c.effects()) == 1, f"{label}: one launch and effect at death")
        reopen(c, label, 1, False)
        check(len(c.effects()) == 1, f"{label}: no second effect")


# --- clocks and cancellation --------------------------------------------------------

PRE_CLAIM = ("cut_pre_claim", "-", 1)


def paused_claim(label, rows, want_launches, want_causes, during=None):
    """Pause after Reserve, apply one clock row, and let production resample."""
    c = new_case()
    o = Owner(c, c.run_args(3, 1), [PRE_CLAIM])
    event = o.ready(*PRE_CLAIM, label)
    if event:
        if during:
            during(c)
        o.reply(event, **rows)
    rc, out, err = o.finish(label)
    v = view_of(out)
    check(cause(v) in want_causes, f"{label}: cause {cause(v)} not in {want_causes}: {rc} {err!r}")
    check(len(c.launches()) == want_launches, f"{label}: launches {len(c.launches())}, want {want_launches}")
    _, v2, _ = rp.status(c)
    check(cause(v2) == cause(v), f"{label}: the decision is durable {cause(v2)}")
    run(c.resume_args())
    check(len(c.launches()) == want_launches, f"{label}: resume adds no launch")
    rp.joins_ok(c, label)


def case_clocks_at_claim():
    # --deadline-ms is 60000.
    paused_claim("sleep expiry", dict(wall=90000, elapsed=1), 0, ("timeout",))
    paused_claim("wall deadline equality", dict(wall=60000, elapsed=1), 0, ("timeout",))
    paused_claim("elapsed deadline equality", dict(wall=1, elapsed=60000), 0, ("timeout",))
    one_millisecond_before("wall one millisecond before", dict(wall=59999, elapsed=1))
    one_millisecond_before("elapsed one millisecond before", dict(wall=1, elapsed=59999))
    paused_claim("lost elapsed", dict(valid="0"), 0, ("timeout",))
    paused_claim("boot change", dict(boot="1"), 0, ("timeout",))
    paused_claim("cancel with expiry", dict(wall=90000, elapsed=1), 0, ("cancelled",), during=busy_cancel)


def one_millisecond_before(label, row):
    """The positive boundary control. The provider budget is the remaining time, so a real
    provider cannot finish in one millisecond. The observation is that production issues and
    consumes the right, which is the only way to reach the start point."""
    start = ("cut_before_start", "-", 1)
    c = new_case()
    o = Owner(c, c.run_args(3, 1), [PRE_CLAIM, start])
    event = o.ready(*PRE_CLAIM, label)
    if event:
        o.reply(event, **row)
        event = o.ready(*start, label)
    if event:
        o.reply(event, "die")
    rc, _, err = o.finish(label)
    check(rc == 42 and not c.launches(), f"{label}: the right was consumed before the start: {rc} {err!r}")


def busy_cancel(c):
    rc, _, err = run(["workflow", "cancel", *c.base()])
    check(rc in (0, 1), f"busy cancel: the second process answered: {rc} {err!r}")


def case_regression():
    """Each reading regresses alone inside one owner, from a pinned clock."""
    for name, row in (("wall regression", dict(wall=10, elapsed=5000)),
                      ("elapsed regression", dict(wall=5000, elapsed=10))):
        c = new_case()
        arms = [PRE_CLAIM, ("cut_before_consume", "-", 1)]
        o = Owner(c, c.run_args(3, 1), arms)
        event = o.ready(*arms[0], name)
        if event:
            o.reply(event, wall=5000, elapsed=5000)
            event = o.ready(*arms[1], name)
        if event:
            o.reply(event, **row)
        _, out, _ = o.finish(name)
        check(cause(view_of(out)) == "timeout" and not c.launches(), f"{name}: no extra time and no launch")
        run(c.resume_args())
        check(not c.launches(), f"{name}: a later good clock cannot clear it")


def case_regression_across_owners():
    """The claim commits at a later time. The next owner reads an earlier one."""
    arm = ("cut_after_append", "dispatch", 2)
    for label, clock in (("backward clock", "1,1,1,0"), ("unknown elapsed", "20000,20000,0,0"),
                         ("other boot", "20000,20000,1,1")):
        c = new_case()
        o = Owner(c, c.run_args(3, 1), [PRE_CLAIM, arm])
        event = o.ready(*PRE_CLAIM, label)
        if event:
            o.reply(event, wall=20000, elapsed=20000)
            event = o.ready(*arm, label)
        if event:
            o.reply(event, "die")
        o.finish(label)
        o = Owner(c, c.resume_args(), clock=clock)
        o.finish(label)
        _, v, _ = rp.status(c)
        check(cause(v) == "timeout" and not c.launches(), f"{label}: no launch on reopen: {cause(v)}")
        run(c.resume_args())
        check(not c.launches(), f"{label}: a later good clock cannot clear it")


def case_live_and_consume_cancel():
    live = ("cut_live_wait", "-", 1)
    c = new_case(["mark started", "hang 30"])
    o = Owner(c, c.run_args(20, 1), [live])
    event = o.ready(*live, "live cancel")
    if event:
        wait_mark(c, c.mark(1, "started"), "live cancel")
        busy_cancel(c)
        o.reply(event)
    _, out, _ = o.finish("live cancel")
    check(cause(view_of(out)) == "cancelled" and len(c.launches()) == 1, "live cancel: cancel wins, one start")
    run(c.resume_args())
    check(len(c.launches()) == 1, "live cancel: nothing queued on reopen")
    rp.joins_ok(c, "live cancel")

    # Successor claim and receipt are durable. Cancel lands before consumption.
    consume = ("cut_before_consume", "-", 2)
    c = new_case()
    c.plan("1", rp.plan_stall_receipt())
    o = Owner(c, c.run_args(2, 1, steps=5), [consume])
    event = o.ready(*consume, "successor cancel")
    if event:
        busy_cancel(c)
        o.reply(event)
    _, out, _ = o.finish("successor cancel")
    check(cause(view_of(out)) == "cancelled" and len(c.launches()) == 1, "successor cancel: one start in total")
    run(c.resume_args())
    check(len(c.launches()) == 1, "successor cancel: nothing queued on reopen")


# --- issued work --------------------------------------------------------------------

def case_issued_work_is_never_redispatched():
    # The start is observed on the first agent event. The init record is not one.
    # A thinking delta shows the start without any output or effect.
    shapes = {
        "after start": (["think", "mark started", "sleep 30"], 0, "started"),
        "after effect with partial response": (["effect", "delta " + rp.REPLY_CANARY, "mark effected", "sleep 30"],
                                               1, "effected"),
    }
    for name, (plan, effects, mark) in shapes.items():
        arm = ("cut_after_start", "-", 1)
        c, _ = die_at(arm, name, plan=plan, args=lambda c: c.run_args(2, 3, steps=6),
                      mark=lambda c, m=mark: c.mark(1, m))
        check(len(c.launches()) == 1 and len(c.effects()) == effects, f"{name}: observed counts before resume")
        time.sleep(2.5)  # stall time passes on the real clock
        reopen(c, name, 1, False, orphan=True)
        check(len(c.effects()) == effects, f"{name}: the observed effect count is preserved")
    label = "unreadable response"
    c, _ = die_at(("cut_before_settle", "-", 1), label, plan=["effect", "partial"])
    check(len(c.launches()) == 1 and len(c.effects()) == 1, f"{label}: one launch, one effect")
    reopen(c, label, 1, False)
    check(len(c.effects()) == 1, f"{label}: no second effect")
    label = "before settlement"
    go_through(("cut_before_settle", "-", 1), label)
    c, _ = die_at(("cut_before_settle", "-", 1), label)
    check(len(c.launches()) == 1 and len(c.effects()) == 1, f"{label}: one launch, one effect")
    reopen(c, label, 1, False)
    check(len(c.effects()) == 1, f"{label}: no second effect")


# --- stop confirmation and successor --------------------------------------------------

def stalled_control(label, arm):
    """The same armed row continues. The stopped attempt is joined before one successor wins."""
    c = new_case()
    c.plan("1", rp.plan_stall_receipt())
    o = Owner(c, c.run_args(2, 1, steps=5), [arm])
    event = o.ready(*arm, label)
    if event:
        o.reply(event)
    rc, out, err = o.finish(label)
    v = view_of(out)
    check(rc == 0 and cause(v) == "succeeded", f"{label} control: succeeds: {rc} {cause(v)} {err!r}")
    check(len(c.launches()) == 2 and c.effects() == ["effect-2"], f"{label} control: two launches, successor effect")
    check(len(c.agent_successes(v)) == 1, f"{label} control: one winning agent output")
    rp.joins_ok(c, f"{label} control")


def stalled_case(label, arm, want_after_death, want_after_resume, succeeds):
    stalled_control(label, arm)
    c, _ = die_at(arm, label, args=lambda c: c.run_args(2, 1, steps=5),
                  before=lambda c: c.plan("1", rp.plan_stall_receipt()))
    check(len(c.launches()) == want_after_death, f"{label}: launches at death {len(c.launches())}")
    reopen(c, label, want_after_resume, succeeds)


def case_confirmation_and_successor():
    stalled_case("before stop confirmation", ("cut_before_confirm", "-", 1), 1, 1, False)
    stalled_case("stop confirmation prepared", ("cut_confirm_prepared", "-", 1), 1, 1, False)
    stalled_case("before replace publish", ("cut_before_publish", "replace", 1), 1, 1, False)
    # The image and entry boundaries of the replacement, all before its append.
    for point in ("cut_image_written", "cut_image_synced", "cut_evidence_written", "cut_evidence_synced",
                  "cut_after_publish"):
        stalled_case(f"replace {point}", (point, "replace", 1), 1, 1, False)
    stalled_case("before replace append", ("cut_before_append", "replace", 1), 1, 1, False)
    stalled_case("after replace append", ("cut_after_append", "replace", 1), 1, 2, True)
    stalled_case("before replace receipt", ("cut_before_receipt", "replace", 1), 1, 2, True)
    stalled_case("after replace receipt", ("cut_after_receipt", "replace", 1), 1, 2, True)
    # Successor claim and Dispatch. Dispatch occurrence 3 is the successor.
    stalled_case("before successor claim append", ("cut_before_append", "dispatch", 3), 1, 2, True)
    stalled_case("after successor claim append", ("cut_after_append", "dispatch", 3), 1, 1, False)
    stalled_case("before successor start", ("cut_before_start", "-", 2), 1, 1, False)


def case_successor_after_start():
    label = "after successor start"
    arm = ("cut_before_settle", "-", 2)
    c = new_case(["mark started", "effect", "result second"])
    c.plan("1", rp.plan_stall_receipt())
    o = Owner(c, c.run_args(2, 1, steps=5), [arm])
    event = o.ready(*arm, label)
    if event:
        o.reply(event, "die")
    o.finish(label)
    check(len(c.launches()) == 2, f"{label}: two launches at death")
    reopen(c, label, 2, False)
    check(c.effects() == ["effect-2"], f"{label}: no third launch or duplicate effect {c.effects()}")


# --- bounds and controls --------------------------------------------------------------

def case_no_replacement_bounds():
    silent = ["term silent", "mark started", "hang 30"]
    refused = ["term receipt", "refuse"]
    for name, plan, repl, steps in (("missing receipt", silent, 1, 5),
                                    ("exhausted allowance", rp.plan_stall_receipt(), 0, 5),
                                    ("root limit one", rp.plan_stall_receipt(), 1, 2),
                                    ("provider overflow", refused, 2, 6)):
        c = new_case(plan)
        _, out, _ = run(c.run_args(2, repl, steps=steps))
        check(len(c.launches()) == 1 and cause(view_of(out)) != "succeeded", f"{name}: one launch, no replacement")
        run(c.resume_args())
        check(len(c.launches()) == 1, f"{name}: no unchanged retry on reopen")
        rp.joins_ok(c, name)


def case_release_has_no_controls():
    markers = (b"RH_CUT", b"RH_CLOCK", b"RH_ORIGIN_BACK", b"cut_pre_claim", b"cut_before_append", b"cut_image_synced",
               b"cut_confirm_prepared")
    plain, armed = Path(BIN).read_bytes(), Path(DRIVER).read_bytes()
    for m in markers:
        check(m not in plain, f"release binary carries no {m.decode()}")
        check(m in armed, f"driver binary carries {m.decode()}")
    # The same settings and pipes leave the plain binary unaffected.
    c = new_case()
    o = Owner(c, c.run_args(3, 1), [PRE_CLAIM], clock="90000,90000,0,1", binary=BIN)
    check(o._frame() == b"", "release binary emits no event")
    rc, out, err = rp.finish(o.p, BOUND)
    check(rc == 0 and cause(view_of(out)) == "succeeded", f"release binary ignores the script: {rc} {err!r}")
    check(len(c.launches()) == 1, "release binary launches normally")
    os.close(o.events)
    os.close(o.replies)
    # Positive control: the armed driver responds to the same row.
    paused_claim("armed control", dict(valid="0"), 0, ("timeout",))


def refused_control(label, arms="", extra=None):
    """A malformed control input stops the driver with its refusal code and launches nothing."""
    c = new_case()
    event_read, event_write = os.pipe()
    reply_read, reply_write = os.pipe()
    env = dict(ENV, RH_STORE=str(c.store), RH_RUN_ID=str(c.rid), RH_CUT=f"{event_write},{reply_read}",
               RH_CUT_ARM=arms)
    env.update(extra or {})
    p = subprocess.Popen([DRIVER, *c.run_args(3, 1)], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
                         env=env, start_new_session=True, pass_fds=(event_write, reply_read))
    rp.procs.append(p)
    os.close(event_write)
    os.close(reply_read)
    rc, _, err = rp.finish(p, BOUND)
    os.close(event_read)
    os.close(reply_write)
    check(rc == 45 and not c.launches(), f"{label}: refused with 45 and no launch: {rc} {err!r}")


def case_malformed_controls():
    refused_control("unknown cut op", arms="cut_before_publish/bogus/1")
    refused_control("zero occurrence", arms="cut_before_publish/dispatch/0")
    # A pinned clock needs the binding, and a malformed run id makes it invalid.
    refused_control("invalid binding", extra={"RH_CLOCK": "1,1,1,0", "RH_RUN_ID": "007"})
    refused_control("origin without a clock", extra={"RH_ORIGIN_BACK": "1000"})
    refused_control("zero origin", extra={"RH_CLOCK": "0,0,1,0", "RH_ORIGIN_BACK": "0"})
    refused_control("origin before the clock began", extra={"RH_CLOCK": "0,0,1,0", "RH_ORIGIN_BACK": str(2**63)})


def main():
    cases = [case_malformed_controls, case_release_has_no_controls, case_initial_claim_cuts, case_complete_cut, case_clocks_at_claim,
             case_regression, case_regression_across_owners, case_live_and_consume_cancel,
             case_issued_work_is_never_redispatched, case_confirmation_and_successor, case_successor_after_start,
             case_no_replacement_bounds]
    try:
        for fn in cases:
            fn()
    finally:
        for p in rp.procs:
            if p.poll() is None:
                try:
                    os.killpg(p.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
                p.wait()
        for record in rp.WORK.glob("case*/record/launches.log"):
            for line in record.read_text().splitlines():
                pid = view_of(line).get("pid")
                if pid and alive(pid):
                    try:
                        os.kill(pid, signal.SIGKILL)
                    except ProcessLookupError:
                        pass
    if rp.failures:
        print(f"progress-cuts process checks FAILED: {len(rp.failures)} of {rp.checked}, logs {rp.WORK}", flush=True)
        return 1
    print(f"progress-cuts process checks passed: {rp.checked} observations in {rp.Case.n} isolated cases, "
          f"logs {rp.WORK}", flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
