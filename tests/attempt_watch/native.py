#!/usr/bin/env python3
"""Exercise the shipped CLI and its cut driver with a private offline peer.

Pass prebuilt binaries and an existing private scratch directory. The harness
neither builds binaries nor selects the compiler or test mode.
"""

import argparse
import hashlib
import json
import os
import select
import shlex
import subprocess
import sys
import tempfile
import time
import uuid
from pathlib import Path

PEER = Path(__file__).with_name("peer.py").read_text()
WAIT = 25


def require(condition, label):
    if not condition:
        raise AssertionError(label)


def wait_for(predicate, timeout=8):
    end = time.monotonic() + timeout
    while time.monotonic() < end:
        if predicate():
            return
        time.sleep(0.01)
    raise AssertionError("timed out waiting for peer milestone")


def exited(pid):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return True
    return False


def make_plan(items, window):
    nodes = [{"id": "seed", "kind": "literal", "text": "begin"},
             {"id": "work", "kind": "agent", "agentSandbox": "read-only"}]
    steps = [{"id": "start", "nodeId": "seed"},
             {"id": "each", "nodeId": "work"}]
    target = {"kind": "local", "toStepId": "each"}
    if items or window:
        nodes.append({"id": "copy", "kind": "pass"})
        steps.append({"id": "end", "nodeId": "copy"})
        declaration = {"items": list(map(str, range(items))), "concurrency": 2}
        if window:
            declaration["window"] = True
        target = {"kind": "fanout", "targetStepId": "each", "joinStepId": "end",
                  "fanoutDecl": declaration}
    return {"format": "noko-plan-1", "id": "watch", "entryStepId": "start",
            "nodes": nodes, "steps": steps,
            "transitions": [{"fromStepId": "start", "target": target}]}


class Case:
    def __init__(self, root, name, mode="complete", items=0, window=False, *,
                 max_steps=40, step_timeout_ms=None):
        self.root = root / name
        self.root.mkdir(mode=0o700)
        self.store = self.root / "store"
        self.work = self.root / "work"
        self.private = self.work / "private"
        self.home = self.root / "home"
        self.tmp = self.root / "scratch"
        self.peers = self.work / "peers"
        for path in (self.store, self.work, self.private, self.home, self.tmp, self.peers):
            path.mkdir(mode=0o700)
        model = "fixture-" + uuid.uuid4().hex[:10]
        self.prompt = "continue-" + uuid.uuid4().hex
        config = {"mode": mode, "model": model, "prompt": self.prompt,
                  "wait_for_item": ("8" if window else "2") if items else ""}
        config_path = self.work / "test.conf"
        config_path.write_text(json.dumps(config))
        config_path.chmod(0o600)
        self.model = json.loads(config_path.read_text())["model"]
        self.peer = self.root / "peer"
        # A resolved Python installation may be on a volume with spaces.
        # The kernel splits a shebang on whitespace, even inside quotes.
        source = self.peer.with_suffix(".py")
        source.write_text(PEER)
        source.chmod(0o600)
        interpreter = shlex.quote(str(Path(sys.executable).resolve()))
        self.peer.write_text(f'#!/bin/sh\nexec {interpreter} -IB "$0.py" "$@"\n')
        self.peer.chmod(0o700)
        self.plan = self.root / "workflow.json"
        plan = make_plan(items, window)
        if step_timeout_ms is not None:
            plan["steps"][1]["timeoutMs"] = step_timeout_ms
        self.plan.write_text(json.dumps(plan))
        self.env = {"HOME": str(self.home), "TMPDIR": str(self.tmp),
                    "TMP": str(self.tmp), "TEMP": str(self.tmp),
                    "PATH": "/usr/bin:/bin", "LC_ALL": "C"}
        self.window = window
        self.mode = mode
        self.items = items
        self.max_steps = max_steps

    def argv(self, binary, verb, grant=False):
        argv = [str(binary), "workflow", verb, "--store", str(self.store), "--run-id", "7"]
        if self.window and verb in ("run", "resume"):
            argv += ["--durable-window"]
        if verb == "run":
            argv += ["--max-steps", str(self.max_steps), "--deadline-ms", "20000", "--stall-recovery",
                     "--stall-check-interval-seconds", "1", "--stall-threshold-seconds",
                     ("8" if self.items and self.mode != "replace-item" else "2"), "--stall-nudge-grace-seconds", "2",
                     "--stall-strategy", ("nudge" if self.mode in (
                         "nudge", "handover", "wrong-steer", "wrong-steer-answered") else "rerun"),
                     "--stall-max-handover-restarts", "1",
                     "--stall-nudge-prompt", self.prompt]
        if grant or verb == "run":
            argv += ["--authorize-launch", "--watch-codex", str(self.peer),
                     "--trusted-profile", "--model", self.model, "--workdir", str(self.work),
                     "--home", str(self.private)]
        if verb == "run":
            argv += [str(self.plan)]
        return argv

    def spawn(self, binary, verb, grant=False, extra=None, fds=(), *, driver=False):
        argv = self.argv(binary, verb, grant)
        if driver:
            # The host driver dispatches the verb directly, without the CLI family.
            del argv[1]
        return subprocess.Popen(argv, cwd=self.root,
                                env={**self.env, **(extra or {})}, pass_fds=fds,
                                stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                stderr=subprocess.PIPE)

    def finish(self, proc, label):
        try:
            out, err = proc.communicate(timeout=WAIT)
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.communicate(timeout=WAIT)
        (self.root / f"{label}.stdout").write_bytes(out)
        (self.root / f"{label}.stderr").write_bytes(err)
        require(self.prompt.encode() not in out + err, "private nudge text in CLI output")
        return proc.returncode, json.loads(out) if out.strip() else {}

    def run(self, binary, verb, label=None, grant=False):
        with self.spawn(binary, verb, grant=grant) as proc:
            return self.finish(proc, label or verb)

    def milestones(self, mark):
        return sorted(self.peers.glob(f"*/{mark}"))

    def check_exits(self, starts):
        peers = list(self.peers.iterdir())
        require(len(peers) == starts, f"expected {starts} physical starts")
        for peer in peers:
            wait_for(lambda: exited(int(peer.name)))

    def check_reopened(self, binary, view):
        for attempt in range(2):
            rc, status = self.run(binary, "status", f"status-{attempt}")
            require(rc == 0 and status["digest"] == view["digest"], "reopen changed the head")
            require(status["watch"] == view["watch"], "reopen changed watch accounting")
        rc, resumed = self.run(binary, "resume", grant=True)
        require((rc == 0) == (view["terminal"]["cause"] == "succeeded") and
                resumed["digest"] == view["digest"], "terminal resume changed the head")
        require(resumed["watch"] == view["watch"], "terminal resume changed watch accounting")
        for path in self.store.rglob("*"):
            if path.is_file() and path.name != "watch-prompt":
                require(self.prompt.encode() not in path.read_bytes(), "private nudge text in the store")

    def cut(self, driver, operation, occurrence):
        return self.at_cut(driver, "cut_after_append", operation, occurrence)

    def at_cut(self, driver, point, operation, occurrence, *, clock=None, resume=False,
               before_reply=None, verb="run"):
        read_end, emit_end = os.pipe()
        reply_end, write_end = os.pipe()
        try:
            # Clock replies are elapsed offsets from this run's sealed start.
            cfg = {"RH_STORE": str(self.store), "RH_RUN_ID": "7",
                   "RH_CUT": f"{emit_end},{reply_end}",
                   "RH_CUT_ARM": f"{point}/{operation}/{occurrence}"}
            with self.spawn(driver, verb, grant=verb == "resume", extra=cfg,
                            fds=(emit_end, reply_end), driver=True) as proc:
                try:
                    deadline = time.monotonic() + WAIT
                    frame = b""
                    while len(frame) < 128:
                        require(select.select([read_end], [], [], max(0, deadline - time.monotonic()))[0],
                                "driver did not reach the selected cut")
                        part = os.read(read_end, 128 - len(frame))
                        require(part, "truncated driver cut")
                        frame += part
                    fields = frame.strip().split()
                    # cut_exchange emits ready, pid, point, op, occurrence, attempt, revision.
                    require(len(fields) == 7 and fields[:2] == [b"ready", str(proc.pid).encode()]
                            and fields[2:5] == [point.encode(), operation.encode(), str(occurrence).encode()]
                            and all(field.isdigit() for field in fields[5:]) and frame.endswith(b"\n"),
                            "unexpected driver cut")
                    if before_reply is not None:
                        before_reply()
                    action = b"go" if resume or clock is not None else b"die"
                    row = b"- - 1 0" if clock is None else f"{clock} {clock} 1 0".encode()
                    reply = action + b" " + b" ".join(fields[2:5]) + b" " + row
                    os.write(write_end, reply.ljust(127) + b"\n")
                    rc, view = self.finish(proc, point)
                    if action == b"die":
                        require(rc == 42, "cut did not exit at the requested barrier")
                    return rc, view
                finally:
                    if proc.poll() is None:
                        proc.kill()
                        proc.communicate(timeout=WAIT)
        finally:
            for fd in (read_end, emit_end, reply_end, write_end):
                os.close(fd)


def succeeded(case, cli, starts):
    rc, view = case.run(cli, "run")
    require(rc == 0 and view["terminal"]["cause"] == "succeeded", "watch execution did not succeed")
    case.check_reopened(cli, view)
    case.check_exits(starts)
    return view


def check_fanout(case, view, indices, held_until=None):
    expected = json.dumps(list(map(str, indices)), separators=(",", ":")).encode()
    require(view["terminal"]["sink"]["hash"] == hashlib.sha256(expected).hexdigest(),
            "fanout join departed from source order")
    workers = [r for r in view["receipts"] if 2 <= int(r["key"][0]) <= len(indices) + 1]
    require([int(r["key"][3]) for r in workers] == indices and
            all(r["disposition"] == "success" for r in workers),
            "fanout lost or duplicated an indexed receipt")
    if held_until is not None:
        require(int(workers[1]["revision"]) < int(workers[0]["revision"]) and
                len(case.milestones(f"item-{held_until}")) == 1,
                "the first sibling settled before the refill")


def cancel_during_refill(case, cli):
    def refill_started():
        return any(mark.with_name("started").exists() for mark in case.milestones("item-2"))

    with case.spawn(cli, "run") as proc:
        try:
            wait_for(refill_started)
            case.run(cli, "cancel")
            rc, view = case.finish(proc, "cancelled-refill")
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.communicate(timeout=WAIT)
    require(rc != 0 and view["terminal"]["cause"] == "cancelled" and
            view["terminal"]["sink"] is None and view["used"] == "4" and
            view["watch"]["restarts"] == "0",
            "cancellation during refill issued more work or published a join")
    case.check_reopened(cli, view)
    case.check_exits(3)
    require(len(case.milestones("interrupted")) == 2, "cancellation did not drain both live siblings")


def require_usage(view, launched, pending, unreported):
    require(view["watch"]["usage"] == {
        "launched": str(launched), "pending": str(pending), "reported": "0",
        "unreported": str(unreported), "zero": "0", "unitsNano": "0",
        "complete": False,
    }, "interrupted usage was lost, duplicated or reported as a zero cost")


def check_denial(case, cli, rc, view, cause, launched=1, pending=1, unreported=0, restarts="0"):
    require(rc != 0 and view["terminal"]["cause"] == cause, "unexpected stop classification")
    require(view["watch"]["restarts"] == restarts, "an unqualified stop consumed a replacement")
    require_usage(view, launched, pending, unreported)
    case.check_reopened(cli, view)
    case.check_exits(launched)


def check_step_timeout_admission(root, cli):
    cases = (
        ("zero", "0", 1),
        ("negative", "-1", 1),
        ("overflow", "86399001", 1),
        ("fraction", "8000.0", 1),
        ("exponent", "8e3", 1),
        ("text", '"8000"', 1),
        ("null", "null", 1),
        ("duplicate", '8000, "timeoutMs": 8000', 1),
        ("non-agent", "8000", 0),
    )
    for name, value, step in cases:
        case = Case(root, f"timeout-invalid-{name}")
        plan = make_plan(0, False)
        plan["steps"][step]["timeoutMs"] = "TIMEOUT"
        case.plan.write_text(json.dumps(plan).replace('"TIMEOUT"', value))
        rc, _ = case.run(cli, "run")
        require(rc != 0 and (case.root / "run.stderr").read_text() ==
                "noko: workflow run: invalid_plan\n", f"unexpected admission for {name}")
        require(not any(case.store.iterdir()), "invalid step timeout touched the store")
        case.check_exits(0)

    for window in (False, True):
        case = Case(root, f"timeout-unwatched-{window}", items=2, window=window, step_timeout_ms=8000)
        args = [str(cli), "workflow", "run", "--store", str(case.store), "--run-id", "7"]
        if window:
            args.append("--durable-window")
        args += ["--max-steps", "40", "--deadline-ms", "20000", str(case.plan)]
        with subprocess.Popen(args, cwd=case.root, env=case.env, stdin=subprocess.DEVNULL,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE) as proc:
            rc, _ = case.finish(proc, "run")
        require(rc != 0 and (case.root / "run.stderr").read_text() ==
                "noko: workflow run: invalid_plan\n", "ordinary run admitted a step timeout")
        require(not any(case.store.iterdir()), "ordinary step timeout touched the store")
        case.check_exits(0)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("cli", type=lambda p: Path(p).resolve(strict=True))
    parser.add_argument("driver", type=lambda p: Path(p).resolve(strict=True))
    parser.add_argument("scratch", type=lambda p: Path(p).resolve(strict=True))
    parser.add_argument("--close-fault-cli", type=lambda p: Path(p).resolve(strict=True),
                        help="optional prebuilt CLI with the existing NOKO_USAGE_CLOSE_FAULT define")
    args = parser.parse_args()
    root = Path(tempfile.mkdtemp(prefix="native-watch-", dir=args.scratch))
    print(f"watch logs: {root}", flush=True)

    check_step_timeout_admission(root, args.cli)
    nudge = Case(root, "nudge", "nudge")
    nudge_view = succeeded(nudge, args.cli, 1)
    require(len(nudge.milestones("steered")) == 1 and nudge_view["watch"]["nudges"] == "1",
            "missing acknowledged steer or selected charge")
    require_usage(nudge_view, 1, 0, 1)
    handover = Case(root, "handover", "handover")
    handover_view = succeeded(handover, args.cli, 2)
    require(handover_view["watch"]["nudges"] == "1" and handover_view["watch"]["restarts"] == "1" and
            len(handover.milestones("handover")) == 1,
            "handover did not use the charged fresh turn and redacted input")
    rerun = Case(root, "rerun", "rerun")
    rerun_view = succeeded(rerun, args.cli, 2)
    require(len(rerun.milestones("interrupted")) == 1 and rerun_view["watch"]["restarts"] == "1",
            "missing definitive stop or selected replacement debit")
    for case, view, nudges in ((handover, handover_view, 1), (rerun, rerun_view, 0)):
        require(len(case.milestones("interrupted")) == 1 and len(case.milestones("fresh-successor")) == 1,
                "replacement did not follow one fully reaped interruption")
        require(len(case.milestones("steered")) == nudges and view["watch"]["nudges"] == str(nudges),
                "replacement took the wrong steering path")
        require(view["terminal"]["sink"]["hash"] == hashlib.sha256(b"finished").hexdigest(),
                "fenced output escaped instead of the successor answer")
        require_usage(view, 2, 0, 2)
        require(not any(case.private.iterdir()), "completed replacement left a private home")

    for name, count, window in (("static", 4, False), ("window", 10, True)):
        case = Case(root, name, items=count, window=window)
        view = succeeded(case, args.cli, count)
        check_fanout(case, view, list(range(count)), held_until=8 if window else 2)
        require_usage(view, count, 0, count)
        cancel = Case(root, f"{name}-cancel-refill", "cancel-refill", items=count, window=window)
        cancel_during_refill(cancel, args.cli)

    empty = Case(root, "window-empty", window=True)
    empty_view = succeeded(empty, args.cli, 0)
    check_fanout(empty, empty_view, [])
    require(empty_view["used"] == "2", "empty watch window must issue only the source and join")

    replacement = Case(root, "window-replacement", mode="replace-item", items=10, window=True)
    replaced = succeeded(replacement, args.cli, 11)
    check_fanout(replacement, replaced, list(range(10)))
    require_usage(replaced, 11, 0, 11)
    require(len(replacement.milestones("item-8")) == 2 and
            len(replacement.milestones("interrupted")) == 1 and
            len(replacement.milestones("fresh-successor")) == 1 and
            replaced["watch"]["restarts"] == "1" and replaced["used"] == "12",
            "replacement did not preserve the high window index")

    for mode in ("ack-only", "error-ack-only", "foreign-terminal", "tool-drain", "tool-started-drain",
                 "tool-completed-drain", "completed-under-cancel", "home-removal-fault", "home-swapped", "wrong-steer"):
        case = Case(root, mode, mode)
        rc, view = case.run(args.cli, "run")
        check_denial(case, args.cli, rc, view, "ambiguous")
        if mode == "wrong-steer":
            require(len(case.milestones("steered")) == 1, "wrong reply did not test a sent steer")
        else:
            require(len(case.milestones("interrupted")) == 1, "negative peer did not reach interrupt")
        if mode == "home-swapped":
            require(any(p.is_file() for p in case.private.iterdir()), "cleanup removed a substituted home")

    answered = Case(root, "wrong-steer-after-progress", "wrong-steer-answered")
    rc, view = answered.at_cut(args.driver, "cut_after_receipt", "progress", 1, resume=True,
                               before_reply=lambda: (answered.work / "release-steer").touch())
    check_denial(answered, args.cli, rc, view, "ambiguous")
    require(len(answered.milestones("steered")) == 1, "progress did not race a sent steer")

    missing_start = Case(root, "missing-start", "missing-start")
    rc, view = missing_start.run(args.cli, "run")
    require(rc != 0 and view["terminal"]["cause"] == "ambiguous" and
            view["watch"]["restarts"] == "0", "a turn without Start gained a settlement right")
    require_usage(view, 0, 0, 0)
    missing_start.check_reopened(args.cli, view)
    missing_start.check_exits(1)

    if args.close_fault_cli:
        close_fault = Case(root, "close-fault", "rerun")
        rc, view = close_fault.run(args.close_fault_cli, "run")
        check_denial(close_fault, args.cli, rc, view, "ambiguous")
        require(len(close_fault.milestones("interrupted")) == 1, "missing matched terminal before close fault")

    exhausted = Case(root, "exhausted-budget", "rerun", max_steps=2)
    rc, view = exhausted.run(args.cli, "run")
    check_denial(exhausted, args.cli, rc, view, "step_limit", pending=0, unreported=1)

    failed = Case(root, "failed-successor", "failed-successor")
    rc, view = failed.run(args.cli, "run")
    check_denial(failed, args.cli, rc, view, "ambiguous", launched=2, unreported=1, restarts="1")
    require(len(failed.milestones("fresh-successor")) == 1, "the scripted successor never ran")

    for point, op, nth in (("watch_after_join", "-", 1), ("cut_before_append", "replace", 1)):
        expired = Case(root, f"expired-{point}", "rerun", step_timeout_ms=8000)
        rc, view = expired.at_cut(args.driver, point, op, nth, clock=12000,
                                  before_reply=lambda: expired.check_exits(1))
        check_denial(expired, args.cli, rc, view, "timeout", pending=0, unreported=1)

    expiry_over_budget = Case(root, "expiry-over-budget", "rerun", step_timeout_ms=8000, max_steps=2)
    rc, view = expiry_over_budget.at_cut(args.driver, "watch_after_join", "-", 1, clock=12000)
    check_denial(expiry_over_budget, args.cli, rc, view, "timeout", pending=0, unreported=1)

    resumed_expiry = Case(root, "resumed-step-expiry", "rerun", step_timeout_ms=8000)
    resumed_expiry.cut(args.driver, "reserve", 2)
    resumed_expiry.check_exits(0)
    rc, view = resumed_expiry.at_cut(args.driver, "watch_after_join", "-", 1, clock=12000,
                                     verb="resume", before_reply=lambda: resumed_expiry.check_exits(1))
    check_denial(resumed_expiry, args.cli, rc, view, "timeout", pending=0, unreported=1)

    timed_window = Case(root, "timed-window-cancel", "cancel-refill", items=10, window=True,
                        step_timeout_ms=86399000)
    cancel_during_refill(timed_window, args.cli)

    frozen = Case(root, "selection-frozen", "rerun")
    rc, view = frozen.at_cut(args.driver, "cut_before_append", "replace", 1, clock=20000,
                             before_reply=lambda: frozen.check_exits(1))
    check_denial(frozen, args.cli, rc, view, "timeout", pending=0, unreported=1)
    suffixes = sorted(frozen.store.glob("h-*/watch-settle-*"))
    require(len(suffixes) == 1, "superseded stop did not produce exactly one accounting suffix")
    original_suffix = suffixes[0].read_bytes()
    suffixes[0].write_bytes(original_suffix[:-1] + bytes([original_suffix[-1] ^ 1]))
    rc, _ = frozen.run(args.cli, "status", "tampered-suffix")
    require(rc != 0, "status accepted a corrupt frozen accounting suffix")
    suffixes[0].write_bytes(original_suffix)
    for conflict in (False, True):
        duplicate = bytearray(original_suffix)
        duplicate[40:72] = hashlib.sha256(original_suffix).digest()
        if conflict:
            duplicate[178] = 1  # Present, replacing the absent cost with reported zero.
        duplicate[-32:] = hashlib.sha256(duplicate[:-32]).digest()
        extra = suffixes[0].with_name("watch-settle-1")
        extra.write_bytes(duplicate)
        extra.chmod(0o600)
        try:
            rc, _ = frozen.run(args.cli, "status", "conflicting-suffix" if conflict else "duplicate-suffix")
            require(rc != 0, "status accepted a second settlement for the same frozen key")
        finally:
            extra.unlink()
    frozen.check_reopened(args.cli, view)

    for point, op, nth, cause, starts, restarts in (
        ("watch_after_join", "-", 1, "ambiguous", 1, "0"),
        ("cut_before_append", "replace", 1, "ambiguous", 1, "0"),
        ("cut_after_append", "replace", 1, "succeeded", 2, "1"),
        ("cut_after_append", "dispatch", 3, "ambiguous", 1, "1"),
    ):
        case = Case(root, f"replacement-{point}-{op}", "rerun")
        case.at_cut(args.driver, point, op, nth, before_reply=lambda: case.check_exits(1))
        if op == "replace" and point == "cut_after_append":
            denied, _ = case.run(args.cli, "resume", "takeover-no-grant")
            require(denied != 0, "a safe reservation bypassed the owner's launch grant")
            model = case.model
            case.model += "-substitute"
            denied, _ = case.run(args.cli, "resume", "takeover-wrong-grant", grant=True)
            case.model = model
            require(denied != 0, "takeover accepted a substituted model")
            case.check_exits(1)
        rc, view = case.run(args.cli, "resume", "takeover", grant=True)
        require((rc == 0) == (cause == "succeeded") and view["terminal"]["cause"] == cause and
                view["watch"]["restarts"] == restarts, "takeover replayed an effect or charged twice")
        pending = int(restarts == "0")
        require_usage(view, starts, pending, starts - pending)
        case.check_reopened(args.cli, view)
        case.check_exits(starts)

    for operation, want in (("reserve", "succeeded"), ("dispatch", "ambiguous")):
        case = Case(root, f"crash-{operation}")
        case.cut(args.driver, operation, 2)
        case.check_exits(0)
        _, view = case.run(args.cli, "resume", "recover", grant=True)
        require(view["terminal"]["cause"] == want, "takeover did not apply the selected prefix")
        case.check_reopened(args.cli, view)
        case.check_exits(int(want == "succeeded"))

    cancelled = Case(root, "cancel", "cancel")
    with cancelled.spawn(args.cli, "run") as proc:
        try:
            wait_for(lambda: cancelled.milestones("started"))
            cancelled.run(args.cli, "cancel")
            _, view = cancelled.finish(proc, "cancelled-run")
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.communicate(timeout=WAIT)
    require(view["terminal"]["cause"] == "cancelled", "cancel did not freeze the run")
    cancelled.check_reopened(args.cli, view)
    cancelled.check_exits(1)

    pool_stop = Case(root, "cancel-after-selected-start", "cancel")
    rc, view = pool_stop.at_cut(args.driver, "cut_after_receipt", "watch_meta", 1, resume=True,
                                before_reply=lambda: pool_stop.run(args.cli, "cancel"))
    check_denial(pool_stop, args.cli, rc, view, "cancelled", pending=0, unreported=1)
    require(len(pool_stop.milestones("interrupted")) == 1 and
            len(list(pool_stop.store.glob("h-*/watch-settle-*"))) == 1,
            "pool cancellation did not account the joined turn exactly once")
    journal = nudge.store / "0000000000000007" / "journal"
    image = journal.read_bytes()
    selected = image[144 + 1056:144 + 1088].hex()
    delta = nudge.store / "h-0000000000000007" / ("w-" + selected)
    original = delta.read_bytes()
    delta.write_bytes(bytes([original[0] ^ 1]) + original[1:])
    denied, _ = nudge.run(args.cli, "resume", "tampered-selected-delta", grant=True)
    require(denied != 0 and journal.read_bytes() == image, "corrupt selected delta changed the run")
    nudge.check_exits(1)
    print("native watch cases passed")


if __name__ == "__main__":
    main()
