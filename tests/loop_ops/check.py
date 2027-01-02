#!/usr/bin/env python3
"""Gate for `noko loop diff|promote|recover|start` (docs/migration/noko-legacy-loop-ops.md).

Run through `.raven/raven builds run -- python -B tests/loop_ops/check.py` so
RAVEN_RUN_DIR names private scratch for builds, traces and mutants. Synthetic
CLI stores live in a private run directory below the odin_paths.py build root.
Standard library only, no network.
"""
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
from noko_simulation import run_dir, simulation_dir  # noqa: E402
from odin_paths import build_dir  # noqa: E402
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

if not os.environ.get("RAVEN_RUN_DIR"):
    sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
os.chdir(ROOT)
RUN = run_dir(ROOT) / "loop-ops-check"
RUN.mkdir()
DEPS = ".agents/skills/odin-package-design/scripts/deps.py"
PKG = ROOT / "odin/loopops"
SPEC = "odin/loopops/model.qnt"
SEED = "12345"
ALLOWED_IMPORTS = {"core:mem", "core:strings", "../loopviews"}
NAMED = ["conflict", "missing_selector", "gate_resolution", "missing_baseline", "baseline_sources", "absent_loop",
         "advisory_warning", "incomplete_loop", "endpoint", "local_routes"]
UNIT_TESTS = 10
COMMAND_TESTS = ["main.loop_ops_reads_only_bounded_regular_files", "main.loop_ops_words_stay_outside_loop_reads"]
# Marker of the production line, its replacement and the witness that must diverge.
MUTANTS = {
    "conflict": ("if false && has_step && has_gate { return .Conflicting_Selector }", "conflict"),
    "missing-baseline": ("return 0, .None", "missing_baseline"),
    "absent-loop": ("if !meta.present { return {ready = true} }", "absent_loop"),
    "endpoint": ("if false { return .Standalone, .Remote_Unsupported }", "endpoint"),
    "ready": ("report.ready = report.n == 0 && len(report.warnings) == 0", "advisory_warning"),
}
faults = fault_controls.wanted("verify:loop-ops", [
    (name, tuple(sorted(PKG.glob("*.odin"))), f"// {name}\n") for name in MUTANTS
])
FAILURES = []
COUNTER = [0]


def run(label, cmd, expect=(0,), env=None, timeout=1800):
    COUNTER[0] += 1
    log = RUN / f"{COUNTER[0]:02d}-{label}.log"
    cmd = [str(c) for c in cmd]
    started = time.monotonic()
    try:
        p = subprocess.run(cmd, cwd=ROOT, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL,
                           env=env, timeout=timeout)
        code, out = p.returncode, p.stdout
    except subprocess.TimeoutExpired as e:
        code, out = -9, (e.stdout or b"") + b"\nTIMEOUT\n"
    log.write_bytes(b"$ " + " ".join(cmd).encode() + b"\n" + out + f"\n[exit {code}]\n".encode())
    ok = code in expect
    print(f"{'ok  ' if ok else 'FAIL'} {label}: exit {code} in {time.monotonic() - started:.1f}s log: {log}", flush=True)
    text = out.decode("utf-8", "replace")
    if not ok:
        FAILURES.append(f"{label}: exit {code}, log {log}")
        print(text[-4000:], flush=True)
    return ok, text


def require(condition, what):
    if not condition:
        FAILURES.append(what)
        print(f"FAIL {what}", flush=True)
    return condition


def build(label, package, *flags):
    exe = RUN / label
    ok, _ = run(f"build-{label}", ["odin", "build", package, "-vet", *flags, f"-out:{exe}"])
    return exe if ok else None


# 1. Package boundaries.
imports = set()
for source in PKG.glob("*.odin"):
    if not source.name.endswith("_test.odin"):
        imports |= set(re.findall(r'^import (?:\w+ )?"([^"]+)"', source.read_text(), re.M))
require(imports == ALLOWED_IMPORTS, f"loopops imports {sorted(imports)}")
run("deps-pure", ["python", "-B", DEPS, "odin/loopops", "--require", "odin/loopviews",
                  "--forbid", "odin/runhost", "--forbid", "odin/loopbaseline", "--forbid", "odin/planhost",
                  "--forbid", "vendor"])
run("deps-command", ["python", "-B", DEPS, "odin/cmd/noko", "--require", "odin/loopops", "--require", "odin/runhost"])
ok, out = run("private-probe", ["odin", "check", "tests/loop_ops/private_probe"], expect=(1,))
require(ok and "'parse_json' is not exported by 'lo'" in out, "the private probe failed for another reason")

# 2. Lean decision laws.
proof = (PKG / "proofs/LoopOps.lean").read_text()
require(re.search(r"\b(sorry|axiom|admit|extern)\b", proof) is None, "the proof uses sorry, axiom, admit or FFI")
ok, out = run("lean", [".raven/raven", "lean", "prove", "odin/loopops/proofs/LoopOps.lean"])
require(ok and "warning:" not in out, "the proof has warnings")

# 3. Unit tests with exact counts in checked and optimized modes.
for mode in check_modes.select(("none", "speed")):
    memory = ["-define:ODIN_TEST_THREADS=1", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", f"-o:{mode}"]
    ok, out = run(f"unit-{mode}", ["odin", "test", "odin/loopops", "-vet", *memory, f"-out:{RUN}/unit-{mode}"])
    require(ok and re.search(rf"Finished {UNIT_TESTS} tests", out) is not None,
            f"unit-{mode} did not run exactly {UNIT_TESTS} tests")
    ok, out = run(f"command-{mode}", ["odin", "test", "odin/cmd/noko", "-vet-packages:main", *memory,
                                      f"-define:ODIN_TEST_NAMES={','.join(COMMAND_TESTS)}",
                                      f"-out:{RUN}/command-{mode}"])
    require(ok and re.search(rf"Finished {len(COMMAND_TESTS)} tests", out) is not None,
            f"command-{mode} did not run exactly {len(COMMAND_TESTS)} tests")

# 4. Model, witnesses, seeded traces and production replay.
traces = RUN / "traces"
traces.mkdir()
run("quint-check", [".raven/raven", "quint", "check", SPEC])
run("quint-witnesses", ["quint", "test", SPEC, "--match", "_run$", "--backend", "rust", f"--seed={SEED}",
                        "--out-itf", f"{traces}/{{test}}.itf.json"])
run("quint-invariant", ["quint", "run", SPEC, "--invariant=safe", "--max-samples=1000", "--max-steps=12",
                        f"--seed={SEED}", "--backend", "rust", "--verbosity=1"])
ok, text = run("quint-simulate", [".raven/raven", "quint", "simulate", SPEC, "safe", "100", "12", SEED])
simulated = None
if ok:
    try:
        simulated = simulation_dir(ROOT, text)
    except (ValueError, OSError) as exc:
        require(False, f"simulation validation: {exc}")

replay = build("replay", "tests/loop_ops/replay", "-vet-packages:main,loopops", *check_modes.plain())
named = [traces / f"{n}_run.itf.json" for n in NAMED]
require(all(p.is_file() for p in named) and len(list(traces.glob("*_run.itf.json"))) == len(NAMED),
        f"expected exactly {len(NAMED)} witness traces")
if replay:
    run("replay-named", [replay, *named])
    regressions = sorted((ROOT / "tests/loop_ops").glob("*.itf.json"))
    if regressions:
        run("replay-regressions", [replay, *regressions])
    if simulated:
        run("replay-simulated", [replay, *sorted(simulated.glob("*.itf.json"))])

# 5. Mutants of private copies of the decisions. A compile error is a failure,
# never a detection.
sources = sorted(p for p in PKG.glob("*.odin") if not p.name.endswith("_test.odin"))
for name, (replacement, witness) in MUTANTS.items() if faults else ():
    base = RUN / f"mutant-{name}"
    (base / "odin/loopops").mkdir(parents=True)
    (base / "tests/loop_ops/replay").mkdir(parents=True)
    (base / "odin/loopviews").symlink_to(ROOT / "odin/loopviews", target_is_directory=True)
    (base / "vendor").symlink_to(ROOT / "vendor", target_is_directory=True)
    shutil.copyfile(ROOT / "tests/loop_ops/replay/main.odin", base / "tests/loop_ops/replay/main.odin")
    marker = f"// {name}"
    hits = 0
    for source in sources:
        lines = source.read_text().split("\n")
        for i, line in enumerate(lines):
            if line.endswith(marker):
                indent = line[:len(line) - len(line.lstrip())]
                lines[i] = indent + replacement
                hits += 1
        (base / "odin/loopops" / source.name).write_text("\n".join(lines))
    if not require(hits == 1, f"mutant {name} matched {hits} lines"):
        continue
    exe = RUN / f"replay-{name}"
    built, _ = run(f"build-mutant-{name}", ["odin", "build", base / "tests/loop_ops/replay", *check_modes.plain(), f"-out:{exe}"])
    if built:
        ok, out = run(f"mutant-{name}", [exe, traces / f"{witness}_run.itf.json"], expect=(1,))
        require(ok and "STATE_MISMATCH" in out, f"mutant {name} was not detected at {witness}")

# 6. Real debug and speed executables over synthetic private stores.
binaries = [build("noko-debug", "odin/cmd/noko", "-vet-packages:main,loopops", "-debug")]
if check_modes.release():
    binaries.append(build("noko-speed", "odin/cmd/noko", "-vet-packages:main,loopops", "-o:speed"))
if all(binaries):
    scratch = Path(tempfile.mkdtemp(prefix="run.", dir=build_dir(ROOT)))
    try:
        env = dict(os.environ, TMPDIR=str(scratch), TMP=str(scratch), TEMP=str(scratch))
        run("cli-cases", ["python", "-B", "tests/loop_ops/cli_cases.py", *binaries], env=env)
    finally:
        shutil.rmtree(scratch)

if FAILURES:
    print("\nFAILED:\n" + "\n".join(f"  {f}" for f in FAILURES), flush=True)
    sys.exit(1)
print(f"\nloop ops gate ok: {COUNTER[0]} commands, seed {SEED}, logs in {RUN}", flush=True)
