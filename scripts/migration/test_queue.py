"""Validate each generated graph and exercise a rejected first attempt offline."""
import json
from pathlib import Path
import subprocess
import tempfile
from unittest import mock
import importlib.util
import durable as queue

_spec = importlib.util.spec_from_file_location(
    "workflow_roles", Path(__file__).resolve().parents[1] / "check-workflow-roles.py")
_roles = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(_roles)
PROFILES = _roles.PROFILES


def check_proof_routes(root):
    # Exercise both real selectors without invoking a compiler or creating
    # an approval. A missing proof must agree with the generated review task.
    raven = root / ".raven/raven"
    raven.parent.mkdir(parents=True)
    raven.write_text('#!/bin/sh\nset -eu\n'
                     'test "$1" = builds && test "$2" = run && test "$3" = --\n'
                     'shift 3\nRAVEN_RUN_DIR=.raven/fixture-run\n'
                     'export RAVEN_RUN_DIR\nmkdir -p "$RAVEN_RUN_DIR"\nexec "$@"\n')
    raven.chmod(0o700)
    for jobs in queue.LANES.values():
        for pkg in jobs:
            folder = root / "odin" / pkg
            folder.mkdir(parents=True)
            (folder / "design.md").write_text("fixture")
            (folder / "design-review.md").write_text("APPROVED\nfixture")
            missing = f"odin/{pkg}/proofs/{pkg.capitalize()}.lean"
            for script, mode, message in (
                ("verify-design.sh", "check", "Missing or empty"),
                ("watch-proof.sh", "--once", "Missing or unstable proof"),
            ):
                result = subprocess.run(
                    ["sh", queue.ROOT / "scripts" / script, pkg, mode],
                    cwd=root, capture_output=True, text=True, timeout=10)
                if result.returncode != 1 or result.stderr.strip() != f"{message} {missing}":
                    raise AssertionError((script, pkg, result.returncode, result.stderr))


def check_policy(root):
    base = queue.ROOT / ".riela/workflows/noko-flowrun/prompts"
    policy = (base / "review.md").read_text().partition("\n\n")[0]
    original = queue.JOBS
    try:
        for jobs in queue.LANES.values():
            queue.JOBS = jobs
            for pkg in jobs:
                queue.materialize(pkg, root / "generated", ".raven/example")
                prompts = root / "generated" / ("noko-" + pkg) / "prompts"
                for role, text in queue.ROLES.items():
                    if pkg == "agentusage" and role in ("implement", "test"):
                        text = queue.USAGE_SCOPE + text
                    expected = (queue.COMMON + jobs[pkg] + "\n" + text).replace("PACKAGE", pkg).replace("TITLE", pkg.title()).replace("EVIDENCE_ROOT", ".raven/example")
                    actual = (prompts / (role + ".md")).read_text()
                    if role in ("review", "design-review"):
                        assert actual.startswith(policy + "\n\n") and actual.count(policy) == 1
                        assert actual.endswith(expected) and "when.approved" in actual and "payload.findings" in actual
                        assert ("design-review.md" if role == "design-review" else "review.md") in actual
                        if role == "design-review":
                            assert "inspect proofs/" + pkg.title() + ".lean" in actual
                            assert "never create or edit design or proofs" in actual
                    else:
                        assert actual == expected
        fixture = root / "fixture"
        templates = fixture / ".riela/workflows/noko-flowrun/prompts"
        templates.mkdir(parents=True)
        for role in ("design-review", "review"):
            (templates / (role + ".md")).write_text(policy + "\n\nbody")
        queue.JOBS = next(iter(queue.LANES.values()))
        pkg = next(iter(queue.JOBS))
        with mock.patch.object(queue, "ROOT", fixture):
            for case in ("missing", "inconsistent", "truncated", "evidence", "mandatory"):
                review = templates / "review.md"
                if case == "missing":
                    review.unlink()
                elif case == "inconsistent":
                    review.write_text(policy + " changed\n\nbody")
                else:
                    marker = {"truncated": "On re-review", "evidence": "evidence tied to the current change", "mandatory": "mandatory check is absent"}[case]
                    invalid = policy.replace(marker, "omitted")
                    review.write_text(invalid)
                    (templates / "design-review.md").write_text(invalid)
                try:
                    queue.materialize(pkg, root / ("bad-" + case), ".raven/example")
                    raise AssertionError(case + " accepted")
                except ValueError as exc:
                    assert "policy" in str(exc) and ".md" in str(exc)
                assert not (root / ("bad-" + case)).exists()
    finally:
        queue.JOBS = original


def check():
    with tempfile.TemporaryDirectory(dir=queue.ROOT / ".raven") as tmp:
        root = Path(tmp)
        check_policy(root)
        check_proof_routes(root / "selectors")
        definitions = root / "workflows"
        # Every job of every lane, whichever lane the environment selects.
        queue.JOBS = {pkg: job for lane in queue.LANES.values() for pkg, job in lane.items()}
        assert len(queue.JOBS) == 10
        for pkg in queue.JOBS:
            queue.materialize(pkg, definitions, ".raven/example")
            wf = "noko-" + pkg
            subprocess.run(["riela", "workflow", "validate", wf, "--workflow-definition-dir",
                            str(definitions)], check=True, stdout=subprocess.PIPE)
            base = definitions / wf
            graph = json.loads((base / "workflow.json").read_text())
            nodes = {n["id"]: json.loads((base / n["nodeFile"]).read_text()) for n in graph["nodes"]}
            steps = {s["id"]: s for s in graph["steps"]}
            for key, (backend, model, arg_key) in PROFILES.items():
                assert nodes[key]["model"] == model
                assert nodes[key]["executionBackend"] == backend
                assert nodes[key]["effort"] == "medium"
                assert nodes[key][arg_key] == []
                assert not (set(nodes[key]) & {"codexAdditionalArgs", "antigravityAdditionalArgs",
                                               "claudeAdditionalArgs"}) - {arg_key}
                prompt = (base / nodes[key]["promptTemplateFile"]).read_text()
                assert ".raven/example/noko/" in prompt and ".raven/example/riela/" in prompt
                assert "assignments.md" in prompt and "assignments.tsv" in prompt
                assert "service.md" in prompt and "service.tsv" in prompt
                assert "replacements.tsv" in prompt and "replacements.md" in prompt
                assert "docs/migration/recovery-cases.md" in prompt
                assert "EVIDENCE_ROOT" not in prompt
                assert "Leave cleanup to the scratch owner" in prompt
                assert "or delegate a refused operation" in prompt
                assert "odin/" + pkg in prompt and "PACKAGE" not in prompt
                if pkg == "agentusage" and key in ("implement", "test"):
                    assert "For agentusage integration only" in prompt
                    for consumer in ("adapter", "aicli", "flowrun", "codexturn"):
                        assert "odin/" + consumer in prompt
                    assert "with and without --usage" in prompt
                else:
                    assert "For agentusage integration only" not in prompt
                if pkg == "agentquota":
                    for route in ("Claude", "Codex", "Gemini", "Antigravity", "Muse", "Kiro"):
                        assert route in prompt
                    assert "implementation-order.md agentquota" in prompt
                if key == "implement":
                    assert "Create missing Odin source files directly" in prompt
                    assert "leave acceptance false" in prompt
                else:
                    assert "Create missing Odin source files directly" not in prompt
            assert nodes["verify"]["command"]["arguments"][-1] == pkg
            assert graph["entryStepId"] == "design"
            assert steps["design-revision"]["transitions"] == [{"toStepId": "design-review"}]
            assert all(e["toStepId"] != "design" for step in graph["steps"] for e in step.get("transitions", []))
            assert [(e["label"], e["toStepId"]) for e in steps["verify"]["transitions"]] == [
                ("passed", "review"), ("packageFailed", "implement"), ("proofFailed", "proof-handoff")]
            for node, flag, yes, no in [("review", "approved", "accepted", "implement"),
                                         ("design-review", "approved", "proof-gate", "design-revision")]:
                assert [(e["label"], e["toStepId"]) for e in steps[node]["transitions"]] == [
                    (flag, yes), ("!(" + flag + ")", no)]
            print(wf, "valid")

        # A failed session repeats that same stage. An exit code alone does
        # not advance the queue without an explicit accepted result.
        attempts = []
        def fake(args, **kw):
            if args[2] == "run":
                if len(attempts) == 1:
                    assert args[args.index("--entry-step") + 1] == "design-revision"
                else:
                    assert "--entry-step" not in args
                attempts.append(args[3])
                ok = len(attempts) > 1
                data = dict(status="completed" if ok else "failed", exitCode=0 if ok else 1,
                            workflowId=args[3], rootOutput=dict(accepted=ok))
                print(json.dumps(dict(type="run_result", result=data)), file=kw["stdout"])
            return subprocess.CompletedProcess(args, 0)
        with mock.patch.object(queue.evidence, "prepare", return_value=".raven/example"), \
                mock.patch.object(queue, "ROOT", root), mock.patch.object(queue, "materialize"), \
                mock.patch.object(queue.subprocess, "run", fake), mock.patch.object(queue.time, "sleep"):
            try:
                queue.main()
            finally:
                queue.os.chdir(Path(__file__).resolve().parents[2])
        order = ["noko-" + pkg for pkg in queue.JOBS]
        assert attempts == [order[0], *order]
        check_scratch_retry(root / "scratch", order[0])


def refused(name):
    common = dict(workflowId=name, currentStepId="review", sessionId=name+"-session-12")
    diagnostic = ('codex exited with status 1:\nrun=$(mktemp -d "$root/run.XXXXXXXX")\\n'
                  'trap "rm -rf $run" EXIT\\n'
                  'rejected: rm -f style commands are not permitted')
    return [
        dict(common, type="backend_event", backendEventChannel="lifecycle", backendEventType="stop"),
        dict(common, type="session_completed", status="failed", exitCode=1),
        dict(sessionId=common["sessionId"], failureKind="adapterFailure", target=name,
             persistedSession=True, status="failed", exitCode=1, error=diagnostic),
    ]


def check_scratch_retry(root, name):
    events = refused(name)
    assert queue.scratch_retry(name, events) == (name+"-session-12", "design-review")
    assert queue.scratch_retry(name, events[:-1]) is None
    for index, field, value in [
        (1, "status", "cancelled"), (2, "sessionId", "different"),
        (2, "persistedSession", False), (2, "target", "wrong"),
        (2, "error", "permission denied"),
        (2, "error", events[-1]["error"].replace("$run", "odin")),
        (2, "error", events[-1]["error"].replace("$run", "$run/other")),
    ]:
        bad = refused(name)
        bad[index][field] = value
        assert queue.scratch_retry(name, bad) is None

    root.mkdir()
    paths = []
    def reject(args, **kw):
        if args[2] != "run":
            return subprocess.CompletedProcess(args, 0)
        env = kw["env"]
        path = Path(env["TMPDIR"])
        assert path.is_dir() and path not in paths and env["TMP"] == env["TEMP"] == str(path)
        paths.append(path)
        if len(paths) >= 2:
            assert args[args.index("--entry-step") + 1] == "design-review"
        assert len(paths) <= 4
        if len(paths) == 4:
            print(json.dumps(dict(type="session_completed", status="cancelled")), file=kw["stdout"])
            return subprocess.CompletedProcess(args, 1)
        for event in events:
            print(json.dumps(event), file=kw["stdout"])
        return subprocess.CompletedProcess(args, 1)

    with mock.patch.object(queue.evidence, "prepare", return_value=".raven/example"), \
            mock.patch.object(queue, "ROOT", root), mock.patch.object(queue, "materialize"), \
            mock.patch.object(queue.time, "sleep") as sleep, mock.patch.object(queue.subprocess, "run", reject):
        try:
            queue.main()
            raise AssertionError("refusal accepted")
        except SystemExit as exc:
            assert str(exc) == "cancelled"
            assert sleep.call_args_list == [mock.call(n) for n in (15, 30, 60)]
        finally:
            queue.os.chdir(Path(__file__).resolve().parents[2])
    assert len(paths) == 4 and not any(p.exists() for p in paths)


if __name__ == "__main__":
    check()
