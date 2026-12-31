#!/usr/bin/env python3
"""Run the policy's local CLI cases in fresh private stores."""
import argparse
from datetime import datetime
import json
import os
from pathlib import Path
import sys
import time

sys.path.insert(0, str(Path(__file__).resolve().parents[3] / "tests" / "task_command"))
import process as work  # noqa: E402


RUN = ("run", "task-1")
RERUN = ("decide", "task-1", "--rerun", "--expected-version", "3")


def command(home, evidence, args):
    result = home.run(*args)
    code, out, err = result
    with (evidence / "commands.jsonl").open("a", encoding="utf-8") as log:
        log.write(work.compact({"case": home.path.name, "argv": ["noko", "task", *args],
                                "exitStatus": code, "stdout": out, "stderr": err}) + "\n")
    return result


def receipt(home, evidence, state):
    code, out, err = command(home, evidence, RUN)
    work.need(code == 0 and not err and out.count("\n") == 1 and out.endswith("\n"), "completed receipt")
    result = json.loads(out)
    work.need(result == {"taskId": "task-1", "attemptId": result["attemptId"], "sessionId": result["sessionId"],
                         "status": "completed", "taskState": state}, "completed receipt fields")
    return result


def deny(home, store, evidence, reason):
    before = work.decision_snapshot(store)
    work.need(command(home, evidence, RUN) == (1, "", reason + "\n"), reason)
    work.need(work.decision_snapshot(store) == before, "refusal changed durable rows")


def rerun(home, store, evidence):
    work.need(command(home, evidence, RERUN) == (0, '{"decision":"rerun","taskId":"task-1"}\n', ""), "full rerun")
    work.need(work.task_row(store) == ("scheduled", 4, 2), "rerun counters")


def attempt_budget(cli, evidence, limit):
    guard = {"budget": {"maxAttempts": limit, "maxTotalTokens": 1, "maxWallClockMs": None, "maxProposals": 1},
             "onViolation": "warn"}
    home, store = work.run_store(f"attempt-limit-{limit}", cli, [work.chain("a", work.ECHO)],
                                 plan=work.SEEDED, guard=guard, completion={
                                     "gates": [], "verification": [], "acceptance": [], "requiresHumanAccept": True,
                                 })
    before = work.decision_snapshot(store)
    for args in [("list", "--output", "json"), ("show", "task-1"), (*RUN, "--dry-run")]:
        code, out, err = command(home, evidence, args)
        work.need(code == 0 and not err, f"read {args}")
        value = json.loads(out)
        if args[0] == "list":
            value, = value["tasks"]
        work.need(value["guard"] == guard, f"policy projection {args}")
    work.need(work.decision_snapshot(store) == before, "read changed durable rows")

    first = receipt(home, evidence, "needsDecision")
    work.need(work.task_row(store) == ("needsDecision", 3, 2), "first report counters")
    session = first["sessionId"]
    work.check_session(store, session, "completed", [work.ECHO_OUTPUT])
    _, executions = work.session_rows(store, session)
    work.need(json.loads(executions[0][2])["tokens"] == 0, "local metered execution must record zero tokens")
    work.need(store.sql("SELECT state,credential_digest FROM work_leases") == [("released", None)], "lease release")
    work.need(store.sql("SELECT phase FROM workflow_session_claims") == [("released",)], "claim release")

    rerun(home, store, evidence)
    if limit == 1:
        deny(home, store, evidence, "task guard exhausted")
        work.need(work.task_row(store) == ("scheduled", 4, 2), "denied rerun counters")
        work.need(store.sql("SELECT generation FROM work_attempts") == [(1,)], "at most one admission")
    else:
        second = receipt(home, evidence, "needsDecision")
        work.need(second["sessionId"] != session, "fresh rerun session")
        work.check_session(store, second["sessionId"], "completed", [work.ECHO_OUTPUT])
        work.need(work.task_row(store) == ("needsDecision", 6, 4), "second report counters")
        work.need(store.sql("SELECT generation FROM work_attempts ORDER BY generation") == [(1,), (2,)],
                  "exact retry generations")


def convergence_without_judgments(cli, evidence, budget):
    guard = {"convergence": {"maxGateVisits": 1}, "onViolation": "warn"}
    if budget:
        guard["budget"] = {"maxAttempts": 3}
    home, store = work.run_store(f"unjudged-convergence-{budget}", cli, [work.chain("a", work.ECHO)],
                                 plan=work.SEEDED, guard=guard)
    first = receipt(home, evidence, "needsDecision")
    work.check_session(store, first["sessionId"], "completed", [work.ECHO_OUTPUT])
    submitted = store.sql("SELECT json_extract(payload_json,'$.kind'),json_extract(payload_json,'$.fact') "
                          "FROM work_evidence WHERE session_id=? AND json_extract(payload_json,'$.kind')="
                          "'guardEvidenceUnavailable'", (first["sessionId"],))
    work.need(submitted == [("guardEvidenceUnavailable", "convergence")], "missing convergence must be durable")
    rerun(home, store, evidence)
    deny(home, store, evidence, "task guard evidence unavailable")
    work.need(work.task_row(store) == ("scheduled", 4, 2), "unverifiable rerun counters")
    work.need(store.sql("SELECT generation FROM work_attempts") == [(1,)], "unverifiable rerun added attempt")


def live_interruption(probe, evidence, limit, action, failure, state, violation):
    home, store = work.run_store(
        f"live-{violation}-{action}", probe,
        [work.chain("guarded", work.compose("prefix", {"value": 1}), work.compose("late", {"value": 2}))],
        guard={"onViolation": action, "lease": {"ttlMs": 60000, "heartbeatMs": 1000}, **limit},
    )
    prefix = [{"value": 1}]
    with work.held_work(probe, home.env, "work-second-result", ["task", *RUN]) as (child, control):
        attempt, session = store.sql("SELECT attempt_id,session_id FROM work_attempts")[0]
        work.check_session(store, session, "running", prefix)
        header, rows = work.session_rows(store, session)
        progress, = store.sql("SELECT json_extract(payload_json,'$.policyProgress.last') FROM work_evidence "
                              "WHERE json_extract(payload_json,'$.kind')='workflow'")[0]
        wall = "budget" in limit
        anchor = datetime.fromisoformat(header["createdAt"] if wall else progress).timestamp()
        milliseconds = limit["budget"]["maxWallClockMs"] if wall else limit["inactivity"]["stallTimeoutMs"]
        deadline = anchor + (milliseconds + 1) / 1000
        remaining = deadline - time.time()
        work.need(remaining <= 6, "guard deadline outside the fixture window")
        if remaining > 0:
            time.sleep(remaining)
        expires, = store.sql("SELECT expires_at FROM work_leases WHERE state='active'")[0]
        work.need(datetime.fromisoformat(expires).timestamp() - time.time() > 10, "fixture lost lease headroom")
        os.write(control, b"R")
        code, out, err = work.finished(child)
        (evidence / f"{home.path.name}.json").write_text(
            work.compact({"argv": ["noko", "task", *RUN], "exitStatus": code, "stdout": out, "stderr": err}) + "\n",
            encoding="utf-8",
        )
    expected = {"taskId": "task-1", "attemptId": attempt, "sessionId": session, "status": "failed", "taskState": state}
    work.need(code == 1 and err == "" and out.count("\n") == 1 and out.endswith("\n")
              and json.loads(out) == expected, "live guard receipt")
    for _ in range(2):
        root = work.check_session(store, session, "failed", prefix)
        work.need(root["failureKind"] == failure, root)
        work.need(work.session_rows(store, session)[1] == rows, "late output replaced the prefix")
        work.need(work.task_row(store) == (state, 3, 2), "guard settlement counters")
        saved = work.run_attempt(store, "reconciled", "settled", 2)
        execution = json.loads(bytes(rows[0][2]))["executionId"]
        work.need(saved["outcome"] == {"sessionStatus": "failed", "failureKind": failure, "gateResults": [],
                                      "costs": [{"stepExecutionId": execution, "backend": "local", "diagnostics": []}]},
                  "guard outcome")
        work.need(store.sql("SELECT fence,state,credential_digest FROM work_leases") == [(1, "released", None)],
                  "released lease")
        work.need(store.sql("SELECT phase FROM workflow_session_claims") == [("released",)], "released claim")
        records = [(identity, json.loads(raw)) for identity, raw in
                   store.sql("SELECT id,payload_json FROM work_evidence WHERE session_id=? ORDER BY rowid", (session,))]
        work.need([value["kind"] for _, value in records] ==
                  ["placement", "workflow", "guardViolation", "sessionOutcome"], records)
        work.need(records[1][1]["registration"] == "settled", "guard registration")
        guard_id, observed = records[2]
        work.need(observed["code"] == violation and observed["progressOrdinal"] == 1
                  and observed["attemptId"] == attempt and observed["sessionId"] == session, observed)
        decisions = [json.loads(raw) for raw, in store.sql("SELECT payload_json FROM work_decisions ORDER BY rowid")]
        work.need([d["kind"]["kind"] for d in decisions] == (["start", "stop"] if state == "failed" else ["start"]),
                  decisions)
        if state == "failed":
            stop = decisions[-1]
            work.need(stop["id"] == f"decision-report-{attempt}" and stop["producer"] == "system"
                      and stop["caused_by"] == [guard_id] and stop["attempt_id"] == attempt, stop)
        for table in ("work_decision_applications", "work_pending_reservations"):
            work.need(store.sql(f"SELECT count(*) FROM {table}") == [(0,)], table)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("cli", type=Path)
    parser.add_argument("evidence", type=Path)
    parser.add_argument("--probe", type=Path, help="CLI with NOKO_CATALOG_DURABILITY_PROBE enabled")
    args = parser.parse_args()
    cli = args.cli.resolve(strict=True)
    evidence = args.evidence.resolve()
    evidence.mkdir(mode=0o700)
    work.BASE = evidence
    for limit in (1, 2):
        attempt_budget(cli, evidence, limit)
    for budget in (False, True):
        convergence_without_judgments(cli, evidence, budget)
    if args.probe is not None:
        probe = args.probe.resolve(strict=True)
        live_interruption(probe, evidence, {"budget": {"maxWallClockMs": 4000}}, "warn",
                          "budgetExceeded", "failed", "wallClockBudget")
        idle = {"inactivity": {"stallTimeoutMs": 4000, "monitorIntervalMs": 10, "heartbeatBackends": ["local"]}}
        live_interruption(probe, evidence, idle, "fail", "stalled", "failed", "inactivity")
        live_interruption(probe, evidence, idle, "askDirector", "stalled", "needsDecision", "inactivity")
    print("native task policy CLI cases passed")


if __name__ == "__main__":
    main()
