#!/usr/bin/env python3
"""Gate for odin/sessiondiff, the pure two-run comparison and its CLI.

Run through `.raven/raven builds run -- python -B odin/sessiondiff/check.py`
so RAVEN_RUN_DIR names private scratch. Stages are foreground commands run to
exit with their log path printed: boundary scan, Lean proof, checked and speed
unit tests, Quint check, named runs, invariant, simulation, production replay,
targeted mutant replay, then the real CLI fixture suite against debug, speed
and barrier builds. Standard library only. No network, no account.
"""
import os
from pathlib import Path
import re
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parents[2]
PKG = ROOT / "odin" / "sessiondiff"
sys.path.insert(0, str(ROOT / "scripts"))
from noko_simulation import run_dir, simulation_dir  # noqa: E402
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

if not os.environ.get("RAVEN_RUN_DIR"):
    sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
os.chdir(ROOT)
RUN = run_dir(ROOT) / "sessiondiff-check"
RUN.mkdir()
ATTR = "-custom-attribute:raven_checked,raven_wrap"
DEPS = ".agents/skills/odin-package-design/scripts/deps.py"
FAILURES = []
MUTANTS = ["drop_pins", "mixed_heads", "chains_only", "ignore_result", "reverse_sides"]
faults = fault_controls.wanted("verify:session-diff", fault_controls.defines(
    "SD_MUTANT", MUTANTS, 'odin/sessiondiff/replay'))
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


# 1. Boundary.
run("deps", ["python", "-B", DEPS, "odin/sessiondiff", "--require", "odin/flowrun", "--require", "odin/runstate",
             "--forbid", "odin/runhost", "--forbid", "odin/runstore", "--forbid", "odin/operator", "--forbid", "odin/cmd",
             "--forbid", "odin/flowapi", "--forbid", "odin/tui"])
run("deps-host", ["python", "-B", DEPS, "odin/cmd/noko", "--require", "odin/runhost", "--require", "odin/operator"])
IMPORT = re.compile(r'^\s*import\s+(?:\w+\s+)?"([^"]+)"', re.M)
for source in sorted(PKG.glob("*.odin")):
    for imp in IMPORT.findall(source.read_text()):
        allowed = imp in ("../flowrun", "../runstate", "base:runtime") or (
            source.name.endswith("_test.odin") and imp == "core:testing")
        require(allowed, f"{source.name} imports {imp}")

# 2. Lean.
run("lean", [".raven/raven", "lean", "prove", "odin/sessiondiff/proofs/Merge.lean"])

# 3. Native tests in both optimization modes, with bad memory failing the run.
for mode in check_modes.select(("none", "speed")):
    run(f"unit-{mode}", ["odin", "test", "odin/sessiondiff", "-vet", f"-o:{mode}", ATTR,
                         "-define:ODIN_TEST_THREADS=1", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
                         f"-out:{RUN}/unit-{mode}"])

# 4. Model.
spec = "odin/sessiondiff/sessiondiff.qnt"
traces = RUN / "traces"
traces.mkdir()
run("raven-quint-check", [".raven/raven", "quint", "check", spec])
run("quint-named-runs", ["quint", "test", spec, "--match", "_run$", "--backend", "rust", "--seed=12345",
                         "--out-itf", f"{traces}/{{test}}.itf.json"])
run("quint-invariant", ["quint", "run", spec, "--invariant=safe", "--max-samples=1000", "--max-steps=40",
                        "--seed=12345", "--backend", "rust", "--verbosity=1"])
ok, text = run("raven-simulate", [".raven/raven", "quint", "simulate", spec, "safe", "100", "40", "12345"])
simulated = None
if ok:
    try:
        simulated = simulation_dir(ROOT, text)
    except (ValueError, OSError) as exc:
        require(False, f"simulation validation: {exc}")

# 5. Production replay and targeted mutants.
NAMED = ["clean", "contention", "writer_blocked", "changed_result", "incompatible", "added_row", "stale_side",
         "mixed_generations", "late_edit", "replacement", "corrupt_side", "self",
         "post_fence_corrupt", "post_fence_replace", "pre_fence_damage"]
REGRESSIONS = sorted((PKG / "tests").glob("*.itf.json"))
VET = ["-vet", "-vet-packages:main,sessiondiff", ATTR]
exe = RUN / "replay"
built, _ = run("replay-build", ["odin", "build", "odin/sessiondiff/replay", *check_modes.plain(), *VET, f"-out:{exe}"])
if built:
    named = [traces / f"{n}_run.itf.json" for n in NAMED]
    if require(all(p.is_file() for p in named), "a named trace is missing"):
        run("replay-named", [exe, *named])
        if require(len(REGRESSIONS) >= 1, "the checked-in regression trace is missing"):
            run("replay-regressions", [exe, *REGRESSIONS])
        for m in MUTANTS if faults else ():
            mexe = RUN / f"replay-{m}"
            mb, _ = run(f"mutant-build-{m}", ["odin", "build", "odin/sessiondiff/replay", *check_modes.plain(), *VET,
                                              f"-define:SD_MUTANT={m}", f"-out:{mexe}"])
            if mb:
                run(f"mutant-rejected-{m}", [mexe, *named], expect=(1,))
    if simulated:
        files = sorted(simulated.glob("*.itf.json"))
        require(len(files) == 100, f"expected 100 simulated traces, found {len(files)}")
        run("replay-simulated", [exe, *files])

# 6. Real CLI fixtures against debug, speed and barrier builds.
builds = {}
for name, flags in check_modes.select((("debug", ["-o:none"]), ("speed", ["-o:speed"]),
                    ("barrier", ["-o:none", "-define:SESSION_DIFF_BARRIER=true"]))):
    out = RUN / f"noko-{name}"
    ok, _ = run(f"build-noko-{name}", ["odin", "build", "odin/cmd/noko", "-vet", "-vet-packages:main,operator,runhost,sessiondiff",
                                       *flags, f"-out:{out}"])
    if ok:
        builds[name] = out
if len(builds) == len(check_modes.select(("debug", "speed", "barrier"))):
    run("cli-fixtures", ["python", "-B", "odin/sessiondiff/tests/cli.py", builds["debug"], check_modes.path(builds, "speed"), builds["barrier"]])
else:
    require(False, "a noko build failed, so the CLI fixtures did not run")

# 7. Public consumer boundary.
run("deps-consumer", ["python", "-B", DEPS, "tests/sessiondiff_consumer", "--require", "odin/sessiondiff",
                      "--forbid", "odin/runhost", "--forbid", "odin/runstore"])
for mode in check_modes.select(("none", "speed")):
    run(f"consumer-{mode}", ["odin", "build", "tests/sessiondiff_consumer", "-vet", "-vet-packages:main", f"-o:{mode}",
                             f"-out:{RUN}/consumer-{mode}"])
    run(f"consumer-run-{mode}", [RUN / f"consumer-{mode}"])

if FAILURES:
    print("\nFAILED:", *FAILURES, sep="\n  ")
    sys.exit(1)
print("sessiondiff gate ok")
