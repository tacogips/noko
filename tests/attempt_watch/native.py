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
    if items:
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
    def __init__(self, root, name, mode="complete", items=0, window=False):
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
        self.plan.write_text(json.dumps(make_plan(items, window)))
        self.env = {"HOME": str(self.home), "TMPDIR": str(self.tmp),
                    "TMP": str(self.tmp), "TEMP": str(self.tmp),
                    "PATH": "/usr/bin:/bin", "LC_ALL": "C"}
        self.window = window
        self.mode = mode
        self.items = items

    def argv(self, binary, verb, grant=False):
        argv = [str(binary), "workflow", verb, "--store", str(self.store), "--run-id", "7"]
        if self.window and verb in ("run", "resume"):
            argv += ["--durable-window"]
        if verb == "run":
            argv += ["--max-steps", "40", "--deadline-ms", "20000", "--stall-recovery",
                     "--stall-check-interval-seconds", "1", "--stall-threshold-seconds",
                     ("8" if self.items and self.mode != "replace-item" else "2"), "--stall-nudge-grace-seconds", "2",
                     "--stall-strategy", ("nudge" if self.mode in ("nudge", "handover") else "rerun"),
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
        read_end, emit_end = os.pipe()
        reply_end, write_end = os.pipe()
        try:
            cfg = {"RH_CUT": f"{emit_end},{reply_end}",
                   "RH_CUT_ARM": f"cut_after_append/{operation}/{occurrence}"}
            with self.spawn(driver, "run", extra=cfg, fds=(emit_end, reply_end), driver=True) as proc:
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
                    require(fields[1:4] == [b"cut_after_append", operation.encode(), str(occurrence).encode()],
                            "unexpected driver cut")
                    reply = b"die " + b" ".join(fields[1:4]) + b" - - 1 0"
                    os.write(write_end, reply.ljust(127) + b"\n")
                    proc.communicate(timeout=WAIT)
                    require(proc.returncode == 42, "cut did not exit at the requested barrier")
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


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("cli", type=lambda p: Path(p).resolve(strict=True))
    parser.add_argument("driver", type=lambda p: Path(p).resolve(strict=True))
    parser.add_argument("scratch", type=lambda p: Path(p).resolve(strict=True))
    args = parser.parse_args()
    root = Path(tempfile.mkdtemp(prefix="native-watch-", dir=args.scratch))
    print(f"watch logs: {root}", flush=True)

    nudge = Case(root, "nudge", "nudge")
    nudge_view = succeeded(nudge, args.cli, 1)
    require(len(nudge.milestones("steered")) == 1 and nudge_view["watch"]["nudges"] == "1",
            "missing acknowledged steer or selected charge")
    handover = Case(root, "handover", "handover")
    handover_view = succeeded(handover, args.cli, 2)
    require(handover_view["watch"]["nudges"] == "1" and handover_view["watch"]["restarts"] == "1" and
            len(handover.milestones("handover")) == 1,
            "handover did not use the charged fresh turn and redacted input")
    rerun = Case(root, "rerun", "rerun")
    rerun_view = succeeded(rerun, args.cli, 2)
    require(len(rerun.milestones("interrupted")) == 1 and rerun_view["watch"]["restarts"] == "1",
            "missing definitive stop or selected replacement debit")

    for name, count, window in (("static", 4, False), ("window", 10, True)):
        case = Case(root, name, items=count, window=window)
        view = succeeded(case, args.cli, count)
        expected = json.dumps(list(map(str, range(count))), separators=(",", ":")).encode()
        require(view["terminal"]["sink"]["hash"] == hashlib.sha256(expected).hexdigest(),
                "fanout join departed from source order")

    replacement = Case(root, "window-replacement", mode="replace-item", items=10, window=True)
    succeeded(replacement, args.cli, 11)
    require(len(replacement.milestones("item-8")) == 2 and
            len(replacement.milestones("interrupted")) == 1,
            "replacement did not preserve the high window index")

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
