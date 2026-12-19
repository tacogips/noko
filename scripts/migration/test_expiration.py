"""Replay Riela's terminal wall-clock events without starting a provider."""
import json
import os
from pathlib import Path
import tempfile
import unittest
import durable


def expired(entry):
    name = "noko-flowplan"
    common = dict(workflowId=name, currentStepId=entry, sessionId=name + "-session-2")
    return [
        dict(common, type="step_completed"),
        dict(common, type="budget_exceeded", loopBudgetAction="fail",
             loopBudgetDiagnostic="loop budget exceeded: session wall-clock 101ms; maximum is 100ms",
             loopBudgetElapsedMs=101, loopBudgetMaxWallClockMs=100),
        dict(common, type="session_completed", status="failed", exitCode=1),
        dict(sessionId=common["sessionId"], failureKind="budgetExceeded", target=name,
             persistedSession=True, status="failed", exitCode=1),
    ]


class Expiration(unittest.TestCase):
    def test_resume(self):
        for entry in ("implement", "test", "design", "design-revision", "design-review", "proof-gate", "proof-recheck", "verify", "review", "accepted"):
            expected = "design-revision" if entry in ("design", "design-revision") else "design-review"
            events = expired(entry)
            self.assertEqual(durable.restart("noko-flowplan", events), ("noko-flowplan-session-2", expected))
            events[-1] = dict(type="session_failure", sessionId=events[0]["sessionId"], exitCode=1,
                              error='loopBudgetExceeded("' + events[1]["loopBudgetDiagnostic"] + '")')
            self.assertEqual(durable.restart("noko-flowplan", events)[1], expected)

    def test_mismatch(self):
        for index,key,value in [(0,"workflowId","other"),(1,"sessionId","other"),
                                (1,"loopBudgetElapsedMs",100),(1,"loopBudgetAction","pause"),
                                (1,"loopBudgetDiagnostic","steps"),(2,"status","cancelled"),
                                (3,"persistedSession",False),(3,"exitCode",0)]:
            events = expired("test")
            events[index][key] = value
            self.assertIsNone(durable.restart("noko-flowplan", events))
        self.assertIsNone(durable.restart("noko-flowplan", expired("test")[:-1]))
        self.assertIsNone(durable.restart("noko-flowplan", expired("unexpected")))

    def test_newest_only(self):
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            old = base / "flowplan.old/run.jsonl"
            old.parent.mkdir()
            old.write_text("".join(json.dumps(e)+"\n" for e in expired("review")))
            os.utime(old, (1,1))
            self.assertEqual(durable.expired_entry(base,"flowplan")[1], "design-review")
            newer = base / "flowplan.new/run.jsonl"
            newer.parent.mkdir()
            newer.write_text('{"type":"step_started"}\n')
            self.assertIsNone(durable.expired_entry(base,"flowplan"))


if __name__ == "__main__":
    unittest.main()
