#!/usr/bin/env python3
"""Offline evidence from the shipped CLI and the real Operations screen.

Arguments: a clean private run directory, the prepared noko, and the offscreen
driver. All child processes are bounded and joined. Logs and the evidence
index are retained beside the driver.
"""
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import stat
import subprocess
import sys
import time


PRIVATE = "PRIVATE-OPERATIONS-SYNTHETIC"
PAGE_META = re.compile(r"After (\d+) · next (\d+) · head (\d+)")
EVENT = re.compile(r"(\d+) ([a-z_]+)(?: · step (\d+) attempt (\d+))?(?: (.*))?")
STEPS = 24


def require(ok, message):
    if not ok:
        raise AssertionError(message)


def report_plan(steps=1, agent=False, suffix=""):
    """The literal report fixture from tests/instance_execution/check.py."""
    ids = ["s" if i == 0 else f"s{i}" for i in range(steps)]
    nodes = [
        {"id": f"n{i}", "kind": "literal", "text": f"{PRIVATE}-{i}-{suffix}"}
        for i in range(steps)
    ]
    # Both fragments straddle dispatch pages and are withheld like the full marker.
    if steps > 20:
        nodes[10]["text"] = "PRIVATE-OPERATIONS-LEFT"
        nodes[11]["text"] = "PRIVATE-OPERATIONS-RIGHT"
    rows = [{"id": name, "nodeId": f"n{i}"} for i, name in enumerate(ids)]
    if agent:
        nodes.append({"id": "assistant", "kind": "agent"})
        rows.append({"id": "assistant", "nodeId": "assistant"})
        ids.append("assistant")
    edges = [{"fromStepId": left, "target": {"kind": "local", "toStepId": right}}
             for left, right in zip(ids, ids[1:])]
    return {"format": "noko-local-v1", "id": "report", "entryStepId": "s",
            "nodes": nodes, "steps": rows, "transitions": edges}


def fingerprint(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def tree(path):
    return {str(entry.relative_to(path)): (stat.S_IMODE(entry.lstat().st_mode),
            fingerprint(entry) if entry.is_file() and not entry.is_symlink() else None)
            for entry in sorted(path.rglob("*"))}


class Harness:
    def __init__(self, run, noko, driver):
        self.run, self.noko, self.driver = run, noko, driver
        self.logs = driver.parent / "journey-logs"
        self.logs.mkdir(mode=0o700)
        self.entries = []
        self.counter = 0
        self.observations = []
        self.revision = subprocess.check_output(
            ["git", "rev-parse", "HEAD"], cwd=Path(__file__).resolve().parents[2],
            text=True, timeout=10,
        ).strip()

    def child(self, fixture, label, argv, want=0, checkpoint=None, timeout=30):
        self.counter += 1
        label = f"{self.counter:03d}-{fixture.base.name}-{label}"
        log = self.logs / f"{label}.log"
        # All operand paths and the private stop reason stay out of the evidence index.
        shown = [Path(str(argv[0])).name] + [
            "<private>" if str(arg).startswith("/") or str(arg) == "operator stop" else str(arg)
            for arg in argv[1:]
        ]
        began = time.monotonic()
        timed_out = False
        callback_failure = None
        with log.open("xb") as output:
            output.write(("$ " + " ".join(shown) + "\n").encode())
            output.flush()
            with subprocess.Popen(list(map(str, argv)), cwd=fixture.base, env=fixture.env,
                                  stdin=subprocess.DEVNULL, stdout=output,
                                  stderr=subprocess.STDOUT) as proc:
                try:
                    if checkpoint is not None:
                        marker, action = checkpoint
                        until = began + 10
                        path = fixture.base / marker
                        while not path.is_file() and proc.poll() is None and time.monotonic() < until:
                            time.sleep(0.01)
                        require(path.is_file(), f"{label} did not publish its checkpoint")
                        action()
                    code = proc.wait(timeout=max(timeout - (time.monotonic() - began), 0.1))
                except subprocess.TimeoutExpired:
                    timed_out = True
                    proc.kill()
                    code = proc.wait()
                except BaseException as exc:
                    callback_failure = exc
                    if proc.poll() is None:
                        proc.kill()
                    code = proc.wait()
                output.write(f"\n[exit {code} timeout {str(timed_out).lower()}]\n".encode())
        self.entries.append({"argv": shown, "exit": code, "timeout": timed_out, "log": str(log),
                             "fixture": fixture.base.name})
        print(f"{label}: exit {code} log {log}", flush=True)
        if callback_failure is not None:
            raise callback_failure
        payload = log.read_bytes().split(b"\n", 1)[1].rsplit(b"\n[exit ", 1)[0]
        require(not timed_out and code == want, f"{label}: expected exit {want}, log {log}")
        require(b"PRIVATE-OPERATIONS-" not in payload, f"{label}: fixture payload disclosed")
        return payload.decode()

    def evidence(self):
        path = self.logs / "evidence.json"
        path.write_text(json.dumps({"revision": self.revision, "commands": self.entries,
                                    "observations": self.observations}, indent=2) + "\n")
        print(f"evidence {path}", flush=True)


class Fixture:
    def __init__(self, h, name, steps=1, agent=False):
        self.h, self.base = h, h.run / name
        self.home = self.base / "home"
        self.store = self.home / ".noko/nokoapp/instances"
        self.store.mkdir(mode=0o700, parents=True)
        self.env = {"PATH": "/usr/bin:/bin", "HOME": str(self.home),
                    "TMPDIR": str(self.base), "TMP": str(self.base), "TEMP": str(self.base),
                    "LC_ALL": "C"}
        self.definition = self.base / "report.json"
        self.definition.write_text(json.dumps(report_plan(steps, agent)))
        self.initial_definition = fingerprint(self.definition)

    def cli(self, label, *argv, want=0):
        return self.h.child(self, label, (self.h.noko, *argv), want)

    def instance(self, verb, *tail, identity="nightly", scope="user", want=0):
        return self.cli(f"{verb}-{identity}", "instance", verb, "--store", self.store,
                        "--profile", "default", "--scope", scope, "--identity", identity,
                        *tail, want=want)

    def create(self, identity="nightly", scope="user"):
        self.instance("create", "--workflow", "report", "--definition", self.definition,
                      "--display-name", identity.title(), "--if-revision", "0",
                      identity=identity, scope=scope)

    def reload(self, identity="nightly", scope="user"):
        self.instance("reload", "--if-revision", "1", "--definition", self.definition,
                      identity=identity, scope=scope)

    def execute(self, identity="nightly", scope="user"):
        return json.loads(self.instance("run", "--if-revision", "1", identity=identity, scope=scope))

    def history(self, identity="nightly", scope="user"):
        return json.loads(self.instance("executions", "--limit", "100", identity=identity, scope=scope))

    def events(self, session, after=0, limit=32, want=0):
        root = self.store / f"run-{session}"
        payload = self.cli(f"events-{session}-{after}-{limit}", "session", "events", str(session),
                           "--store", root, "--after", str(after), "--limit", str(limit), want=want)
        return json.loads(payload) if want == 0 else payload

    def drive(self, mode, want=0, checkpoint=None):
        return self.h.child(self, mode, (self.h.driver, mode, self.base), want, checkpoint)

    def prepared(self, neighbor=True):
        self.create()
        self.reload()
        if neighbor:
            self.create("neighbor", "project")
            self.reload("neighbor", "project")
        return self

    def record(self, **fields):
        self.h.observations.append({"fixture": self.base.name, "definition": self.initial_definition, **fields})


def frames(payload):
    output = {}
    for line in payload.splitlines():
        if line.startswith("{"):
            row = json.loads(line)
            output[row["frame"]] = row["labels"]
    return output


def compare_page(labels, cli, after):
    fields = [PAGE_META.fullmatch(label) for label in labels]
    fields = [match.groups() for match in fields if match]
    require(fields == [(str(after), cli["nextAfter"], cli["headRevision"])], "frame page stamp")
    rows = []
    for label in labels:
        match = EVENT.fullmatch(label.strip())
        if match is not None:
            revision, kind, serial, attempt, detail = match.groups()
            rows.append((revision, kind, serial, attempt, (detail or "").split()))
    expected = [(event["revision"], event["kind"], event["serial"], event["attempt"],
                 [v for v in (event["outcome"], event["cause"]) if v])
                for event in cli["events"]]
    require(rows == expected, f"frame events diverge from CLI after {after}")
    return [int(row[2]) for row in rows if row[1] == "dispatch"]


def operation_once(h):
    f = Fixture(h, "operation-once", STEPS)
    f.create()
    f.create("neighbor", "project")
    before = tree(f.store)
    baseline = frames(f.drive("before_reload"))
    require("before_reload" in baseline and tree(f.store) == before, "preview before reload changed storage")
    f.reload()
    f.reload("neighbor", "project")
    neighbor_before = f.instance("show", identity="neighbor", scope="project")
    logs = f.store.parent / "logs"
    logs.mkdir()
    log = logs / "supervisor.jsonl"
    log.write_text('{"detail":null,"event":"started","name":"feed"}\n')
    turn = {}

    def interleave():
        turn["first"] = tree(f.store / "run-1")
        require(turn["first"], "the first page did not follow a durable run")
        log.rename(logs / "supervisor.jsonl.1")
        log.write_text('{"detail":null,"event":"exited","name":"feed"}\n')
        require(f.execute("neighbor", "project")["sessionId"] == "2", "neighbor did not consume its own session")
        turn["neighbor"] = tree(f.store / "run-2")
        (f.base / "page-release").touch()

    drawn = frames(f.drive("operation_once", checkpoint=("page-ready", interleave)))
    require(any(v.startswith("project / neighbor") for v in baseline["before_reload"]), "both-scope catalog")
    require(set(drawn) == {"confirmation", "page_0", "page_33", "reconnected", "page_65",
                           "empty", "first_again"}, "real frame journey")
    require(f.history() == [{"sessionId": "1", "status": "completed", "exitCode": 0, "reason": None}],
            "expected one durable operation")
    require(f.instance("show", identity="neighbor", scope="project") == neighbor_before, "neighbor binding changed")
    require(tree(f.store / "run-1") == turn["first"] and tree(f.store / "run-2") == turn["neighbor"],
            "receipt page or rotation changed durable run data")
    read_before = tree(f.store)
    first = f.events(1)
    second = f.events(1, first["nextAfter"])
    third = f.events(1, second["nextAfter"])
    empty = f.events(1, third["nextAfter"])
    small = f.events(1, 0, 2)
    require(small["events"] == first["events"][:2], "limit 2 exact prefix")
    require(not empty["events"] and not empty["hasMore"], "final empty page")
    dispatches = []
    for name, page, after in (("page_0", first, 0), ("page_33", second, int(first["nextAfter"])),
                              ("page_65", third, int(second["nextAfter"])), ("empty", empty, int(third["nextAfter"]))):
        dispatches.extend(compare_page(drawn[name], page, after))
    require(dispatches == list(range(1, STEPS + 1)), "fixture dispatch sequence")
    compare_page(drawn["reconnected"], second, int(first["nextAfter"]))
    compare_page(drawn["first_again"], first, 0)
    reopened = frames(f.drive("reopen"))
    compare_page(reopened["reopen"], first, 0)
    compare_page(reopened["reopen_seek"], second, int(first["nextAfter"]))
    logs_payload = f.cli("backend-logs", "session", "logs", "1", "--store", f.store / "run-1", "--output", "json")
    require(json.loads(logs_payload) == {"logs": []}, "unexpected backend log classes for compute")
    require("pages confirmed" in f.drive("pages"), "typed cursor negative controls")
    for limit in (0, 65):
        f.events(1, 0, limit, want=2)
    require(tree(f.store) == read_before, "readback changed target or neighboring run")
    f.record(dispatches=dispatches, before_reload=before, after=read_before, neighbor_before=turn["neighbor"],
             pages=[int(x["nextAfter"]) for x in (first, second, third, empty)], fresh_process=True)

    original = f.store / "run-1"
    saved = f.base / "confirmed-journal"
    donor = Fixture(h, "different-confirmed-chain", STEPS).prepared(neighbor=False)
    require(donor.execute()["sessionId"] == "1", "replacement fixture session")

    def change_chain():
        original.rename(saved)
        shutil.copytree(donor.store / "run-1", original)
        (f.base / "probe-release").touch()

    require("changed confirmed chain refused" in f.drive("changed_chain", checkpoint=("probe-ready", change_chain)),
            "changed chain disclosed through the prior cursor")
    original.rename(f.base / "different-journal")
    shutil.copytree(saved, original)
    require(tree(original) == turn["first"], "confirmed journal copy")
    recovered = frames(f.drive("reopen"))
    compare_page(recovered["reopen_seek"], second, int(first["nextAfter"]))
    receipt = f.store / "run-1/h-0000000000000001/receipt"
    receipt.write_bytes(b"damaged synthetic receipt")
    damaged = tree(f.store)
    require("damaged" in frames(f.drive("damaged")), "corrupt receipt was not masked")
    f.events(1, 0, 2, want=1)
    require(tree(f.store) == damaged, "damaged read changed storage")
    f.record(damaged_before=damaged, damaged_after=tree(f.store))


def dismiss_unconfirmed(h):
    for mode in ("dismiss_on_close", "dismiss_on_hide"):
        f = Fixture(h, mode).prepared()
        before = tree(f.store)
        drawn = frames(f.drive(mode))
        require(set(drawn) == {"preview", "dismissed", "escaped"}, f"{mode}: mounted confirmation frames")
        require("Confirm Run" in drawn["preview"], f"{mode}: initial confirmation control")
        for frame in ("dismissed", "escaped"):
            labels = drawn[frame]
            require("Run selected local instance" in labels and "Confirm Run" not in labels
                    and not any(label.startswith("Run 1 ·") for label in labels),
                    f"{mode}: {frame} carried prior confirmation or receipt")
        require(f.history() == [] and f.history("neighbor", "project") == [],
                f"{mode}: dismissal admitted a run")
        after = tree(f.store)
        require(after == before, f"{mode}: dismissal changed durable state")
        f.record(before=before, after=after, dispatches=0, frames=list(drawn))


def duplicate_and_quit(h):
    for mode in ("duplicate", "quit_owned", "quit_held", "quit_before_reserve", "quit_after_start",
                 "completion_first", "manual_stop", "manual_quit", "quit_replaced_root"):
        f = Fixture(h, mode).prepared()
        neighbor = f.instance("show", identity="neighbor", scope="project")
        before = tree(f.store)
        parked = f.store.with_name("parked")
        checkpoint = None
        if mode in {"manual_stop", "manual_quit"}:
            def stop_twice():
                marker = f.store / "run-1/h-0000000000000001/cancel"
                require(not marker.exists(), "marker before manual Stop")
                first = json.loads(f.instance("cancel", "--if-revision", "1", "--session", "1",
                                              "--reason", "operator stop"))
                second = json.loads(f.instance("cancel", "--if-revision", "1", "--session", "1",
                                               "--reason", "repeat stop"))
                require(first["cancellationRequested"] and second["cancellationRequested"], "two exact Stop signals")
                (f.base / "probe-release").touch()
            checkpoint = ("probe-ready", stop_twice)
        elif mode == "quit_replaced_root":
            def replace_while_held():
                f.store.rename(parked)
                f.store.mkdir()
                (f.base / "probe-release").touch()
            checkpoint = ("probe-ready", replace_while_held)
        output = f.drive(mode, checkpoint=checkpoint)
        if mode != "completion_first":
            line = json.loads(output)
            require(line["closed"] == 1 and line["joins"] == 1 and not line["marker_before_close"], f"{mode}: close count and marker ordering")
            held = mode in {"quit_held", "quit_replaced_root"}
            require(line["joined"] != held and line["closed_before_cleanup"] != held and
                    line["joined_before_cleanup"] != held and line["released"],
                    f"{mode}: shutdown verdict")
            require(line["journaled"] == (0 if mode in {"quit_before_reserve", "quit_after_start"} else 1),
                    f"{mode}: journal callback count")
            require(line["entries"] == line["journaled"], f"{mode}: engine entry count")
            require(line["marker_released"] == (mode in {"quit_owned", "manual_quit"}), f"{mode}: controller ordering")
        if mode == "quit_replaced_root":
            require(not list(f.store.iterdir()) and not list(parked.rglob("cancel")), "foreign quit marker")
            f.store.rmdir()
            parked.rename(f.store)
        require(f.instance("show", identity="neighbor", scope="project") == neighbor and
                f.history("neighbor", "project") == [], f"{mode}: neighbor changed")
        runs = f.history()
        if mode in {"quit_before_reserve", "quit_after_start"}:
            require(runs == [] and not list(f.store.rglob("receipt")), f"{mode}: pre-entry journal")
            next_id = "1" if mode == "quit_before_reserve" else "2"
            require(f.execute()["sessionId"] == next_id, f"{mode}: high water mark")
        elif mode == "quit_replaced_root":
            require(len(runs) == 1 and runs[0]["status"] in {"running", "completed"}, "replaced root custody")
        else:
            phase = "completed" if mode in {"duplicate", "completion_first"} else "cancelled"
            require(len(runs) == 1 and runs[0]["status"] == phase and runs[0]["sessionId"] == "1", f"{mode}: terminal record")
            events = f.events(1)
            count = sum(row["kind"] == "dispatch" for row in events["events"])
            require(count == int(phase == "completed"), f"{mode}: dispatch count")
            if mode in {"manual_stop", "manual_quit"}:
                require(runs[0]["reason"] == "operator stop", "repeat Stop changed first reason")
            if mode == "quit_owned":
                require(runs[0]["reason"] == "application quit", "quit reason")
            if mode == "duplicate":
                require("lookups confirmed" in f.drive("lookups"), "reconnect duplicate receipt")
                require(f.execute()["sessionId"] == "2", "intentional second run")
            f.record(dispatches=count, terminal=runs)
        f.record(before=before, after=tree(f.store))


def refusals_and_cuts(h):
    for mode in ("stale_profile", "stale_root", "stale_revision", "changed_number", "changed_reload"):
        f = Fixture(h, mode).prepared()
        baseline = tree(f.store)
        excepted = {}
        parked = f.store.with_name("parked")

        def change():
            if mode == "stale_profile":
                f.drive("switch_profile")
            elif mode == "stale_root":
                f.store.rename(parked)
                f.store.mkdir()
            elif mode == "stale_revision":
                f.instance("update", "--display-name", "Renamed", "--if-revision", "1")
            elif mode == "changed_number":
                require(f.execute("neighbor", "project")["sessionId"] == "1", "competing session")
            elif mode == "changed_reload":
                f.definition.write_text(json.dumps(report_plan(suffix="changed")))
                f.reload()
            excepted["after_change"] = tree(f.store)
            (f.base / "probe-release").touch()

        out = json.loads(f.drive(mode, checkpoint=("probe-ready", change)))
        require(out["joined"] and out["entries"] == out["journaled"] == 0, f"{mode}: stale request entered")
        require(tree(f.store) == excepted["after_change"], f"{mode}: stale request changed store")
        if mode == "stale_root":
            require(tree(parked) == baseline, "replaced instance root changed")
            f.store.rmdir()
            parked.rename(f.store)
        require(f.history() == [], f"{mode}: target acquired a session")
        f.record(before=baseline, after=tree(f.store), dispatches=0)

    for mode in ("cut_reserve", "cut_created", "cut_start", "cut_journal", "cut_terminal", "cut_settle"):
        f = Fixture(h, mode).prepared()
        before = tree(f.store)
        f.drive(mode, want=75)
        require("Busy" in f.instance("run", "--if-revision", "1", want=1), f"{mode}: unresolved custody lost")
        require(f.history("neighbor", "project") == [], f"{mode}: neighbor receipt")
        if mode in {"cut_reserve", "cut_created", "cut_start"}:
            require(f.history() == [], f"{mode}: CLI cannot confirm a journal")
            require((f.store / "run-1").is_dir() == (mode in {"cut_created", "cut_start"}), f"{mode}: recorded stage")
            f.events(1, 0, 2, want=1)
        else:
            require([row["status"] for row in f.history()] == ["running"], f"{mode}: active reservation retained")
            page = f.events(1)
            n = sum(event["kind"] == "dispatch" for event in page["events"])
            require(n == (0 if mode == "cut_journal" else 1), f"{mode}: exact crash dispatches")
        require("lookups confirmed" in f.drive("lookups"), f"{mode}: duplicate would rerun")
        f.record(before=before, after=tree(f.store), unresolved=True)

    f = Fixture(h, "denied-grant", agent=True).prepared(neighbor=False)
    before = tree(f.store)
    require("LaunchNotAuthorized" in f.drive("denied_grant"), "agent denied before admission")
    require(f.history() == [] and tree(f.store) == before, "agent refusal changed storage")
    f = Fixture(h, "unsupported-settings").prepared(neighbor=False)
    f.drive("unsupported_settings")
    before = tree(f.store)
    refused = f.instance("reload", "--if-revision", "2", "--definition", f.definition, want=1)
    require("Unsupported instance configuration fields:" in refused, "unsupported settings reload")
    require("Unselected" in f.drive("stale_selection"), "unsupported settings offered Run")
    require(f.history() == [] and tree(f.store) == before, "unsupported settings changed storage")
    f = Fixture(h, "allocation").prepared(neighbor=False)
    before = tree(f.store)
    require("allocation acquisitions checked" in f.drive("allocation"), "allocation failure control")
    require(tree(f.store) == before, "allocation failure changed storage")
    f = Fixture(h, "expiration").prepared(neighbor=False)
    for expected in range(1, 102):
        require(int(f.execute()["sessionId"]) == expected, "session high water mark")
    require(len(f.history()) == 100 and "expired history refused" in f.drive("expired"), "history expiration")
    require((f.store / "run-1").is_dir(), "compaction changed journal retention")


def main():
    require(len(sys.argv) == 4, "usage: journey.py RUN NOKO DRIVER")
    run, noko, driver = map(lambda value: Path(value).resolve(strict=True), sys.argv[1:])
    os.umask(0o077)
    require(run.is_dir() and not any(run.iterdir()) and stat.S_IMODE(run.stat().st_mode) == 0o700,
            "RUN must be an empty private directory")
    require(noko.is_file() and driver.is_file() and not driver.is_relative_to(run), "prepared binaries")
    h = Harness(run, noko, driver)
    try:
        operation_once(h)
        dismiss_unconfirmed(h)
        duplicate_and_quit(h)
        refusals_and_cuts(h)
    finally:
        h.evidence()


if __name__ == "__main__":
    main()
