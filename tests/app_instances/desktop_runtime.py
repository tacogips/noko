#!/usr/bin/env python3
"""Drive the real Instances, Settings and Timeline screens with an offline Desk.

Usage: python3 -B tests/app_instances/desktop_runtime.py NOKO DRIVER PRIVATE_SCRATCH [ADMISSION_FIXTURE_NOKO]
"""

import hashlib
import json
import os
from pathlib import Path
import secrets
import selectors
import shlex
import signal
import struct
import sys
import tempfile
import time

from desktop_jobs import Case, available, gone, require, until


RUN_REVISION = ("--if-revision", "1")
BIRTH_TEXT = "before reload"


def private_file(path, data, mode=0o600):
    path.write_text(data, encoding="utf-8")
    path.chmod(mode)
    return path


def definition(text, agent):
    nodes = [{"id": "value", "kind": "literal", "text": text}]
    steps = [{"id": "start", "nodeId": "value"}]
    transitions = []
    if agent:
        nodes += [{"id": "offlineAgent", "kind": "agent"}]
        steps += [{"id": "finish", "nodeId": "offlineAgent"}]
        transitions += [{"fromStepId": "start", "target": {"kind": "local", "toStepId": "finish"}}]
    return json.dumps({
        "format": "noko-local-v1", "id": "nightly-flow", "entryStepId": "start",
        "nodes": nodes, "steps": steps, "transitions": transitions,
    })


class Native(Case):
    def __init__(self, base, name, noko, driver, agent=False):
        super().__init__(base, name, noko, driver)
        self.store = self.app / "instances"
        self.model = "offline-" + secrets.token_hex(6)
        self.run_driver("desktop-configure", self.model)
        self.store.mkdir(mode=0o700)
        path = private_file(self.base / "birth.json", definition(BIRTH_TEXT, agent))
        private_file(self.base / "reload.json", definition("after reload", agent))
        self.cli("workflow", "register", path.name)
        self.instance("create", "--workflow", "nightly-flow", "--definition", path,
                      "--display-name", "Nightly", "--if-revision", "0")
        selection = json.loads(self.instance("reload", *RUN_REVISION, "--definition", path))
        self.selected = selection["planInstance"]

    def instance_args(self, verb, *args):
        return ("instance", verb, "--store", self.store, "--profile", "default",
                "--scope", "user", "--identity", "nightly", *args)

    def instance(self, verb, *args, code=0):
        return self.cli(*self.instance_args(verb, *args), code=code)

    def refusal(self, verb, reason, *args):
        require(self.instance(verb, *args, code=1) == f"noko: instance: {reason}\n".encode(),
                f"{verb}: expected {reason}")

    def compute_run(self, session, *, wait=True):
        tail = ("--wait",) if wait else ()
        result = json.loads(self.instance("run", *RUN_REVISION, *tail))
        require(result == {"sessionId": str(session), "revision": "1",
                           "planInstance": self.selected, "status": "completed"},
                f"foreground run did not complete exact session {session}")

    def completed_compute(self, session):
        status = self.status(session)
        require(status["planInstance"] == self.selected and status["terminal"]["cause"] == "succeeded" and
                status["terminal"]["sink"]["hash"] == hashlib.sha256(BIRTH_TEXT.encode()).hexdigest() and
                len(status["receipts"]) == 1, f"session {session}: wrong selected plan or durable terminal")
        return status

    def image(self):
        return (self.store / "instances.img").read_bytes()

    def executions(self):
        return {int(row["sessionId"]): row for row in
                json.loads(self.instance("executions", "--limit", "100"))}

    def driver_process(self, name, *options):
        return self.process(self.driver, (name, str(self.base), *options))

    def run_driver(self, name, *options):
        with self.driver_process(name, *options) as child:
            out = self.finish(child, 0, timeout=90).decode().splitlines()
            if name == "desktop-configure":
                require(not out, "configuration unexpectedly ran desktop services")
            else:
                require(out and out[-1] == "joined desktop services", "desktop driver returned before joining")
            return [json.loads(line) for line in out if line.startswith("{")]

    def install_agent(self, label):
        fixture = self.base / label
        fixture.mkdir(mode=0o700)
        (fixture / "private").mkdir(mode=0o700)
        script = (Path(__file__).resolve().parents[1] / "instance_agents" / "fake.py").read_text()
        # Same offline Claude protocol and argv recorder. Gate result delivery
        # on a controller file so a sleep cannot accidentally pick the winner.
        point = '    if SCENARIO == "fail":'
        require(point in script, "fixture protocol changed")
        script = script.replace(point, '''    if SCENARIO == "hold":
        deadline = time.monotonic() + 35
        while not os.path.isfile(os.path.join(os.path.dirname(SELF), "release")):
            if time.monotonic() > deadline:
                sys.exit(95)
            time.sleep(0.01)
''' + point, 1)
        interpreter = sys.executable
        if len(os.fsencode(interpreter)) < 100 and not any(ch.isspace() for ch in interpreter):
            launcher = f"#!{interpreter}\n" + script
        else:
            # Python must read Python source, and the protocol fixture must
            # still observe the approved executable name in argv[0].
            private_file(fixture / "claude.py", "import sys\nsys.argv[0] = sys.argv.pop(1)\n" + script)
            launcher = f'#!/bin/sh\nexec {shlex.quote(interpreter)} "$0.py" "$0" "$@"\n'
        private_file(fixture / "claude", launcher, 0o700)
        private_file(fixture / "claude.cfg", json.dumps({"scenario": "hold"}))

    def journal(self, session):
        return self.store / f"run-{session}" / f"{session:016x}" / "journal"

    def status(self, session):
        return json.loads(self.cli("workflow", "status", "--store", self.store / f"run-{session}",
                                   "--run-id", str(session)))

    def lock(self, slot):
        return self.slot / f"desktop-{slot}.lock"

    def slot_state(self, slot):
        data = (self.slot / f"desktop-{slot}.record").read_bytes()
        require(data[:8] == b"NOKODESK" and data[9] == slot, "unexpected slot envelope")
        return data[10], struct.unpack_from("=i", data, 11)[0]


def overlap(base, noko, driver):
    c = Native(base, "overlap", noko, driver, agent=True)
    for label in "abc":
        c.install_agent(label)
    child_exits = c.run_driver("desktop-overlap", c.model)
    require([entry["session"] for entry in child_exits] == [1, 2, 3], "reaps for exact A/B/C")
    require(len({entry["ticket"] for entry in child_exits}) == 3, "separate one-use tickets")
    for session, label in enumerate("abc", 1):
        path = c.base / label / "claude.obs"
        observed = [json.loads(line) for line in path.read_text().splitlines()]
        launches = [row for row in observed if "argv" in row]
        require(len(launches) == 1 and sum("stdin" in row for row in observed) == 1,
                f"{label}: expected one fixture dispatch")
        argv = launches[0]["argv"]
        require(argv[argv.index("--model") + 1] == c.model, "model was replaced at dispatch")
        # The ordinary Claude grant uses its own home directly. Concurrent
        # grants isolate the dispatch using the complete flowrun ticket.
        expected = c.base / label / "private"
        if session != 1:
            expected /= f"c-{session}-1-2-0-0"
        require(launches[0]["home"] == str(expected), f"{label}: wrong per-grant home")
        require(gone(launches[0]["pid"]), "offline fixture child was not reaped")
        if session != 1:
            require(not os.path.lexists(expected), f"{label}: dispatch home survived reap")
    reopened = c.executions()
    require({session: row["status"] for session, row in reopened.items()} ==
            {1: "cancelled", 2: "completed", 3: "completed"}, "independent durable winners")
    results = {i: c.status(i) for i in (1, 2, 3)}
    require([results[i]["terminal"]["cause"] for i in (1, 2, 3)] ==
            ["cancelled", "succeeded", "succeeded"], "independent terminal causes")
    require(results[1]["planInstance"] == results[2]["planInstance"] != results[3]["planInstance"],
            "reload retargeted old sessions")
    before = {i: c.journal(i).read_bytes() for i in (1, 2, 3)}
    c.instance("cancel", "--if-revision", "1", "--session", "1", code=1)
    c.run_driver("desktop-reopen")
    require(before == {i: c.journal(i).read_bytes() for i in (1, 2, 3)},
            "late Stop or reopened Timeline wrote a journal")


def read_report(parent, prefix):
    deadline = time.monotonic() + 10
    with selectors.DefaultSelector() as ready:
        ready.register(parent.stdout, selectors.EVENT_READ)
        chunks = b""
        while time.monotonic() < deadline:
            if not ready.select(max(0, deadline - time.monotonic())):
                break
            data = os.read(parent.stdout.fileno(), 4096)
            if not data:
                break
            chunks += data
            parent.prefix += data
            line = next((line for line in chunks.splitlines(keepends=True)
                         if line.endswith(b"\n") and line.startswith(prefix)), None)
            if line is not None:
                return line.decode().split()
    raise AssertionError(f"fixture did not report {prefix!r}")


def catalog_stop(base, noko, driver):
    c = Native(base, "catalog-agent-stop", noko, driver, agent=True)
    c.install_agent("a")
    result, = c.run_driver("desktop-catalog-stop", c.model)
    number = str(result["run"])
    status = json.loads(c.cli("workflow", "status", "--store", c.app / "runs" / number, "--run-id", number))
    require(status["terminal"]["cause"] == "cancelled", "exact Catalog cancel winner")
    observations = [json.loads(line) for line in (c.base / "a" / "claude.obs").read_text().splitlines()]
    require(sum("argv" in event for event in observations) == 1, "Catalog approval dispatched twice")
    require(not c.executions(), "default run cancellation touched instance history")
    require([path.name for path in (c.app / "runs").iterdir()] == [str(number)],
            "withheld consent reserved a default run")


def dispatched_loss(base, noko, driver):
    c = Native(base, "parent-after-dispatch", noko, driver, agent=True)
    c.install_agent("a")
    with c.driver_process("desktop-running", c.model) as parent:
        _, child = read_report(parent, b"dispatch ")
        child_pid = int(child)
        require(not gone(child_pid) and c.journal(1).is_file(), "dispatch cut did not have a live foreground job")
        require(c.slot_state(0) == (4, child_pid), "dispatch crossed no durable Confirmed phase")
        parent.kill()
        c.finish(parent, -signal.SIGKILL)
        until(lambda: gone(child_pid) and available(c.lock(0)), "dispatched orphan exit and lifetime release")
    recovered = c.run_driver("desktop-recover")
    require(recovered == [{"slot": 0, "blocked": False, "orphan_exited": True, "reaped": False}],
            "dispatched orphan was not reconciled")
    require(c.executions()[1]["status"] == "cancelled", "cooperative EOF did not settle the original session")
    require(c.status(1)["terminal"]["cause"] == "cancelled", "durable EOF winner differs")
    lines = (c.base / "a" / "claude.obs").read_text().splitlines()
    require(sum("argv" in json.loads(line) for line in lines) == 1, "orphan recovery relaunched agent")


def foreground_cli(base, noko, driver):
    c = Native(base, "foreground-cli", noko, driver)
    before = c.image()
    for tail in (("--wait", *RUN_REVISION), (*RUN_REVISION, "--wait", "--wait")):
        output = c.instance("run", *tail, code=2)
        require(output.startswith(b"usage: noko instance "), "malformed Run missed usage")
    c.cli("__desktop-job", *c.instance_args("run", *RUN_REVISION, "--wait"), code=2)
    c.refusal("run", "Stale", "--if-revision", "0", "--wait")
    require(c.image() == before and not list(c.store.glob("run-*")) and not c.executions(),
            "malformed, stale or unauthenticated invocation had effects")
    for session, wait in ((1, True), (2, False)):
        c.compute_run(session, wait=wait)
        c.completed_compute(session)
    require(set(c.executions()) == {1, 2}, "unexpected session after foreground runs")

    agent = Native(base, "foreground-agent-without-grant", noko, driver, agent=True)
    before = agent.image()
    agent.refusal("run", "LaunchNotAuthorized", *RUN_REVISION, "--wait")
    require(agent.image() == before and not list(agent.store.glob("run-*")) and not agent.executions(),
            "ungranted Run reserved or started a session")


def cut_case(base, noko, driver, cut, phase, *, child_only=False, competitor=False, damaged=False):
    suffix = "-damaged" if damaged else ("-child" if child_only else "-parent")
    c = Native(base, cut + suffix, noko, driver)
    before = c.image()
    held_pid = None
    slot = None
    try:
        with c.driver_process("desktop-cut", cut) as parent:
            _, label, slot_text = read_report(parent, b"cut ")
            require(label == cut, "unexpected cut")
            slot = int(slot_text)
            actual, held_pid = c.slot_state(slot)
            require(actual == phase and held_pid > 1 and held_pid != parent.pid, "unexpected durable predecessor")
            require(not available(c.lock(slot)), "child lost lifetime lock at the barrier")
            require(not (c.store / "run-1").exists(), "session directory created before StartAck")
            reserved = not cut.startswith("Prepared")
            cut_image = c.image()
            if reserved:
                require(cut_image != before, "Reserved preceded publication")
            else:
                require(cut_image == before, "Reserve preceded PreparedAck")
            record = c.lock(slot).with_suffix(".record")
            cut_record = record.read_bytes()
            if child_only:
                os.kill(held_pid, signal.SIGKILL)
                private_file(c.base / "release", "release")
                out = c.finish(parent, 0)
                rows = [json.loads(line) for line in out.splitlines() if line.startswith(b"{")]
                require(rows == [{"wait_status": signal.SIGKILL, "reaped": True, "blocked": False}],
                        "exact child SIGKILL wait status and confirmed cleanup")
                require(gone(held_pid), "live parent did not reap killed child")
            else:
                parent.kill()
                c.finish(parent, -signal.SIGKILL)
                until(lambda: gone(held_pid) and available(c.lock(slot)), "orphan exit and lock release")
        if competitor:
            c.compute_run(1)
            completed = c.completed_compute(1)
            history = c.executions()
            require(history == {1: {"sessionId": "1", "status": "completed", "exitCode": 0, "reason": None}},
                    "independent winner did not publish its execution row")
            image = c.image()
            journal = c.journal(1).read_bytes()
        if damaged:
            c.journal(1).parent.mkdir(mode=0o700, parents=True)
            c.journal(1).parent.parent.chmod(0o700)
            private_file(c.journal(1), "invalid journal fixture")
        blocked = phase == 3 or damaged
        if not child_only:
            recovered = c.run_driver("desktop-recover")
            require(recovered == [{"slot": slot, "blocked": blocked, "orphan_exited": True, "reaped": False}],
                    "replacement confused exact exit, Prepared, Confirmed or reap authority")
        require(available(c.lock(slot)), "recovery left the lifetime lock held")
        if blocked:
            require(record.read_bytes() == cut_record, "recovery rewrote the unresolved slot")
        else:
            require(c.slot_state(slot) == (1, 0), "recovery did not retire the exact slot")
        if competitor:
            require(c.image() == image and c.executions() == history and c.completed_compute(1) == completed,
                    "Prepared-only recovery changed the independent winner's row or terminal")
            require(c.journal(1).read_bytes() == journal, "Prepared-only recovery touched independent winner")
        elif damaged:
            c.refusal("executions", "Corrupt", "--limit", "100")
            c.refusal("run", "Busy", *RUN_REVISION, "--wait")
            require(c.image() == cut_image and
                    c.journal(1).read_text() == "invalid journal fixture", "ambiguous journal evidence was modified")
        else:
            require(not c.journal(1).exists() and not c.executions(), "cut fabricated a dispatched execution")
            if phase == 4:
                require(c.image() != cut_image, "recovery did not remove the confirmed reservation")
                c.refusal("cancel", "NotFound", *RUN_REVISION, "--session", "1")
                c.compute_run(2)
                c.completed_compute(2)
                require(set(c.executions()) == {2} and not (c.store / "run-1").exists(),
                        "recovery reused the abandoned session or created its directory")
            else:
                if reserved:
                    c.refusal("run", "Busy", *RUN_REVISION, "--wait")
                require(c.image() == cut_image, "unconfirmed recovery changed the instance image")
    finally:
        if held_pid is not None:
            until(lambda: gone(held_pid), "bounded fixture exit")


def child_boundary(base, fixture_noko, driver, point, phase):
    c = Native(base, "child-boundary-" + point, fixture_noko, driver)
    c.slot.mkdir(mode=0o700)
    private_file(c.slot / f"desktop-test-{point}", "")
    baseline = c.image()
    with c.driver_process("desktop-cut", "child-observer") as parent:
        until((c.slot / f"desktop-observed-{point}").exists, f"real child {point} boundary")
        actual, child = c.slot_state(0)
        require(actual == phase and child > 1 and child != parent.pid and not available(c.lock(0)),
                "wrong child or durable phase at its private boundary")
        has_dir = (c.store / "run-1").exists()
        require(has_dir == (point in ("mkdir", "start", "terminal")), "mkdir crossed the wrong barrier")
        at_cut = c.image()
        same = at_cut == baseline
        require(same == (point == "prepare"), "Reserve crossed the wrong barrier")
        require(c.journal(1).exists() == (point == "terminal"), "journal crossed the wrong barrier")
        journal = c.journal(1).read_bytes() if point == "terminal" else None
        record = c.lock(0).with_suffix(".record")
        at_cut_record = record.read_bytes()
        os.kill(child, signal.SIGKILL)
        out = c.finish(parent, 0)
        rows = [json.loads(line) for line in out.splitlines() if line.startswith(b"{")]
        require(rows == [{"wait_status": signal.SIGKILL, "reaped": True, "blocked": phase == 3}],
                "wrong wait or recovery classification after independent child cut")
    require(gone(child) and available(c.lock(0)), "child survived a reported exact wait")
    if phase == 3:
        if point == "reserve":
            c.refusal("run", "Busy", *RUN_REVISION, "--wait")
        require(c.image() == at_cut and record.read_bytes() == at_cut_record,
                "Prepared child exit changed the instance image or unresolved slot")
    else:
        require(c.slot_state(0) == (1, 0) and c.image() != at_cut,
                "Confirmed child exit did not retire the slot and resolve the reservation")
    if point == "terminal":
        c.completed_compute(1)
        require(c.executions()[1]["status"] == "completed" and c.journal(1).read_bytes() == journal,
                "child exit rewrote the committed winner after terminal publication")
    else:
        require(not c.journal(1).exists() and not c.executions(), "cut created a journal")
        if phase == 4:
            c.refusal("cancel", "NotFound", *RUN_REVISION, "--session", "1")


def main():
    if len(sys.argv) not in (4, 5):
        raise SystemExit(__doc__)
    noko, driver, scratch = (Path(arg).resolve(strict=True) for arg in sys.argv[1:4])
    require(scratch.is_dir() and scratch.stat().st_mode & 0o777 == 0o700, "private 0700 scratch required")
    base = Path(tempfile.mkdtemp(prefix="desktop-runtime.", dir=scratch))
    overlap(base, noko, driver)
    catalog_stop(base, noko, driver)
    dispatched_loss(base, noko, driver)
    foreground_cli(base, noko, driver)
    cuts = {
        "Prepared-Before_File_Sync": 2,
        "Prepared-After_File_Sync": 2,
        "Prepared-Before_Directory_Sync": 3,
        "Prepared-After_Directory_Sync": 3,
        "Prepared_Ack-false": 3,
        "Confirmed-Before_File_Sync": 3,
        "Confirmed-After_File_Sync": 3,
        "Confirmed-Before_Directory_Sync": 4,
        "Confirmed-After_Directory_Sync": 4,
        "Start_Ack-false": 4,
    }
    for cut, phase in cuts.items():
        cut_case(base, noko, driver, cut, phase, competitor=cut == "Prepared_Ack-false")
    cut_case(base, noko, driver, "Start_Ack-false", 4, child_only=True)
    cut_case(base, noko, driver, "Start_Ack-false", 4, damaged=True)
    if len(sys.argv) == 5:
        fixture_noko = Path(sys.argv[4]).resolve(strict=True)
        for point, phase in (("prepare", 3), ("reserve", 3), ("start-ack", 4),
                             ("mkdir", 4), ("start", 4), ("terminal", 4)):
            child_boundary(base, fixture_noko, driver, point, phase)


if __name__ == "__main__":
    main()
