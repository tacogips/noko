#!/usr/bin/env python3
"""Exercise admission and report policy through the native task command.

Usage: python3 -B tests/task_command/enforcement.py CLI EVIDENCE
The catalog lifecycle consumer also uses the evidence and receipt helpers.
"""
from contextlib import ExitStack, contextmanager
import hashlib
import json
from pathlib import Path
import subprocess
import sys

import process as work

RUN = ("run", "task-1")
RERUN = ("decide", "task-1", "--rerun", "--expected-version", "3")
ACCEPT = ("decide", "task-1", "--accept", "--expected-version", "3")
SUCCESS = '{"decision":"%s","taskId":"task-1"}\n'


class Evidence:
    def __init__(self, root):
        self.root = root.resolve()
        self.root.mkdir(mode=0o700)
        repo = Path(__file__).resolve().parents[2]
        self.commit = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=repo, text=True).strip()

    def write(self, name, event, **data):
        log = self.root / f"{name}.jsonl"
        with log.open("a", encoding="utf-8") as stream:
            json.dump(dict(commit=self.commit, event=event, log=str(log), **data), stream,
                      ensure_ascii=False, default=lambda value: {"bytesHex": value.hex()})
            stream.write("\n")

    @contextmanager
    def case(self, home, store):
        name = home.path.name
        home.env.update(TMP=str(home.path), TEMP=str(home.path))
        before = work.decision_snapshot(store)
        complete = False
        try:
            self.write(name, "before", rows=before)
            yield
            complete = True
        finally:
            after = work.decision_snapshot(store)
            self.write(name, "end", exitStatus=0 if complete else 1, cleanup="child scopes exited",
                       rows={table: rows for table, rows in after.items() if rows != before.get(table)})

    def result(self, home, args, result):
        code, out, err = result
        self.write(home.path.name, "command", argv=["noko", "task", *args], exitStatus=code,
                   stdout=out, stderr=err)
        return result

    def command(self, home, args):
        return self.result(home, args, home.run(*args))


def assert_receipt(result, status, state, code=0):
    actual, out, err = result
    work.need(actual == code and not err and out.endswith("\n") and out.count("\n") == 1, result)
    value = json.loads(out)
    fields = ["taskId", "attemptId", "sessionId", "status", "taskState"]
    work.need(list(value) == fields and value["attemptId"] and value["sessionId"], value)
    work.need(value == dict(taskId="task-1", attemptId=value["attemptId"], sessionId=value["sessionId"],
                            status=status, taskState=state), value)
    return value


def unchanged(evidence, home, store, args, reason):
    before = work.decision_snapshot(store)
    work.need(evidence.command(home, args) == (1, "", reason + "\n"), reason)
    work.need(work.decision_snapshot(store) == before, f"{args} changed durable rows")


def rerun(evidence, home, store):
    work.need(evidence.command(home, RERUN) == (0, SUCCESS % "rerun", ""), "human full rerun")
    work.need(work.task_row(store) == ("scheduled", 4, 2), "rerun counters")


def set_policy(store, **fields):
    for field, value in fields.items():
        store.sql("UPDATE work_tasks SET payload_json=json_set(payload_json,?,json(?)) WHERE id='task-1'",
                  ("$." + field, work.compact(value)))


def attempt_limits(cli, evidence):
    for limit, human in ((1, False), (1, True), (2, True)):
        guard = {"budget": {"maxAttempts": limit}, "onViolation": "fail"}
        home, store = work.run_store(f"attempts-{limit}-human-{human}", cli, [work.chain("a", work.ECHO)],
                                     plan=work.SEEDED, guard=guard)
        set_policy(store, **{"completion.requiresHumanAccept": human})
        with evidence.case(home, store):
            payload, = store.sql("SELECT payload_json FROM work_tasks")[0]
            before = work.decision_snapshot(store)
            files = home.files()
            code, out, err = evidence.command(home, ("list", "--output", "json"))
            work.need(code == 0 and not err and json.loads(out)["tasks"] == [json.loads(payload)], out)
            work.need(evidence.command(home, ("show", "task-1")) == (0, payload + "\n", ""), "show bytes")
            typed = json.loads(payload)
            typed["plan"]["workflow"].pop("input")
            typed["guard"]["budget"].update(maxTotalTokens=None, maxWallClockMs=None, maxProposals=None)
            work.need(evidence.command(home, (*RUN, "--dry-run")) == (0, work.compact(typed) + "\n", ""),
                      "typed preview bytes")
            work.need(work.decision_snapshot(store) == before and home.files() == files, "preview wrote")
            state = "needsDecision" if human else "succeeded"
            first = assert_receipt(evidence.command(home, RUN), "completed", state)
            session = first["sessionId"]
            work.check_session(store, session, "completed", [work.ECHO_OUTPUT])
            released(store, first, "completed", state)
            if not human:
                code, guide, err = evidence.command(home, ("--skill",))
                work.need(code == 0 and not err and all(word in guide for word in (
                    "maxAttempts", "maxGateVisits", "task guard evidence unavailable", "taskState",
                    "task reconcile --expired-leases --dry-run")), "embedded task guide")
                continue
            rerun(evidence, home, store)
            if limit == 1:
                unchanged(evidence, home, store, RUN, "task guard exhausted")
                work.need(work.task_row(store) == ("scheduled", 4, 2), "denied rerun counters")
            else:
                race_last_slot(cli, evidence, home, store, session)


def race_last_slot(cli, evidence, home, store, old_session):
    def reap(child):
        if child.poll() is None:
            child.kill()
        child.communicate(timeout=20)

    with ExitStack() as children:
        runs = []
        for _ in range(2):
            child = subprocess.Popen([str(cli), "task", *RUN], env=home.env, stdin=subprocess.DEVNULL,
                                     stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            children.callback(reap, child)
            runs.append(child)
        results = [evidence.result(home, RUN, work.finished(child)) for child in runs]
    work.need(sorted(code for code, _, _ in results) == [0, 1], results)
    first, second = sorted(results)
    work.need(first[1] and second[1] == "" and second[2] in {
        "task guard exhausted\n", "task is not runnable\n", "task version conflict\n",
        "task attempt is still active\n", "work store owner is busy\n"}, results)
    session = assert_receipt(first, "completed", "needsDecision")["sessionId"]
    work.need(session != old_session and work.task_row(store) == ("needsDecision", 6, 4), results)
    work.check_session(store, session, "completed", [work.ECHO_OUTPUT])
    work.need(store.sql("SELECT generation,state,launch_phase FROM work_attempts ORDER BY generation")
              == [(1, "reconciled", "settled"), (2, "reconciled", "settled")], "exact retry generations")
    work.need(store.sql("SELECT count(*) FROM workflow_runtime_executions") == [(2,)], "one retry output")


def released(store, receipt, status, state):
    attempt = work.run_attempt(store, "reconciled", "settled", 2, task_id="task-1")
    session = attempt["sessionId"]
    work.need((attempt["id"], session) == (receipt["attemptId"], receipt["sessionId"]), "receipt identity")
    work.need(work.task_row(store) == (state, 3, 2), "settled task")
    work.need(store.sql("SELECT session_id,fence,state,credential_digest FROM work_leases")
              == [(session, 1, "released", None)], "released lease")
    work.need(store.sql("SELECT session_id,phase FROM workflow_session_claims") == [(session, "released")],
              "released claim")
    work.need(store.sql("SELECT session_id,json_extract(payload_json,'$.registration') FROM work_evidence "
                        "WHERE json_extract(payload_json,'$.kind')='workflow'") == [(session, "settled")],
              "settled registration")
    work.need(store.sql("SELECT session_id,json_extract(payload_json,'$.attemptId'),"
                        "json_extract(payload_json,'$.sessionStatus') FROM work_evidence "
                        "WHERE json_extract(payload_json,'$.kind')='sessionOutcome'")
              == [(session, attempt["id"], status)], "exactly one outcome")
    return attempt["outcome"]


def gate(gate_id="g", execution="prior-execution", verdict="accepted", finding=None):
    return dict(gateId=gate_id, stepId="review", stepExecutionId=execution, decision=verdict,
                severityCounts=dict(high=int(finding is not None), medium=0, low=0, informational=0),
                blockingFindings=[] if finding is None else [dict(id=finding, severity="high", message="fix")],
                evidenceRefs=[], residualRisks=[], diagnostics=[])


def seed_history(store, outcome):
    # Supply only a predecessor. The production human command authorizes generation two.
    store.sql("UPDATE work_tasks SET state='needsDecision',version=3,fence=2,payload_json="
              "json_set(payload_json,'$.state','needsDecision','$.version',3,'$.fence',2)")
    store.attempt("task-1")
    if outcome is None:
        store.sql("UPDATE work_attempts SET payload_json=json_remove(payload_json,'$.outcome')")
    else:
        store.sql("UPDATE work_attempts SET payload_json=json_set(payload_json,'$.outcome',json(?))",
                  (work.compact(outcome),))


def check_candidate(evidence, home, store, reason):
    # A real first run allocates its own session ID. Compare every recorded
    # execution, including its ordinal, root and digest, across the refusal.
    execution_rows = ("SELECT session_id, ordinal, root_session_id, payload_sha256 "
                      "FROM workflow_runtime_executions ORDER BY session_id, ordinal")
    before = store.sql(execution_rows)
    rerun(evidence, home, store)
    if reason:
        unchanged(evidence, home, store, RUN, f"task guard {reason}")
        work.need(work.task_row(store) == ("scheduled", 4, 2), "unchanged scheduled counters")
        work.need(store.sql("SELECT count(*) FROM work_attempts") == [(1,)], "refusal inserted an attempt")
        work.need(store.sql(execution_rows) == before, "refusal changed recorded executions")
    else:
        result = evidence.command(home, RUN)
        got = assert_receipt(result, "completed", "succeeded")
        work.need(work.task_row(store) == ("succeeded", 6, 4), "rerun settlement counters")
        work.check_session(store, got["sessionId"], "completed", [work.ECHO_OUTPUT])
        work.need(store.sql("SELECT generation,state FROM work_attempts ORDER BY generation")
                  == [(1, "reconciled"), (2, "reconciled")], "one admitted rerun")


def convergence(cli, evidence):
    a = gate(verdict="rejected", finding="A")
    b = gate(verdict="rejected", finding="B")
    passed = gate()
    for budget in (False, True):
        guard = {"onViolation": "fail", "convergence": {"maxGateVisits": 2}}
        if budget:
            guard["budget"] = {"maxAttempts": 3}
        home, store = work.run_store(f"empty-first-{budget}", cli, [work.chain("a", work.ECHO)],
                                     plan=work.SEEDED, guard=guard)
        with evidence.case(home, store):
            got = assert_receipt(evidence.command(home, RUN), "completed", "needsDecision")
            released(store, got, "completed", "needsDecision")
            work.check_session(store, got["sessionId"], "completed", [work.ECHO_OUTPUT])
            work.need(store.sql("SELECT json_extract(payload_json,'$.fact') FROM work_evidence "
                                "WHERE json_extract(payload_json,'$.kind')='guardEvidenceUnavailable'")
                      == [("convergence",)], "empty report history must be unknown")
            check_candidate(evidence, home, store, "evidence unavailable")

        for name, limits, results, reason in (
            ("visits-zero", {"maxGateVisits": 0}, [passed], "exhausted"),
            ("visits-equal", {"maxGateVisits": 1}, [passed], None),
            ("visits-over", {"maxGateVisits": 1}, [passed, passed], "exhausted"),
            ("rounds-equal", {"maxRepeatedFindingRounds": 2}, [a, a], "exhausted"),
            ("rounds-change", {"maxRepeatedFindingRounds": 2}, [a, b], None),
            ("rounds-reset", {"maxRepeatedFindingRounds": 2}, [a, passed, a], None),
            ("rounds-other-gate", {"maxRepeatedFindingRounds": 2}, [a, dict(a, gateId="other")], None),
            ("missing", {"maxGateVisits": 1}, None, "evidence unavailable"),
            ("empty", {"maxGateVisits": 1}, [], "evidence unavailable"),
            ("malformed", {"maxGateVisits": 1}, [passed, {}], "evidence unavailable"),
        ):
            guard["convergence"] = limits
            home, store = work.run_store(f"{name}-budget-{budget}", cli, [work.chain("a", work.ECHO)],
                                         plan=work.SEEDED, guard=guard)
            seed_history(store, None if results is None else
                         dict(sessionStatus="completed", gateResults=results, costs=[]))
            with evidence.case(home, store):
                check_candidate(evidence, home, store, reason)


def proposal(store, session, attempt, identifier="proposal", valid=True):
    kind = {"kind": "proposeWorkflowChange"}
    if valid:
        kind["proposal"] = {}
    payload = dict(id=identifier, task_id="task-1", attempt_id=attempt, producer="human",
                   kind=kind, reason="fixture", caused_by=[], created_at=work.STAMP)
    store.sql("INSERT INTO work_decisions VALUES(?,'task-1',?,?)", (identifier, session, work.compact(payload)))


def budget_inputs(cli, evidence):
    fields = ("maxAttempts", "maxTotalTokens", "maxWallClockMs", "maxProposals")
    matrix = [(f"zero-{field}", {"budget": {field: 0}}, "exhausted") for field in fields]
    matrix += [(f"overflow-{field}", {"budget": {field: 2**64}}, "unsupported") for field in fields]
    matrix += [
        ("empty-budget", {"budget": {}}, "unsupported"),
        ("unknown-budget", {"budget": {"maxTokens": 1}}, "unsupported"),
        ("wall-overflow", {"budget": {"maxWallClockMs": 2**63 // 10**6 + 1}}, "unsupported"),
        ("empty-convergence", {"convergence": {}}, "unsupported"),
        ("visit-overflow", {"convergence": {"maxGateVisits": 2**64}}, "unsupported"),
        ("round-overflow", {"convergence": {"maxRepeatedFindingRounds": 2**64}}, "unsupported"),
        ("invalid-monitor", {"inactivity": {"stallTimeoutMs": 5, "monitorIntervalMs": 6,
                                            "heartbeatBackends": ["local"]}}, "unsupported"),
    ]
    for name, guard, refusal in matrix:
        home, store = work.run_store(name, cli, [work.chain("a", work.ECHO)], plan=work.SEEDED,
                                     guard=dict(guard, onViolation="warn"))
        with evidence.case(home, store):
            reason = "unsupported task guard" if refusal == "unsupported" else "task guard exhausted"
            unchanged(evidence, home, store, RUN, reason)
            work.need(not store.sql("SELECT * FROM work_attempts"), name)

    for name, costs, reason in (
        ("tokens-below", [(99, "e"), (9, "e")], None),
        ("tokens-equal", [(10, "e")], "exhausted"),
        ("tokens-over", [(11, "e")], "exhausted"),
        ("tokens-saturate", [(2**64 - 1, "e"), (1, "f")], "exhausted"),
        ("tokens-invalid", [(-1, "e")], "evidence unavailable"),
        ("tokens-missing", [(None, "e")], "evidence unavailable"),
    ):
        home, store = work.run_store(name, cli, [work.chain("a", work.ECHO)], plan=work.SEEDED,
                                     guard={"onViolation": "fail", "budget": {"maxTotalTokens": 10}})
        seed_history(store, dict(sessionStatus="suspended", gateResults=[], costs=[
            dict(stepExecutionId=ident, totalTokens=count) for count, ident in costs]))
        with evidence.case(home, store):
            check_candidate(evidence, home, store, reason)

    for count, valid, reason in ((0, True, None), (1, True, "exhausted"), (2, True, "exhausted"),
                                 (1, False, "evidence unavailable")):
        home, store = work.run_store(f"proposals-{count}-{valid}", cli, [work.chain("a", work.ECHO)],
                                     plan=work.SEEDED, guard={"onViolation": "fail", "budget": {"maxProposals": 1}})
        seed_history(store, dict(sessionStatus="completed", gateResults=[], costs=[]))
        for i in range(count):
            proposal(store, "session-1", "attempt-1", f"proposal-{i}", valid)
        with evidence.case(home, store):
            check_candidate(evidence, home, store, reason)


def rerun_authority(cli, evidence):
    home, store = work.run_store("rerun-authority", cli, [work.chain("a", work.ECHO)], plan=work.SEEDED,
                                 guard={"budget": {"maxAttempts": 2}, "onViolation": "fail"})
    set_policy(store, **{"completion.requiresHumanAccept": True})
    with evidence.case(home, store):
        first = assert_receipt(evidence.command(home, RUN), "completed", "needsDecision")
        released(store, first, "completed", "needsDecision")
        unchanged(evidence, home, store, (*RERUN[:-1], "2"), "task version conflict")
        rerun(evidence, home, store)
        identifier, original = store.sql("SELECT id,payload_json FROM work_decisions "
                                         "WHERE json_extract(payload_json,'$.producer')='human'")[0]
        changed = dict(json.loads(original), producer="agentDirector")
        store.sql("UPDATE work_decisions SET payload_json=? WHERE id=?", (work.compact(changed), identifier))
        unchanged(evidence, home, store, RUN, "a prior attempt requires a full rerun decision")
        store.sql("UPDATE work_decisions SET payload_json=? WHERE id=?", (original, identifier))
        second = assert_receipt(evidence.command(home, RUN), "completed", "needsDecision")
        work.need(first["sessionId"] != second["sessionId"], "rerun reused a session")
        work.check_session(store, second["sessionId"], "completed", [work.ECHO_OUTPUT])
        work.need(work.task_row(store) == ("needsDecision", 6, 4), "human authorized exactly one rerun")


def wall_history(cli, evidence):
    # A suspended, verified prior snapshot contributes elapsed wall time.
    # Leave seconds of headroom in the passing case for process startup.
    for name, updated, corrupt, reason in (
        ("below", "2020-01-01T00:00:05Z", False, None),
        ("equal", "2020-01-01T00:00:10Z", False, "exhausted"),
        ("over", "2020-01-01T00:00:11Z", False, "exhausted"),
        ("clock-regressed", "2019-12-31T23:59:59Z", False, "evidence unavailable"),
        ("bad-witness", "2020-01-01T00:00:10Z", True, "evidence unavailable"),
    ):
        home, store = work.run_store(f"wall-{name}", cli, [work.chain("a", work.ECHO)],
                                     guard={"budget": {"maxWallClockMs": 10000}, "onViolation": "fail"},
                                     plan=work.SEEDED)
        seed_history(store, dict(sessionStatus="suspended", gateResults=[], costs=[]))
        header = dict(sessionId="session-1", rootSessionId="session-1", parentSessionId=None, workflowId="a",
                      status="suspended", failureKind=None, currentStepId="echo", createdAt=work.STAMP,
                      updatedAt=updated, executions=[], _rielaExecutionStorage="rows",
                      _rielaExecutionCount=0, _rielaExecutionWitness=hashlib.sha256(b"[{}]" if corrupt else b"[]").hexdigest())
        store.sql("INSERT INTO workflow_runtime_snapshots VALUES('session-1','session-1',NULL,?)",
                  (work.compact(header),))
        with evidence.case(home, store):
            check_candidate(evidence, home, store, reason)


def check(cli, directory):
    evidence = Evidence(directory)
    attempt_limits(cli, evidence)
    convergence(cli, evidence)
    rerun_authority(cli, evidence)
    budget_inputs(cli, evidence)
    wall_history(cli, evidence)


def main():
    cli, directory = map(Path, sys.argv[1:])
    work.BASE = directory.resolve()
    check(cli.resolve(strict=True), work.BASE)


if __name__ == "__main__":
    main()
