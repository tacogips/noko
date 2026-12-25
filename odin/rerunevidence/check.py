#!/usr/bin/env python3
"""Gate for odin/rerunevidence, the pure latest-attempt carry decision.

Run through `.raven/raven builds run -- python -B odin/rerunevidence/check.py`
so RAVEN_RUN_DIR names private scratch. Stages are foreground commands run to
exit with their log path printed: boundary scan, Lean proof and checked and
speed unit tests, then the Quint model with production replay and mutants from
model_check.py. The native and real binary suites run after this script
in the verify:rerun-evidence task and are not claimed by this script. Standard library only. No network, no account.
"""
import os
from pathlib import Path
import re
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parents[2]
PKG = ROOT / "odin" / "rerunevidence"
sys.path.insert(0, str(ROOT / "scripts"))
from noko_simulation import run_dir  # noqa: E402
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402

if not os.environ.get("RAVEN_RUN_DIR"):
    sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
os.chdir(ROOT)
RUN = run_dir(ROOT) / "rerunevidence-check"
RUN.mkdir()
ATTR = "-custom-attribute:raven_checked,raven_wrap"
DEPS = ".agents/skills/odin-package-design/scripts/deps.py"
FAILURES = []
COUNTER = [0]


def run(label, cmd, expect=(0,), timeout=1800):
    COUNTER[0] += 1
    log = RUN / f"{COUNTER[0]:02d}-{label}.log"
    cmd = [str(c) for c in cmd]
    started = time.monotonic()
    try:
        p = subprocess.run(cmd, cwd=ROOT, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL,
                           timeout=timeout)
        code, out = p.returncode, p.stdout
    except subprocess.TimeoutExpired as e:
        code, out = -9, (e.stdout or b"") + b"\nTIMEOUT\n"
    log.write_bytes(b"$ " + " ".join(cmd).encode() + b"\n" + out + f"\n[exit {code}]\n".encode())
    ok = code in expect
    print(f"{'ok  ' if ok else 'FAIL'} {label}: exit {code} in {time.monotonic() - started:.1f}s log: {log}", flush=True)
    if not ok:
        FAILURES.append(f"{label}: exit {code}, log {log}")
    return ok, out.decode("utf-8", "replace")


def require(cond, what):
    if not cond:
        FAILURES.append(what)
        print(f"FAIL {what}", flush=True)
    return cond


# 1. Boundary. The package is pure and imports only core test support.
run("deps", ["python", "-B", DEPS, "odin/rerunevidence", "--forbid", "odin/runhost", "--forbid", "odin/runstore",
             "--forbid", "odin/operator", "--forbid", "odin/cmd", "--forbid", "odin/flowapi", "--forbid", "odin/tui"])
IMPORT = re.compile(r'^\s*import\s+(?:\w+\s+)?"([^"]+)"', re.M)
sources = sorted(PKG.glob("*.odin"))
require(len(sources) >= 3, "rerunevidence sources missing")
for source in sources:
    for imp in IMPORT.findall(source.read_text()):
        allowed = source.name.endswith("_test.odin") and imp == "core:testing"
        require(allowed, f"{source.name} imports {imp}")

# 2. Lean. A placeholder or added axiom fails the gate.
proof = PKG / "proofs" / "Carry.lean"
text = proof.read_text()
require(not re.search(r"\b(sorry|admit|axiom)\b", re.sub(r"--[^\n]*", "", text)), "Carry.lean has a placeholder or axiom")
run("lean", [".raven/raven", "lean", "prove", "odin/rerunevidence/proofs/Carry.lean"])

# 3. Native tests in both optimization modes, with bad memory failing the run.
for mode in check_modes.select(("none", "speed")):
    ok, out = run(f"unit-{mode}", ["odin", "test", "odin/rerunevidence", "-vet", *(["-debug"] if mode == "none" else []), f"-o:{mode}", ATTR,
                                   "-define:ODIN_TEST_THREADS=1", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
                                   f"-out:{RUN}/unit-{mode}"])
    require(ok and "Finished 13 tests" in out, f"unit-{mode} did not finish all 13 tests")

# 4. Quint model, seeded traces, production replay and targeted mutants. The
# stages live in model_check.py, which also runs alone.
sys.path.insert(0, str(PKG))
import model_check  # noqa: E402

model_check.stages(ROOT, RUN, run, require)

if FAILURES:
    print("\n".join(["FAILED"] + FAILURES))
    sys.exit(1)
print(f"rerunevidence gate passed, logs in {RUN}")
