#!/usr/bin/env python3
"""Real process acceptance of the durable window mode (docs/migration/noko-window-durable.md,
Required evidence, CLI bullets).

usage: python -B tests/durable_window/cli_check.py ABS_DEBUG_NOKO ABS_SPEED_NOKO

Both binaries are the plain production build of odin/cmd/noko, debug and -o:speed, with
no staging define, the window mode being always on. The checks run
the production argv `noko workflow run|resume|status|cancel --store ROOT --run-id N
[--durable-window ...]` against offline fixture workers (fake_worker.py) reached
through a real launch grant. Nothing uses a network, a credential, a provider or
user data. Every case has its own private store, workdir, home and record
directory. See cli_common.py for the evidence rules.

Crash cuts at named barriers need the RUNHOST_DRIVER build and live in
fault_check.py. This file needs no driver. Where a restart is needed it kills
the whole noko process group at a point fixed by fixture barriers.

Not covered here, by design of the current production surface
  * stall: the window header carries stall_ms 0, there is no CLI way to set it
  * equal-time cancellation: needs a clock driver, see fault_check.py
  * the closed default build: these binaries are built with the gate open
"""
import hashlib
import json
import subprocess
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import cli_common as cc  # noqa: E402
from cli_common import (Case, check, expect, plan, tokens, array_bytes, view, cause, sink_ref, judge_success,  # noqa: E402
                        verdict, order, wait_events, has_start, has_finish, all_of, finish, kill_group, uncertain_items,
                        decisive_item, success_receipts, phases, ERROR_LINE)
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
# Names above come from cli_common so every case reads the same evidence helpers.

cc.parse_binaries(sys.argv[1:], 2, "usage: cli_check.py ABS_DEBUG_NOKO ABS_SPEED_NOKO")
BINS = check_modes.given({"debug": sys.argv[1], "speed": sys.argv[2]})
cc.work_root("durable-window-cli-")


def make(label, mode, **kw):
    return Case(label, mode, BINS[mode], **kw)


def agent_case(mode, label, items, conc, hold=None, reply=None, fail=None, join="pass", extra=(), params=None):
    c = make(label, mode)
    c.control(hold=hold, fail=fail, reply=reply)
    c.write_plan(plan(items, conc=conc, worker="agent", join=join, params=params))
    return c, c.noko(c.run_argv(extra=extra))


def replies_for(n, escaped=True):
    return cc.escaped_replies(n) if escaped else [f"r{k}" for k in range(n)]


def refused(c, got, what, usage=False, unchanged=None, no_launch=True):
    """A refusal: closed error line, empty stdout, nothing started, nothing created."""
    code, out, err = got
    want_code = cc.USAGE_EXIT if usage else cc.FAIL_EXIT
    check(code == want_code and out == b"" and ERROR_LINE.fullmatch(err) is not None,
          f"[{c.mode}] {what}: exit {want_code} with one error line: {code} {out[:60]!r} {err!r}")
    if no_launch:
        check(c.events() == [], f"[{c.mode}] {what}: no worker started")
    if unchanged is not None:
        check(c.state() == unchanged, f"[{c.mode}] {what}: no file was created or changed")


def short_budget(c, got, what):
    code, out, err = got
    v = view(out)
    ok = code == cc.FAIL_EXIT and ((v is not None and cause(v) == "step_limit" and sink_ref(v) is None) or b"step_limit" in err)
    check(ok, f"[{c.mode}] {what}: step_limit with no sink: {code} {out[:120]!r} {err!r}")
    check(c.events() == [], f"[{c.mode}] {what}: zero starts")


# --- the fixture itself ---------------------------------------------------------------

def case_fixture_order():
    test = Path(__file__).resolve().parent / "test_fixture_order.py"
    done = subprocess.run([sys.executable, "-B", str(test)], capture_output=True, timeout=cc.RUN_TIMEOUT)
    check(done.returncode == 0, f"fixture publishes a start only after its ledger line: {done.stderr[-600:]!r}")


# --- excluded modes and admission -----------------------------------------------------

def case_excluded_modes():
    for mode in BINS:
        c = make("modes", mode)
        c.write_plan(plan(tokens(2), worker="agent"))
        before = c.state()
        base = c.base("run")
        g = c.grant()
        f = str(c.file)
        usage_argvs = {
            "flag after grant": [*base, *g, cc.WINDOW_FLAG, f],
            "flag after the file": [*base, f, cc.WINDOW_FLAG],
            "flag twice": [*base, cc.WINDOW_FLAG, cc.WINDOW_FLAG, *g, f],
            "flag before run id": ["workflow", "run", "--store", str(c.store), cc.WINDOW_FLAG, "--run-id", "1", *g, f],
            "profile grant": [*base, cc.WINDOW_FLAG, "--authorize-launch", "--workdir", str(c.wd), "--default-profile", "claude",
                              "--profile", "claude", str(c.exe), str(c.home),
                              "--grant-model", "fake-profile-model", f],
            "allow-model": [*base, cc.WINDOW_FLAG, *g, "--allow-model", cc.OTHER_MODEL, f],
            "status with flag": [*c.base("status"), cc.WINDOW_FLAG],
            "cancel with flag": [*c.base("cancel"), cc.WINDOW_FLAG],
            "continue with flag": [*c.base("continue"), cc.WINDOW_FLAG],
            "resume budget": [*c.base("resume"), cc.WINDOW_FLAG, *g, "--max-steps", "9"],
            "resume deadline": [*c.base("resume"), cc.WINDOW_FLAG, *g, "--deadline-ms", "9"],
            "flag without file": [*base, cc.WINDOW_FLAG, *g],
            "flag with a value": [*base, cc.WINDOW_FLAG + "=1", *g, f],
        }
        for name, argv in usage_argvs.items():
            got = c.noko(argv)
            check(got[0] == cc.USAGE_EXIT and got[1] == b"" and got[2].endswith(b": usage\n") and got[2].count(b"\n") == 1,
                  f"[{mode}] excluded form '{name}' is usage: {got}")
        check(c.events() == [] and c.state() == before, f"[{mode}] usage forms start nothing and write nothing")

        # Legacy durable run of a window plan and the flag with a legacy plan are both refused.
        refused(c, c.noko(c.run_argv(flag=False)), "window plan without the flag", unchanged=before)
        legacy = json.dumps({
            "format": "noko-local-v1", "id": "demo", "entryStepId": "start",
            "nodes": [{"id": "seed", "kind": "literal", "text": "go"}, {"id": "w", "kind": "pass"}, {"id": "j", "kind": "pass"}],
            "steps": [{"id": "start", "nodeId": "seed"}, {"id": "each", "nodeId": "w"}, {"id": "end", "nodeId": "j"}],
            "transitions": [{"fromStepId": "start", "target": {"kind": "fanout", "targetStepId": "each", "joinStepId": "end",
                                                               "fanoutDecl": {"items": ["a", "b"], "concurrency": 2}}}]})
        c.write_plan(legacy)
        before = c.state()
        refused(c, c.noko(c.run_argv(grant=False, flag=True)), "legacy plan with the flag", unchanged=before)
        # Control: the same legacy plan runs on the old durable path and is not a window run.
        code, out, err = c.noko(c.run_argv(grant=False, flag=False))
        v = view(out)
        check(code == 0 and err == b"" and v is not None and cause(v) == "succeeded" and v.get("id") == str(c.rid),
              f"[{mode}] legacy durable run is unchanged: {code} {err!r} {out[:100]!r}")
        # A legacy run and a window run each refuse the other mode's resume before any start.
        c2 = make("modes-resume", mode)
        c2.control(hold={0: "release"})
        c2.write_plan(plan(tokens(1), conc=1, worker="agent"))
        p = c2.spawn(c2.run_argv())
        check(wait_events(c2, p, has_start(0)), f"[{mode}] mode-resume run reached its worker")
        kill_group(p)
        finish(p)
        c2.kill_orphans()
        starts_before = verdict(c2.events())[0]
        refused(c2, c2.noko(c2.resume_argv(flag=False)), "window run resumed without the flag", no_launch=False)
        check(verdict(c2.events())[0] == starts_before, f"[{mode}] mode mismatch starts nothing")
        refused(c, c.noko(c.resume_argv(grant=False, flag=True)), "legacy run resumed with the flag", no_launch=False)
        code, out, err = c.noko(c.status_argv())
        check(code == 0 and cause(view(out)) == "succeeded", f"[{mode}] status by id alone serves the legacy run: {code} {err!r}")


def reject_sources():
    two = ["a", "b"]
    good = plan(two)
    return {
        "window-false": plan(two, window=False),
        "window-null": good.replace('"window":true', '"window":null'),
        "window-string": good.replace('"window":true', '"window":"true"'),
        "window-duplicate": good.replace('"window":true', '"window":true,"window":true'),
        "unknown-key": plan(two, extra_decl={"slide": 1}),
        "conc-zero": plan(two, conc=0),
        "conc-three": plan(two, conc=3),
        "conc-missing": good.replace('"concurrency":2,', ""),
        "items-255": plan([f"i{k}" for k in range(cc.MAX_ITEMS + 1)]),
        "item-4097": plan([cc.padded_item(0, cc.MAX_TEXT + 1)]),
        "bad-reference": plan([{"param": "missing"}]),
        "legacy-format": plan(two, fmt="noko-local-v1"),
        "oversize-source": plan(two) + " " * cc.MAX_SOURCE,
        "not-json": "{",
    }


def case_admission_failures():
    for name, src in reject_sources().items():
        lines = {}
        for mode in BINS:
            c = make(f"reject-{name}", mode)
            c.write_plan(src)
            before = c.state()
            got = c.noko(c.run_argv())
            refused(c, got, f"reject {name}", unchanged=before)
            lines[mode] = got[2]
        if len(lines) > 1:
            check(lines.get("debug") == lines.get("speed"), f"reject {name}: same line in {check_modes.describe(lines)}: {lines}")
    for mode in BINS:
        # Zero-start denials.
        c = make("denied", mode)
        c.write_plan(plan(tokens(3), worker="agent"))
        before = c.state()
        expect(mode, "agent plan without a grant", c.noko(c.run_argv(grant=False)), (cc.FAIL_EXIT, b"", b"noko: workflow run: denied\n"))
        check(c.events() == [] and c.state() == before, f"[{mode}] no grant starts nothing and writes nothing")
        rel = [*c.base("run"), cc.WINDOW_FLAG, "--authorize-launch", "--claude", "claude", "--workdir", str(c.wd), "--home", str(c.home), str(c.file)]
        refused(c, c.noko(rel), "relative executable", usage=True, unchanged=before)
        c.write_plan(plan(tokens(3), worker="pass"))
        before = c.state()
        expect(mode, "pure plan with a grant", c.noko(c.run_argv()), (cc.FAIL_EXIT, b"", b"noko: workflow run: denied\n"))
        check(c.events() == [] and c.state() == before, f"[{mode}] a grant for a pure plan starts nothing and writes nothing")
        # Budget shortage on entry commits Step_Limit with zero starts.
        c = make("short-agent", mode)
        c.write_plan(plan(tokens(3), worker="agent"))
        short_budget(c, c.noko(c.run_argv(extra=["--max-steps", "4"])), "agent N=3 with 4 steps")
        c = make("exact-agent", mode)
        c.control()
        c.write_plan(plan(tokens(3), worker="agent"))
        judge_success(c, "agent N=3 with exactly 5 steps", c.noko(c.run_argv(extra=["--max-steps", "5"])), replies_for(3, False), 2)


# --- pure windows -------------------------------------------------------------------------

def case_pure_runs():
    pool = cc.ESCAPES + ["ctl\x01\x1f"]
    for mode in BINS:
        for n in (0, 1, 2, 9, 17, cc.MAX_ITEMS):
            texts = [pool[k % len(pool)] + f" {k}" for k in range(n)]
            for conc in (1, 2):
                c = make(f"pure-n{n}-c{conc}", mode)
                c.write_plan(plan(texts, conc=conc))
                judge_success(c, f"pure N={n} capacity {conc}", c.noko(c.run_argv(grant=False)), texts, conc, receipts=n <= 17)
            need = n + cc.SOURCE_AND_JOIN
            c = make(f"pure-n{n}-exact", mode)
            c.write_plan(plan(texts))
            judge_success(c, f"pure N={n} exact budget {need}", c.noko(c.run_argv(grant=False, extra=["--max-steps", str(need)])), texts, 2,
                          receipts=n <= 17)
            c = make(f"pure-n{n}-short", mode)
            c.write_plan(plan(texts))
            short_budget(c, c.noko(c.run_argv(grant=False, extra=["--max-steps", str(need - 1)])), f"pure N={n} one short {need - 1}")
        # Equal values stay distinct. Item and encoded size boundaries.
        same = ["same"] * 5
        c = make("pure-equal", mode)
        c.write_plan(plan(same))
        judge_success(c, "five equal values", c.noko(c.run_argv(grant=False)), same, 2)
        big = [cc.padded_item(0, cc.MAX_TEXT), cc.padded_item(1, cc.MAX_TEXT)]
        c = make("pure-4096", mode)
        c.write_plan(plan(big))
        judge_success(c, "two items of exactly 4096 bytes", c.noko(c.run_argv(grant=False)), big, 2)


# --- real agent workers -----------------------------------------------------------------------

def case_barriers_and_refill():
    for mode in BINS:
        # Item 0 is held until item 2 starts, which needs item 1 to settle first.
        n = 6
        c, r = agent_case(mode, "refill", cc.tokens(n), 2, hold={0: "start-2", 1: "start-0"}, reply={k: v for k, v in enumerate(replies_for(n))})
        judge_success(c, "refill after one settlement", r, replies_for(n), 2, want_peak=2)
        ev = order(c.events())
        if ("finish", 1) in ev and ("start", 2) in ev and ("finish", 0) in ev:
            check(ev.index(("finish", 1)) < ev.index(("start", 2)) < ev.index(("finish", 0)),
                  f"[{mode}] item 2 starts after 1 settled and before 0 returned: {ev}")
        else:
            check(False, f"[{mode}] refill events missing: {ev}")
        # Repeated refills while 0 stays held.
        c, r = agent_case(mode, "repeat", cc.tokens(8), 2, hold={0: "start-4", 1: "start-0"})
        judge_success(c, "repeated refill", r, replies_for(8, False), 2, want_peak=2)
        started, finished, *_ = verdict(c.events())
        check(all(finished.index(k) < finished.index(0) for k in (1, 2, 3)), f"[{mode}] 1, 2 and 3 return while 0 is held: {finished}")
        # Reverse completion. Item 0 returns last. The array is still in index order.
        # Item 0 is released only after the last peer, finish-5, has been written to the ledger.
        c, r = agent_case(mode, "reverse", cc.tokens(6), 2, hold={0: "finish-5", 1: "start-0"}, reply={k: v for k, v in enumerate(replies_for(6))})
        judge_success(c, "reverse completion", r, replies_for(6), 2, want_peak=2)
        started, finished, *_ = verdict(c.events())
        # Items 0 and 1 launch together, so their start lines may land in either order.
        # Every later start follows a settlement, so those lines are in index order.
        check(finished == [1, 2, 3, 4, 5, 0] and sorted(started[:2]) == [0, 1] and started[2:] == [2, 3, 4, 5],
              f"[{mode}] 0 settles last after 1-5 and every index started in order: {started} {finished}")
        for k in range(6):
            check(c.prompt(k) is not None and tokens(6)[k].encode() in c.prompt(k),
                  f"[{mode}] reverse: the prompt of index {k} is the operand of index {k}")
        c, r = agent_case(mode, "interleave", cc.tokens(5), 2, hold={0: "start-1", 1: "finish-2"})
        judge_success(c, "interleaved completion", r, replies_for(5, False), 2, want_peak=2)
        check(verdict(c.events())[1] != [0, 1, 2, 3, 4], f"[{mode}] interleaved order is not index order")
        # Equal replies from distinct indices stay distinct.
        c, r = agent_case(mode, "equal", cc.tokens(5), 2, reply={k: "same" for k in range(5)})
        judge_success(c, "five equal replies", r, ["same"] * 5, 2)
        # Capacities one and two, singleton and empty.
        c, r = agent_case(mode, "cap1", cc.tokens(5), 1)
        judge_success(c, "capacity one", r, replies_for(5, False), 1, want_peak=1)
        check(verdict(c.events())[0] == [0, 1, 2, 3, 4], f"[{mode}] capacity one issues in index order")
        c, r = agent_case(mode, "single", cc.tokens(1), 2)
        judge_success(c, "singleton", r, ["r0"], 2, want_peak=1)
        c, r = agent_case(mode, "empty", [], 1)
        judge_success(c, "empty wave", r, [], 1)
        check(c.events() == [], f"[{mode}] empty wave launches nothing")
        # The real join receives exactly the array.
        c, r = agent_case(mode, "agent-join", cc.tokens(4), 2, hold={0: "start-2", 1: "start-0"}, reply={k: v for k, v in enumerate(replies_for(4))},
                          join="agent")
        judge_success(c, "agent join", r, replies_for(4), 2, want_peak=2, agent_join=True)
        c, r = agent_case(mode, "agent-join-empty", [], 2, join="agent")
        judge_success(c, "agent join of an empty wave", r, [], 2, agent_join=True)
        # Sizes 9 and 17.
        for n in (9, 17):
            c, r = agent_case(mode, f"n{n}", cc.tokens(n), 2, hold={0: "start-3", 1: "start-0"}, reply={k: v for k, v in enumerate(replies_for(n))})
            judge_success(c, f"N={n}", r, replies_for(n), 2, want_peak=2)
            c, r = agent_case(mode, f"n{n}-exact", cc.tokens(n), 2, extra=["--max-steps", str(n + 2)])
            judge_success(c, f"N={n} exact budget", r, replies_for(n, False), 2)
            c, r = agent_case(mode, f"n{n}-short", cc.tokens(n), 2, extra=["--max-steps", str(n + 1)])
            short_budget(c, r, f"N={n} one short")
        # The largest wave at its exact budget.
        c, r = agent_case(mode, "n254", cc.tokens(cc.MAX_ITEMS), 2, extra=["--max-steps", str(cc.MAX_ITEMS + 2)])
        judge_success(c, "N=254 exact budget", r, replies_for(cc.MAX_ITEMS, False), 2, receipts=False)
        c, r = agent_case(mode, "n254-short", cc.tokens(cc.MAX_ITEMS), 2, extra=["--max-steps", str(cc.MAX_ITEMS + 1)])
        short_budget(c, r, "N=254 one short")


def ceiling_replies(extra):
    """49 replies whose compact array is exactly JOIN_CEILING + extra bytes."""
    n = 49
    total = cc.JOIN_CEILING - 2 - 3 * n + 1 + extra
    lengths = [total // n + (1 if i < total % n else 0) for i in range(n)]
    return ["a" * length for length in lengths]


def case_size_boundaries():
    for mode in BINS:
        for extra, ok in ((0, True), (1, False)):
            replies = ceiling_replies(extra)
            check(len(array_bytes(replies)) == cc.JOIN_CEILING + extra and max(map(len, replies)) <= cc.MAX_TEXT,
                  f"ceiling construction {extra} is {cc.JOIN_CEILING + extra} bytes within the item limit")
            if ok:
                # The join agent received the full array and answers with a bounded reply.
                # It cannot echo 196633 bytes: an agent reply is limited to MAX_TEXT bytes.
                want = array_bytes(replies)
                bounded = "J" + hashlib.sha256(want).hexdigest()
                c = make(f"ceiling{extra}", mode)
                c.control(reply={k: v for k, v in enumerate(replies)}, join_reply="digest")
                c.write_plan(plan(cc.tokens(49), conc=2, worker="agent", join="agent"))
                r = c.noko(c.run_argv())
                judge_success(c, "agent join at the ceiling", r, replies, 2, agent_join=True, join_sink=bounded.encode())
                check(len(want) == cc.JOIN_CEILING, f"[{mode}] the join prompt is exactly the ceiling")
                # Full-size identity join: pure join, exact output bytes and 51 receipts.
                c = make("ceiling-identity", mode)
                c.control(reply={k: v for k, v in enumerate(replies)})
                c.write_plan(plan(cc.tokens(49), conc=2, worker="agent", join="pass"))
                r = c.noko(c.run_argv())
                v = judge_success(c, "identity join at the ceiling", r, replies, 2)
                check(v is not None and len(success_receipts(v)) == 51 and int(sink_ref(v)["size"]) == cc.JOIN_CEILING,
                      f"[{mode}] the ceiling identity run has 51 success receipts and the full-size sink")
            else:
                c, r = agent_case(mode, f"ceiling{extra}", cc.tokens(49), 2, reply={k: v for k, v in enumerate(replies)}, join="agent")
                code, out, err = r
                v = view(out)
                check(code != 0 and (v is None or (cause(v) != "succeeded" and sink_ref(v) is None)),
                      f"[{mode}] one byte over fails with no sink: {code} {out[:120]!r} {err!r}")
                started, finished, dups, joins, peak, _ = verdict(c.events())
                check(joins == 0 and dups == [] and sorted(started) == list(range(49)),
                      f"[{mode}] one byte over never dispatches the join and starts each item once: {joins} {started}")
                check(c.survivors() == [], f"[{mode}] one byte over leaves no process")
        # An item of exactly 4096 bytes is delivered unchanged to a real worker.
        item = cc.padded_item(0, cc.MAX_TEXT)
        c, r = agent_case(mode, "item4096", [item, cc.padded_item(1, cc.MAX_TEXT)], 2)
        judge_success(c, "items of 4096 bytes", r, ["r0", "r1"], 2)
        prompt = c.prompt(0)
        check(prompt is not None and item.encode() in prompt, f"[{mode}] the worker received the 4096 byte operand unchanged")


# --- failure, cancellation and deadline ----------------------------------------------------------------

def terminal_failure(c, p, label, forbid, cause_want="failed", code_want=cc.FAIL_EXIT):
    code, out, err = finish(p)
    v = view(out)
    check(code == code_want and err == b"" and v is not None and cause(v) == cause_want,
          f"[{c.mode}] {label}: exit {code_want} cause {cause_want}: {code} {err!r} {out[:160]!r}")
    check(v is not None and sink_ref(v) is None, f"[{c.mode}] {label}: no sink and no partial array")
    started, finished, dups, joins, peak, _ = verdict(c.events())
    check(all(k not in started for k in forbid) and dups == [] and joins == 0 and peak <= 2,
          f"[{c.mode}] {label}: no start of {forbid} after the stop, one start per index, no join: {started} {dups} {joins}")
    check(c.survivors() == [], f"[{c.mode}] {label}: every owned job was signalled and joined")
    scode, sout, serr = c.noko(c.status_argv())
    check(scode == 0 and view(sout) == v, f"[{c.mode}] {label}: status repeats the frozen terminal")
    c.release_all(8)
    again = c.noko(c.status_argv())
    after = verdict(c.events())
    check(again == (scode, sout, serr) and after[0] == started and after[1] == finished,
          f"[{c.mode}] {label}: no late start, finish or output after the held items are released")
    return v, started, finished


def case_failure_and_cancel():
    for mode in BINS:
        # A worker that exits without a verified reply is Lost. The window freezes Ambiguous: the lost
        # index is the decisive key and, still dispatched, uncertain together with the blocked sibling.
        c = make("lost", mode)
        c.control(hold={0: "release"}, fail=[1])
        c.write_plan(plan(tokens(6), worker="agent"))
        p = c.spawn(c.run_argv())
        v, started, finished = terminal_failure(c, p, "exit without reply with a blocked sibling", forbid=(2, 3, 4, 5),
                                                cause_want="ambiguous")
        check(v is not None and decisive_item(v) == 1 and uncertain_items(v) == [0, 1] and sorted(started) == [0, 1] and finished == [],
              f"[{mode}] lost item 1 decisive, items 0 and 1 uncertain, nothing settled: {started} {finished} {v and v.get('terminal')}")
        starts = verdict(c.events())[0]
        for _ in range(2):
            rcode, rout, rerr = c.noko(c.resume_argv())
            check(rcode == cc.FAIL_EXIT and view(rout) == v and verdict(c.events())[0] == starts,
                  f"[{mode}] lost: a repeated resume reads the frozen Ambiguous and relaunches nothing: {rcode} {rerr!r}")
        # The same on a refilled index. 1 and 2 settle, then 3 exits without a reply.
        c = make("lost-refill", mode)
        c.control(hold={0: "release"}, fail=[3])
        c.write_plan(plan(tokens(6), worker="agent"))
        p = c.spawn(c.run_argv())
        v, started, finished = terminal_failure(c, p, "exit after refills", forbid=(4, 5), cause_want="ambiguous")
        check(sorted(started) == [0, 1, 2, 3] and finished == [1, 2] and decisive_item(v) == 3 and uncertain_items(v) == [0, 3],
              f"[{mode}] starts 0-3, 1 then 2 settled, 3 decisive, 0 and 3 uncertain: {started} {finished} {v and v.get('terminal')}")
        ev = order(c.events())
        want = [("finish", 1), ("start", 2), ("finish", 2), ("start", 3)]
        check(all(x in ev for x in want) and [ev.index(x) for x in want] == sorted(ev.index(x) for x in want),
              f"[{mode}] refill causality 1 settles, 2 starts, 2 settles, 3 starts: {ev}")

        # A genuine decisive Failed with an active sibling: the canonical overflow race. Item 0 stays held
        # while 1..9 settle with replies of 23698 array bytes. Eight fit under the ceiling, the ninth passes it.
        big = "x" + "\x01" * 3949
        check(len(array_bytes([big] * 8)) <= cc.JOIN_CEILING < len(array_bytes([big] * 9)),
              f"[{mode}] overflow construction crosses the ceiling at the ninth reply")
        c = make("overflow", mode)
        c.control(hold={0: "release"}, reply={k: big for k in range(1, 12)})
        c.write_plan(plan(tokens(12), worker="agent"))
        p = c.spawn(c.run_argv())
        v, started, finished = terminal_failure(c, p, "overflow with a blocked sibling", forbid=(10, 11))
        check(sorted(started) == list(range(10)) and finished == list(range(1, 10)) and decisive_item(v) == 9 and uncertain_items(v) == [0],
              f"[{mode}] overflow: 9 decisive Failed, 0 uncertain, 10 never started: {started} {finished} {v and v.get('terminal')}")
        starts = verdict(c.events())[0]
        rcode, rout, rerr = c.noko(c.resume_argv())
        check(rcode == cc.FAIL_EXIT and view(rout) == v and verdict(c.events())[0] == starts,
              f"[{mode}] overflow: resume repeats the frozen Failed and relaunches nothing: {rcode} {rerr!r}")

        # Cancel while item 3 waits for a free slot. 0 and 2 are held.
        c = make("cancel-refill", mode)
        c.control(hold={0: "release", 2: "release"})
        c.write_plan(plan(tokens(6), worker="agent"))
        p = c.spawn(c.run_argv())
        check(wait_events(c, p, all_of(has_start(2), has_finish(1))), f"[{mode}] cancel case holds 0 and 2 with 1 settled")
        ccode, cout, cerr = c.noko(c.cancel_argv())
        check(ccode == 0 and cerr == b"" and cause(view(cout)) == "cancelled", f"[{mode}] cancel client reports cancelled: {ccode} {cerr!r} {cout[:100]!r}")
        v, started, finished = terminal_failure(c, p, "cancellation during refill", forbid=(3, 4, 5), cause_want="cancelled",
                                                code_want=cc.CANCEL_EXIT)
        check(finished == [1] and uncertain_items(v) == [0, 2], f"[{mode}] only 1 settled, 0 and 2 uncertain: {finished} {uncertain_items(v)}")
        # A resume after the frozen cancel repeats the view and launches nothing.
        before = verdict(c.events())[0]
        rcode, rout, rerr = c.noko(c.resume_argv())
        check(view(rout) == v and verdict(c.events())[0] == before, f"[{mode}] resume after cancel changes nothing: {rcode} {rerr!r}")

        # Cancellation racing the final success ends in the full array or in a frozen cancel, never a mix.
        c = make("cancel-race", mode)
        c.control(hold={2: "release"})
        c.write_plan(plan(tokens(3), worker="agent"))
        p = c.spawn(c.run_argv())
        check(wait_events(c, p, has_start(2)), f"[{mode}] race case reaches the last item")
        q = c.spawn(c.cancel_argv())
        c.release(2)
        code, out, err = finish(p)
        qcode, qout, qerr = finish(q)
        v = view(out)
        want = array_bytes(["r0", "r1", "r2"])
        won = code == 0 and v is not None and cause(v) == "succeeded" and cc.sink_matches(c, v, want)
        lost = code == cc.CANCEL_EXIT and v is not None and cause(v) == "cancelled" and sink_ref(v) is None
        check(won or lost, f"[{mode}] race ends in the exact array or in a frozen cancel: {code} {err!r} {out[:140]!r}")
        check(not (won and qcode == 0), f"[{mode}] a cancel that lost the race is not reported as cancelled: {qcode} {qout[:80]!r}")
        started, finished, dups, joins, peak, _ = verdict(c.events())
        check(sorted(started) == [0, 1, 2] and dups == [] and c.survivors() == [], f"[{mode}] race: each index started once, no survivor: {started}")
        scode, sout, _ = c.noko(c.status_argv())
        check(scode == 0 and view(sout) == v, f"[{mode}] race: status equals the first terminal")

        # Native deadline with a held worker, on real elapsed time. The deadline may win before
        # item 0 starts, so uncertainty is judged only from what did start. The deterministic
        # held item case is in fault_check.py.
        c = make("deadline", mode)
        c.control(hold={0: "release"})
        c.write_plan(plan(tokens(3), worker="agent"))
        began = time.monotonic()
        p = c.spawn(c.run_argv(extra=["--deadline-ms", "1500"]))
        code, out, err = finish(p)
        elapsed = time.monotonic() - began
        v = view(out)
        check(code == cc.TIMEOUT_EXIT and v is not None and cause(v) == "timeout" and sink_ref(v) is None,
              f"[{mode}] deadline: exit 124, timeout, no sink: {code} {err!r} {out[:140]!r}")
        check(elapsed >= 1.5, f"[{mode}] deadline: the real deadline elapsed: {elapsed}")
        started, finished, dups, joins, peak, _ = verdict(c.events())
        check(set(started) - set(finished) <= set(uncertain_items(v)) and 0 not in finished,
              f"[{mode}] deadline: every started unfinished item is uncertain: {started} {finished} {uncertain_items(v)}")
        check(joins == 0 and dups == [] and c.survivors() == [], f"[{mode}] deadline: no join, no repeat, no survivor")

        # The plain binary ignores every driver clock control.
        c = make("plain-clock", mode)
        c.control()
        c.write_plan(plan(tokens(2), worker="agent"))
        evidence = c.dir / "evidence.log"
        controls = {"RH_FAKE_NOW": "exact", "RH_FAKE_STRICT": "immediate", "RH_STORE": str(c.dir / "absent"),
                    "RH_RUN_ID": str(c.rid), "RH_FAKE_EVIDENCE": str(evidence)}
        judge_success(c, "plain binary under driver controls", c.noko(c.run_argv(), env_extra=controls), ["r0", "r1"], 2)
        check(not evidence.exists(), f"[{mode}] the plain binary wrote no clock evidence")


# --- restart in another process -----------------------------------------------------------------------

REPLACEMENT = plan(["other-a", "other-b", "other-c"], worker="agent")


def killed_run(mode, label, n, hold, ready, plan_source=None, conc=2):
    """Runs to a fixture-fixed point, then kills the whole noko process group."""
    c = make(label, mode)
    c.control(hold=hold)
    c.write_plan(plan_source or plan(tokens(n), conc=conc, worker="agent"))
    p = c.spawn(c.run_argv())
    check(wait_events(c, p, ready), f"[{mode}] {label}: reached the kill point")
    kill_group(p)
    finish(p)
    c.kill_orphans()
    return c


def case_restart_ambiguity():
    for mode in BINS:
        for variant in ("kept", "replaced", "removed"):
            c = killed_run(mode, f"cut-{variant}", 3, {0: "release", 1: "release"}, all_of(has_start(0), has_start(1)))
            if variant == "replaced":
                c.write_plan(REPLACEMENT)
            elif variant == "removed":
                c.file.unlink()
            scode, sout, serr = c.noko(c.status_argv())
            before = view(sout)
            check(scode == 0 and before is not None and cause(before) is None and sorted(phases(before)) == ["dispatched", "dispatched"],
                  f"[{mode}/{variant}] status of the cut run: two dispatched, no terminal: {scode} {serr!r} {sout[:160]!r}")
            starts = verdict(c.events())[0]
            check(sorted(starts) == [0, 1], f"[{mode}/{variant}] before restart exactly 0 and 1 started: {starts}")
            head = (before or {}).get("revision"), (before or {}).get("digest")
            # Wrong grants are denied before any start and leave the head unchanged.
            alt = c.install("bin-other")
            other_wd = c.dir / "wd-other"
            other_home = c.dir / "home-other"
            other_wd.mkdir(mode=0o700)
            other_home.mkdir(mode=0o700)
            wrong = {
                "changed executable": dict(exe=alt),
                "changed workdir": dict(workdir=other_wd),
                "changed home": dict(home=other_home),
                "changed model": dict(model=cc.OTHER_MODEL),
            }
            for name, over in wrong.items():
                got = c.noko(c.resume_argv(**over))
                expect(mode, f"{variant} resume with {name}", got, (cc.FAIL_EXIT, b"", b"noko: workflow resume: denied\n"))
                s2 = view(c.noko(c.status_argv())[1])
                check((s2 or {}).get("revision") == head[0] and (s2 or {}).get("digest") == head[1] and verdict(c.events())[0] == starts,
                      f"[{mode}/{variant}] {name}: head unchanged and nothing started")
            # A missing grant may only commit a winning stop. Nothing is started.
            got = c.noko(c.resume_argv(grant=False))
            check(got[0] == cc.FAIL_EXIT, f"[{mode}/{variant}] resume without a grant is refused or only a safety stop: {got}")
            check(verdict(c.events())[0] == starts, f"[{mode}/{variant}] resume without a grant starts nothing")
            # The right grant freezes the unresolved dispatches. Nothing is repeated.
            code, out, err = c.noko(c.resume_argv())
            v = view(out)
            check(code == cc.FAIL_EXIT and err == b"" and v is not None and cause(v) == "ambiguous" and sink_ref(v) is None,
                  f"[{mode}/{variant}] resume freezes Ambiguous with no sink: {code} {err!r} {out[:200]!r}")
            check(v is not None and uncertain_items(v) == [0, 1], f"[{mode}/{variant}] both dispatched items are uncertain: {v and v.get('terminal')}")
            started, finished, dups, joins, peak, timeouts = verdict(c.events())
            check(sorted(started) == [0, 1] and finished == [] and dups == [] and joins == 0,
                  f"[{mode}/{variant}] no index was started again and item 2 never started: {started} {finished} {dups}")
            check(c.survivors() == [], f"[{mode}/{variant}] no fixture process survives")
            again = c.noko(c.resume_argv())
            check(view(again[1]) == v and verdict(c.events())[0] == started, f"[{mode}/{variant}] resuming the frozen run repeats it and starts nothing")
            code, out, err = c.noko(c.status_argv())
            check(code == 0 and view(out) == v, f"[{mode}/{variant}] status equals the frozen terminal")

        # A committed completion survives with a dispatched sibling and a refilled dispatch.
        c = killed_run(mode, "cut-committed", 3, {0: "release", 2: "release"}, all_of(has_finish(1), has_start(2)))
        c.file.unlink()
        before = view(c.noko(c.status_argv())[1])
        done = [r for r in success_receipts(before) if r["key"][3] == "1"]
        check(len(done) == 1 and sorted(phases(before)) == ["dispatched", "dispatched"],
              f"[{mode}] item 1 is committed and 0 and 2 are dispatched at the cut: {before and before.get('receipts')}")
        starts = verdict(c.events())[0]
        code, out, err = c.noko(c.resume_argv())
        v = view(out)
        check(code == cc.FAIL_EXIT and v is not None and cause(v) == "ambiguous" and uncertain_items(v) == [0, 2] and sink_ref(v) is None,
              f"[{mode}] committed completion survives, 0 and 2 freeze: {code} {err!r} {out[:200]!r}")
        check(all(r in success_receipts(v) for r in done), f"[{mode}] the committed receipt is retained unchanged")
        started, finished, dups, *_ = verdict(c.events())
        check(sorted(started) == [0, 1, 2] and started == starts and finished == [1] and dups == [] and c.survivors() == [],
              f"[{mode}] nothing was relaunched: {started} {finished}")


def case_owner_race():
    for mode in BINS:
        c = make("owner-race", mode)
        # 0 and 2 are held, so after item 1 settles the live owner is quiescent while the callers run.
        c.control(hold={0: "release", 2: "release"})
        c.write_plan(plan(tokens(3), worker="agent"))
        p = c.spawn(c.run_argv())
        check(wait_events(c, p, all_of(has_start(0), has_start(2), has_finish(1))), f"[{mode}] live owner holds items 0 and 2")
        starts = verdict(c.events())[0]
        busy = (cc.FAIL_EXIT, b"", b"noko: workflow status: busy_acquire\n")
        frozen = c.store_state()
        # The owner holds the store exclusively. Status is refused with the exact busy error and writes nothing.
        expect(mode, "status while the owner is live", c.noko(c.status_argv()), busy)
        expect(mode, "second status while the owner is live", c.noko(c.status_argv()), busy)
        check(c.store_state() == frozen, f"[{mode}] busy status created or changed no store file")
        for name, argv in (("second run of the same id", c.run_argv()), ("resume while owned", c.resume_argv())):
            got = c.noko(argv)
            check(got[0] == cc.FAIL_EXIT and got[1] == b"" and ERROR_LINE.fullmatch(got[2]) is not None,
                  f"[{mode}] {name} is refused by the live owner: {got}")
        check(verdict(c.events())[0] == starts and verdict(c.events())[2] == [] and c.store_state() == frozen,
              f"[{mode}] the refused callers started nothing, repeated nothing and wrote nothing")
        c.release(2)
        check(wait_events(c, p, has_finish(2)), f"[{mode}] item 2 settled while 0 stays held")
        c.release(0)
        code, out, err = finish(p)
        v = view(out)
        check(code == 0 and v is not None and cause(v) == "succeeded" and cc.sink_matches(c, v, array_bytes(["r0", "r1", "r2"])),
              f"[{mode}] the owner still completes with exact bytes: {code} {err!r}")
        started, finished, dups, *_ = verdict(c.events())
        check(sorted(started) == [0, 1, 2] and dups == [] and c.survivors() == [], f"[{mode}] one start per index after the race: {started}")
        before = verdict(c.events())[0]
        settled = c.store_state()
        scode, sout, serr = c.noko(c.status_argv())
        check((scode, serr) == (0, b"") and view(sout) == v and c.store_state() == settled,
              f"[{mode}] after shutdown status reads the terminal and writes nothing: {scode} {serr!r}")
        rcode, rout, rerr = c.noko(c.resume_argv())
        check(rcode == 0 and view(rout) == v and verdict(c.events())[0] == before and c.store_state() == settled,
              f"[{mode}] resume of a terminal run is a read: {rcode} {rerr!r}")


cc.run_cases(globals())
