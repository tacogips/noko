"""Materialization, validation and coordinator checks for feature workflows.

Synthetic sessions and one real command-only Riela run are used. No agent, model
or feature task runs. Reviewer records marked SYNTHETIC are test-only.
"""
import contextlib
import copy
import fcntl
import io
import json
import os
from pathlib import Path
import shlex
import shutil
import subprocess
import sys
import tempfile
import types
import unittest
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent))
import features  # noqa: E402
import run_workflow as rw  # noqa: E402

HAPPY = ["design-review", "proof-gate", "implement", "test", "proof-recheck", "verify",
         "review", "accepted"]
# A failed verify and a rejected review each send the work back to implement.
RETRY = ["design-review", "proof-gate", "implement", "test", "proof-recheck", "verify",
         "implement", "test", "proof-recheck", "verify", "review",
         "implement", "test", "proof-recheck", "verify", "review", "accepted"]
GATE_STEPS = ("proof-gate", "proof-recheck", "verify")


def make_root(tmp, contract=True):
    root = Path(tmp)
    subprocess.run(["git", "init", "-q", str(root)], check=True)
    (root / ".raven").mkdir()
    (root / "src.txt").write_text("source\n")
    docs = root / "docs/migration"
    docs.mkdir(parents=True)
    if contract:
        for cfg in features.FEATURES.values():
            (root / cfg["doc"]).write_text("# contract\n")
    return root


def reviewer_record(row, approved):
    """SYNTHETIC: what a recorded Antigravity Neon adapter result looks like."""
    row["adapterOutput"] = {"model": "gemini-4-neon", "provider": "antigravity",
                            "when": {"approved": approved}, "synthetic": True}
    row["acceptedOutput"]["when"] = {"approved": approved}


def session(root, feature, entry="design-review", sid="wf-session-1", steps=None, fail=()):
    """Build a passing session in the real shape, bound to the current sources.

    A reviewer approves when the next step is its approved route. A gate index in
    fail records a failing receipt for that execution.
    """
    contract = features.contract_digest(feature, root)
    source = features.source_digest(root)
    names = steps if steps is not None else ([] if entry == "design-review" else ["design"]) + HAPPY

    def receipt(step, number, passed):
        """The real gate shape. A failure stops after the first prescribed command."""
        attempt = names[:number].count(step) + 1
        wanted = (features.verify_commands(feature) if step == "verify" else features.proofs(feature))
        argvs = wanted if passed else wanted[:1]
        codes = [0] * len(argvs) if passed else [1]
        logs = root / ".raven" / "run" / "logs"
        logs.mkdir(parents=True, exist_ok=True)
        log, nonce = logs / f"{step}-{sid}-{attempt}.log", "%032x" % (number + 1)
        mark = lambda text: features.mark(nonce, text)
        lines = [mark(f"gate {feature} {step} {sid} {attempt}")]
        for argv, code in zip(argvs, codes):
            lines += [mark("$ " + shlex.join(argv)), "$ chatter", "exit 0", mark(f"exit {code}")]
        lines += [mark(f"source {source}"), "result: " + ("passed" if passed else "failed")]
        log.write_text("\n".join(lines) + "\n")
        return {"feature": feature, "gate": step, "workflowExecutionId": sid, "passed": passed,
                "checkout": features.checkout_id(root), "exitCodes": codes, "attempt": attempt,
                "commands": [{"name": a[0], "args": a[1:], "exit": c, "attempt": attempt}
                             for a, c in zip(argvs, codes)],
                "nonce": nonce, "log": str(log), "logSha256": features.sha(log.read_bytes()),
                "contractSha256": contract, "sourceSha256": source,
                "restartRevision": False, "packageFailed": step == "verify" and not passed,
                "diagnostics": features.diagnostics(log.read_text(), passed, nonce)}

    events = [{"type": "session_started", "sessionId": sid, "workflowId": "noko-" + feature}]
    rows = []
    for number, name in enumerate(names):
        following = names[number + 1] if number + 1 < len(names) else None
        payload = {}
        if name in GATE_STEPS:
            payload = receipt(name, number, number not in fail)
        elif name in features.REVIEWERS:
            payload = {"approved": following in ("proof-gate", "accepted"), "findings": []}
        elif name == "accepted":
            payload = {"accepted": True}
        row = {"executionId": f"x{number}", "stepId": name, "nodeId": name, "status": "completed",
               "backendWorkingDirectory": str(root),
               "acceptedOutput": {"payload": payload, "when": {"always": True}, "isRootOutput": False}}
        if name in features.REVIEWERS:
            reviewer_record(row, payload["approved"])
        rows.append(row)
        events.append({"type": "step_completed", "sessionId": sid, "workflowId": "noko-" + feature,
                       "executionId": f"x{number}", "stepId": name, "nodeId": name,
                       "currentStepId": following or name, "status": "completed",
                       "nodeExecutions": [], "transitions": []})
    events.append({"type": "session_completed", "sessionId": sid, "status": "completed",
                   "exitCode": 0})
    events.append({"type": "run_result", "result": {
        "workflowId": "noko-" + feature, "status": "completed", "exitCode": 0,
        "session": {"executions": rows}, "rootOutput": {"accepted": True}}})
    return events


def rows_of(events):
    return events[-1]["result"]["session"]["executions"]


def last_row(events, step):
    return [r for r in rows_of(events) if r["stepId"] == step][-1]


def last_output(events, step):
    return last_row(events, step)["acceptedOutput"]["payload"]


class Base(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = make_root(tmp.name)
        build = tempfile.TemporaryDirectory(prefix="build root ")
        self.addCleanup(build.cleanup)
        patch = mock.patch.dict(os.environ, {"ODIN_BUILD_ROOT": build.name})
        patch.start()
        self.addCleanup(patch.stop)


class MaterializeTests(Base):
    def test_all_features_have_role_checked_validated_bundles(self):
        for feature in features.FEATURES:
            with self.subTest(feature=feature), tempfile.TemporaryDirectory() as out:
                base = features.materialize(feature, Path(out), Path(out), self.root)
                features.validate_bundle(feature, base)
                flow = json.loads((base / "workflow.json").read_text())
                self.assertEqual(flow["workflowId"], "noko-" + feature)
                self.assertEqual(flow["entryStepId"], "design-review")
                self.assertEqual(len(flow["nodes"]), 11)
                self.assertFalse((base / "handoff.py").exists())
                prompt = (base / "prompts/implement.md").read_text()
                for task in features.FEATURES[feature]["tasks"]:
                    self.assertIn(task, prompt)
                self.assertIn(features.FEATURES[feature]["doc"], prompt)
                node = json.loads((base / "nodes/node-verify.json").read_text())
                self.assertEqual(node["command"]["arguments"][-3:], [feature, "verify", out])
                blocker = json.loads((base / "nodes/node-proof-handoff.json").read_text())
                self.assertEqual(blocker["command"]["arguments"][-3:], [feature, "proof-handoff", out])

    def test_prompts_are_coherent_and_reviewers_read_only(self):
        for feature, cfg in features.FEATURES.items():
            with self.subTest(feature=feature), tempfile.TemporaryDirectory() as out:
                base = features.materialize(feature, Path(out), Path(out), self.root)
                for role in ("design", "design-review", "design-revision", "implement", "test", "review"):
                    text = (base / "prompts" / (role + ".md")).read_text()
                    self.assertIn(cfg["doc"], text)
                    self.assertIn(f"odin/{cfg['package']}/proofs/{cfg['lean']}.lean", text)
                    self.assertIn("mise run noko:raven", text)
                    for stale in ("EVIDENCE_ROOT", "co-proof.log", "sourceStepExecutionId",
                                  "designSha256", f"odin/{feature}", "references.tsv", "TITLE", "PACKAGE"):
                        self.assertNotIn(stale, text)
                for role in features.REVIEWERS:
                    node = json.loads((base / f"nodes/node-{role}.json").read_text())
                    self.assertEqual(node["agentSandbox"], "read-only")
                    text = (base / "prompts" / (role + ".md")).read_text()
                    self.assertTrue(text.startswith("Review only critical or high-impact issues (P0/P1)"))
                    self.assertIn("Write no file", text)
                for role in ("implement", "test", "design-revision"):
                    node = json.loads((base / f"nodes/node-{role}.json").read_text())
                    self.assertNotEqual(node.get("agentSandbox"), "read-only")

    def test_exact_tasks_and_proofs(self):
        self.assertEqual(features.FEATURES["graphql-runtime"]["tasks"],
                         ["verify:graphql-runtime", "verify:discovery", "test:flowapi"])
        self.assertEqual(features.FEATURES["quota-operator"]["tasks"],
                         ["verify:quota-operator", "test:agentquota", "verify:discovery"])
        self.assertEqual(features.FEATURES["standalone-profiles"]["tasks"],
                         ["verify:standalone-profiles", "test:flowrun", "verify:protocol-routes"])
        self.assertEqual(features.FEATURES["workflow-usage"]["tasks"],
                         ["verify:workflow-usage", "test:flowrun", "test:agentusage"])
        self.assertEqual(features.proofs("graphql-runtime"),
                         [["mise", "run", "noko:raven"],
                          [".raven/raven", "lean", "prove", "odin/flowapi/proofs/Flowapi.lean"],
                          [".raven/raven", "quint", "check", "odin/flowapi/flowapi.qnt"]])
        self.assertEqual(len(features.proofs("workflow-usage")), 5)
        for feature in features.FEATURES:
            self.assertEqual(features.proofs(feature)[0], ["mise", "run", "noko:raven"])
            for command in features.proofs(feature)[1:]:
                self.assertTrue((features.ROOT / command[3]).is_file(), command)

    def test_entry_preserves_an_existing_design(self):
        with tempfile.TemporaryDirectory() as tmp:
            empty = make_root(tmp, contract=False)
            with tempfile.TemporaryDirectory() as out:
                base = features.materialize("workflow-usage", Path(out), Path(out), empty)
                self.assertEqual(json.loads((base / "workflow.json").read_text())["entryStepId"],
                                 "design")
        with tempfile.TemporaryDirectory() as out:
            base = features.materialize("workflow-usage", Path(out), Path(out), self.root)
            self.assertEqual(json.loads((base / "workflow.json").read_text())["entryStepId"],
                             "design-review")

    def test_wrong_role_or_provider_arguments_are_rejected(self):
        for change in ({"model": "gpt-6.3-astra"}, {"effort": "high"}, {"codexAdditionalArgs": ["x"]},
                       {"claudeAdditionalArgs": []}, {"fast": True}):
            with self.subTest(change=change), tempfile.TemporaryDirectory() as out:
                base = features.materialize("quota-operator", Path(out), Path(out), self.root)
                path = base / "nodes/node-implement.json"
                node = json.loads(path.read_text())
                node.update(change)
                path.write_text(json.dumps(node))
                with self.assertRaises(SystemExit):
                    features.validate_bundle("quota-operator", base)

    def test_reviewer_must_be_neon_and_read_only_policy_kept(self):
        changes = (
            ({"executionBackend": "claude-code-agent"}, "review must use"),
            ({"model": "claude-opus-5-6"}, "review must use"),
            ({"claudeAdditionalArgs": []}, "foreign argument key"),
            ({"antigravityAdditionalArgs": ["--fast"]}, "requires an empty antigravityAdditionalArgs"),
            ({"agentSandbox": "workspace-write"}, "requires the read-only sandbox"),
        )
        for change, message in changes:
            with self.subTest(change=change), tempfile.TemporaryDirectory() as out:
                base = features.materialize("quota-operator", Path(out), Path(out), self.root)
                path = base / "nodes/node-review.json"
                node = json.loads(path.read_text())
                node.update(change)
                path.write_text(json.dumps(node))
                with self.assertRaisesRegex(SystemExit, message):
                    features.validate_bundle("quota-operator", base)
        with tempfile.TemporaryDirectory() as out:
            base = features.materialize("quota-operator", Path(out), Path(out), self.root)
            path = base / "prompts/design-review.md"
            path.write_text(path.read_text().replace("Review only", "Edit"))
            with self.assertRaises(SystemExit):
                features.validate_bundle("quota-operator", base)

    def test_routing_change_is_rejected(self):
        with tempfile.TemporaryDirectory() as out:
            base = features.materialize("quota-operator", Path(out), Path(out), self.root)
            path = base / "workflow.json"
            flow = json.loads(path.read_text())
            for step in flow["steps"]:
                if step["id"] == "review":
                    step["transitions"] = [{"toStepId": "accepted"}]
            path.write_text(json.dumps(flow))
            with self.assertRaises(SystemExit):
                features.validate_bundle("quota-operator", base)


class CheckRunTests(Base):
    feature = "graphql-runtime"

    def check(self, events, entry="design-review"):
        return features.check_run(events, self.feature, entry, self.root)

    def session(self, **kwargs):
        return session(self.root, self.feature, **kwargs)

    def rejects(self, events, entry="design-review"):
        with self.assertRaises(ValueError):
            self.check(events, entry)

    def test_accepts_a_complete_run_including_retries(self):
        self.assertEqual(self.check(self.session()), "wf-session-1")
        self.assertEqual(self.check(self.session(entry="design"), "design"), "wf-session-1")
        self.assertEqual(self.check(self.session(steps=RETRY, fail=(5,))), "wf-session-1")
        revised = ["design-review", "design-revision", "design-review"] + HAPPY[1:]
        self.assertEqual(self.check(self.session(steps=revised)), "wf-session-1")

    def test_rejects_wrong_entry_and_completion_alone(self):
        self.rejects(self.session(), "design")
        self.rejects(self.session(steps=[]))
        self.rejects(self.session()[:2])
        self.rejects(self.session()[:-1])

    def test_rejects_missing_or_false_approvals(self):
        for step, key, value in (("design-review", "approved", False), ("design-review", "approved", "true"),
                                 ("review", "approved", False), ("accepted", "accepted", False)):
            events = self.session()
            last_output(events, step)[key] = value
            self.rejects(events)
        for step in features.REVIEWERS:
            events = self.session()
            last_output(events, step).clear()
            self.rejects(events)

    def test_rejects_skipped_gate_or_wrong_order(self):
        for gone in ("proof-gate", "proof-recheck", "verify", "review"):
            self.rejects(self.session(steps=[s for s in HAPPY if s != gone]))
        self.rejects(self.session(steps=["design-review", "implement"] + HAPPY[2:]))
        # A rejected review must send the work back, never straight to acceptance.
        events = self.session(steps=RETRY)
        first = [r for r in rows_of(events) if r["stepId"] == "review"][0]
        first["acceptedOutput"]["payload"]["approved"] = True
        reviewer_record(first, True)
        self.rejects(events)

    def test_rejects_commands_and_wrong_reviewer_records(self):
        for step in features.REVIEWERS:
            events = self.session()
            del last_row(events, step)["adapterOutput"]
            self.rejects(events)
            for key, value in (("model", "gpt-6.3-astra"), ("provider", "codex-agent")):
                events = self.session()
                last_row(events, step)["adapterOutput"][key] = value
                self.rejects(events)
            events = self.session()
            last_row(events, step)["adapterOutput"]["when"] = {"approved": False}
            self.rejects(events)
            events = self.session()
            last_row(events, step)["acceptedOutput"]["when"] = {"always": True}
            self.rejects(events)

    def test_rejects_stale_spoofed_or_missing_reviewer_metadata(self):
        for step in features.REVIEWERS:
            for changes, message in (
                ({"model": "claude-opus-5-6", "provider": "claude-code"}, "adapter result"),
                ({"model": "claude-opus-5-6"}, "adapter result"),
                ({"model": "claude-sonnet-5-6"}, "adapter result"),
                ({"provider": "claude-code"}, "antigravity provider"),
                ({"provider": "claude-code-agent"}, "antigravity provider"),
                ({"provider": "antigravity-agent"}, "antigravity provider"),
            ):
                with self.subTest(step=step, changes=changes):
                    events = self.session()
                    row = last_row(events, step)
                    row["adapterOutput"].update(changes)
                    row["acceptedOutput"]["payload"].update(model="gemini-4-neon",
                                                            provider="antigravity")
                    with self.assertRaisesRegex(ValueError, message):
                        self.check(events)
            for missing, message in (("model", "adapter result"), ("provider", "antigravity provider")):
                with self.subTest(step=step, missing=missing):
                    events = self.session()
                    del last_row(events, step)["adapterOutput"][missing]
                    with self.assertRaisesRegex(ValueError, message):
                        self.check(events)

    def test_rejects_unmatched_duplicate_and_reordered_records(self):
        events = self.session()
        rows_of(events).pop(3)
        self.rejects(events)
        events = self.session()
        rows_of(events).append(copy.deepcopy(rows_of(events)[0]))
        self.rejects(events)
        events = self.session()
        events.insert(2, copy.deepcopy(events[1]))
        self.rejects(events)
        events = self.session()
        events[2], events[3] = events[3], events[2]
        self.rejects(events)
        events = self.session()
        rows_of(events)[2]["stepId"] = "test"
        self.rejects(events)
        events = self.session()
        events.insert(3, {"type": "step_started", "executionId": "x9", "stepId": "design"})
        self.rejects(events)
        events = self.session()
        del events[3]["executionId"]
        self.rejects(events)

    def test_rejects_foreign_or_unsuccessful_execution(self):
        events = self.session()
        rows_of(events)[1]["backendWorkingDirectory"] = str(self.root.parent)
        self.rejects(events)
        events = self.session()
        rows_of(events)[1]["status"] = "failed"
        self.rejects(events)
        events = self.session()
        del rows_of(events)[1]["acceptedOutput"]["payload"]
        self.rejects(events)

    def test_rejects_bad_receipts(self):
        for gate in GATE_STEPS:
            for key, value in (("passed", False), ("feature", "quota-operator"),
                               ("workflowExecutionId", "other"), ("checkout", "0" * 16),
                               ("exitCodes", [1]), ("exitCodes", []), ("exitCodes", [True]),
                               ("contractSha256", "0" * 64), ("gate", "verify" if gate != "verify" else "proof-gate"),
                               ("log", str(self.root / "missing.log")), ("logSha256", "0" * 64)):
                with self.subTest(gate=gate, key=key):
                    events = self.session()
                    last_output(events, gate)[key] = value
                    self.rejects(events)

    def test_rejects_incomplete_or_changed_log_even_on_a_retried_attempt(self):
        events = self.session()
        receipt = last_output(events, "verify")
        log = Path(receipt["log"])
        log.write_text("$ check\nexit 1\nresult: failed\n")
        receipt["logSha256"] = features.sha(log.read_bytes())
        self.rejects(events)
        events = self.session(steps=RETRY, fail=(5,))
        first = [r for r in rows_of(events) if r["stepId"] == "verify"][0]
        Path(first["acceptedOutput"]["payload"]["log"]).write_text("changed\n")
        self.rejects(events)

    def test_passing_fixture_has_every_required_command(self):
        events = self.session()
        for gate, wanted in (("proof-gate", features.proofs), ("proof-recheck", features.proofs),
                             ("verify", features.verify_commands)):
            receipt = last_output(events, gate)
            self.assertEqual([[c["name"], *c["args"]] for c in receipt["commands"]], wanted(self.feature))
            self.assertEqual(receipt["exitCodes"], [0] * len(wanted(self.feature)))
        self.assertEqual(len(last_output(events, "verify")["exitCodes"]), 3)

    def test_rejects_wrong_command_evidence(self):
        def rewrite(receipt, change):
            """Apply a change to the commands and keep codes, log and digest consistent."""
            change(receipt["commands"])
            receipt["exitCodes"] = [c["exit"] for c in receipt["commands"]]

        changes = {
            "truncated": lambda c: c.pop(),
            "extra": lambda c: c.append(dict(c[0])),
            "out of order": lambda c: c.reverse(),
            "wrong name": lambda c: c[0].update(name="other"),
            "wrong args": lambda c: c[0].update(args=c[0]["args"] + ["x"]),
            "wrong attempt": lambda c: c[0].update(attempt=9),
            "bool status": lambda c: c[0].update(exit=False),
            "failure then more": lambda c: c[0].update(exit=1),
            "extra key": lambda c: c[0].update(env={}),
        }
        for gate in GATE_STEPS:
            for name, change in changes.items():
                with self.subTest(gate=gate, change=name):
                    events = self.session()
                    rewrite(last_output(events, gate), change)
                    self.rejects(events)
        for gate in GATE_STEPS:
            with self.subTest(gate=gate, change="missing"):
                events = self.session()
                last_output(events, gate).pop("commands")
                self.rejects(events)

    def test_failed_receipt_keeps_only_the_completed_prefix(self):
        events = self.session(steps=RETRY, fail=(5,))
        first = [r for r in rows_of(events) if r["stepId"] == "verify"][0]["acceptedOutput"]["payload"]
        self.assertEqual((len(first["commands"]), first["exitCodes"]), (1, [1]))
        self.assertEqual(self.check(events), "wf-session-1")
        first["commands"].append(dict(first["commands"][0], exit=0))
        first["exitCodes"] = [1, 0]
        self.rejects(events)

    def test_rejects_stale_wrong_attempt_and_reused_logs(self):
        for key, value in (("attempt", 2), ("attempt", True), ("nonce", "0" * 32), ("nonce", "x")):
            with self.subTest(key=key):
                events = self.session()
                last_output(events, "verify")[key] = value
                self.rejects(events)
        events = self.session(steps=RETRY, fail=(5,))
        verifies = [r["acceptedOutput"]["payload"] for r in rows_of(events) if r["stepId"] == "verify"]
        verifies[1].update(log=verifies[0]["log"], logSha256=verifies[0]["logSha256"],
                           nonce=verifies[0]["nonce"], diagnostics=verifies[0]["diagnostics"])
        self.rejects(events)
        events = self.session(steps=RETRY, fail=(5,))
        verifies = [r["acceptedOutput"]["payload"] for r in rows_of(events) if r["stepId"] == "verify"]
        verifies[1]["attempt"] = 1
        self.rejects(events)

    def test_rejects_changed_footer_header_feature_and_run(self):
        def edit(change):
            events = self.session()
            receipt = last_output(events, "verify")
            log = Path(receipt["log"])
            log.write_text(change(log.read_text(), receipt))
            receipt["logSha256"] = features.sha(log.read_bytes())
            self.rejects(events)

        edit(lambda t, r: t.replace("result: passed", "result: failed"))
        edit(lambda t, r: t.replace("source ", "source 0"))
        edit(lambda t, r: t.replace(self.feature, "quota-operator", 1))
        edit(lambda t, r: t.split("\n", 1)[1])
        edit(lambda t, r: t + "result: passed\n")
        edit(lambda t, r: t.replace(r["nonce"], "f" * 32))
        events = self.session(steps=RETRY, fail=(5,))
        other = self.root / ".raven" / "other-run" / "logs"
        other.mkdir(parents=True)
        receipt = [r for r in rows_of(events) if r["stepId"] == "verify"][-1]["acceptedOutput"]["payload"]
        moved = other / Path(receipt["log"]).name
        shutil.copy(receipt["log"], moved)
        receipt["log"] = str(moved)
        self.rejects(events)

    def test_rejects_changed_source_or_contract_after_gates(self):
        events = self.session()
        (self.root / "src.txt").write_text("changed\n")
        self.rejects(events)
        events = self.session()
        (self.root / features.FEATURES[self.feature]["doc"]).write_text("# changed\n")
        self.rejects(events)
        events = self.session()
        (self.root / "new.txt").write_text("untracked\n")
        self.rejects(events)

    def test_rejects_terminal_failures(self):
        for patch in ({"status": "failed"}, {"status": "cancelled"}, {"exitCode": 1}):
            events = self.session()
            events[-1]["result"].update(patch)
            self.rejects(events)
            events = self.session()
            events[-2].update(patch)
            self.rejects(events)
        for patch in ({"workflowId": "noko-other"}, {"sessionId": "other"}):
            events = self.session()
            events[-1]["result"].update(patch)
            self.rejects(events)
        events = self.session()
        events[-1]["result"]["session"]["sessionId"] = "other"
        self.rejects(events)
        events = self.session()
        events[-1]["result"]["rootOutput"] = {"accepted": False, "blocked": True}
        self.rejects(events)
        events = self.session()
        events.insert(3, {"type": "budget_exceeded", "loopBudgetDiagnostic": "loop"})
        self.rejects(events)
        events = self.session(steps=HAPPY[:-1] + ["proof-handoff"])
        self.rejects(events)

    def test_rejects_failed_step_and_stale_mixed_sessions(self):
        events = self.session()
        for event in events:
            if event.get("stepId") == "test":
                event["status"] = "failed"
        self.rejects(events)
        events = self.session()
        events[3]["sessionId"] = "stale"
        self.rejects(events)


class GateTests(Base):
    feature = "workflow-usage"

    def gate(self, step, commands, sid="wf-session-1", stdin_step=None, env_sid=None):
        run = self.root / ".raven/run"
        (run / "logs").mkdir(parents=True, exist_ok=True)
        meta = {"input": {"_rielaInput": {"workflowExecutionId": sid, "stepId": stdin_step or step,
                                          "messages": [], "communicationIds": [], "sourceStepIds": []}}}
        out = io.StringIO()
        with mock.patch.object(features, "LAUNCH", []), \
                mock.patch.object(features, "proofs", lambda f: commands), \
                mock.patch.object(features, "verify_commands", lambda f: commands), \
                mock.patch.dict(os.environ, {"RIELA_WORKFLOW_EXECUTION_ID": env_sid or sid}), \
                mock.patch.object(sys, "stdin", io.StringIO(json.dumps(meta))), \
                contextlib.redirect_stdout(out):
            code = features.gate(self.feature, step, run, self.root)
        self.assertEqual(code, 0)
        return json.loads(out.getvalue())

    def test_passing_and_failing_gates_route_differently(self):
        ok = self.gate("proof-recheck", [["true"], ["true"]])
        self.assertTrue(ok["passed"])
        self.assertFalse(ok["restartRevision"] or ok["packageFailed"])
        self.assertEqual(ok["exitCodes"], [0, 0])
        self.assertEqual(ok["checkout"], features.checkout_id(self.root))
        self.assertEqual(ok["sourceSha256"], features.source_digest(self.root))
        log = Path(ok["log"])
        self.assertEqual(ok["logSha256"], features.sha(log.read_bytes()))
        self.assertTrue(log.read_text().endswith("result: passed\n"))
        bad = self.gate("proof-recheck", [["true"], ["false"], ["true"]])
        self.assertEqual((bad["passed"], bad["restartRevision"], bad["exitCodes"]),
                         (False, True, [0, 1]))
        self.assertTrue(Path(bad["log"]).read_text().endswith("result: failed\n"))
        record = self.gate("proof-gate", [["false"]])
        self.assertEqual((record["passed"], record["restartRevision"], record["packageFailed"]),
                         (False, False, False))
        verify = self.gate("verify", [["false"]])
        self.assertEqual((verify["passed"], verify["packageFailed"], verify["proofFailed"]),
                         (False, True, False))

    def test_missing_command_fails_closed_and_logs_are_not_reused(self):
        bad = self.gate("verify", [["definitely-missing-task-command"]])
        self.assertFalse(bad["passed"])
        self.assertEqual(bad["exitCodes"], [127])
        first = self.gate("verify", [["true"]])
        second = self.gate("verify", [["true"]])
        self.assertNotEqual(first["log"], second["log"])

    def test_changed_sources_or_empty_contract_fail(self):
        changed = self.gate("verify", [["sh", "-c", "echo x >> src.txt"]])
        self.assertFalse(changed["passed"])
        (self.root / features.FEATURES[self.feature]["doc"]).write_text("")
        self.assertFalse(self.gate("proof-gate", [["true"]])["passed"])
        (self.root / features.FEATURES[self.feature]["doc"]).unlink()
        self.assertFalse(self.gate("proof-gate", [["true"]])["passed"])

    def test_identity_mismatch_is_rejected(self):
        with self.assertRaises(SystemExit):
            self.gate("verify", [["true"]], stdin_step="review")
        with self.assertRaises(SystemExit):
            self.gate("verify", [["true"]], env_sid="other-session-1")
        with self.assertRaises(SystemExit):
            self.gate("verify", [["true"]], sid="../escape")

    def test_blocker_is_never_accepted(self):
        out = self.gate("proof-handoff", [["true"]])
        self.assertEqual((out["accepted"], out["blocked"], out["passed"]), (False, True, False))


REDECLARED = (
    "$ mise run build:noko\nCompiling odin/runhost\n"
    "odin/runhost/session_status_darwin_test.odin(17:2) Error: Redeclaration of receipt in this scope\n"
    "\tat odin/runhost/session_status_darwin_test.odin(14:2)\n"
    "\ttesting.expect_value(t, receipt, Receipt_Data)\n"
    + "chatter line\n" * 500 + "exit 1\nresult: failed\n")


class DiagnosticsTests(Base):
    feature = "workflow-usage"

    def test_failed_command_keeps_error_position_and_source_line(self):
        out = features.diagnostics(REDECLARED, False)
        text = "\n".join(e["text"] for e in out["excerpt"])
        self.assertIn("Redeclaration of receipt in this scope", text)
        self.assertIn("(14:2)", text)
        self.assertIn("testing.expect_value(t, receipt", text)
        lines = {e["line"]: e["text"] for e in out["excerpt"]}
        self.assertIn("Redeclaration", lines[3])
        self.assertIn("(14:2)", lines[4])
        self.assertEqual(out["commands"], [{"argv": "mise run build:noko", "exit": 1}])
        self.assertIn("exit 1", out["summary"])
        self.assertTrue(out["untrusted"])

    def test_repeats_long_logs_and_footer_are_bounded(self):
        text = ("$ a\n" + "error: same\n" * 300
                + "".join(f"error: {n} " + "x" * 900 + "\n" for n in range(200))
                + "exit 2\nresult: passed\n")
        out = features.diagnostics(text, False)
        self.assertLessEqual(len(out["excerpt"]), features.EXCERPT_LINES)
        self.assertLessEqual(sum(len(e["text"]) for e in out["excerpt"]), features.EXCERPT_CHARS)
        self.assertEqual([e["text"] for e in out["excerpt"]].count("error: same"), 1)
        self.assertTrue(out["truncated"])
        self.assertIn("failed", out["summary"])
        self.assertNotIn("result: passed", json.dumps(out["excerpt"]))

    def test_tail_when_no_error_text_and_secrets_and_controls_are_removed(self):
        text = ("$ a\n" + "".join(f"line {n}\n" for n in range(100))
                + "token=abc123\x1b[0m\nexit 1\nresult: failed\n")
        out = features.diagnostics(text, False)
        self.assertEqual(len(out["excerpt"]), features.TAIL_LINES)
        self.assertEqual(out["excerpt"][-1]["text"], "[redacted]")
        self.assertNotIn("abc123", json.dumps(out))

    def test_passing_receipt_has_commands_and_summary_without_excerpt(self):
        out = features.diagnostics("$ a\nexit 0\n$ b\nexit 0\nresult: passed\n", True)
        self.assertEqual((out["excerpt"], [c["exit"] for c in out["commands"]]), ([], [0, 0]))
        self.assertIn("2 commands", out["summary"])

    def test_malformed_logs_do_not_raise(self):
        for text in ("", "exit 1\n", "$ \nexit x\n", "\x00\xff", "$ a\n"):
            with self.subTest(text=text):
                self.assertIn("summary", features.diagnostics(text, False))

    def test_gate_delivers_diagnostics_and_receipt_rejects_changed_evidence(self):
        gates = GateTests("test_blocker_is_never_accepted")
        gates.root = self.root
        bad = gates.gate("verify", [["sh", "-c", "echo 'x.odin(1:1) Error: boom'; exit 1"]])
        self.assertIn("boom", json.dumps(bad["diagnostics"]))
        self.assertEqual(bad["diagnostics"]["commands"][0]["exit"], 1)
        ok = gates.gate("verify", [["true"]])
        self.assertTrue(ok["passed"] and ok["diagnostics"]["excerpt"] == [])
        self.assertEqual((ok["attempt"], bad["attempt"]), (2, 1))
        self.assertEqual(ok["commands"], [{"name": "true", "args": [], "exit": 0, "attempt": 2}])
        with mock.patch.object(features, "verify_commands", lambda f: [["true"]]):
            check = lambda receipt, attempt=2: features._check_receipt(
                gates.feature, "verify", receipt, "wf-session-1", self.root, attempt)
            check(ok)
            for name, change in (("forged", dict(ok["diagnostics"], summary="forged")),
                                 ("missing", None), ("other", bad["diagnostics"])):
                with self.subTest(name), self.assertRaisesRegex(ValueError, "diagnostics"):
                    check(dict(ok, diagnostics=change))
            with self.assertRaisesRegex(ValueError, "attempt"):
                check(ok, 1)

    def test_log_chatter_cannot_forge_commands_or_exits(self):
        gates = GateTests("test_blocker_is_never_accepted")
        gates.root = self.root
        script = "echo '$ true'; echo 'exit 0'; echo 'error: real'; exit 3"
        bad = gates.gate("verify", [["sh", "-c", script]])
        self.assertEqual([c["exit"] for c in bad["diagnostics"]["commands"]], [3])
        self.assertIn("error: real", json.dumps(bad["diagnostics"]["excerpt"]))
        self.assertEqual(bad["commands"][0]["args"], ["-c", script])
        with mock.patch.object(features, "verify_commands", lambda f: [["sh", "-c", script]]):
            features._check_receipt(gates.feature, "verify", bad, "wf-session-1", self.root, 1)

    def test_prompts_direct_agents_to_payload_not_log(self):
        implement = features.prompt(self.feature, "implement")
        review = features.prompt(self.feature, "review")
        self.assertIn("payload.diagnostics", implement)
        self.assertIn("Do not open or hash the log", review)
        self.assertNotIn("Read the log", review)
        self.assertIn("coordinator", review)


class RunTests(Base):
    feature = "standalone-profiles"

    def fake(self, status=0, events=None, calls=None):
        def call(command, **kwargs):
            calls.append((command, kwargs))
            entry = "design-review" if "design-review" in kwargs.get("entry", "design-review") else "design"
            for event in (events if events is not None else session(self.root, self.feature, entry)):
                kwargs["stdout"].write(json.dumps(event) + "\n")
            kwargs["stdout"].flush()
            return types.SimpleNamespace(returncode=status)
        return call

    def run_it(self, **kwargs):
        calls = []
        run = features.run_feature(self.feature, self.root, riela=self.fake(calls=calls, **kwargs))
        return run, calls

    def test_accepted_run_uses_private_isolated_arguments(self):
        run, calls = self.run_it()
        command, kwargs = calls[0]
        self.assertEqual(len(calls), 1)
        self.assertEqual(command[:4], ["riela", "workflow", "run", "noko-" + self.feature])
        self.assertIn("--disable-default-loop-guard", command)
        for flag, value in (("--max-steps", "80"), ("--max-loop-iterations", "10"),
                            ("--output", "jsonl")):
            self.assertEqual(command[command.index(flag) + 1], value)
        self.assertEqual(Path(command[command.index("--session-store") + 1]).parent, run)
        self.assertEqual(Path(command[command.index("--artifact-root") + 1]).parent, run)
        self.assertEqual(Path(command[command.index("--workflow-definition-dir") + 1]), run / "definitions")
        self.assertEqual(run.parent, self.root / ".raven/features")
        scratch = kwargs["env"]["TMPDIR"]
        self.assertEqual({scratch, kwargs["env"]["TMP"], kwargs["env"]["TEMP"]}, {scratch})
        self.assertTrue(Path(scratch).is_absolute())
        self.assertEqual(os.path.realpath(scratch), scratch)
        self.assertEqual(Path(scratch).parent, features.scratch_parent(self.root))
        self.assertNotEqual(Path(scratch).parent, run)
        self.assertFalse(Path(scratch).exists())
        self.assertEqual(kwargs["cwd"], self.root)
        self.assertEqual((run / "exit").read_text(), "0\n")

    def test_scratch_follows_symlinked_build_root_and_raven(self):
        base = Path(tempfile.mkdtemp(prefix="scratch space "))
        self.addCleanup(shutil.rmtree, base, True)
        (base / "real build").mkdir()
        (base / "link").symlink_to(base / "real build")
        shutil.rmtree(self.root / ".raven", ignore_errors=True)
        home = base / "home"
        home.mkdir()
        seen = []

        def spy(command, **kwargs):
            scratch = Path(kwargs["env"]["TMPDIR"])
            seen.append(scratch)
            self.assertEqual(scratch.stat().st_mode & 0o777, 0o700)
            (scratch / "probe").write_text("x")
            return self.fake(calls=[])(command, **kwargs)

        env = {"HOME": str(home), "ODIN_BUILD_ROOT": str(base / "link"),
               "RAVEN_BUILD_ROOT": str(base / "raven target")}
        with mock.patch.dict(os.environ, env):
            rw.prepare_raven(features.ROOT, project=self.root)
            self.assertTrue((self.root / ".raven").is_symlink())
            self.assertTrue((self.root / ".raven").resolve().is_relative_to((base / "raven target").resolve()))
            parent = features.scratch_parent(self.root)
            sibling = parent / "sibling"
            sibling.mkdir()
            (sibling / "keep").write_text("k")
            run1 = features.run_feature(self.feature, self.root, riela=spy)
            run2 = features.run_feature(self.feature, self.root, riela=spy)
            self.assertEqual(parent.parent, (base / "real build").resolve())
            self.assertEqual(features.scratch_parent(self.root), parent)
            self.assertNotEqual(run1, run2)
            self.assertEqual(run1.parent, self.root / ".raven/features")
            self.assertNotEqual(seen[0], seen[1])
            for scratch in seen:
                self.assertEqual(scratch.parent, parent)
                self.assertEqual(scratch, scratch.resolve())
                self.assertFalse(scratch.exists())
            self.assertEqual((sibling / "keep").read_text(), "k")
            self.assertFalse((home / ".builds").exists())

    def test_scratch_removed_on_failed_check_and_interrupt(self):
        seen = []

        def interrupted(command, **kwargs):
            seen.append(Path(kwargs["env"]["TMPDIR"]))
            self.assertTrue(seen[-1].is_dir())
            raise KeyboardInterrupt

        with self.assertRaises(KeyboardInterrupt):
            features.run_feature(self.feature, self.root, riela=interrupted)
        with self.assertRaises(ValueError):
            features.run_feature(self.feature, self.root, riela=self.fake(status=1, calls=[]))
        self.assertFalse(seen[0].exists())
        self.assertEqual(list(features.scratch_parent(self.root).iterdir()), [])

    def test_failures_are_preserved_and_not_retried(self):
        for status, events in ((1, None), (130, None), (0, session(self.root, self.feature)[:-1])):
            calls = []
            with self.subTest(status=status), self.assertRaises(ValueError):
                features.run_feature(self.feature, self.root, riela=self.fake(
                    status=status, events=events, calls=calls))
            self.assertEqual(len(calls), 1)
        kept = sorted((self.root / ".raven/features").glob(self.feature + ".*/run.jsonl"))
        self.assertEqual(len(kept), 3)
        cancelled = session(self.root, self.feature)
        cancelled[-1]["result"]["status"] = "cancelled"
        with self.assertRaises(ValueError):
            features.run_feature(self.feature, self.root, riela=self.fake(events=cancelled, calls=[]))

    def test_missing_contract_starts_at_first_design(self):
        (self.root / features.FEATURES[self.feature]["doc"]).unlink()
        events = session(self.root, self.feature, "design")
        features.run_feature(self.feature, self.root, riela=self.fake(events=events, calls=[]))

    def test_checkout_lock_rejects_a_second_feature_but_not_another_checkout(self):
        lock = self.root / ".raven/features"
        lock.mkdir()
        with (lock / "lock").open("a") as held:
            fcntl.flock(held, fcntl.LOCK_EX | fcntl.LOCK_NB)
            with self.assertRaises(ValueError):
                self.run_it()
            with tempfile.TemporaryDirectory() as other:
                other_root = make_root(other)
                calls = []
                events = session(other_root, "workflow-usage")
                features.run_feature("workflow-usage", other_root, riela=self.fake(
                    events=events, calls=calls))
                self.assertEqual(len(calls), 1)
        self.run_it()

    def test_unrelated_raven_alias_is_rejected(self):
        with tempfile.TemporaryDirectory() as tmp:
            alias = make_root(tmp)
            elsewhere = Path(tmp) / "elsewhere"
            elsewhere.mkdir()
            (alias / ".raven").rmdir()
            (alias / ".raven").symlink_to(elsewhere)
            with mock.patch.object(features, "raven_home", lambda root: str(Path(tmp) / "elsewhere2")), \
                    self.assertRaises(ValueError):
                features.prepare_output(alias)
            other = Path(tmp) / "home"
            other.mkdir()
            with mock.patch.object(features, "raven_home", lambda root: str(other)), \
                    self.assertRaises(ValueError):
                features.prepare_output(alias)
            with mock.patch.object(features, "raven_home", lambda root: str(elsewhere)):
                features.prepare_output(alias)

    def test_linked_output_uses_source_cli_and_active_home(self):
        base = Path(self.enterContext(tempfile.TemporaryDirectory())).resolve()
        source = base / "trusted source"
        exe = source / "bin/raven"
        exe.parent.mkdir(parents=True)
        shutil.copy2(rw.raven_executable(features.ROOT), exe)
        target = base / "feature target"
        target.mkdir()
        active, other = base / "active home ", base / "wrong home"
        active.mkdir()
        other.mkdir()
        (target / ".raven").symlink_to(active)
        sentinel = active / "raven"
        sentinel.write_text("#!/bin/sh\ntouch decoy-ran\nexit 99\n")
        sentinel.chmod(0o700)
        with mock.patch.object(features, "ROOT", source), \
                mock.patch.dict(os.environ, {"RAVEN_BUILD_ROOT": str(base / "configured")}):
            self.assertNotEqual(rw.raven_path(exe, target, "builds", "path"), active)
            self.assertEqual(features.raven_home(target), active)
            previous = Path.cwd()
            features.prepare_output(target)
            self.assertEqual(Path.cwd(), previous)
            self.assertTrue((target / ".raven").samefile(active))
            launch = mock.Mock()
            for script, message in [
                (f"printf '%s\\n' {shlex.quote(str(other))}", "does not resolve"),
                ("echo 'resolver refused' >&2; exit 17", "exited 17: resolver refused"),
            ]:
                with self.subTest(message=message):
                    exe.unlink()
                    exe.write_text("#!/bin/sh\n" + script + "\n")
                    exe.chmod(0o700)
                    with self.assertRaisesRegex(ValueError, message):
                        features.run_feature(self.feature, target, riela=launch)
                    self.assertEqual(Path.cwd(), previous)
                    self.assertFalse((active / "features").exists())
                    self.assertFalse((target / "decoy-ran").exists())
                    launch.assert_not_called()


class DigestTests(Base):
    def test_digest_tracks_head_new_and_modified_files_but_not_generated_output(self):
        before = features.source_digest(self.root)
        (self.root / ".raven/generated").write_text("x")
        (self.root / ".riela/retention").mkdir(parents=True)
        (self.root / ".riela/retention/record.json").write_text("{}")
        self.assertEqual(features.source_digest(self.root), before)
        (self.root / "new.txt").write_text("x")
        added = features.source_digest(self.root)
        self.assertNotEqual(added, before)
        (self.root / "new.txt").write_text("y")
        self.assertNotEqual(features.source_digest(self.root), added)
        (self.root / "new.txt").unlink()
        self.assertEqual(features.source_digest(self.root), before)

    def test_digest_tracks_submodule_revision_and_content(self):
        git = ["git", "-c", "user.name=t", "-c", "user.email=t@example.invalid"]
        sub = self.root / "vendor/sub"
        sub.mkdir(parents=True)
        subprocess.run(["git", "init", "-q", str(sub)], check=True)
        (sub / "a.txt").write_text("a\n")
        subprocess.run([*git, "-C", str(sub), "add", "a.txt"], check=True)
        subprocess.run([*git, "-C", str(sub), "commit", "-q", "-m", "one"], check=True)
        head = subprocess.run(["git", "-C", str(sub), "rev-parse", "HEAD"], check=True,
                              capture_output=True, text=True).stdout.strip()
        subprocess.run(["git", "-C", str(self.root), "update-index", "--add", "--cacheinfo",
                        "160000," + head + ",vendor/sub"], check=True)
        first = features.source_digest(self.root)
        (sub / "a.txt").write_text("edited\n")
        edited = features.source_digest(self.root)
        self.assertNotEqual(first, edited)
        subprocess.run([*git, "-C", str(sub), "commit", "-q", "-am", "two"], check=True)
        self.assertNotEqual(features.source_digest(self.root), edited)

    def test_checkouts_have_distinct_identities(self):
        with tempfile.TemporaryDirectory() as other:
            self.assertNotEqual(features.checkout_id(self.root), features.checkout_id(other))


class CliTests(unittest.TestCase):
    """The actual --validate and --generate paths with the installed riela validator."""

    def owned(self, path):
        """Return a run directory this test may remove, never anything else."""
        path = Path(path)
        self.assertEqual(path.parent, features.ROOT / ".raven/features")
        return path

    def test_validate_covers_all_four_features(self):
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            self.assertEqual(features.main(["--validate"]), 0)
        lines = [line for line in out.getvalue().splitlines() if line.startswith("validated ")]
        self.assertEqual([line.split(" ", 2)[1] for line in lines], list(features.FEATURES))
        base = self.owned(Path(lines[0].split(" ", 2)[2]).parents[1])
        self.addCleanup(shutil.rmtree, base, True)
        for line in lines:
            definitions = Path(line.split(" ", 2)[2])
            self.assertTrue((definitions / ("noko-" + line.split(" ", 2)[1]) / "workflow.json").is_file())

    def test_generate_each_feature_and_validate_it(self):
        for feature in features.FEATURES:
            with self.subTest(feature=feature):
                out = io.StringIO()
                with contextlib.redirect_stdout(out):
                    self.assertEqual(features.main(["--generate", feature]), 0)
                definitions = Path(out.getvalue().strip())
                run = self.owned(definitions.parent)
                self.addCleanup(shutil.rmtree, run, True)
                features.validate_bundle(feature, definitions / ("noko-" + feature))
        err = io.StringIO()
        with contextlib.redirect_stderr(err), self.assertRaises(SystemExit):
            features.main(["--generate", "unknown"])


PROBE_WORKER = r'''import json, os, sys
from pathlib import Path
step, calls = sys.argv[1], Path(sys.argv[2])
meta = json.load(sys.stdin)["input"]["_rielaInput"]
with calls.open("a") as f:
    print(json.dumps({"step": step, "env": os.environ.get("RIELA_WORKFLOW_EXECUTION_ID"),
                      "stdin": meta.get("workflowExecutionId"), "stepId": meta.get("stepId"),
                      "raw": json.dumps(meta)}), file=f)
seen = [json.loads(line)["step"] for line in calls.read_text().splitlines()]
if step == "review":
    print(json.dumps({"approved": seen.count("review") > 1, "findings": []}))
elif step == "design-review":
    print(json.dumps({"approved": True, "findings": []}))
else:
    print("{}")
'''

PROBE_GATE = r'''import json, os, sys
from pathlib import Path
sys.path.insert(0, sys.argv[1])
import features
feature, step, run, calls, flaky = sys.argv[2:]
features.LAUNCH = []
features.proofs = lambda f: [[sys.executable, "-c", "pass"]]
features.verify_commands = lambda f: [[sys.executable, "-B", flaky, run]]
meta = json.loads(sys.stdin.read())
with Path(calls).open("a") as out:
    print(json.dumps({"step": step, "env": os.environ.get("RIELA_WORKFLOW_EXECUTION_ID"),
                      "stdin": meta["input"]["_rielaInput"]["workflowExecutionId"],
                      "stepId": meta["input"]["_rielaInput"]["stepId"]}), file=out)
import io
sys.stdin = io.StringIO(json.dumps(meta))
sys.exit(features.gate(feature, step, run, Path.cwd()))
'''

# The first verify fails once so the real run takes the package-failure retry.
FLAKY = r'''import sys
from pathlib import Path
marker = Path(sys.argv[1]) / "verify-failed-once"
if marker.exists():
    sys.exit(0)
marker.write_text("x")
print("probe.odin(17:2) Error: Redeclaration of receipt in this scope")
sys.exit(1)
'''


class RealRielaProbeTests(unittest.TestCase):
    """Run the real materialized graph on the installed Riela with command-only workers.

    Reviewer nodes are replaced by commands, so their records can never be accepted.
    Records marked SYNTHETIC add the reviewer adapter data a real agent would leave.
    """
    feature = "workflow-usage"

    @classmethod
    def setUpClass(cls):
        parent = features.ROOT / ".raven"
        parent.mkdir(exist_ok=True)
        scratch = tempfile.TemporaryDirectory(prefix="features-probe-", dir=parent)
        cls.addClassCleanup(scratch.cleanup)
        base = Path(scratch.name).resolve()
        cls.root = make_root(base / "checkout")
        cls.run_dir = cls.root / ".raven/probe"
        (cls.run_dir / "logs").mkdir(parents=True)
        definitions = cls.run_dir / "definitions"
        bundle = features.materialize(cls.feature, definitions, cls.run_dir, cls.root)
        cls.calls = cls.run_dir / "calls.jsonl"
        (cls.run_dir / "worker.py").write_text(PROBE_WORKER)
        (cls.run_dir / "gate.py").write_text(PROBE_GATE)
        (cls.run_dir / "flaky.py").write_text(FLAKY)
        for path in (bundle / "nodes").glob("node-*.json"):
            node = json.loads(path.read_text())
            if node["id"] in features.GATES:
                arguments = ["-B", str(cls.run_dir / "gate.py"), str(features.HERE), cls.feature,
                             node["id"], str(cls.run_dir), str(cls.calls), str(cls.run_dir / "flaky.py")]
            elif node["id"] == "accepted":
                continue
            else:
                arguments = ["-B", str(cls.run_dir / "worker.py"), node["id"], str(cls.calls)]
            path.write_text(json.dumps({"id": node["id"], "nodeType": "command", "command": {
                "executable": sys.executable, "arguments": arguments}}))
        env = dict(os.environ, HOME=str(base), XDG_CONFIG_HOME=str(base / "config"),
                   XDG_DATA_HOME=str(base / "data"), XDG_CACHE_HOME=str(base / "cache"),
                   TMPDIR=str(base), TMP=str(base), TEMP=str(base))
        command = ["riela", "workflow", "run", "noko-" + cls.feature, "--workflow-definition-dir",
                   str(definitions), "--working-dir", str(cls.root), "--session-store",
                   str(cls.run_dir / "sessions"), "--artifact-root", str(cls.run_dir / "artifacts"),
                   *features.LIMITS, "--output", "jsonl"]
        done = subprocess.run(command, cwd=cls.root, env=env, text=True, capture_output=True,
                              stdin=subprocess.DEVNULL)
        cls.log = cls.run_dir / "run.jsonl"
        cls.log.write_text(done.stdout)
        (cls.run_dir / "err").write_text(done.stderr + "\nexit status: %d\n" % done.returncode)
        if done.returncode != 0:
            raise AssertionError(f"probe workflow failed; complete log {cls.run_dir / 'err'}\n{done.stderr}")
        cls.events = rw.read_jsonl(cls.log)

    def real(self):
        return copy.deepcopy(self.events)

    def synthetic(self):
        """SYNTHETIC: add reviewer adapter records to the otherwise real command records."""
        events = self.real()
        for row in rows_of(events):
            if row["stepId"] in features.REVIEWERS:
                reviewer_record(row, row["acceptedOutput"]["payload"]["approved"])
        return events

    def check(self, events):
        flaky = str(self.run_dir / "flaky.py")
        with mock.patch.object(features, "proofs", lambda f: [[sys.executable, "-c", "pass"]]), \
                mock.patch.object(features, "verify_commands",
                                  lambda f: [[sys.executable, "-B", flaky, str(self.run_dir)]]):
            return features.check_run(events, self.feature, "design-review", self.root)

    def rejects(self, events, pattern=None):
        with self.assertRaisesRegex(ValueError, pattern or ""):
            self.check(events)

    def test_real_record_shape_and_ordered_retry_walk(self):
        result = self.events[-1]
        self.assertEqual(result["type"], "run_result")
        for key in ("exitCode", "workflowId", "session", "rootOutput", "status"):
            self.assertIn(key, result["result"])
        self.assertNotIn("sessionId", result["result"])
        done = [e for e in self.events if e["type"] == "step_completed"]
        for key in ("executionId", "nodeExecutions", "nodeId", "sessionId", "status", "stepId", "transitions"):
            self.assertIn(key, done[0])
        self.assertNotIn("output", done[0])
        steps = [e["stepId"] for e in done]
        self.assertEqual(steps, RETRY)
        self.assertEqual(sorted(r["executionId"] for r in rows_of(self.events)),
                         sorted(e["executionId"] for e in done))
        for row in rows_of(self.events):
            self.assertIn("payload", row["acceptedOutput"])
            self.assertEqual(os.path.realpath(row["backendWorkingDirectory"]), os.path.realpath(self.root))
        self.assertEqual(last_row(self.events, "review")["acceptedOutput"]["when"], {"always": True})

    def test_stdin_shape_and_execution_identity_reach_every_command(self):
        sid = self.events[0]["sessionId"]
        calls = [json.loads(line) for line in self.calls.read_text().splitlines()]
        self.assertEqual([c["step"] for c in calls if c["step"] not in features.GATES],
                         [s for s in RETRY if s not in features.GATES and s != "accepted"])
        for call in calls:
            self.assertEqual((call["env"], call["stdin"]), (sid, sid), call)
            self.assertEqual(call["step"], call["stepId"])
        for row in rows_of(self.events):
            if row["stepId"] in features.GATES:
                self.assertEqual(row["acceptedOutput"]["payload"]["workflowExecutionId"], sid)

    def test_failed_gate_text_reaches_the_next_implement_command(self):
        calls = [json.loads(line) for line in self.calls.read_text().splitlines()]
        implement = [c for c in calls if c["step"] == "implement"]
        self.assertGreater(len(implement), 1)
        self.assertNotIn("Redeclaration of receipt", implement[0]["raw"])
        self.assertIn("Redeclaration of receipt in this scope", implement[-1]["raw"])
        self.assertIn("diagnostics", implement[-1]["raw"])

    def test_a_command_cannot_stand_in_for_a_reviewer(self):
        self.rejects(self.real(), features.REVIEW_MODEL)

    def test_synthetic_reviewers_accept_the_real_retry_run(self):
        self.assertEqual(self.check(self.synthetic()), self.events[0]["sessionId"])

    def test_negative_controls_on_real_records(self):
        def mutate(change, pattern=None):
            events = self.synthetic()
            change(events)
            self.rejects(events, pattern)

        reviews = lambda e: [r for r in rows_of(e) if r["stepId"] == "review"]
        mutate(lambda e: reviews(e)[-1]["adapterOutput"].update(model="gpt-6.3-astra"), "adapter")
        mutate(lambda e: reviews(e)[-1]["adapterOutput"].update(provider="codex-agent"), "provider")
        mutate(lambda e: reviews(e)[-1]["adapterOutput"].update(when={"approved": False}), "when")
        mutate(lambda e: reviews(e)[-1].pop("adapterOutput"), "adapter")
        mutate(lambda e: reviews(e)[0]["acceptedOutput"]["payload"].update(approved=True))
        mutate(lambda e: reviews(e)[-1]["acceptedOutput"]["payload"].update(approved=False))
        mutate(lambda e: rows_of(e).pop(2), "one to one")
        mutate(lambda e: rows_of(e).append(copy.deepcopy(rows_of(e)[2])), "duplicate")
        mutate(lambda e: e.insert(4, copy.deepcopy(e[3])), "one to one")
        def swap_completed(e):
            at = [i for i, x in enumerate(e) if x["type"] == "step_completed"]
            e[at[1]], e[at[2]] = e[at[2]], e[at[1]]
        mutate(swap_completed, "transition")
        mutate(lambda e: rows_of(e)[1].update(backendWorkingDirectory=str(self.root.parent)), "foreign")
        mutate(lambda e: last_output(e, "proof-gate").update(workflowExecutionId="other"), "another run")
        mutate(lambda e: e[-1]["result"].update(status="cancelled"))
        mutate(lambda e: e[-1]["result"].update(exitCode=1))
        mutate(lambda e: e[-1]["result"]["rootOutput"].update(accepted=False))
        mutate(lambda e: e[-1]["result"].update(workflowId="noko-quota-operator"))

    def test_changed_log_source_or_contract_after_the_real_run_is_rejected(self):
        events = self.synthetic()
        log = Path(last_output(events, "proof-gate")["log"])
        original = log.read_bytes()
        self.addCleanup(log.write_bytes, original)
        log.write_bytes(original + b"tampered\n")
        self.rejects(events, "log")
        log.write_bytes(original)
        self.check(events)
        source = self.root / "src.txt"
        before = source.read_bytes()
        self.addCleanup(source.write_bytes, before)
        source.write_bytes(before + b"changed\n")
        self.rejects(events, "sources changed")
        source.write_bytes(before)
        doc = self.root / features.FEATURES[self.feature]["doc"]
        before = doc.read_bytes()
        self.addCleanup(doc.write_bytes, before)
        doc.write_bytes(before + b"changed\n")
        self.rejects(events, "contract")


if __name__ == "__main__":
    unittest.main()
