"""Protect ordinary workflow limits alongside the opt-in review runner.

Exercise compiled routing independently of the typed review protocol. The
durable runner only supports acyclic plans, so use an unrolled chain there.
Neither fixture needs a launch grant, credentials or an external service.
"""
import hashlib
import json
from pathlib import Path
import subprocess
import sys
import tempfile


def fixture(names, outputs, edges, *, durable=False):
    plan = {
        "format": "noko-local-v1" if durable else "noko-plan-1",
        "id": "gate",
        "entryStepId": names[0],
        "nodes": [{"id": "n" + step, "kind": "literal", "text": text}
                  for step, text in zip(names, outputs, strict=True)],
        "steps": [{"id": step, "nodeId": "n" + step} for step in names],
        "transitions": [
            {"fromStepId": src, "target": {"kind": "local", "toStepId": dst, **condition}}
            for src, dst, condition in edges
        ],
    }
    if not durable:
        plan["maxIssues"] = 12
    return json.dumps(plan).encode()


def check(binary, scratch):
    path = scratch / "case.json"

    def invoke(*args):
        return subprocess.run([binary, "workflow", *args], capture_output=True, timeout=15)

    for verdict in ("rejected", "approved"):
        names = ["verify", "review", "repair", "accept"]
        edges = [("verify", "review", {}),
                 ("review", "accept", {"equals": "approved"}),
                 ("review", "repair", {"otherwise": True}),
                 ("repair", "verify", {})]
        path.write_bytes(fixture(names, ["passed", verdict, "fixed", "accepted"], edges))
        for budget in (1, 2, 3, 4, 5, 6, 7, 11, 12, 13):
            result = invoke("run", "--max-steps", str(budget), path)
            if verdict == "approved" and budget >= 3:
                assert result.returncode == 0 and result.stdout.strip() == b"accepted" and not result.stderr, result
            else:
                assert (result.returncode, result.stdout, result.stderr) == (
                    1, b"", b"noko: workflow run: step_limit\n"), result

    names = ["verify", "review", "repair", "recheck", "reassess", "publish", "accept"]
    outputs = ["passed", "rejected", "fixed", "passed", "approved", "published", "accepted"]
    edges = [(src, dst, {}) for src, dst in zip(names, names[1:])]
    path.write_bytes(fixture(names, outputs, edges, durable=True))
    store = scratch / "store"
    store.mkdir(mode=0o700)
    for budget in (1, 3, 4, 5, 6, 7, 8):
        opts = ["--store", store, "--run-id", str(budget)]
        result = invoke("run", *opts, "--max-steps", str(budget), path)
        complete = budget >= len(names)
        assert result.returncode == int(not complete) and result.stdout, result
        data = json.loads(result.stdout)
        assert data["terminal"]["cause"] == ("succeeded" if complete else "step_limit"), data
        assert int(data["used"]) == len(data["receipts"]) == min(budget, len(names)), data
        if complete:
            assert data["terminal"]["sink"]["hash"] == hashlib.sha256(b"accepted").hexdigest()
        else:
            assert not data["terminal"].get("sink"), data
            refusal = invoke("resume", *opts, "--max-steps", "8")
            assert refusal.returncode == 2 and not refusal.stdout, refusal
        for kind in ("status", "resume", "status"):
            response = invoke(kind, *opts)
            expected_code = int(not complete) if kind == "resume" else 0
            assert (response.returncode, response.stdout) == (expected_code, result.stdout), response


if __name__ == "__main__":
    if not __debug__:
        raise SystemExit("run with Python assertions enabled")
    home = Path(subprocess.check_output([".raven/raven", "home"], text=True).strip()).resolve(strict=True)
    with tempfile.TemporaryDirectory(prefix="review-limits.", dir=home) as tmp:
        check(Path(sys.argv[1]).resolve(strict=True), Path(tmp))
    print("20 ordinary budgets and 7 durable runs passed including sealed status and resume")
