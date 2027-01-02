#!/usr/bin/env python3
"""Drive the external adapter consumer and count launches from the peer's own record.

usage: consumer_check.py WORK_DIR CONSUMER_BINARY [CONSUMER_BINARY ...]
"""
import importlib.util
import os
import subprocess
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("protocol_route_check", HERE / "check.py")
check = importlib.util.module_from_spec(spec)
spec.loader.exec_module(check)

# scenario -> (expected first line, launches of the peer, peer scenario)
# Anything that must be refused before launch has zero launches and zero opens.
CASES = {
    "ok": (["None 1 1 1", "Duplicate_Dispatch 0 0 0"], 1),
    "route_mismatch": (["Authorization_Mismatch 0 0 0"], 0),
    "model_mismatch": (["Authorization_Mismatch 0 0 0"], 0),
    "model_default": (["Invalid_Model 0 0 0"], 0),
    "effort": (["Unsupported_Feature 0 0 0"], 0),
    "effort_medium": (["Unsupported_Feature 0 0 0"], 0),
    "tools": (["Tools_Unavailable 0 0 0"], 0),
    "feature": (["Unsupported_Feature 0 0 0"], 0),
    "system_prompt": (["Unsupported_Feature 0 0 0"], 0),
    "permission": (["Permission_Required 0 0 0"], 0),
    "blank": (["Invalid_Prompt 0 0 0"], 0),
    "cancelled": (["Cancelled 0 0 0"], 0),
    "foreign_route": (["Invalid_Driver 0 0 0"], 0),  # a route outside the five has no driver here
    "limits": (["Invalid_Limits 0 0 0"], 0),
    # Another route's entry point carries no driver for this grant, as for Antigravity.
    "foreign_claude": (["Invalid_Driver 0 0 0"], 0),
    "foreign_codex": (["Authorization_Mismatch 0 0 0"], 0),
    "wrong_grant_route": (["Authorization_Mismatch 0 0 0"], 0),
}


def main():
    work = Path(sys.argv[1]).resolve()
    work.mkdir(parents=True, exist_ok=True)
    root = Path(os.path.realpath(work))
    for binary in sys.argv[2:]:
        label = f"[{Path(binary).parent.name}]"
        for name, (expected, launches) in CASES.items():
            case = check.Case(root, "pi-rpc", "ok")
            done = subprocess.run([binary, name, str(case.exe), str(case.work), str(case.scratch), "consumer prompt ✓"],
                                  capture_output=True, text=True, timeout=60, env={"NOKO_PARENT_ONLY": "canary"})
            seen = len([r for r in case.observations() if r["kind"] == "start"])
            lines = done.stdout.splitlines()
            check.expect(done.returncode == 0 and lines == expected,
                         f"{label} {name}: exit {done.returncode}, {lines} != {expected}, {done.stderr[-300:]}")
            check.expect(seen == launches, f"{label} {name}: launcher started {seen} times, wanted {launches}")
            check.no_leftovers(case, f"{label} {name}")
        # A launcher that cannot be spawned. Pi only spawns at the prompt, so the
        # adapter has counted one attempt; the real launcher never ran, every open is
        # closed and nothing is left behind.
        case = check.Case(root, "pi-rpc", "ok")
        done = subprocess.run([binary, "spawn_failure", str(case.exe), str(case.work), str(case.scratch), "x"],
                              capture_output=True, text=True, timeout=60)
        parts = done.stdout.split()
        check.expect(done.returncode == 0 and len(parts) == 4 and parts[0] != "None" and parts[1] == parts[3] and int(parts[2]) <= 1,
                     f"{label} spawn_failure: {done.stdout!r} {done.stderr[-300:]}")
        check.expect(not case.obs.exists(), f"{label} spawn_failure: the real launcher ran")
        check.no_leftovers(case, f"{label} spawn_failure")
        # Allocation faults at every position of the grant.
        case = check.Case(root, "pi-rpc", "ok")
        done = subprocess.run([binary, "faults", str(case.exe), str(case.work), str(case.scratch), "x"],
                              capture_output=True, text=True, timeout=60)
        check.expect(done.returncode == 0 and done.stdout.strip() == "faults ok", f"{label} faults: {done.stdout!r} {done.stderr[-300:]}")
        check.expect(not case.obs.exists(), f"{label} faults: a launcher ran")
    if check.FAILURES:
        sys.exit(1)
    print("Protocol route consumer passed")


main()
