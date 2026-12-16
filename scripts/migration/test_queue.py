"""Validate each generated graph and exercise a rejected first attempt offline."""
import json
from pathlib import Path
import subprocess
import tempfile
from unittest import mock
import durable as queue


def check():
    with tempfile.TemporaryDirectory(dir=queue.ROOT / ".raven") as tmp:
        root = Path(tmp)
        definitions = root / "workflows"
        for pkg in queue.JOBS:
            queue.materialize(pkg, definitions, ".raven/example")
            wf = "noko-" + pkg
            subprocess.run(["riela", "workflow", "validate", wf, "--workflow-definition-dir",
                            str(definitions)], check=True, stdout=subprocess.PIPE)
            base = definitions / wf
            graph = json.loads((base / "workflow.json").read_text())
            nodes = {n["id"]: json.loads((base / n["nodeFile"]).read_text()) for n in graph["nodes"]}
            steps = {s["id"]: s for s in graph["steps"]}
            for key, model in {"design": "gpt-6.3-astra", "design-review": "gemini-4-neon",
                               "implement": "gpt-6.1-terra", "test": "gpt-6.1-terra",
                               "review": "gemini-4-neon"}.items():
                assert nodes[key]["model"] == model
                prompt = (base / nodes[key]["promptTemplateFile"]).read_text()
                assert ".raven/example/noko/" in prompt and ".raven/example/riela/" in prompt
                assert "service.md" in prompt and "service.tsv" in prompt
                assert "replacements.tsv" in prompt and "replacements.md" in prompt
                assert "docs/migration/recovery-cases.md" in prompt
                assert "EVIDENCE_ROOT" not in prompt
                assert "odin/" + pkg in prompt and "PACKAGE" not in prompt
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
            for node, flag, yes, no in [("verify", "passed", "review", "implement"),
                                         ("review", "approved", "accepted", "implement"),
                                         ("design-review", "approved", "proof-gate", "design")]:
                assert [(e["label"], e["toStepId"]) for e in steps[node]["transitions"]] == [
                    (flag, yes), ("!(" + flag + ")", no)]
            print(wf, "valid")

        # A failed session repeats that same stage. An exit code alone does
        # not advance the queue without an explicit accepted result.
        attempts = []
        def fake(args, **kw):
            if args[2] == "run":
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


if __name__ == "__main__":
    check()
