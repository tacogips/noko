#!/usr/bin/env python3
"""usage: check.py CONSUMER_BINARY. Denied turns reach no clock, poll or dial."""
import subprocess
import sys

result = subprocess.run([sys.argv[1]], capture_output=True, text=True, timeout=30, env={})
lines = result.stdout.splitlines()
bad = []
if result.returncode or result.stderr or len(lines) != 25:
    bad.append(f"exit {result.returncode} lines {len(lines)} {result.stderr[:200]}")
for line in lines:
    if line.split()[-2:] != ["0", "0"]:
        bad.append(f"effect before denial: {line}")
    if " public " in line:
        if "Capability_Blocked" not in line:
            bad.append(f"public turn not blocked: {line}")
    elif "Authorization_Mismatch" not in line and "Invalid_Driver" not in line:
        bad.append(f"unexpected reason: {line}")
if bad:
    print("\n".join(bad), file=sys.stderr)
    sys.exit(1)
print("http turns consumer ok")
