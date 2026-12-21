"""Run from the repository root. Mock all workers, including the check command."""
import json
from pathlib import Path
import subprocess
import tempfile

name = Path(__file__).resolve().parent.name
cli = ["riela", "workflow"]
args = [name, "--workflow-definition-dir", ".riela/workflows", "--output", "json"]
def run(action, *extra):
    return subprocess.run([*cli, action, *args, *extra], capture_output=True, text=True)

validation = run("validate")
assert validation.returncode == 0, (validation.stdout, validation.stderr)
assert json.loads(validation.stdout)["valid"]
steps = ["design", "design-review", "proof-gate", "implement", "test", "proof-recheck", "verify", "review", "accepted"]
inspected = run("inspect")
assert inspected.returncode == 0, (inspected.stdout, inspected.stderr)
inspection = json.loads(inspected.stdout)
assert set(inspection["stepIds"]) == set(steps + ["design-revision", "proof-handoff"])
yes = {"when":{"approved":True, "passed":True, "packageFailed":False, "proofFailed":False, "restartRevision":False}, "payload":{"approved":True, "passed":True, "packageFailed":False, "proofFailed":False, "restartRevision":False, "accepted":True}}
no = {"when":{"approved":False, "passed":False, "restartRevision":False}, "payload":{"approved":False, "passed":False, "restartRevision":False}}
good = dict.fromkeys(steps + ["design-revision", "proof-handoff"], yes)
retry = {step: [yes] * 20 for step in good}
retry.update({"design-review": [no, yes], "verify": [{"when": {"passed": False, "packageFailed": True, "proofFailed": False}, "payload": {"passed": False, "packageFailed": True, "proofFailed": False}}, yes, yes], "review": [no, yes]})
expected = steps[:2] + ["design-revision"] + steps[1:7] + steps[3:8] + steps[3:]
Path(".raven").mkdir(exist_ok=True)
with tempfile.TemporaryDirectory(prefix="routes-", dir=".raven") as tmp:
    path = Path(tmp)/"scenario.json"
    # Recheck failure terminates the old session at the revision handoff.
    handoff = {"when": {}, "payload": {"accepted": False, "restartRevision": True}}
    scenario = dict(good, **{"proof-recheck": no, "proof-handoff": handoff})
    path.write_text(json.dumps(scenario))
    p = run("run", "--entry-step", "implement", "--mock-scenario", str(path))
    result = json.loads(p.stdout)
    history = [e["stepId"] for e in result["session"]["executions"]]
    assert p.returncode == 0 and history == steps[3:6] + ["proof-handoff"], result
    assert result["rootOutput"]["accepted"] is False
    assert result["rootOutput"]["restartRevision"] is True
    # A failed record without a snapshot requires a fresh review in this session.
    record_retry = dict(good, **{"design-review": [yes, yes], "proof-gate": [
        {"when": {"passed": False, "restartRevision": False}, "payload": {"passed": False, "restartRevision": False}}, yes]})
    # Once a snapshot exists, and for any later proof audit failure, stop here.
    record_handoff = dict(good, **{"proof-gate": {
        "when": {"passed": False, "restartRevision": True}, "payload": {"passed": False, "restartRevision": True}},
        "proof-handoff": handoff})
    verify_handoff = dict(good, **{"verify": {
        "when": {"passed": False, "packageFailed": False, "proofFailed": True}, "payload": {"passed": False, "packageFailed": False, "proofFailed": True}},
        "proof-handoff": handoff})
    for scenario, order in [
        (record_retry, steps[:3] + ["design-revision"] + steps[1:]),
        (record_handoff, steps[:3] + ["proof-handoff"]),
        (verify_handoff, steps[:7] + ["proof-handoff"]),
    ]:
        path.write_text(json.dumps(scenario))
        p = run("run", "--mock-scenario", str(path))
        assert p.returncode == 0, (p.stdout, p.stderr)
        result = json.loads(p.stdout)
        history = [e["stepId"] for e in result["session"]["executions"]]
        assert result["status"] == "completed" and history == order, result
        if order[-1] == "proof-handoff":
            assert result["rootOutput"]["accepted"] is False
            assert result["rootOutput"]["restartRevision"] is True
        else:
            assert result["rootOutput"]["accepted"] is True
    for scenario, order in [(good,steps), (retry,expected), ({**{step: [yes] * 20 for step in good}, "review": [no] * 20},None)]:
        path.write_text(json.dumps(scenario))
        p = run("run", "--mock-scenario", str(path))
        result = json.loads(p.stdout)
        if order is None:
            assert result["status"] == "failed" and p.returncode != 0
            assert result["failureKind"] == "maxStepsExceeded"
            diag = result["stepBudgetDiagnostic"]
            counts = diag["perStepExecutionCounts"]
            assert counts.get("accepted", 0) == 0 and counts["review"] > 1
            assert diag["executionCount"] == inspection["defaultMaxSteps"]
            print(name, "blocked after repeated rejection", counts, flush=True)
        else:
            history = [e["stepId"] for e in result["session"]["executions"]]
            print(name, result["status"], history, flush=True)
            assert p.returncode == 0 and result["status"] == "completed" and history == order, {"status": result["status"], "actual": history, "expected": order, "returncode": p.returncode, "result": result}
            assert result["rootOutput"]["accepted"] is True
