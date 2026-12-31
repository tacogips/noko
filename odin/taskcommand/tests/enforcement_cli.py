#!/usr/bin/env python3
"""Run the policy's local CLI cases in fresh private stores."""
import argparse
import json
from pathlib import Path
import sys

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


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("cli", type=Path)
    parser.add_argument("evidence", type=Path)
    args = parser.parse_args()
    cli = args.cli.resolve(strict=True)
    evidence = args.evidence.resolve()
    evidence.mkdir(mode=0o700)
    work.BASE = evidence
    for limit in (1, 2):
        attempt_budget(cli, evidence, limit)
    for budget in (False, True):
        convergence_without_judgments(cli, evidence, budget)
    print("native task policy CLI cases passed")


if __name__ == "__main__":
    main()
