#!/usr/bin/env python3
"""Generate Selection traces with Raven and exercise replay mutation controls."""
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile
import sys
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]

def run(args, log, env=None):
    result = subprocess.run(args, cwd=ROOT, env=env, text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    log.write_text(result.stdout + f"\nexit status: {result.returncode}\n")
    return result

def main():
    work = Path(tempfile.mkdtemp(prefix="codex-route-", dir=os.environ["RAVEN_RUN_DIR"]))
    print(f"Logs: {work}", flush=True)
    binary = work / "replay"
    build = run(["mise", "exec", "--", "odin", "build", "tests/codex_route/replay", *check_modes.plain(), f"-out:{binary}"], work / "build.log")
    if build.returncode: raise RuntimeError("replay build failed")
    env = os.environ.copy()
    env["RAVEN_RUNNER"] = "tests/codex_route/replay"
    result = run([".raven/raven", "quint", "simulate", "tests/codex_route/Selection.qnt", "safe", "100", "30", "12345"], work / "raven.log", env)
    if result.returncode: raise RuntimeError("Raven simulation failed")
    match = re.search(r"^ITF directory (\S+)", result.stdout, re.M)
    if not match: raise RuntimeError("Raven did not report traces")
    traces = sorted((ROOT / match.group(1)).glob("*.itf.json"))
    if not traces: raise RuntimeError("Raven produced no traces")
    if run([str(binary), *map(str, traces)], work / "pristine.log").returncode: raise RuntimeError("pristine replay failed")
    trace = json.loads(traces[0].read_text())
    for field in ("decision", "route", "effort", "reason"):
        source = trace
        index = 0
        if field == "route":
            selected = next(((t, n) for p in traces for t in [json.loads(p.read_text())]
                             for n, row in enumerate(t["states"]) if row["op"] == "select"), None)
            if selected is None: raise RuntimeError("no selected transition for route mutation")
            source, index = selected
        changed = json.loads(json.dumps(source))
        changed["states"][index][field] = "mutation"
        path = work / f"mutation-{field}.itf.json"
        path.write_text(json.dumps(changed))
        result = run([str(binary), str(path)], work / f"mutation-{field}.log")
        if result.returncode == 0 or f"field {field}:" not in result.stdout:
            raise RuntimeError(f"mutation did not fail at {field}")
    if run([str(binary), *map(str, traces)], work / "restored.log").returncode: raise RuntimeError("restored replay failed")

if __name__ == "__main__":
    main()
