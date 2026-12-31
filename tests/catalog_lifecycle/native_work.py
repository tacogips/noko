#!/usr/bin/env python3
"""Run the Local Work journey against a real hub, private SQLite store and offscreen Desk.

Usage: python3 -B tests/catalog_lifecycle/native_work.py CLI CLI_PROBE DRIVER EVIDENCE
DRIVER is built from tests/catalog_lifecycle/native_work with the existing
NOKO_CATALOG_DURABILITY_PROBE enabled. The flag provides interruption points
only. Every decision is a click on the rendered one-use owner prompt.
"""
from contextlib import ExitStack, contextmanager
from datetime import datetime
import fcntl
import hashlib
import json
import os
from pathlib import Path
import select
import shutil
import signal
import subprocess
import sys
import tempfile
import time

from check import Server, seeded

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "task_command"))
import process as work
import enforcement as policy
from native_repeat import independent_repeat


class Desk:
    def __init__(self, proc, log):
        self.proc = proc
        self.log = log
        self.transcript = bytearray()
        self.unread = bytearray()

    def send(self, line):
        self.proc.stdin.write(line.encode() + b"\n")
        self.proc.stdin.flush()

    def see(self, predicate, seconds=45):
        deadline = time.monotonic() + seconds
        while time.monotonic() < deadline:
            while b"\n" in self.unread:
                line, _, rest = self.unread.partition(b"\n")
                self.unread = bytearray(rest)
                if predicate(line):
                    return line.decode()
            if not select.select([self.proc.stdout], [], [], max(0, deadline - time.monotonic()))[0]:
                break
            more = os.read(self.proc.stdout.fileno(), 16384)
            if not more:
                break
            self.transcript.extend(more)
            self.unread.extend(more)
        raise AssertionError(f"Missing Desk event in {self.log}")

    def run(self, *commands):
        for command in commands:
            self.send(command)
            self.see(lambda line: line == f"ok {command}".encode())

    def capture_prompt(self):
        self.send("prompt")
        fields = self.see(lambda line: line.startswith(b"proposal ")).split()
        self.see(lambda line: line == b"ok prompt")
        return fields[1:]

    def finish(self, code=0, kill=False):
        if self.proc.poll() is None:
            if kill:
                self.proc.kill()
            else:
                self.send("quit")
        self.wait()
        assert self.proc.returncode == code, self.log
        if not kill:
            assert b"joined\n" in self.transcript, self.log

    def wait(self):
        if self.proc.stdin:
            self.proc.stdin.close()
            self.proc.stdin = None
        try:
            tail, _ = self.proc.communicate(timeout=24)
        except subprocess.TimeoutExpired:
            self.proc.kill()
            tail, _ = self.proc.communicate(timeout=10)
            self.transcript.extend(tail)
            raise
        else:
            self.transcript.extend(tail)
        finally:
            self.log.write_bytes(self.transcript + f"\nexit status: {self.proc.returncode}\n".encode())


class Cut:
    def __init__(self, point, stack):
        self.point = point
        self.event, self.control = None, None
        if not point:
            return
        self.event, write = os.pipe()
        read, self.control = os.pipe()
        for fd in (self.event, write, read, self.control):
            stack.callback(os.close, fd)
        self.inherited = tuple(fcntl.fcntl(fd, fcntl.F_DUPFD, 20) for fd in (write, read))
        for fd in self.inherited:
            stack.callback(os.close, fd)
            os.set_inheritable(fd, True)

    def descriptors(self):
        os.dup2(self.inherited[0], 3)
        os.dup2(self.inherited[1], 4)

    def wait(self):
        assert select.select([self.event], [], [], 15)[0], self.point
        assert os.read(self.event, 2) == b"D\n", self.point

    def release(self):
        os.write(self.control, b"R")


@contextmanager
def launch(driver, home, evidence, name, mode="normal", point=None):
    with ExitStack() as stack:
        cut = Cut(point, stack)
        options = {}
        env = dict(home.env, ASAN_OPTIONS="detect_stack_use_after_return=1")
        if point:
            env["NOKO_CATALOG_DURABILITY_TEST"] = point
            options = dict(close_fds=False, preexec_fn=cut.descriptors)
        proc = subprocess.Popen([driver, str(home.path.parent), mode], env=env,
                                stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, **options)
        desk = Desk(proc, evidence / f"{name}.log")
        try:
            if point:
                os.write(cut.control, b"NOKODUR1")
            desk.see(lambda line: line == b"ready", 15)
            yield desk, cut
        finally:
            if proc.poll() is None:
                proc.kill()
            if proc.stdout and not proc.stdout.closed:
                desk.wait()


def open_work(desk):
    desk.run("open", "wait open")


def entries(desk):
    return [line.decode().split()[1:] for line in desk.transcript.splitlines() if line.startswith(b"entry ")]


def count_sink(desk, marker=b"local-work-result task-1"):
    return desk.transcript.splitlines().count(marker)


def refusal_cases(driver, home, store, evidence):
    baseline = work.run_rows(store)
    with launch(driver, home, evidence, "denial-stale-and-timeout") as (desk, _):
        open_work(desk)
        desk.run("request")
        first = desk.capture_prompt()
        assert work.run_rows(store) == baseline, "the proposal granted a start"
        desk.run("cancel", "wait refused", "request")
        second = desk.capture_prompt()
        assert first[0] != second[0] and first[1] == second[1] and first[2] != second[2]
        desk.run("stale")
        assert work.run_rows(store) == baseline
        desk.run("wait refused", "absent allow")
        desk.finish()
        assert not entries(desk) and count_sink(desk) == 0
    assert work.run_rows(store) == baseline

    with launch(driver, home, evidence, "close-prompt") as (desk, _):
        open_work(desk)
        desk.run("request", "prompt", "back", "wait closed", "absent allow")
        open_work(desk)
        desk.run("request", "prompt")
        desk.finish()
        assert not entries(desk) and count_sink(desk) == 0
    assert work.run_rows(store) == baseline

    with launch(driver, home, evidence, "permission-loss") as (desk, _):
        open_work(desk)
        desk.run("request", "prompt")
        mode = store.path.stat().st_mode & 0o777
        try:
            store.path.chmod(0o666)
            desk.run("refresh", "wait disabled", "absent allow")
        finally:
            store.path.chmod(mode)
        desk.run("refresh")
        open_work(desk)
        desk.run("absent allow")
        desk.finish()
        assert not entries(desk) and count_sink(desk) == 0
    assert work.run_rows(store) == baseline

    with launch(driver, home, evidence, "manifest-drift") as (desk, _):
        open_work(desk)
        desk.run("request")
        desk.capture_prompt()
        original, = store.sql("SELECT definition_json FROM workflows WHERE id='custody'")
        changed = work.work_suspension_flow()
        changed["nodes"][-1]["config"]["payload"]["effect"] = 8
        store.sql("UPDATE workflows SET definition_json=? WHERE id='custody'", (work.compact(changed),))
        after_drift = work.run_rows(store)
        desk.run("allow", "wait refused")
        desk.finish()
        assert not entries(desk) and count_sink(desk) == 0
        assert work.run_rows(store) == after_drift
        store.sql("UPDATE workflows SET definition_json=? WHERE id='custody'", original)
    assert work.run_rows(store) == baseline

    foreign = work.Home(home.binary, work.BASE / "foreign")
    foreign_store = foreign.store()
    # A byte-for-byte copy has the evidence but a different file identity.
    shutil.copyfile(store.path, foreign_store.path)
    foreign_before = work.run_rows(foreign_store)
    with launch(driver, foreign, evidence, "foreign-store") as (desk, _):
        open_work(desk)
        desk.run("absent request")
        desk.finish()
        assert not entries(desk) and count_sink(desk) == 0
    assert work.run_rows(foreign_store) == foreign_before


def approval_race(driver, home, store, evidence, source):
    baseline = work.run_rows(store)
    saved_source = work.session_rows(store, source)
    with launch(driver, home, evidence, "winner", "held", "work-successor-transfer-before") as (first, cut):
        with launch(driver, home, evidence, "contender") as (second, _):
            for desk in (first, second):
                open_work(desk)
                desk.run("request")
            a, b = first.capture_prompt(), second.capture_prompt()
            assert a[1] == b[1] and a[2] != b[2]
            first.run("allow")
            cut.wait()
            second.run("allow")
            second.see(lambda line: line == b"writer-busy task-1", 10)
            assert work.run_rows(store) == baseline
            cut.release()
            entered = first.see(lambda line: line.startswith(b"entry next "), 10).split()
            assert entered[2] == a[2] and entered[-1] == "0"
            assert work.task_row(store) == ("running", 5, 3)
            second.run("wait refused")
            second.finish()
            assert not entries(second) and count_sink(second) == 0
            first.run("release", "wait complete")
            first.finish()
            assert len(entries(first)) == 1 and count_sink(first) == 1
    assert work.session_rows(store, source) == saved_source
    work.check_work_successor_settlement(store, source)


def work_journey(cli, driver, evidence):
    home, store = work.run_store("topics", cli, [work.work_suspension_flow()])
    fresh = work.run_rows(store)
    with launch(driver, home, evidence, "absent-owner", "disabled") as (desk, _):
        desk.run("wait disabled", "absent work")
        desk.finish()
    assert work.run_rows(store) == fresh

    with launch(driver, home, evidence, "interrupt-report", point="work-report-before") as (desk, cut):
        open_work(desk)
        desk.run("start")
        cut.wait()
        source, = store.sql("SELECT session_id FROM work_attempts")[0]
        work.check_signed_suspension(store, source, packet_expected=False)
        desk.finish(-signal.SIGKILL, kill=True)
        assert [row[0] for row in entries(desk)] == ["prefix", "ask"]
        assert count_sink(desk, b"local-work-waiting task-1") == 0

    with launch(driver, home, evidence, "recover-report") as (desk, _):
        open_work(desk)
        desk.run("recover", "wait waiting")
        desk.finish()
        assert not entries(desk) and count_sink(desk, b"local-work-waiting task-1") == 1
    work.check_signed_suspension(store, source)

    work.ok(home, ("answer", "task-1", "--question", "q", "--answer-json", "{}"),
            '{"state":"scheduled","taskId":"task-1"}\n')
    assert work.task_row(store) == ("scheduled", 4, 2)
    work.refused(home, store, ("run", "task-1"), "task reservation is pending")
    refusal_cases(driver, home, store, evidence)
    approval_race(driver, home, store, evidence, source)

    settled = work.run_rows(store)
    with launch(driver, home, evidence, "reopen-settled") as (desk, _):
        open_work(desk)
        desk.run("absent request", "absent start")
        desk.finish()
        assert not entries(desk) and count_sink(desk) == 0
    assert work.run_rows(store) == settled


def expired_executor(cli, driver, evidence):
    home, store = work.run_store("expired", cli, [work.work_suspension_flow()])
    with launch(driver, home, evidence, "expired-start") as (desk, _):
        open_work(desk)
        desk.run("start", "wait waiting")
        desk.finish()
    work.ok(home, ("answer", "task-1", "--question", "q", "--answer-json", "{}"),
            '{"state":"scheduled","taskId":"task-1"}\n')
    with launch(driver, home, evidence, "expired-held", point="work-successor-result") as (desk, cut):
        open_work(desk)
        desk.run("request", "prompt", "allow")
        _, _, _, session, _ = desk.see(lambda line: line.startswith(b"entry next ")).split()
        cut.wait()
        # Inject elapsed lease time while the actual executor still holds an
        # unreturned step. No fake stop, credential or successful result.
        store.sql("UPDATE work_leases SET expires_at='2000-01-01T00:00:00Z' WHERE session_id=?", (session,))
        before = work.run_rows(store)
        with launch(driver, home, evidence, "expired-other-owner") as (other, _):
            open_work(other)
            other.run("absent request", "absent start")
            other.finish()
            assert not entries(other) and count_sink(other) == 0
        code, out, err = home.run("reconcile", "--expired-leases")
        assert code == 1 and not out and "custody could not be verified" in err, (code, out, err)
        assert work.run_rows(store) == before
        cut.release()
        desk.run("wait refused")
        desk.finish()
        assert count_sink(desk) == 0
        assert work.session_rows(store, session)[1] == []
        assert work.run_rows(store) == before


def late_predecessor(cli, driver, evidence):
    home, store = work.run_store("late", cli, [work.work_suspension_flow()])
    fresh = work.run_rows(store)
    with launch(driver, home, evidence, "credentials", "credentials") as (desk, _):
        desk.see(lambda line: line == b"credentials refused")
        desk.wait()
        assert desk.proc.returncode == 0 and not entries(desk)
    assert work.run_rows(store) == fresh

    with launch(driver, home, evidence, "late-predecessor", "late-owner") as (host, _):
        source = host.see(lambda line: line.startswith(b"source ")).split()[1]
        work.check_signed_suspension(store, source)
        _, saved = work.session_rows(store, source)
        prefix = bytes(saved[0][2]).decode()
        work.ok(home, ("answer", "task-1", "--question", "q", "--answer-json", "{}"),
                '{"state":"scheduled","taskId":"task-1"}\n')
        store.sql("UPDATE work_leases SET expires_at='2000-01-01T00:00:00Z' WHERE session_id=?", (source,))
        with launch(driver, home, evidence, "late-successor", "held") as (desk, _):
            open_work(desk)
            desk.run("request", "prompt", "allow")
            desk.see(lambda line: line.startswith(b"entry next "))
            assert work.task_row(store) == ("running", 5, 3)
            in_flight = work.run_rows(store)
            host.send(prefix)
            host.see(lambda line: line == b"late predecessor refused")
            host.wait()
            assert host.proc.returncode == 0
            assert work.run_rows(store) == in_flight
            assert count_sink(host) == count_sink(desk) == 0
            desk.run("release", "wait complete")
            desk.finish()
            assert len(entries(desk)) == count_sink(desk) == 1
        work.check_work_successor_settlement(store, source)


def runtime_prefix(store, output):
    session, attempt = store.sql("SELECT session_id,attempt_id FROM work_attempts WHERE task_id='task-1'")[0]
    header, rows = work.session_rows(store, session)
    work.check_session_rows(header, rows, "running", [output])
    return session, attempt, header, rows


def gate_envelope(store, identifier, session, kind, payload, inline=False):
    envelope = {"kind": kind}
    if inline:
        envelope["payloadRef"] = {"kind": "inline", "inline": payload}
    else:
        envelope["payload"] = payload
    store.sql("INSERT INTO work_evidence VALUES(?,'task-1',?,?)", (identifier, session, work.compact(envelope)))


def input_rows(store):
    return store.sql("SELECT * FROM work_evidence WHERE id LIKE 'fixture-%' ORDER BY rowid")


def completion(gates, human, clause=True):
    return {"gates": [{"id": gate, "stepId": "review", "required": True} for gate in gates],
            "verification": [{"name": "unit", "command": "/synthetic/never-execute"}],
            "acceptance": [{"id": "reviewed", "statement": "Reviewed", "gateIds": gates}] if clause else [],
            "requiresHumanAccept": human}


def gate_projection(probe, evidence):
    """Consumer evidence only. The pipe fixture supplies independent ledger inputs."""
    for name, visits, state, human in (
        ("pass", [("g", "accepted")], "succeeded", False),
        ("wrapped-clause", [("g", "accepted")], "succeeded", False),
        ("consent", [("g", "accepted")], "needsDecision", True),
        ("absent", [], "needsDecision", False),
        ("output-only", [], "needsDecision", False),
        ("stale-execution", [("g", "accepted")], "needsDecision", False),
        ("ambiguous-execution", [("g", "accepted")], "needsDecision", False),
        ("bad-suffix", [("g", "accepted"), ("g", "wrong-execution")], "needsDecision", False),
        ("malformed", [("g", "accepted"), ("g", "malformed"), ("g", "accepted")], "needsDecision", False),
        ("positive-blockers", [("g", "blocked")], "needsDecision", False),
        ("cross-session", [("g", "accepted")], "needsDecision", False),
        ("false-clause", [("g", "accepted")], "needsDecision", False),
        ("failed-verification", [("g", "accepted")], "needsDecision", False),
        ("open-high", [("g", "accepted")], "needsDecision", False),
        ("two-gates", [("g", "accepted"), ("h", "accepted")], "succeeded", False),
        ("two-gates-consent", [("g", "accepted"), ("h", "accepted")], "needsDecision", True),
        ("second-rejects", [("g", "accepted"), ("h", "rejected")], "needsDecision", False),
        ("rejudgment", [("g", "rejected"), ("g", "accepted")], "succeeded", False),
        ("rejudgment-consent", [("g", "rejected"), ("g", "accepted")], "needsDecision", True),
        ("reverse-rejudgment", [("g", "accepted"), ("g", "rejected")], "needsDecision", False),
        ("visit-limit", [("g", "rejected"), ("g", "accepted")], "needsDecision", False),
    ):
        clause = name not in {"two-gates", "second-rejects", "stale-execution"}
        met = name not in {"absent", "false-clause"}
        output = {"loopGate": {"acceptance": {"met": met}}}
        if name == "output-only":
            output["loopGate"]["decision"] = "accepted"
        if name == "wrapped-clause":
            output = {"payload": output}
        tail = {"finished": True}
        plan = {}
        flow = work.chain("proof", work.compose("review", output), work.compose("tail", tail))
        outputs = [output, tail]
        if name == "stale-execution":
            # Advance flips the input after the first review. A bounded second
            # visit completes with a different execution ID and no new judgment.
            plan = {"input": {"next": False}}
            output = {"ready": False}
            tail = {"next": True}
            flow = work.chain("proof", work.compose("review", {"ready": "{{next}}"}), work.compose("tail", tail))
            flow["loops"] = [{"fromStepId": "tail", "toStepId": "review", "maxIterations": 2,
                              "until": {"variable": "ready", "equals": True}}]
            outputs = [output, tail, {"ready": True}, tail]
        contract = completion(["g", "h"] if any(gate == "h" for gate, _ in visits) else ["g"], human, clause)
        guard = {"onViolation": "warn"}
        if name == "visit-limit":
            guard["convergence"] = {"maxGateVisits": 1}
        home, store = work.run_store(f"gate-{name}", probe, [flow], plan=plan, completion=contract, guard=guard)
        if name == "cross-session":
            store.add(work.task("foreign-task"))
            store.attempt("foreign-task", session="foreign-session", name="foreign-attempt")
        with evidence.case(home, store):
            expected = []
            with work.held_work(probe, home.env, "work-second-result", ["task", *policy.RUN]) as (child, control):
                session, _, _, prefix = runtime_prefix(store, output)
                execution = json.loads(prefix[0][2])["executionId"]
                if name == "ambiguous-execution":
                    # A valid row digest and witness prove bytes, not unique
                    # execution identity. Duplicate the input at ordinal one.
                    _, digest, payload = prefix[0]
                    witness = hashlib.sha256(b"[" + payload + b"," + payload + b"]").hexdigest()
                    store.sql("INSERT INTO workflow_runtime_executions VALUES(?,1,?,?)", (session, session, digest))
                    store.sql("UPDATE workflow_runtime_snapshots SET header_json=json_set(header_json,"
                              "'$._rielaExecutionCount',2,'$._rielaExecutionWitness',?) WHERE session_id=?",
                              (witness, session))
                    outputs = [output, output, tail]
                    work.check_session(store, session, "running", outputs[:2])
                # Descending IDs deliberately disagree with insertion order.
                for ordinal, (gate_id, verdict) in enumerate(visits):
                    item = policy.gate(gate_id, execution, verdict)
                    compact = {key: item[key] for key in ("gateId", "stepId", "stepExecutionId", "decision")}
                    compact["blockingFindingCount"] = 0
                    if verdict == "blocked":
                        compact = policy.gate(gate_id, execution, "accepted", finding="blocking-1")
                        item = compact
                    if verdict == "wrong-execution":
                        compact.update(decision="accepted", stepExecutionId="unknown-execution")
                    if verdict == "malformed":
                        compact = {"gateId": gate_id}
                    gate_envelope(store, f"fixture-gate-{9 - ordinal}", "foreign-session" if name == "cross-session"
                                  else session, "gate", compact, inline=ordinal % 2 == 1)
                    expected.append(item)
                gate_envelope(store, "fixture-unit", session, "verification",
                              {"id": "unit", "outcome": "failed" if name == "failed-verification" else "passed"},
                              inline=True)
                if name == "open-high":
                    finding = {"fingerprint": "fixture", "gateId": "g", "severity": "high", "status": "open"}
                    store.sql("INSERT INTO work_findings VALUES('fixture-high','task-1',?,?)",
                              (session, work.compact(finding)))
                rows = input_rows(store)
                os.write(control, b"R")
                got = policy.assert_receipt(evidence.result(home, policy.RUN, work.finished(child)), "completed", state)
            if name in {"bad-suffix", "malformed", "cross-session", "ambiguous-execution"}:
                expected = []
            outcome = policy.released(store, got, "completed", state)
            assert outcome["gateResults"] == expected, (name, outcome)
            settled = work.decision_snapshot(store)
            for _ in range(2):
                header, reopened = work.session_rows(store, session)
                work.check_session_rows(header, reopened, "completed", outputs)
                assert reopened[:1] == prefix and input_rows(store) == rows
                if name == "stale-execution":
                    assert json.loads(reopened[2][2])["executionId"] != execution
                assert work.decision_snapshot(store) == settled
            if name == "visit-limit":
                assert guard_rows(store) == [("guardViolation", "gateVisits", "g", 0, 2)]
            if human:
                assert evidence.command(home, policy.ACCEPT) == (0, policy.SUCCESS % "accept", "")
                assert work.task_row(store) == ("succeeded", 4, 2)
                application, = store.sql("SELECT payload_json FROM work_decision_applications")
                assert json.loads(application[0]) == {
                    "attemptId": got["attemptId"], "taskId": "task-1", "fromVersion": 3, "toVersion": 4}
                policy.unchanged(evidence, home, store, policy.ACCEPT, "task does not need a decision")
                assert input_rows(store) == rows and work.session_rows(store, session) == (header, reopened)
            elif state == "needsDecision":
                policy.unchanged(evidence, home, store, policy.ACCEPT, "completion is not satisfied")
            else:
                assert not store.sql("SELECT * FROM work_decision_applications")


def guard_rows(store):
    return store.sql("SELECT json_extract(payload_json,'$.kind'),"
                     "COALESCE(json_extract(payload_json,'$.code'),json_extract(payload_json,'$.fact')),"
                     "json_extract(payload_json,'$.gateId'),json_extract(payload_json,'$.ordinal'),"
                     "json_extract(payload_json,'$.progressOrdinal') FROM work_evidence "
                     "WHERE json_extract(payload_json,'$.kind') IN ('guardViolation','guardEvidenceUnavailable') "
                     "ORDER BY rowid")


def verify_stop(store, attempt, session, needed):
    rows = store.sql("SELECT id,task_id,session_id,payload_json FROM work_decisions "
                     "WHERE json_extract(payload_json,'$.kind.kind')='stop'")
    if not needed:
        assert rows == [], rows
        return
    identifier, task, bound_session, raw = rows[0]
    assert len(rows) == 1 and (identifier, task, bound_session) == (f"decision-report-{attempt}", "task-1", session)
    value = json.loads(raw)
    datetime.fromisoformat(value.pop("created_at"))
    cause = store.sql("SELECT id FROM work_evidence WHERE json_extract(payload_json,'$.kind')='guardViolation' "
                      "ORDER BY rowid")
    assert cause and cause == [(f"evidence-guard-{attempt}-{i}",) for i in range(len(cause))]
    assert value == dict(id=identifier, task_id=task, attempt_id=attempt, producer="system",
                         kind={"kind": "stop", "violation": "terminal guard violation"},
                         reason="terminal guard violation", caused_by=[row[0] for row in cause])


def wait_until(child, deadline):
    assert deadline <= time.monotonic() + 12, "unbounded barrier hold"
    while time.monotonic() < deadline:
        assert child.poll() is None, "worker exited at the result barrier"
        time.sleep(min(0.02, max(0, deadline - time.monotonic())))


def guard_receipts(probe, evidence):
    prefix_output, tail = {"from": "prefix"}, {"from": "late"}
    lease = {"ttlMs": 60000, "heartbeatMs": 100}
    stall_ms = 900
    wall_ms = 2500
    for name, action, escalation, kind, state, failure, stop in (
        ("wall", "fail", True, "wallClockBudget", "failed", "budgetExceeded", True),
        ("wall-warn", "warn", False, "wallClockBudget", "failed", "budgetExceeded", True),
        ("wall-ask", "askDirector", True, "wallClockBudget", "failed", "budgetExceeded", True),
        ("wall-over-stall", "askDirector", False, "wallClockBudget", "failed", "budgetExceeded", True),
        ("stall-fail", "fail", True, "inactivity", "failed", "stalled", True),
        ("stall-fail-no-escalation", "fail", False, "inactivity", "failed", "stalled", True),
        ("stall-ask", "askDirector", True, "inactivity", "needsDecision", "stalled", False),
        ("stall-ask-no-escalation", "askDirector", False, "inactivity", "needsDecision", "stalled", False),
        ("stall-warn", "warn", True, "inactivity", "needsDecision", None, False),
        ("unmonitored", "fail", True, None, "succeeded", None, False),
        ("report-only", "warn", True, "proposalBudget", "failed", None, True),
    ):
        guard = {"onViolation": action, "lease": lease}
        if kind == "wallClockBudget":
            guard["budget"] = {"maxWallClockMs": wall_ms}
        if name == "report-only":
            guard["budget"] = {"maxProposals": 1}
        elif kind != "wallClockBudget" or name == "wall-over-stall":
            guard["inactivity"] = {"stallTimeoutMs": stall_ms, "monitorIntervalMs": 10,
                                   "heartbeatBackends": ["fixture-unmonitored" if kind is None else "local"]}
        rules = work.director()
        rules.update(agentWorkflow={"name": "ungranted"})
        rules["humanEscalation"]["escalateOnGuardViolation"] = escalation
        home, store = work.run_store(f"guard-{name}", probe, [
            work.chain("a", work.compose("prefix", prefix_output), work.compose("late", tail)),
            work.chain("ungranted", work.compose("director-entry", {"director": True})),
        ], guard=guard, director=rules)
        with evidence.case(home, store):
            with work.held_work(probe, home.env, "work-second-result", ["task", *policy.RUN]) as (child, control):
                held_at = time.monotonic()
                session, attempt, header, prefix = runtime_prefix(store, prefix_output)
                if kind == "wallClockBudget":
                    created = datetime.fromisoformat(header["createdAt"]).timestamp()
                    deadline = created + wall_ms / 1000
                    assert deadline > time.time(), "prefix must be observed before wall deadline"
                    wait_until(child, time.monotonic() + deadline - time.time() + 0.03)
                elif name == "report-only":
                    # Task-scoped proposal visible at report. Live accounting
                    # sees this attempt's session decisions and its pinned prior usage.
                    policy.proposal(store, None, attempt)
                else:
                    wait_until(child, held_at + (stall_ms + 40) / 1000)
                expires, active, credential = store.sql("SELECT expires_at,state,credential_digest FROM work_leases")[0]
                assert datetime.fromisoformat(expires).timestamp() > time.time() + 15
                assert active == "active" and credential
                os.write(control, b"R")
                status = "failed" if failure else "completed"
                got = policy.assert_receipt(evidence.result(home, policy.RUN, work.finished(child)),
                                            status, state, code=int(bool(failure)))
            outcome = policy.released(store, got, status, state)
            assert outcome["sessionStatus"] == status and outcome["failureKind"] == failure
            assert outcome["gateResults"] == []
            saved = work.decision_snapshot(store)
            for _ in range(2):
                header, rows = work.session_rows(store, session)
                work.check_session_rows(header, rows, status, [prefix_output] if failure else [prefix_output, tail])
                assert header["failureKind"] == failure and rows[:1] == prefix
                assert [cost["stepExecutionId"] for cost in outcome["costs"]] == [
                    json.loads(bytes(payload))["executionId"] for _, _, payload in rows]
                assert work.decision_snapshot(store) == saved
            progress = 2 if name == "report-only" else 1
            expected = [("guardViolation", kind, None, 0, progress)] if kind else []
            if name == "wall-over-stall":
                expected.append(("guardViolation", "inactivity", None, 1, progress))
            assert guard_rows(store) == expected
            verify_stop(store, attempt, session, stop)
            assert not store.sql("SELECT * FROM work_decision_applications")
            assert not store.sql("SELECT * FROM work_pending_reservations")
            assert not store.sql("SELECT * FROM work_handovers")
            assert store.sql("SELECT session_id FROM workflow_runtime_snapshots") == [(session,)]
            assert not store.sql("SELECT id FROM work_evidence WHERE json_extract(payload_json,'$.kind')='ownerLoss'")
            if state == "needsDecision":
                policy.unchanged(evidence, home, store, policy.ACCEPT, "completion is not satisfied")
            policy.unchanged(evidence, home, store, policy.RUN, "task is not runnable")


def guarded_custody(probe, evidence):
    output = {"from": "prefix"}
    flow = work.chain("a", work.compose("prefix", output), work.compose("late", {"from": "late"}))
    for mode in ("cancel", "expired", "killed", "guard-evidence", "outcome"):
        home, store = work.run_store(f"guard-cut-{mode}", probe, [flow], guard={
            "onViolation": "fail", "lease": {"ttlMs": 60000, "heartbeatMs": 100},
            "inactivity": {"stallTimeoutMs": 900, "monitorIntervalMs": 10, "heartbeatBackends": ["local"]},
        })
        with evidence.case(home, store):
            with work.held_work(probe, home.env, "work-second-result", ["task", *policy.RUN]) as (child, control):
                start = time.monotonic()
                session, _, _, prefix = runtime_prefix(store, output)
                before = work.decision_snapshot(store)
                if mode == "cancel":
                    args = ("decide", "task-1", "--cancel", "--expected-version", "2")
                    assert evidence.command(home, args) == (0, policy.SUCCESS % "cancel", "")
                elif mode == "expired":
                    store.sql("UPDATE work_leases SET expires_at='2000-01-01T00:00:00Z'")
                    policy.unchanged(evidence, home, store, ("reconcile", "--expired-leases"),
                                     "task run custody could not be verified")
                elif mode in {"guard-evidence", "outcome"}:
                    kind = "guardViolation" if mode == "guard-evidence" else "sessionOutcome"
                    store.sql("CREATE TRIGGER reject_guard BEFORE INSERT ON work_evidence "
                              f"WHEN json_extract(NEW.payload_json,'$.kind')='{kind}' "
                              "BEGIN SELECT RAISE(ABORT,'fixture rollback'); END")
                if mode == "killed":
                    child.kill()
                else:
                    wait_until(child, start + 0.94)
                    os.write(control, b"R")
                result = evidence.result(home, policy.RUN, work.finished(child))
                expected = {
                    "cancel": (1, "", "task run cancelled\n"),
                    "expired": (1, "", "task lease lost\n"),
                    "killed": (-signal.SIGKILL, "", ""),
                    "guard-evidence": (1, "", "report failed\n"),
                    "outcome": (1, "", "report failed\n"),
                }
                assert result == expected[mode], (mode, result)
            after = work.decision_snapshot(store)
            assert guard_rows(store) == []
            for table in ("workflow_runtime_executions", "workflow_runtime_payloads", "work_decisions",
                          "work_decision_applications", "work_findings", "work_pending_reservations", "work_handovers"):
                assert before[table] == after[table], (mode, table)
            assert work.session_rows(store, session)[1] == prefix
            if mode == "cancel":
                assert work.task_row(store) == ("cancelled", 3, 2)
                work.check_abandoned(store, "released")
                assert store.sql("SELECT pending,pending_handover FROM work_cancellations") == [(0, 0)]
                continue
            assert work.task_row(store) == ("running", 2, 1)
            assert not store.sql("SELECT id FROM work_evidence WHERE json_extract(payload_json,'$.kind')='sessionOutcome'")
            if mode in {"guard-evidence", "outcome"}:
                assert store.sql("SELECT json_extract(payload_json,'$.registration') FROM work_evidence "
                                 "WHERE json_extract(payload_json,'$.kind')='workflow'") == [("stopped",)]
                store.sql("DROP TRIGGER reject_guard")
            store.sql("UPDATE work_leases SET expires_at='2000-01-01T00:00:00Z'")
            scan = ("reconcile", "--expired-leases")
            expected_ids = (0, work.compact([session]) + "\n", "")
            before_scan = work.decision_snapshot(store)
            assert evidence.command(home, (*scan, "--dry-run")) == expected_ids
            assert work.decision_snapshot(store) == before_scan
            assert evidence.command(home, scan) == expected_ids
            fenced = work.check_session(store, session, "failed", [output])
            assert fenced["failureKind"] == {"unknown": "leaseLost"}
            assert work.task_row(store) == ("running", 3, 2)
            assert store.sql("SELECT state,credential_digest FROM work_leases") == [("fenced", None)]
            assert store.sql("SELECT phase FROM workflow_session_claims") == [("released",)]
            committed = work.decision_snapshot(store)
            assert evidence.command(home, scan) == (0, "[]\n", "")
            assert work.decision_snapshot(store) == committed
            policy.unchanged(evidence, home, store, policy.RUN, "task is not runnable")


def guarded_topics(cli, driver, evidence):
    flow = work.chain("a", work.compose("one", {"value": 1}))
    for name, guard, expected in (
        ("clear", {"budget": {"maxAttempts": 1}, "onViolation": "fail"}, "succeeded"),
        ("convergence", {"budget": {"maxAttempts": 3}, "convergence": {"maxGateVisits": 2},
                         "onViolation": "fail"}, "needsDecision"),
        ("exhausted", {"budget": {"maxAttempts": 0}, "onViolation": "fail"}, None),
    ):
        home, store = work.run_store(f"desk-{name}", cli, [flow], guard=guard)
        foreground, other = work.run_store(f"foreground-{name}", cli, [flow], guard=guard)
        with evidence.case(foreground, other), evidence.case(home, store):
            if expected is None:
                policy.unchanged(evidence, foreground, other, policy.RUN, "task guard exhausted")
            else:
                got = policy.assert_receipt(evidence.command(foreground, policy.RUN), "completed", expected)
                policy.released(other, got, "completed", expected)
            before = work.decision_snapshot(store)
            with launch(driver, home, evidence.root, home.path.name) as (desk, _):
                open_work(desk)
                if expected is None:
                    desk.run("absent start")
                else:
                    desk.run("start", "wait complete")
                desk.finish()
                assert [row[0] for row in entries(desk)] == (["one"] if expected else [])
                assert count_sink(desk) == int(expected is not None)
            if expected is None:
                assert work.decision_snapshot(store) == before
                continue
            assert work.task_row(store) == work.task_row(other)
            session, attempt = store.sql("SELECT session_id,attempt_id FROM work_attempts")[0]
            policy.released(store, {"attemptId": attempt, "sessionId": session}, "completed", expected)
            work.check_session(store, session, "completed", [{"value": 1}])
            assert guard_rows(store) == guard_rows(other)


def guarded_clicks(cli, driver, evidence):
    flow = work.chain("a", work.compose("one", {"value": 1}), work.compose("next", {"late": True}))
    guard = {"onViolation": "fail", "budget": {"maxAttempts": 1}}
    for mode in ("policy-drift", "selection-loss", "cancel"):
        home, store = work.run_store(f"desk-{mode}", cli, [flow], guard=guard)
        with evidence.case(home, store):
            with launch(driver, home, evidence.root, home.path.name, "held" if mode == "cancel" else "normal") as (desk, _):
                open_work(desk)
                if mode == "cancel":
                    desk.run("start")
                    desk.see(lambda line: line.startswith(b"entry next "))
                    session, _, _, prefix = runtime_prefix(store, {"value": 1})
                    args = ("decide", "task-1", "--cancel", "--expected-version", "2")
                    assert evidence.command(home, args) == (0, policy.SUCCESS % "cancel", "")
                    desk.run("release", "wait refused")
                    desk.finish()
                    assert work.task_row(store) == ("cancelled", 3, 2)
                    assert [row[0] for row in entries(desk)] == ["one", "next"]
                    assert work.session_rows(store, session)[1] == prefix
                    assert count_sink(desk) == 1
                    work.check_abandoned(store, "released")
                    continue
                desk.run("capture start")
                if mode == "policy-drift":
                    policy.set_policy(store, **{"guard.budget.maxAttempts": 0})
                else:
                    desk.run("back", "wait closed")
                before = work.decision_snapshot(store)
                if mode == "policy-drift":
                    desk.run("refresh", "wait open", "absent start")
                desk.run("post start")
                desk.finish()
                assert not entries(desk) and count_sink(desk) == 0
                assert work.decision_snapshot(store) == before


def main():
    cli, probe, driver, evidence = [Path(x).resolve() for x in sys.argv[1:]]
    evidence.mkdir(mode=0o700, exist_ok=False)
    with tempfile.TemporaryDirectory(prefix="noko-native-work-", dir=os.environ["TMPDIR"]) as scratch:
        work.BASE = Path(scratch).resolve()
        policy_evidence = policy.Evidence(evidence / "task-enforcement")
        gate_projection(probe, policy_evidence)
        guard_receipts(probe, policy_evidence)
        guarded_custody(probe, policy_evidence)
        guarded_topics(cli, driver, policy_evidence)
        guarded_clicks(cli, driver, policy_evidence)
        work_journey(cli, driver, evidence)
        expired_executor(cli, driver, evidence)
        late_predecessor(cli, driver, evidence)
        independent_repeat(cli, probe, driver, evidence, Server=Server, seeded=seeded,
                           launch=launch, open_work=open_work, entries=entries)
    print(f"Native Work journey passed. Logs: {evidence}")


if __name__ == "__main__":
    main()
