"""Run local workflows with the actual Noko executable and no provider credentials."""
import json
from pathlib import Path
import subprocess
import sys
import tempfile


def exercise(binary, path, name, plan, code, out="", err="", opts=()):
    path.write_text(plan if isinstance(plan, str) else json.dumps(plan))
    result = subprocess.run([binary, "workflow", "run", *opts, path],
                            capture_output=True, timeout=15, env={})
    expected = (code, out.encode(), (f"noko: workflow run: {err}\n" if err else "").encode())
    actual = (result.returncode, result.stdout, result.stderr)
    if actual != expected:
        raise SystemExit(f"{name} expected {expected!r}, received {actual!r}")


def main():
    base = {
        "format": "noko-local-v1", "id": "demo", "entryStepId": "start",
        "nodes": [{"id": "seed", "kind": "literal", "text": "go"}, {"id": "copy", "kind": "pass"}],
        "steps": [{"id": "start", "nodeId": "seed"}, {"id": "each", "nodeId": "copy"},
                  {"id": "end", "nodeId": "copy"}],
        "transitions": [{"fromStepId": "start", "target": {
            "kind": "fanout", "targetStepId": "each", "joinStepId": "end",
            "fanoutDecl": {"items": ["left", "right"], "concurrency": 2}}}],
    }
    with tempfile.TemporaryDirectory(dir=".raven") as work:
        binary = Path(sys.argv[1]).resolve(strict=True)
        path = Path(work) / "local plan.json"
        def test(*args, **kwargs):
            exercise(binary, path, *args, **kwargs)
        test("order", base, 0, '["left","right"]\n')
        test("cost", base, 1, err="step_limit", opts=["--max-steps", "3"])
        test("boundary", base, 0, '["left","right"]\n', opts=["--max-steps", "4"])
        test("syntax", "{", 1, err="invalid_json")
        test("missing", dict(base, entryStepId="missing"), 1, err="invalid_plan")
        test("unknown", dict(base, command="invalid"), 1, err="invalid_plan")
        test("no-grant", dict(base, nodes=[base["nodes"][0], dict(id="copy", kind="agent")]),
             1, err="denied")
        base["transitions"][0]["target"]["fanoutDecl"]["items"] = ["日\n本", '"\\\t']
        test("escape", base, 0, '["日\\u000a本","\\"\\\\\\u0009"]\n')
    print("Eight workflow run CLI cases passed")


if __name__ == "__main__":
    main()
