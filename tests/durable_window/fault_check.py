#!/usr/bin/env python3
"""Crash-cut acceptance of the durable window mode (optional fault driver).

usage: python -B tests/durable_window/fault_check.py ABS_DEBUG_DRIVER ABS_SPEED_DRIVER

The two binaries are `noko` built with -define:RUNHOST_DRIVER=true, in
debug and in -o:speed, with no staging define. The driver build
adds one test-only hook (odin/runhost/driver_darwin.odin): the environment
variable RH_CRASH_POINT=<point>[:N] makes the process leave with _exit(42) at the
Nth hit of a named barrier. The window journal reports every cut it commits
through the same barriers (window_journal.odin hit_barrier).
RH_CRASH_WAIT_FILE makes a named cut wait for a fixture publication before
exiting. Production binaries ignore both variables.

Each cut is a separate private case. The first process crashes at the cut, the
restart is another process without the variable. Evidence
  * the status view before and after, the fixture ledger and the stored sink
  * a sweep of every barrier occurrence of one run, with invariants that hold at
    every cut: nothing starts twice, an unresolved Dispatch freezes Ambiguous, no
    Dispatch means the run completes with the exact array, committed receipts
    survive unchanged, the FILE is replaced or removed, nothing survives
  * named deterministic cuts on a serial run (capacity one) whose barrier
    positions are fixed by construction and whose preconditions are asserted
    before the restart is judged
No sleeps are evidence. A child that survives its crashed parent is awaited by
its process state, then reaped by this script.
"""
import hashlib
import json
import os
import subprocess
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import cli_common as cc  # noqa: E402
from cli_common import (Case, check, expect, plan, tokens, array_bytes, view, cause, sink_ref, verdict,  # noqa: E402
                        wait_events, has_start, success_receipts, phases, uncertain_items)
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402

cc.parse_binaries(sys.argv[1:], 2, "usage: fault_check.py ABS_DEBUG_DRIVER ABS_SPEED_DRIVER")
BINS = check_modes.given({"debug": sys.argv[1], "speed": sys.argv[2]})
cc.work_root("durable-window-fault-")

CRASH_ENV = "RH_CRASH_POINT"
POINTS = ["before_initial_receipt", "after_create", "after_reserve", "after_dispatch", "after_result_sync", "after_receipt_commit"]
MAX_OCCURRENCE = 40
SWEEP_ITEMS = 3
QUIESCE_SECONDS = 30
REQUIRED = ("reserved_replaced", "refill_no_dispatch", "ambiguous_started_sibling", "dispatch_never_started")
REQUIRED_AGENT_JOIN = ("join_dispatch_unstarted", "join_started")


def make(label, mode):
    return Case(label, mode, BINS[mode])


def crash_run(c, point, occurrence, wait_file=None):
    """First process: stops with _exit(42) at the cut. Returns the exit code."""
    env = {CRASH_ENV: f"{point}:{occurrence}"}
    if wait_file is not None:
        env["RH_CRASH_WAIT_FILE"] = str(wait_file)
    code, out, err = c.noko(c.run_argv(), env_extra=env)
    return code, out, err


def quiesce(c, label):
    """Waits until no fixture child of the case runs. Children without a hold end on their own."""
    end = time.monotonic() + QUIESCE_SECONDS
    while time.monotonic() < end and c.survivors():
        time.sleep(cc.POLL_SECONDS)
    left = c.survivors()
    if left:
        c.kill_orphans()
        check(False, f"[{c.mode}] {label}: a fixture child outlived its crashed parent without a hold: {left}")


def cut_state(c):
    """Status of the crashed run: the confirmed head, read only."""
    code, out, err = c.noko(c.status_argv())
    return code, view(out), err


def judge_restart(c, label, n, join, cov, occurrence_parity):
    """Invariants after one cut and one restart in another process."""
    mode = c.mode
    agent_join = join == "agent"
    scode, v0, serr = cut_state(c)
    starts0, finished0, dups0, joins0, _, _ = verdict(c.events())
    disp0 = phases(v0).count("dispatched") if v0 else 0
    resv0 = phases(v0).count("reserved") if v0 else 0
    done0 = len(success_receipts(v0)) if v0 else 0
    terminal0 = v0 is not None and cause(v0) is not None
    # The restart must not need the original FILE.
    if occurrence_parity:
        c.file.unlink()
    else:
        c.write_plan(plan(["replaced-a", "replaced-b"], worker="agent"))
    code, out, err = c.noko(c.resume_argv())
    v1 = view(out)
    starts1, finished1, dups1, joins1, peak1, timeouts1 = verdict(c.events())
    want = array_bytes([f"r{k}" for k in range(n)])
    check(len(set(starts1)) == len(starts1) and dups1 == [] and dups0 == [],
          f"[{mode}] {label}: no index started twice: {starts1} {dups1}")
    check(starts1[: len(starts0)] == starts0, f"[{mode}] {label}: earlier starts are a prefix of all starts: {starts0} {starts1}")
    check(joins1 <= 1, f"[{mode}] {label}: the join ran at most once: {joins1}")
    check(c.survivors() == [], f"[{mode}] {label}: nothing survives the restart")
    if v1 is None:
        # A cut before the first confirmed record may leave nothing to resume. It must be a closed error.
        check(v0 is None and cc.ERROR_LINE.fullmatch(err) is not None and starts1 == starts0,
              f"[{mode}] {label}: unreadable cut ends in one closed error and no start: {code} {err!r} {out[:80]!r}")
        return
    if terminal0:
        check(v1 == v0 and starts1 == starts0, f"[{mode}] {label}: a frozen terminal is repeated and nothing starts")
        return
    if disp0 > 0:
        check(cause(v1) == "ambiguous" and code == cc.FAIL_EXIT and sink_ref(v1) is None and starts1 == starts0,
              f"[{mode}] {label}: {disp0} unresolved dispatch(es) freeze Ambiguous and start nothing: {code} {cause(v1)} {starts0} {starts1}")
        check(len(uncertain_items(v1)) >= 1, f"[{mode}] {label}: the frozen terminal lists its uncertain keys")
    else:
        check(code == 0 and cause(v1) == "succeeded" and cc.sink_matches(c, v1, want),
              f"[{mode}] {label}: no dispatch outstanding, the run completes with the exact array: {code} {err!r} {cause(v1)}")
        check(sorted(starts1) == list(range(n)) and joins1 == (1 if agent_join else 0) and v1.get("used") == str(n + cc.SOURCE_AND_JOIN),
              f"[{mode}] {label}: each index and the join ran once in total: {starts1} {joins1} {v1.get('used')}")
    kept = [r for r in success_receipts(v0) if r in success_receipts(v1)]
    check(len(kept) == done0, f"[{mode}] {label}: committed receipts are retained unchanged")
    again = c.noko(c.resume_argv())
    check(view(again[1]) == v1 and verdict(c.events())[0] == starts1, f"[{mode}] {label}: a second restart repeats the terminal and starts nothing")
    scode2, sout2, _ = c.noko(c.status_argv())
    check(scode2 == 0 and view(sout2) == v1, f"[{mode}] {label}: status equals the terminal")
    # Coverage of the interesting cut states.
    if disp0 == 0 and resv0 > 0:
        cov["reserved_replaced"] += 1
    if disp0 == 0 and 2 <= done0 <= n + 1:
        cov["refill_no_dispatch"] += 1
    if disp0 > 0 and starts0:
        cov["ambiguous_started_sibling"] += 1
    if disp0 > 0 and not starts0 and not finished0:
        cov["dispatch_never_started"] += 1
    if agent_join and disp0 > 0 and joins0 == 0 and len(finished0) == n:
        cov["join_dispatch_unstarted"] += 1
        check(joins1 == 0, f"[{mode}] {label}: a dispatched join that never started is not started by the restart")
    if agent_join and disp0 > 0 and joins0 == 1:
        cov["join_started"] += 1
        check(joins1 == 1, f"[{mode}] {label}: a started join is not started again")
    if disp0 == 0 and done0 == n + 1 and not terminal0:
        cov["join_committed_unpublished"] += 1


def sweep(mode, join, conc):
    label = f"sweep-join-{join}-cap{conc}"
    cov = {k: 0 for k in (*REQUIRED, *REQUIRED_AGENT_JOIN, "join_committed_unpublished", "cuts")}
    for point in POINTS:
        for occurrence in range(1, MAX_OCCURRENCE + 1):
            c = make(f"{label}-{point}-{occurrence}", mode)
            c.control()
            c.write_plan(plan(tokens(SWEEP_ITEMS), conc=conc, worker="agent", join=join))
            code, out, err = crash_run(c, point, occurrence)
            if code != cc.CRASH_EXIT:
                # The run finished before this occurrence. It must be a clean, exact success.
                v = view(out)
                check(code == 0 and v is not None and cause(v) == "succeeded" and
                      cc.sink_matches(c, v, array_bytes([f"r{k}" for k in range(SWEEP_ITEMS)])),
                      f"[{mode}] {label} {point}: uncut run ends cleanly: {code} {err!r}")
                check(c.survivors() == [], f"[{mode}] {label} {point}: uncut run leaves no process")
                break
            quiesce(c, f"{label} {point}:{occurrence}")
            cov["cuts"] += 1
            judge_restart(c, f"{label} {point}:{occurrence}", SWEEP_ITEMS, join, cov, occurrence % 2 == 1)
        else:
            check(False, f"[{mode}] {label} {point}: more than {MAX_OCCURRENCE} occurrences")
    for key in REQUIRED + (REQUIRED_AGENT_JOIN if join == "agent" else ()):
        check(cov[key] > 0, f"[{mode}] {label}: the sweep reached the cut state '{key}': {cov}")
    print(f"[{mode}] {label}: coverage {cov}", flush=True)


def case_sweep_every_cut():
    for mode in BINS:
        sweep(mode, "pass", 2)
        sweep(mode, "agent", 2)
        sweep(mode, "agent", 1)


# --- named cuts on a serial run --------------------------------------------------------------

def serial(mode, label, point, occurrence, n=3, join="pass", hold=None, wait_start=None):
    c = make(label, mode)
    c.control(hold=hold)
    c.write_plan(plan(tokens(n), conc=1 if hold is None else 2, worker="agent", join=join))
    wait_file = c.rec / f"published-{wait_start}" if wait_start is not None else None
    code, out, err = crash_run(c, point, occurrence, wait_file)
    check(code == cc.CRASH_EXIT, f"[{mode}] {label}: stopped at {point}:{occurrence}: {code} {err!r} {out[:80]!r}")
    if wait_start is not None:
        check(has_start(wait_start)(c.events()), f"[{mode}] {label}: the started child published its start")
        c.kill_orphans()
    else:
        quiesce(c, label)
    return c


def case_refill_after_committed_settlement():
    for mode in BINS:
        # Serial: source, item 0, ... The second committed Complete is item 0.
        c = serial(mode, "settled-no-dispatch", "after_receipt_commit", 2)
        scode, v0, serr = cut_state(c)
        starts0, finished0, *_ = verdict(c.events())
        check(scode == 0 and v0 is not None and cause(v0) is None and phases(v0) == [] and len(success_receipts(v0)) == 2
              and starts0 == [0] and finished0 == [0],
              f"[{mode}] precondition: item 0 committed, nothing dispatched, nothing started after it: {scode} {phases(v0)} {starts0} {finished0}")
        c.file.unlink()
        code, out, err = c.noko(c.resume_argv())
        v = view(out)
        want = array_bytes(["r0", "r1", "r2"])
        check(code == 0 and v is not None and cause(v) == "succeeded" and cc.sink_matches(c, v, want),
              f"[{mode}] refill continues after the committed settlement: {code} {err!r}")
        started, finished, dups, *_ = verdict(c.events())
        check(started == [0, 1, 2] and finished == [0, 1, 2] and dups == [], f"[{mode}] item 0 is not repeated and 1 and 2 run once: {started}")

        # A wrong and a missing grant leave the cut resumable.
        c = serial(mode, "settled-grants", "after_receipt_commit", 2)
        head = view(c.noko(c.status_argv())[1])
        alt = c.install("bin-other")
        got = c.noko(c.resume_argv(exe=alt))
        expect(mode, "changed executable at the cut", got, (cc.FAIL_EXIT, b"", b"noko: workflow resume: denied\n"))
        got = c.noko(c.resume_argv(grant=False))
        check(got[0] == cc.FAIL_EXIT and verdict(c.events())[0] == [0], f"[{mode}] a missing grant starts nothing: {got}")
        after = view(c.noko(c.status_argv())[1])
        check((after or {}).get("digest") == (head or {}).get("digest") or cause(after) is not None,
              f"[{mode}] denied callers leave the head unchanged or only commit a stop")
        if after is not None and cause(after) is None:
            code, out, err = c.noko(c.resume_argv())
            check(code == 0 and cc.sink_matches(c, view(out), array_bytes(["r0", "r1", "r2"])),
                  f"[{mode}] the right grant still completes after the denials: {code} {err!r}")


def case_dispatch_freezes_ambiguous():
    for mode in BINS:
        # Dispatched and never started: the cut is right after the commit of item 0.
        c = serial(mode, "dispatched-unstarted", "after_dispatch", 2)
        scode, v0, _ = cut_state(c)
        check(scode == 0 and v0 is not None and phases(v0) == ["dispatched"] and verdict(c.events())[0] == [],
              f"[{mode}] precondition: item 0 dispatched and not started: {scode} {phases(v0)} {verdict(c.events())[0]}")
        code, out, err = c.noko(c.resume_argv())
        v = view(out)
        check(code == cc.FAIL_EXIT and v is not None and cause(v) == "ambiguous" and uncertain_items(v) == [0] and sink_ref(v) is None,
              f"[{mode}] a dispatch with no start freezes Ambiguous: {code} {err!r} {out[:160]!r}")
        check(c.events() == [], f"[{mode}] the dispatched item is never started afterwards")

        # A started held sibling and a dispatched second one.
        c = serial(mode, "dispatched-sibling", "after_dispatch", 3, hold={0: "release"}, wait_start=0)
        scode, v0, _ = cut_state(c)
        starts0 = verdict(c.events())[0]
        check(scode == 0 and v0 is not None and phases(v0) == ["dispatched", "dispatched"] and starts0 == [0],
              f"[{mode}] precondition: 0 started, 1 dispatched and not started: {phases(v0)} {starts0}")
        c.write_plan(plan(["changed"], worker="agent"))
        code, out, err = c.noko(c.resume_argv())
        v = view(out)
        check(code == cc.FAIL_EXIT and v is not None and cause(v) == "ambiguous" and uncertain_items(v) == [0, 1] and sink_ref(v) is None,
              f"[{mode}] ambiguity with a dispatched sibling: {code} {err!r} {out[:160]!r}")
        check(verdict(c.events())[0] == [0] and verdict(c.events())[2] == [], f"[{mode}] neither sibling is started again: {verdict(c.events())[0]}")

        # A reserved attempt is replaced and runs once.
        c = serial(mode, "reserved", "after_reserve", 2)
        scode, v0, _ = cut_state(c)
        check(scode == 0 and v0 is not None and phases(v0) == ["reserved"] and verdict(c.events())[0] == [],
              f"[{mode}] precondition: item 0 reserved only: {phases(v0)}")
        code, out, err = c.noko(c.resume_argv())
        v = view(out)
        check(code == 0 and v is not None and cause(v) == "succeeded" and cc.sink_matches(c, v, array_bytes(["r0", "r1", "r2"])),
              f"[{mode}] the reserved attempt is replaced and the run completes: {code} {err!r}")
        started, finished, dups, *_ = verdict(c.events())
        check(started == [0, 1, 2] and dups == [], f"[{mode}] each index ran once: {started}")


def case_cancel_never_launches():
    for mode in BINS:
        for point, occurrence in (("after_reserve", 2), ("after_dispatch", 2), ("after_receipt_commit", 2)):
            c = serial(mode, f"cancel-{point}", point, occurrence)
            starts0 = verdict(c.events())[0]
            code, out, err = c.noko(c.cancel_argv())
            v = view(out)
            check(code == 0 and err == b"" and v is not None and cause(v) == "cancelled" and sink_ref(v) is None,
                  f"[{mode}] cancel after {point}:{occurrence} freezes Cancelled: {code} {err!r} {out[:160]!r}")
            check(verdict(c.events())[0] == starts0 and c.survivors() == [], f"[{mode}] cancel after {point}:{occurrence} starts nothing")
            again = c.noko(c.resume_argv())
            check(view(again[1]) == v and verdict(c.events())[0] == starts0, f"[{mode}] a later resume repeats the cancel and starts nothing")


def case_join_cuts():
    for mode in BINS:
        # Serial agent join: source, items 0..2, join. The join is the fifth Dispatch and the fifth Complete.
        c = serial(mode, "join-dispatched", "after_dispatch", 5, join="agent")
        scode, v0, _ = cut_state(c)
        check(scode == 0 and v0 is not None and phases(v0) == ["dispatched"] and verdict(c.events())[3] == 0 and
              sorted(verdict(c.events())[0]) == [0, 1, 2],
              f"[{mode}] precondition: join dispatched and not started: {phases(v0)} {verdict(c.events())}")
        code, out, err = c.noko(c.resume_argv())
        v = view(out)
        check(code == cc.FAIL_EXIT and v is not None and cause(v) == "ambiguous" and sink_ref(v) is None and verdict(c.events())[3] == 0,
              f"[{mode}] a dispatched join is never started by the restart: {code} {err!r}")

        c = serial(mode, "join-committed", "after_receipt_commit", 5, join="agent")
        scode, v0, _ = cut_state(c)
        starts0, _, _, joins0, *_ = verdict(c.events())
        check(scode == 0 and v0 is not None and joins0 == 1 and phases(v0) == [],
              f"[{mode}] precondition: join settled, nothing dispatched: {phases(v0)} {joins0}")
        if v0 is not None and cause(v0) is None:
            c.file.unlink()
            code, out, err = c.noko(c.resume_argv())
            v = view(out)
            want = array_bytes(["r0", "r1", "r2"])
            check(code == 0 and v is not None and cause(v) == "succeeded" and cc.sink_matches(c, v, want) and verdict(c.events())[3] == 1,
                  f"[{mode}] the terminal sink is published once from the settled join without relaunch: {code} {err!r}")
        else:
            check(cause(v0) == "succeeded", f"[{mode}] a cut after the terminal commit is already frozen")


# --- strict driver clock -----------------------------------------------------------------------
#
# RH_FAKE_STRICT makes a requested sample mandatory. A refused request leaves with exit 45. Every
# injected sample writes one evidence line, compared here with an independent read of the binding.

CLOCK_EXIT = 45
BINDING_BYTES = 232
IMAGE_HEADER, IMAGE_FRAME, IMAGE_SEAL = 144, 1088, 80


def binding_path(store, rid):
    return Path(store) / f"h-{rid:016x}" / "binding"


def binding_clock(path):
    """(magic, start, duration) of a sealed binding, read without the code under test."""
    data = path.read_bytes()
    if len(data) != BINDING_BYTES or hashlib.sha256(data[:200]).digest() != data[200:]:
        raise RuntimeError("fixture binding is not sealed")
    return data[:8], int.from_bytes(data[96:104], "little"), int.from_bytes(data[104:112], "little")


def record_times(c):
    """now_ms of every record of the run journal, in order."""
    data = (c.store / f"{c.rid:016x}" / "journal").read_bytes()
    size = len(data) - IMAGE_HEADER - IMAGE_SEAL
    if size < 0 or size % IMAGE_FRAME:
        raise RuntimeError("partial journal")
    bodies = (IMAGE_HEADER + i * IMAGE_FRAME + 14 for i in range(size // IMAGE_FRAME))
    return [int.from_bytes(data[b + 88:b + 96], "little") for b in bodies]


def clock_env(c, now, strict="immediate", store=None):
    env = {"RH_STORE": str(store or c.store), "RH_RUN_ID": str(c.rid), "RH_FAKE_NOW": now,
           "RH_FAKE_EVIDENCE": str(c.dir / "evidence.log")}
    if strict:
        env["RH_FAKE_STRICT"] = strict
    return env


def judge_evidence(c, label, now):
    """Positive evidence of the injected samples. Returns the fixture start and duration."""
    path = c.dir / "evidence.log"
    rows = [line.split() for line in path.read_text().splitlines()] if path.exists() else []
    _, start, duration = binding_clock(binding_path(c.store, c.rid))
    check(rows != [], f"[{c.mode}] {label}: the driver recorded an injected sample")
    for row in rows:
        head = [now, str(c.rid), str(start), str(duration)]
        ok = len(row) == 6 and row[:4] == head
        if ok and now == "exact":
            ok = row[4:] == [str(start + duration), "1"]
        elif ok and now == "regress":
            ok = start > 0 and row[4:] == [str(start - 1), "1"]
        elif ok:
            ok = row[5] == "0"
        check(ok, f"[{c.mode}] {label}: evidence agrees with the fixture binding: {row} {start} {duration}")
    return start, duration


def judge_stop(c, label, v, uncertain):
    """A frozen stop: no sink, join, repeat, later launch or survivor. Status and reopen agree."""
    mode = c.mode
    check(v is not None and sink_ref(v) is None and uncertain_items(v) == uncertain,
          f"[{mode}] {label}: no sink and uncertain {uncertain}: {v and v.get('terminal')}")
    events = c.events()
    check(verdict(events)[2] == [] and verdict(events)[3] == 0 and c.survivors() == [],
          f"[{mode}] {label}: no repeat, join or surviving worker")
    scode, v1, serr = cut_state(c)
    check(scode == 0 and v1 == v, f"[{mode}] {label}: status equals the stop: {scode} {serr!r}")
    again = c.noko(c.resume_argv())
    check(view(again[1]) == v and c.events() == events, f"[{mode}] {label}: a reopen repeats it and starts nothing")


def case_strict_stop_cuts():
    for mode in BINS:
        for label, point, occurrence, now in (("exact-created", "after_create", 1, "exact"),
                                              ("exact-reserved", "after_reserve", 2, "exact"),
                                              ("regress-reserved", "after_reserve", 2, "regress"),
                                              ("lost-reserved", "after_reserve", 2, "lost")):
            c = serial(mode, label, point, occurrence)
            scode, v0, _ = cut_state(c)
            phase = [] if point == "after_create" else ["reserved"]
            check(scode == 0 and v0 is not None and cause(v0) is None and phases(v0) == phase and c.events() == [],
                  f"[{mode}] {label}: precondition: {scode} {v0 and phases(v0)}")
            before = record_times(c)
            code, out, err = c.noko(c.resume_argv(), env_extra=clock_env(c, now))
            v = view(out)
            check(code == cc.TIMEOUT_EXIT and v is not None and cause(v) == "timeout",
                  f"[{mode}] {label}: timeout exit 124: {code} {err!r} {out[:160]!r}")
            if v is None or v0 is None:
                continue
            check(v.get("used") == v0.get("used") and v.get("active") == [] and c.events() == [],
                  f"[{mode}] {label}: charge unchanged, nothing replaced or started: {v0.get('used')} {v.get('used')}")
            start, duration = judge_evidence(c, label, now)
            times = record_times(c)
            want = {"exact": start + duration, "regress": start - 1, "lost": before[-1] if before else None}[now]
            check(times[:len(before)] == before and len(times) == len(before) + 1 and times[-1] == want,
                  f"[{mode}] {label}: one stop record at time {want}: {before} {times}")
            judge_stop(c, label, v, [])


def case_cancel_wins_at_exact_expiry():
    for mode in BINS:
        c = serial(mode, "cancel-expiry", "after_reserve", 2)
        code, out, err = c.noko(c.cancel_argv(), env_extra=clock_env(c, "exact"))
        v = view(out)
        check(code == 0 and err == b"" and v is not None and cause(v) == "cancelled",
              f"[{mode}] cancel wins the exact expiry sample: {code} {err!r} {out[:160]!r}")
        start, duration = judge_evidence(c, "cancel-expiry", "exact")
        check(record_times(c)[-1] == start + duration, f"[{mode}] the cancel record carries the expiry instant")
        judge_stop(c, "cancel-expiry", v, [])


def case_exact_expiry_with_held_items():
    for mode in BINS:
        c = make("held-expiry", mode)
        c.control(hold={0: "release", 1: "release"})
        c.write_plan(plan(tokens(3), worker="agent"))
        gate = c.dir / "gate"
        env = {**clock_env(c, "exact", strict="gated"), "RH_FAKE_GATE": str(gate)}
        p = c.spawn(c.run_argv(extra=["--deadline-ms", "120000"]), env_extra=env)
        try:
            held = wait_events(c, p, cc.all_of(has_start(0), has_start(1)))
            check(held and p.poll() is None, f"[{mode}] held-expiry: the barrier was observed with a live owner")
            check(not (c.dir / "evidence.log").exists(), f"[{mode}] held-expiry: nothing is injected before the gate")
            gate.write_text("")
            code, out, err = cc.finish(p)
            v = view(out)
            check(code == cc.TIMEOUT_EXIT and v is not None and cause(v) == "timeout",
                  f"[{mode}] held-expiry: timeout exit 124: {code} {err!r} {out[:160]!r}")
            started, finished, *_ = verdict(c.events())
            check(sorted(started) == [0, 1] and finished == [], f"[{mode}] held-expiry: 0 and 1 unfinished: {started} {finished}")
            judge_evidence(c, "held-expiry", "exact")
            judge_stop(c, "held-expiry", v, [0, 1])
        finally:
            c.release_all(3)
            cc.kill_group(p)
            c.kill_orphans()


def case_bootstrap_then_verified_injection():
    for mode in BINS:
        c = make("bootstrap-expiry", mode)
        c.control()
        c.write_plan(plan(tokens(2), worker="agent"))
        code, out, err = c.noko(c.run_argv(), env_extra=clock_env(c, "exact", strict=None))
        v = view(out)
        check(code == cc.TIMEOUT_EXIT and v is not None and cause(v) == "timeout" and c.events() == [],
              f"[{mode}] a fresh run bootstraps natively and then expires exactly: {code} {err!r} {out[:160]!r}")
        judge_evidence(c, "bootstrap-expiry", "exact")


def reseal(sealed, start):
    """The binding with another start instant and both digests recomputed, so the decoder admits it."""
    body = bytearray(sealed)
    body[96:104] = start.to_bytes(8, "little")
    body[120:152] = hashlib.sha256(body[8:120]).digest()
    body[200:232] = hashlib.sha256(body[:200]).digest()
    return bytes(body)


def judge_refused_controls(c, sealed, head):
    """Bad controls, a foreign run id and impossible arithmetic leave with the driver error."""
    mode = c.mode
    start = int.from_bytes(sealed[96:104], "little")
    check(reseal(sealed, start) == sealed, f"[{mode}] the fixture sealer reproduces the production bytes")

    def source(label, rid, data):
        root = c.dir / f"source-{label}"
        root.mkdir(mode=0o700)
        target = binding_path(root, rid)
        target.parent.mkdir(mode=0o700)
        target.write_bytes(data)
        return root

    valid = clock_env(c, "exact")
    foreign = c.rid + 1
    rows = (("unknown-mode", {**valid, "RH_FAKE_NOW": "later"}),
            ("unknown-strictness", {**valid, "RH_FAKE_STRICT": "sometimes"}),
            ("strict-without-mode", {**valid, "RH_FAKE_NOW": ""}),
            ("gate-unnamed", {**valid, "RH_FAKE_STRICT": "gated"}),
            ("loss-not-strict", clock_env(c, "lost", strict=None)),
            ("no-store", {**valid, "RH_STORE": ""}),
            ("no-run-id", {**valid, "RH_RUN_ID": ""}),
            ("padded-run-id", {**valid, "RH_RUN_ID": f"0{c.rid}"}),
            ("no-evidence-path", {**valid, "RH_FAKE_EVIDENCE": ""}),
            ("foreign-binding", {**valid, "RH_RUN_ID": str(foreign),
                                 "RH_STORE": str(source("foreign", foreign, sealed))}),
            ("overflow", {**valid, "RH_STORE": str(source("overflow", c.rid, reseal(sealed, 2 ** 64 - 1)))}),
            ("underflow", {**clock_env(c, "regress"),
                           "RH_STORE": str(source("underflow", c.rid, reseal(sealed, 0)))}))
    for label, env in rows:
        code, out, err = c.noko(c.resume_argv(), env_extra=env)
        check(code == CLOCK_EXIT and out == b"", f"[{mode}] {label} is refused: {code} {err!r} {out[:80]!r}")
        check(not (c.dir / "evidence.log").exists() and c.events() == [] and record_times(c) == head,
              f"[{mode}] {label}: no sample, launch or record")


def case_strict_read_refuses_bad_bindings():
    """A fresh or corrupt clock source never yields a sample, so it cannot pass as exact expiry."""
    for mode in BINS:
        c = serial(mode, "clock-source", "after_create", 1)
        sealed = binding_path(c.store, c.rid).read_bytes()
        check(binding_clock(binding_path(c.store, c.rid))[0] == b"NOKOWIN1", f"[{mode}] the fixture is a window binding")
        flipped = sealed[:100] + bytes([sealed[100] ^ 1]) + sealed[101:]
        head = record_times(c)
        for label, data, strict in (("fresh", None, "immediate"), ("corrupt", flipped, "immediate"),
                                    ("short", sealed[:-1], "immediate"), ("long", sealed + b"\0", "immediate"),
                                    ("corrupt-bootstrap", flipped, None)):
            probe = c.dir / f"probe-{label}"
            probe.mkdir(mode=0o700)
            if data is not None:
                target = binding_path(probe, c.rid)
                target.parent.mkdir(mode=0o700)
                target.write_bytes(data)
            code, out, err = c.noko(c.resume_argv(), env_extra=clock_env(c, "exact", strict, store=probe))
            check(code == CLOCK_EXIT and out == b"", f"[{mode}] {label} clock source is refused: {code} {err!r} {out[:80]!r}")
            check(not (c.dir / "evidence.log").exists() and c.events() == [] and record_times(c) == head,
                  f"[{mode}] {label}: no sample, launch or record")
        judge_refused_controls(c, sealed, head)
        # The same fixture with its own valid window binding is sampled.
        code, out, err = c.noko(c.resume_argv(), env_extra=clock_env(c, "exact"))
        check(code == cc.TIMEOUT_EXIT, f"[{mode}] the valid window binding is read: {code} {err!r}")
        judge_evidence(c, "clock-source", "exact")

        # Strict creation has no binding yet, so the first sample is refused.
        c = make("strict-create", mode)
        c.control()
        c.write_plan(plan(tokens(2), worker="agent"))
        code, out, err = c.noko(c.run_argv(), env_extra=clock_env(c, "exact"))
        check(code == CLOCK_EXIT and out == b"" and c.events() == [] and not binding_path(c.store, c.rid).exists(),
              f"[{mode}] strict creation publishes and starts nothing: {code} {err!r}")

        # A corrupt binding is also refused by the ordinary reopen, with no clock control.
        c = serial(mode, "corrupt-reopen", "after_create", 1)
        target = binding_path(c.store, c.rid)
        data = target.read_bytes()
        target.write_bytes(data[:100] + bytes([data[100] ^ 1]) + data[101:])
        code, out, err = c.noko(c.resume_argv())
        check(code == cc.FAIL_EXIT and out == b"" and cc.ERROR_LINE.fullmatch(err) is not None and c.events() == [],
              f"[{mode}] the ordinary reopen refuses a corrupt binding: {code} {err!r}")


def case_strict_read_of_a_legacy_binding():
    legacy = json.dumps({
        "format": "noko-local-v1", "id": "demo", "entryStepId": "start",
        "nodes": [{"id": "seed", "kind": "literal", "text": "go"}, {"id": "w", "kind": "pass"}, {"id": "j", "kind": "pass"}],
        "steps": [{"id": "start", "nodeId": "seed"}, {"id": "each", "nodeId": "w"}, {"id": "end", "nodeId": "j"}],
        "transitions": [{"fromStepId": "start", "target": {"kind": "fanout", "targetStepId": "each", "joinStepId": "end",
                                                           "fanoutDecl": {"items": ["a", "b"], "concurrency": 2}}}]})
    for mode in BINS:
        c = make("legacy-expiry", mode)
        c.write_plan(legacy)
        code, out, err = c.noko(c.run_argv(grant=False, flag=False), env_extra={CRASH_ENV: "after_reserve:1"})
        check(code == cc.CRASH_EXIT, f"[{mode}] the legacy run stopped at the cut: {code} {err!r}")
        check(binding_clock(binding_path(c.store, c.rid))[0] != b"NOKOWIN1", f"[{mode}] the fixture is a legacy binding")
        code, out, err = c.noko(c.resume_argv(grant=False, flag=False), env_extra=clock_env(c, "exact"))
        v = view(out)
        check(code == cc.TIMEOUT_EXIT and v is not None and cause(v) == "timeout" and sink_ref(v) is None,
              f"[{mode}] the legacy binding is read and expires exactly: {code} {err!r} {out[:160]!r}")
        judge_evidence(c, "legacy-expiry", "exact")


# --- monotonic harness waits -------------------------------------------------------------------

class FakeTime:
    """Monotonic time that advances on every read. The wall clock fails on access."""

    def __init__(self):
        self.now = 0.0

    def monotonic(self):
        self.now += 1.0
        return self.now

    def sleep(self, seconds):
        self.now += seconds

    def time(self):
        raise AssertionError("a wait read the wall clock")


def case_waits_use_monotonic_time():
    mode = next(iter(BINS))
    c = make("waits", mode)
    g = globals()
    real = (g["time"], cc.time, cc.alive_here, g["check"])
    complaints, got = [], {}

    def elapsed(name, call):
        fake = g["time"] = cc.time = FakeTime()
        got[name] = (call(), fake.now)

    try:
        cc.alive_here = lambda pid, case_dir: False  # no real signal in this case
        g["check"] = lambda cond, what: complaints.append(what) if not cond else None
        c.events = lambda: []
        c.survivors = lambda: [0]
        elapsed("events-expire", lambda: wait_events(c, None, lambda ev: False, timeout=5))
        elapsed("events-early", lambda: wait_events(c, None, lambda ev: True, timeout=5))
        elapsed("orphans-expire", c.kill_orphans)
        c.kill_orphans = lambda: 0
        elapsed("quiesce-expire", lambda: quiesce(c, "waits"))
        expired = len(complaints)
        c.survivors = lambda: []
        del c.kill_orphans
        elapsed("orphans-early", c.kill_orphans)
        elapsed("quiesce-early", lambda: quiesce(c, "waits"))
    finally:
        g["time"], cc.time, cc.alive_here, g["check"] = real
    check(got["events-expire"][0] is False and 5 <= got["events-expire"][1] <= 10, f"wait_events expires: {got}")
    check(got["events-early"][0] is True and got["events-early"][1] <= 3, f"wait_events ends early: {got}")
    check(15 <= got["orphans-expire"][1] <= 20, f"kill_orphans expires: {got}")
    check(QUIESCE_SECONDS <= got["quiesce-expire"][1] <= QUIESCE_SECONDS + 5 and expired == 1,
          f"quiesce expires and reports: {got} {complaints}")
    check(got["orphans-early"][1] <= 3 and got["quiesce-early"][1] <= 3 and len(complaints) == expired,
          f"quiet cases end early: {got} {complaints}")


# --- process identity of the fixture scan ------------------------------------------------------

def decoy(argv):
    return subprocess.Popen(argv, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def stop(procs):
    for p in procs:
        if p.poll() is None:
            p.kill()
        p.wait(timeout=30)


def poll_until(pred, seconds=30):
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        if pred():
            return True
        time.sleep(cc.POLL_SECONDS)
    return pred()


def case_survivors_see_prior_worker_before_ledger():
    """A launched worker that has not written its first ledger line is found by the process
    table alone, and it is gone from the table once it ends."""
    mode = next(iter(BINS))
    c = make("pre-ledger", mode)
    held = subprocess.Popen([str(c.exe)], stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        check(poll_until(lambda: held.pid in c.survivors()), f"[{mode}] a live worker without ledger lines is a survivor")
        check(c.events() == [] and c.pids() == [] and cc.alive_here(held.pid, c.dir),
              f"[{mode}] the worker is found while the ledger is empty")
    finally:
        held.stdin.close()
        stop([held])
    check(poll_until(lambda: c.survivors() == []), f"[{mode}] an ended worker is no survivor")
    check(not cc.alive_here(held.pid, c.dir), f"[{mode}] an ended worker is not alive_here")


def case_survivors_ignore_unrelated_processes():
    """Processes that merely mention or neighbour the case path are neither survivors nor signalled."""
    mode = next(iter(BINS))
    c = make("identity", mode)
    sibling = cc.WORK / (c.dir.name + "1")
    (sibling / "bin").mkdir(parents=True)
    sleeper = "import time\ntime.sleep(60)\n"
    scripts = [sibling / "bin" / "claude", c.dir / "bin" / "claude2"]
    for s in scripts:
        s.write_text(sleeper)
    procs = [decoy([sys.executable, "-c", sleeper, str(c.exe)]),
             decoy([sys.executable, "-c", sleeper, str(c.dir)]),
             *[decoy([sys.executable, str(s)]) for s in scripts]]
    try:
        pids = {p.pid for p in procs}
        check(poll_until(lambda: pids <= {pid for pid, _ in cc.ps_table()}), f"[{mode}] the stand-ins run")
        check(c.survivors() == [] and not any(cc.alive_here(p, c.dir) for p in pids),
              f"[{mode}] mentions of the case path and sibling paths are no survivors: {c.survivors()}")
        check(c.kill_orphans() == 0 and all(p.poll() is None for p in procs),
              f"[{mode}] kill_orphans signals no unrelated process")
    finally:
        stop(procs)
        for s in scripts:
            s.unlink()
        (sibling / "bin").rmdir()
        sibling.rmdir()


def case_survivors_fail_closed_when_process_table_fails():
    """A failed, empty or truncated process listing never proves that nothing runs."""
    mode = next(iter(BINS))
    c = make("ps-failure", mode)
    good = cc.PS
    try:
        for label, tool in (("failing", "/usr/bin/false"), ("truncated", "/bin/echo"), ("missing", str(c.dir / "no-ps"))):
            cc.PS = tool
            try:
                got = c.survivors()
                check(False, f"[{mode}] {label} ps read as a quiet table: {got}")
            except RuntimeError:
                pass
            try:
                got = cc.alive_here(os.getpid(), c.dir)
                check(False, f"[{mode}] {label} ps answered alive_here: {got}")
            except RuntimeError:
                pass
    finally:
        cc.PS = good
    check(c.survivors() == [], f"[{mode}] the real table reads again")


cc.run_cases(globals())
