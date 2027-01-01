#!/usr/bin/env python3
"""Gate for the local `noko loop` reads (docs/migration/noko-loop-read-commands.md).

Run through `.raven/raven builds run -- python -B tests/loop_cli/check.py` so
RAVEN_RUN_DIR names private scratch for builds, traces and mutants. Synthetic
CLI stores live in a private run directory below the odin_paths.py build root.
Every stage is a foreground command. Its status and complete log path are
printed. Standard library only, no network.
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
RUN = run_dir(ROOT) / "loop-cli-check"
RUN.mkdir()
DEPS = ".agents/skills/odin-package-design/scripts/deps.py"
# Provider and service packages that the pure package and its consumer must not reach.
NO_EFFECT = [arg for name in ("adapter", "aicli", "connectors", "serviceapi", "servingadmission")
             for arg in ("--forbid", f"odin/{name}")]
PKG = ROOT / "odin/loopcli"
SPEC = "odin/loopcli/loop_cli.qnt"
SEED = "12345"
NAMED = ["success", "skipped_grant", "wrong_identity", "stale_second", "late_fence", "failed_close",
         "repeated_publish", "filter_then_limit", "off_page", "pending_pass", "rejection_precedence"]
# Marker of the production line, its replacement and the witness that must diverge.
MUTANTS = {
    "identity": ("identical := true || same_identity(p.grants[slot], facts)", "wrong_identity"),
    "complete": ("complete := p.batch.opened || full == 0", "skipped_grant"),
    "close": ("return lv.batch_settle(&p.batch, closed || true)", "failed_close"),
    "page": ("n, ok := lv.page(sessions[:min(len(sessions), filter.limit)], filter, &out.selected)",
             "filter_then_limit"),
    # Unused slots of the zeroed page name index 0, so this totals one row per session.
    "totals": ("count, gates, counted := lv.totals(sessions, out.selected[:len(sessions)])", "off_page"),
    "pass": ("case .Passed: review, accept = true, true", "pending_pass"),
}
faults = fault_controls.wanted("verify:loop-cli", [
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
    ok, _ = run(f"build-{label}", ["python", "-IB", str(ROOT / "scripts/noko_artifact.py"), "build", "--", "odin", "build", package, "-vet", *flags, f"-out:{exe}"])
    return exe if ok else None


# 1. Package boundaries.
run("deps-pure", ["python", "-B", DEPS, "odin/loopcli", "--require", "odin/loopviews", "--forbid", "odin/runhost",
                  "--forbid", "odin/runstore", "--forbid", "odin/cmd", "--forbid", "odin/flowapi",
                  "--forbid", "vendor", *NO_EFFECT])
run("deps-command", ["python", "-B", DEPS, "odin/cmd/noko", "--require", "odin/loopcli", "--require",
                     "odin/loopviews", "--require", "odin/runhost"])
run("deps-consumer", ["python", "-B", DEPS, "tests/loop_cli/consumer", "--require", "odin/loopcli",
                      "--forbid", "odin/runhost", "--forbid", "odin/runstore", "--forbid", "vendor", *NO_EFFECT])

# 2. Unit tests with an exact count, the external consumer and the private probe.
for mode in check_modes.select(("none", "speed")):
    ok, out = run(f"unit-{mode}", ["odin", "test", "tests/loop_cli/unit", "-vet", f"-o:{mode}",
                                   "-define:ODIN_TEST_THREADS=1", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
                                   f"-out:{RUN}/unit-{mode}"])
    require(ok and re.search(r"Finished 6 tests", out) is not None, f"unit-{mode} did not run exactly 6 tests")
    exe = build(f"consumer-{mode}", "tests/loop_cli/consumer", "-vet-packages:main", f"-o:{mode}")
    if exe:
        ok, out = run(f"consumer-run-{mode}", [exe])
        require(ok and "loopcli consumer ok" in out, f"consumer-{mode} did not report success")
ok, out = run("private-probe", ["odin", "check", "tests/loop_cli/private_probe"], expect=(1,))
require(ok and "'render' is not exported by 'lc'" in out, "the private probe failed for another reason")

# 3. Lean page law.
proof = (PKG / "proofs/Page.lean").read_text()
require(re.search(r"\b(sorry|axiom|admit|extern)\b", proof) is None, "the proof uses sorry, axiom, admit or FFI")
run("lean", [".raven/raven", "lean", "prove", "odin/loopcli/proofs/Page.lean"])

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

replay = build("replay", "tests/loop_cli/replay", "-vet-packages:main,loopcli")
named = [traces / f"{n}_run.itf.json" for n in NAMED]
require(all(p.is_file() for p in named) and len(list(traces.glob("*_run.itf.json"))) == len(NAMED),
        f"expected exactly {len(NAMED)} witness traces")
if replay:
    run("replay-named", [replay, *named])
    regressions = sorted((ROOT / "tests/loop_cli").glob("*.itf.json"))
    if regressions:
        run("replay-regressions", [replay, *regressions])
    if simulated:
        run("replay-simulated", [replay, *sorted(simulated.glob("*.itf.json"))])

# 5. Mutants of private copies of the consumer. A compile error is a failure,
# never a detection. The shared provider and vendor trees are linked, not copied.
sources = sorted(PKG.glob("*.odin"))
for name, (replacement, witness) in MUTANTS.items() if faults else ():
    base = RUN / f"mutant-{name}"
    (base / "odin/loopcli").mkdir(parents=True)
    (base / "tests/loop_cli/replay").mkdir(parents=True)
    (base / "odin/loopviews").symlink_to(ROOT / "odin/loopviews", target_is_directory=True)
    (base / "vendor").symlink_to(ROOT / "vendor", target_is_directory=True)
    shutil.copyfile(ROOT / "tests/loop_cli/replay/main.odin", base / "tests/loop_cli/replay/main.odin")
    marker = f"// {name}"
    hits = 0
    for source in sources:
        lines = source.read_text().split("\n")
        for i, line in enumerate(lines):
            if line.endswith(marker):
                indent = line[:len(line) - len(line.lstrip())]
                lines[i] = indent + replacement
                hits += 1
        (base / "odin/loopcli" / source.name).write_text("\n".join(lines))
    if not require(hits == 1, f"mutant {name} matched {hits} lines"):
        continue
    exe = RUN / f"replay-{name}"
    built, _ = run(f"build-mutant-{name}", ["odin", "build", base / "tests/loop_cli/replay", *check_modes.plain(), f"-out:{exe}"])
    if built:
        ok, out = run(f"mutant-{name}", [exe, traces / f"{witness}_run.itf.json"], expect=(1,))
        require(ok and "STATE_MISMATCH" in out, f"mutant {name} was not detected at {witness}")

# 6. Real debug and speed executables over synthetic private stores.
producer = build("producer", "tests/graphql_loop_views/producer", "-vet-packages:main")
binaries = [build("noko-debug", "odin/cmd/noko", "-vet-packages:main,loopcli", "-debug")]
if check_modes.release():
    binaries.append(build("noko-speed", "odin/cmd/noko", "-vet-packages:main,loopcli", "-o:speed"))
if producer and all(binaries):
    scratch = Path(tempfile.mkdtemp(prefix="run.", dir=build_dir(ROOT)))
    try:
        env = dict(os.environ, TMPDIR=str(scratch), TMP=str(scratch), TEMP=str(scratch))
        run("cli-cases", ["python", "-B", "tests/loop_cli/cli_cases.py", producer, *binaries], env=env)
    finally:
        shutil.rmtree(scratch)

if FAILURES:
    print("\nFAILED:\n" + "\n".join(f"  {f}" for f in FAILURES), flush=True)
    sys.exit(1)
print(f"\nloop cli gate ok: {COUNTER[0]} commands, seed {SEED}, logs in {RUN}", flush=True)
