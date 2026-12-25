#!/usr/bin/env python3
"""Gate for `noko workflow checkout|create` (`mise run verify:workflow-copy`).

Run through `.raven/raven builds run -- python -B odin/workflowcopy/check.py`
so RAVEN_RUN_DIR names private scratch. Every stage is a foreground command run
to exit. Its command line, exit status and complete log path are printed.
Standard library only. No network, account or desktop.
"""
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
from noko_simulation import run_dir, simulation_dir  # noqa: E402
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402

if not os.environ.get("RAVEN_RUN_DIR"):
    sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
os.chdir(ROOT)
RUN = Path(tempfile.mkdtemp(prefix="workflow-copy-", dir=run_dir(ROOT))).resolve()
SCRATCH = RUN / "scratch"
SCRATCH.mkdir(mode=0o700)
ENV = dict(os.environ, TMPDIR=str(SCRATCH), TMP=str(SCRATCH), TEMP=str(SCRATCH))
DEPS = ".agents/skills/odin-package-design/scripts/deps.py"
PKG = ROOT / "odin" / "workflowcopy"
TEST_FLAGS = ["-define:ODIN_TEST_THREADS=1", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true"]
FAILURES = []
COUNTER = [0]


def run(label, cmd, expect=(0,), timeout=1800):
    COUNTER[0] += 1
    log = RUN / f"{COUNTER[0]:02d}-{label}.log"
    cmd = [str(c) for c in cmd]
    started = time.monotonic()
    try:
        p = subprocess.run(cmd, cwd=ROOT, env=ENV, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                           stdin=subprocess.DEVNULL, timeout=timeout)
        code, out = p.returncode, p.stdout
    except subprocess.TimeoutExpired as e:
        code, out = -9, (e.stdout or b"") + b"\nTIMEOUT\n"
    log.write_bytes(b"$ " + " ".join(cmd).encode() + b"\n" + out + f"\n[exit {code}]\n".encode())
    ok = code in expect
    print(f"{'ok  ' if ok else 'FAIL'} {label}: exit {code} in {time.monotonic() - started:.1f}s log: {log}", flush=True)
    text = out.decode("utf-8", "replace")
    if not ok:
        print(text[-6000:], flush=True)
        FAILURES.append(f"{label}: exit {code}, log {log}")
    return ok, text


def require(cond, what):
    if not cond:
        FAILURES.append(what)
        print(f"FAIL {what}", flush=True)
    return cond


def deps(label, entry, require_dirs=(), forbid_dirs=()):
    cmd = ["python", "-B", DEPS, entry]
    for d in require_dirs:
        cmd += ["--require", d]
    for d in forbid_dirs:
        cmd += ["--forbid", d]
    run(label, cmd)


# 1. Package boundaries, import scan and hardcoded fixture values.
deps("deps-policy", "odin/workflowcopy", forbid_dirs=(
    "odin/workflowcopy/local", "odin/catalog", "odin/cmd", "odin/planhost", "odin/flowplan", "vendor/hako", "vendor/miko"))
deps("deps-local", "odin/workflowcopy/local", require_dirs=("odin/workflowcopy",),
     forbid_dirs=("odin/catalog", "odin/cmd", "odin/planhost", "vendor/hako", "vendor/miko"))
deps("deps-host", "odin/cmd/noko", require_dirs=("odin/catalog", "odin/workflowcopy", "odin/workflowcopy/local"))
deps("deps-consumer", "tests/workflow_copy/consumer", require_dirs=("odin/workflowcopy/local",),
     forbid_dirs=("odin/catalog", "odin/cmd"))
deps("deps-replay", "odin/workflowcopy/replay", require_dirs=("odin/workflowcopy", "vendor/raven/quint-odin"),
     forbid_dirs=("odin/workflowcopy/local", "odin/catalog", "odin/cmd"))
IMPORT = re.compile(r'^\s*import\s+(?:\w+\s+)?"([^"]+)"', re.M)
policy = [p for p in PKG.glob("*.odin") if not p.name.endswith("_test.odin")]
require(len(policy) == 2, f"unexpected policy sources {policy}")
for source in policy:
    for imp in IMPORT.findall(source.read_text()):
        require(imp == "core:mem", f"{source.name} imports {imp}")
production = [*policy, *(PKG / "local").glob("*.odin"), *(ROOT / "odin/cmd/noko").glob("workflow_copy*.odin")]
require(sorted(p.name for p in production) == ["identity.odin", "policy.odin", "publish_darwin.odin", "tree_darwin.odin",
                                              "workflow_copy_args.odin", "workflow_copy_darwin.odin"],
        f"unexpected production sources {production}")
for source in production:
    text = source.read_text()
    for fixture in ("newname", "checked-out", "alias-a", "wfc-", "NOKO_TEST", "/Users/", "/Volumes/"):
        require(fixture not in text, f"{source.name} holds the fixture value {fixture}")

# 2. Private helpers stay inaccessible.
ok, out = run("private-probe", ["odin", "build", "tests/workflow_copy/probe_private", *check_modes.plain(), "-vet", "-max-error-count:20",
                                f"-out:{RUN}/probe-private"], expect=(1,))
for name in ("walk", "retire", "restore", "remove_empty", "write_file", "Job"):
    require(f"'{name}' is not exported" in out, f"the private probe did not refuse {name}")

# 3. Lean, with an axiom audit.
ok, out = run("lean", [".raven/raven", "lean", "prove", "odin/workflowcopy/proofs/WorkflowCopy.lean"])
proof = (PKG / "proofs" / "WorkflowCopy.lean").read_text()
for banned in ("sorry ", "admit", "native_decide", "\naxiom "):
    require(banned not in proof.split("namespace WorkflowCopy", 1)[1], f"the proof uses {banned.strip()}")

# 4. Native tests with an exact count in both modes, and the vetted publisher.
run("vet-local", ["odin", "check", "odin/workflowcopy/local", "-vet", "-no-entry-point"])
for mode in check_modes.select(("none", "speed")):
    ok, out = run(f"unit-{mode}", ["odin", "test", "odin/workflowcopy", "-vet", f"-o:{mode}", *TEST_FLAGS,
                                   f"-out:{RUN}/unit-{mode}"])
    require("Finished 7 tests" in out, f"unit-{mode} did not finish exactly 7 tests")

# 5. Model, witnesses, invariant, production replay and mutants.
spec = "odin/workflowcopy/workflowcopy.qnt"
traces = RUN / "traces"
traces.mkdir()
NAMED = ["checkout_new", "create_rename", "create_same_name", "replace_current", "replace_prior", "exists", "foreign",
         "extra", "user_scope", "unbound", "stale_select", "stale_publish", "race", "edited_target",
         "rollback_exchange", "rollback_withdraw", "blocked_restore", "interrupt"]
run("raven-quint-check", [".raven/raven", "quint", "check", spec])
run("quint-named-runs", ["quint", "test", spec, "--match", "_run$", "--backend", "rust", "--seed=12345",
                         "--out-itf", f"{traces}/{{test}}.itf.json"])
run("quint-invariant", ["quint", "run", spec, "--invariant=safe", "--max-samples=1000", "--max-steps=20",
                        "--seed=12345", "--backend", "rust", "--verbosity=1"])
ok, text = run("raven-simulate", [".raven/raven", "quint", "simulate", spec, "safe", "100", "20", "12345"])
simulated = None
if ok:
    try:
        simulated = simulation_dir(ROOT, text)
    except (ValueError, OSError) as exc:
        require(False, f"simulation validation: {exc}")

replay = RUN / "replay"
built, _ = run("replay-build", ["odin", "build", "odin/workflowcopy/replay", *check_modes.plain(), "-vet", "-vet-packages:main,workflowcopy",
                                f"-out:{replay}"])
named = [traces / f"{n}_run.itf.json" for n in NAMED]
if built and require(all(p.is_file() for p in named), "a named trace is missing"):
    run("replay-named", [replay, *named])
    if simulated:
        files = sorted(simulated.glob("*.itf.json"))
        require(len(files) == 100, f"expected 100 simulated traces, found {len(files)}")
        if files:
            run("replay-simulated", [replay, *files])

    def altered(src, name, edit):
        data = json.loads((traces / src).read_text())
        edit(data["states"])
        path = RUN / name
        path.write_text(json.dumps(data))
        return path

    bad = altered("checkout_new_run.itf.json", "m-leaf.json", lambda s: s[-1]["s"].__setitem__("leaf", "absent"))
    ok, out = run("reject-leaf", [replay, bad], expect=(1,))
    require("STATE_MISMATCH" in out, "an altered leaf was not reported")
    bad = altered("checkout_new_run.itf.json", "m-op.json", lambda s: s[1]["inp"].__setitem__("op", "unknown"))
    ok, out = run("reject-op", [replay, bad], expect=(1,))
    require("DECODE" in out, "an unknown operation was not a decode fault")

    for mutant, trace in (("sequence", "stale_select"), ("scope", "user_scope"), ("nested", "create_rename"),
                          ("extra", "extra"), ("race", "race"), ("rollback", "rollback_exchange")):
        exe = RUN / f"replay-mutant-{mutant}"
        mb, _ = run(f"mutant-build-{mutant}", ["odin", "build", "odin/workflowcopy/replay", *check_modes.plain(),
                                               f"-define:WFC_MUTANT={mutant}", f"-out:{exe}"])
        if mb:
            ok, out = run(f"mutant-diverges-{mutant}", [exe, traces / f"{trace}_run.itf.json"], expect=(1,))
            require("STATE_MISMATCH" in out, f"the {mutant} mutant did not report a state mismatch")
    run("replay-restored", [replay, *named])

# 6. Publisher faults, races and interruption through an independent consumer,
#    then the real CLI, both without any probe in the shipped sources.
binaries = []
for mode in check_modes.select(("none", "speed")):
    consumer = RUN / f"consumer-{mode}"
    # The fault table exists only in this consumer. The CLI builds below never define it.
    ok, _ = run(f"consumer-build-{mode}", ["odin", "build", "tests/workflow_copy/consumer", "-vet",
                                           "-vet-packages:main", "-define:WFC_FAULTS=true", f"-o:{mode}",
                                           f"-out:{consumer}"])
    if ok:
        run(f"consumer-{mode}", ["python", "-B", "tests/workflow_copy/consumer_check.py", consumer])
    noko = RUN / f"noko-{mode}"
    ok, _ = run(f"noko-build-{mode}", ["odin", "build", "odin/cmd/noko", "-vet",
                                       "-vet-packages:main,workflowcopy,cliargs", f"-o:{mode}", f"-out:{noko}"])
    if ok:
        binaries.append(noko)
if require(len(binaries) == len(check_modes.select(("none", "speed"))), "every selected build is required"):
    run("cli", ["python", "-B", "tests/workflow_copy/check.py", *binaries])

if FAILURES:
    print("\nFAILED:", *FAILURES, sep="\n  ")
    sys.exit(1)
print(f"workflow copy gate ok, logs in {RUN}")
