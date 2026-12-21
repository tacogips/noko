#!/usr/bin/env python3
"""Direct import boundaries of the local Cursor route.

Compiler closure checks (deps.py) prove who is reachable. This script proves who
imports whom directly, so the chain host -> aicli -> adapter -> cursor cannot be
shortcut. Test files are ignored for production rules and listed separately.
Run from the repository root.
"""
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
IMPORT = re.compile(r'^\s*import\s+(?:\w+\s+)?"([^"]+)"', re.M)


def imports(path):
    return [str((path.parent / m).resolve().relative_to(ROOT)) if m.startswith(".") else m
            for m in IMPORT.findall(path.read_text())]


def production(directory):
    return sorted(p for p in (ROOT / directory).glob("*.odin") if not p.name.endswith("_test.odin"))


def main():
    failures = []

    def forbid(directory, banned, only=None):
        for path in production(directory):
            if only and path.name not in only:
                continue
            for target in imports(path):
                if any(target == b or target.startswith(b + "/") for b in banned):
                    failures.append(f"{path.relative_to(ROOT)} imports {target}")

    def require(path, wanted):
        text = [i for i in imports(ROOT / path)]
        if wanted not in text:
            failures.append(f"{path} must import {wanted}")

    require("odin/cmd/noko/main.odin", "odin/aicli")
    require("odin/aicli/host_darwin.odin", "odin/adapter")
    require("odin/adapter/cursor_darwin.odin", "vendor/miko/cursor")
    # Only the adapter's Cursor runner imports the driver.
    for directory in ("odin/aicli", "odin/cmd/noko", "tests/local_cursor/consumer", "odin/cliargs"):
        forbid(directory, ["vendor/miko/cursor"])
    for path in production("odin/adapter"):
        if path.name != "cursor_darwin.odin" and "vendor/miko/cursor" in imports(path):
            failures.append(f"{path.relative_to(ROOT)} imports the Cursor driver")
    # The adapter and the consumer stay free of the CLI.
    forbid("odin/adapter", ["odin/aicli", "odin/cliargs"])
    forbid("tests/local_cursor/consumer", ["odin/aicli", "odin/cliargs"])
    # cliargs knows neither Miko nor the adapter.
    forbid("odin/cliargs", ["vendor/miko", "odin/adapter"])
    # The neutral Miko agent package imports no provider.
    forbid("vendor/miko/agent", [f"vendor/miko/{n}" for n in ("claude", "codex", "cursor", "acp", "pi_rpc")])
    for failure in failures:
        print(f"import boundary: {failure}", file=sys.stderr)
    if failures:
        sys.exit(1)
    print("Local Cursor import boundaries passed")


if __name__ == "__main__":
    main()
