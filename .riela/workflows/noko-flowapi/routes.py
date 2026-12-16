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

assert json.loads(run("validate").stdout)["valid"]
steps = ["design", "design-review", "proof-gate", "implement", "test", "proof-recheck", "verify", "review", "accepted"]
inspection = json.loads(run("inspect").stdout)
assert set(inspection["stepIds"]) == set(steps)
yes = {"when":{"approved":True}, "payload":{"passed":True,"accepted":True}}
no = {"when":{"approved":False}, "payload":{"passed":False}}
good = dict.fromkeys(steps,yes)
retry = dict(good, **{s:[no,yes,yes] for s in ("design-review","verify","review")})
proof_retry = dict(good, **{s:[no, yes, yes] for s in ("proof-gate","proof-recheck")})
proof_order = steps[:3] + steps[1:6] + steps[1:]
expected = steps[:2] + steps[:7] + steps[3:8] + steps[3:]
Path(".raven").mkdir(exist_ok=True)
with tempfile.TemporaryDirectory(dir=".raven") as tmp:
    path = Path(tmp)/"scenario.json"
    # A model fallback starts a fresh session. A missing snapshot must
    # reach independent review before another implementation attempt.
    path.write_text(json.dumps(dict(good, **{"proof-recheck": [no, yes]})))
    p = run("run", "--entry-step", "implement", "--mock-scenario", str(path))
    result = json.loads(p.stdout)
    history = [e["stepId"] for e in result["session"]["executions"]]
    assert p.returncode == 0 and result["status"] == "completed", result
    assert history == steps[3:6] + steps[1:], history
    assert result["rootOutput"]["accepted"] is True
    print(name, "renewed missing approval", history, flush=True)
    for scenario, order in [(good,steps), (retry,expected), (proof_retry,proof_order), (dict(good,review=[no]*20),None)]:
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
            assert p.returncode == 0 and result["status"] == "completed" and history == order
            assert result["rootOutput"]["accepted"] is True
