#!/usr/bin/env python3
"""Gate for `noko run` and `noko workflow-call`
(docs/migration/noko-legacy-direct-run.md).

Run through `.raven/raven builds run -- python -B tests/direct_run/check.py` so
RAVEN_RUN_DIR names private scratch. Every stage is a foreground command run to
exit with its status and complete log path printed. Standard library only.
"""
import atexit
import os
from pathlib import Path
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[2]
PKG = ROOT / "odin" / "directrun"
sys.path.insert(0, str(ROOT / "scripts"))
from noko_simulation import run_dir, simulation_dir  # noqa: E402
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

if not os.environ.get("RAVEN_RUN_DIR"):
    sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
os.chdir(ROOT)
RUN = Path(os.path.realpath(run_dir(ROOT))) / "direct-run-check"
RUN.mkdir(mode=0o700)
DEPS = ".agents/skills/odin-package-design/scripts/deps.py"
SEED = "12345"
PACKAGE_TESTS = 10
HOST_TESTS = [
    "main.direct_run_refusals_exit_two",
    "main.direct_variables_keep_precedence",
    "main.direct_variables_refuse_non_text",
    "main.direct_routes_precede_the_agent_fallback",
    "main.direct_allocation_failures_refuse_before_any_effect",
    "main.submit_launch_value_allocation_failures",
    "main.session_allocation_failures_refuse_before_any_effect",
    "main.a_session_report_is_sent_whole_or_not_at_all",
    "main.a_node_report_is_sent_whole_or_not_at_all",
]
RUNS = ["standalone", "catalog", "success", "unsupported", "grant", "caller", "stale", "authority", "self", "reuse",
        "cancel", "expiry"]
MUTANTS = {
    "ignore_unsupported_flag": "unsupported",
    "skip_caller_check": "caller",
    "allow_cross_authority": "authority",
    "allow_self_call": "self",
    "missing_grant": "grant",
    "second_issue": "reuse",
    "deadline_equality": "expiry",
    "late_success": "cancel",
}

faults = fault_controls.wanted("verify:direct-run", fault_controls.defines(
        "DIRECTRUN_MUTANT", MUTANTS, "odin/directrun/replay"))
FAILURES = []
COUNTER = [0]


def ancestors_private(path):
    """The rule the CLI applies to a private root: no ancestor others can write."""
    for directory in path.parents:
        info = os.stat(directory)
        if info.st_uid not in (0, os.geteuid()) or stat.S_IMODE(info.st_mode) & 0o022:
            return False
    return True


def private_scratch():
    """Scratch below the Raven run directory when the CLI accepts private roots
    there, else the same checkout-hashed layout below the per-user temporary
    directory. Only the new run directory is removed at exit."""
    base = RUN
    if not ancestors_private(base / "x"):
        user_tmp = subprocess.run(["getconf", "DARWIN_USER_TEMP_DIR"], check=True, stdout=subprocess.PIPE,
                                  stdin=subprocess.DEVNULL, timeout=30).stdout.decode().strip()
        env = dict(os.environ, ODIN_BUILD_ROOT=os.path.join(os.path.realpath(user_tmp), "odin"))
        root = subprocess.run([sys.executable, "-B", str(ROOT / "scripts" / "odin_paths.py")], check=True, env=env,
                              cwd=ROOT, stdout=subprocess.PIPE, stdin=subprocess.DEVNULL, timeout=60)
        base = Path(root.stdout.decode().strip())
    path = Path(tempfile.mkdtemp(prefix="run.", dir=base)).resolve()
    path.chmod(0o700)
    atexit.register(shutil.rmtree, path, True)
    return path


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
        print(out.decode("utf-8", "replace")[-4000:], flush=True)
        FAILURES.append(f"{label}: exit {code}, log {log}")
    return ok, out.decode("utf-8", "replace")


def require(cond, what):
    if not cond:
        FAILURES.append(what)
        print(f"FAIL {what}", flush=True)
    return cond


def deps(label, package, require_list=(), forbid=()):
    cmd = [sys.executable, "-B", DEPS, package]
    for item in require_list:
        cmd += ["--require", item]
    for item in forbid:
        cmd += ["--forbid", item]
    run(label, cmd)


# 1. Boundaries.
OUTER = ["odin/cmd", "odin/catalog", "odin/runhost", "odin/planhost", "odin/callstep", "odin/adapter",
         "odin/flowrun", "vendor/hako", "vendor/miko"]
deps("deps-directrun", "odin/directrun", forbid=["vendor", *OUTER])
deps("deps-replay", "odin/directrun/replay", ["odin/directrun", "vendor/raven/quint-odin"], OUTER)
deps("deps-consumer", "odin/directrun/consumer", ["odin/directrun"], OUTER)
deps("deps-cli", "odin/cmd/noko", ["odin/directrun", "odin/serviceclient"])
deps("deps-submit", "odin/serviceclient", ["odin/launchvalues"],
     ["odin/cmd", "odin/runhost", "odin/flowapi", "odin/flowrun", "odin/webcli"])

# 2. Private helpers stay private to an external consumer.
PROBE = RUN / "probes"
PROBE.mkdir()
for name, line in {"private-scan": "_ = dr.scan", "private-names": "_ = dr.OPTION_NAMES"}.items():
    directory = PROBE / name
    directory.mkdir()
    (directory / "main.odin").write_text(f'package main\nimport dr "sk:directrun"\nmain :: proc() {{\n\t{line}\n}}\n')
    ok, text = run(f"api-negative-{name}", ["odin", "check", directory, f"-collection:sk={ROOT / 'odin'}"], expect=(1,))
    require(ok and re.search(r"not exported|undeclared|private", text, re.I) is not None,
            f"probe {name} did not fail on a private name")

# 3. Product source guards, route wiring and task registration.
products = [p for p in PKG.glob("*.odin") if not p.name.endswith("_test.odin")]
products.append(ROOT / "odin/cmd/noko/direct_run_darwin.odin")
for source in products:
    text = source.read_text()
    for word in ("SENTINEL", "PROBE", "MUTANT", "fake_claude", "/Users", "/Volumes", "turso"):
        require(word not in text, f"{source.name} mentions {word}")
main_text = (ROOT / "odin/cmd/noko/main.odin").read_text()
for handler in ("direct_run_main(", "workflow_call_main("):
    require(main_text.count(handler) == 1, f"main.odin must dispatch {handler} exactly once")
tasks = (ROOT / "mise.toml").read_text()
require(tasks.count('[tasks."verify:direct-run"]') == 1, "exactly one verify:direct-run task")
aggregate = re.search(r'^\[tasks\.test\]\ndepends = \[(.*)\]$', tasks, re.M)
require(aggregate is not None and aggregate[1].count('"verify:direct-run"') == 1,
        "the aggregate runs verify:direct-run once")

# 3b. Lean, and no proof hole.
for label, lean in (
    ("lean", PKG / "proofs" / "DirectRun.lean"),
    ("lean-submit", ROOT / "odin/serviceclient/submit/proofs/Submit.lean"),
):
    ok, text = run(label, [".raven/raven", "lean", "prove", lean])
    require(ok and "axiom audit ok" in text.lower() and "sorryAx" not in text, "the proof did not pass the axiom audit")
    source = re.sub(r"/-.*?-/", "", lean.read_text(), flags=re.S)
    source = re.sub(r"--[^\n]*", "", source)
    for hole in ("sorry", "axiom", "native_decide", "unsafe", "implemented_by", "extern"):
        require(not re.search(rf"\b{hole}\b", source), f"proof mentions {hole}")

# 4. Native tests and the consumer, both modes, bad memory failing the run.
for mode in check_modes.select(("none", "speed")):
    flags = ["-vet", f"-o:{mode}", "-define:ODIN_TEST_THREADS=1", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true"]
    ok, text = run(f"unit-directrun-{mode}", ["odin", "test", "odin/directrun", *flags, f"-out:{RUN}/directrun-{mode}"])
    require(ok and re.search(rf"Finished {PACKAGE_TESTS} tests", text), f"directrun {mode}: expected {PACKAGE_TESTS} tests")
    ok, text = run(f"unit-cmd-{mode}", ["odin", "test", "odin/cmd/noko", *flags, "-vet-packages:main,directrun",
                                        "-define:ODIN_TEST_NAMES=" + ",".join(HOST_TESTS), f"-out:{RUN}/cmd-{mode}"])
    require(ok and re.search(rf"Finished {len(HOST_TESTS)} tests", text), f"cmd {mode}: expected {len(HOST_TESTS)} tests")
    consumer = RUN / f"consumer-{mode}"
    run(f"consumer-build-{mode}", ["odin", "build", "odin/directrun/consumer", "-vet", f"-o:{mode}", f"-out:{consumer}"])
    ok, text = run(f"consumer-{mode}", [consumer])
    require(ok and "directrun consumer ok" in text, f"consumer {mode} did not finish")

# 5. Model.
spec = "odin/directrun/model.qnt"
traces = RUN / "traces"
traces.mkdir()
run("raven-quint-check", [".raven/raven", "quint", "check", spec])
run("quint-named-runs", ["quint", "test", spec, "--match", "_run$", "--backend", "rust", f"--seed={SEED}",
                         "--out-itf", f"{traces}/{{test}}.itf.json"])
run("quint-invariant", ["quint", "run", spec, "--invariant=safe", "--max-samples=10000", "--max-steps=30",
                        f"--seed={SEED}", "--backend", "rust", "--verbosity=1"])
ok, text = run("raven-simulate", [".raven/raven", "quint", "simulate", spec, "safe", "100", "30", SEED])
simulated = None
if ok:
    try:
        simulated = simulation_dir(ROOT, text)
    except (ValueError, OSError) as exc:
        require(False, f"simulation validation: {exc}")


submit_spec = "odin/serviceclient/submit/model.qnt"
run("raven-quint-submit-check", [".raven/raven", "quint", "check", submit_spec])
run("quint-submit-named-runs", ["quint", "test", submit_spec, "--match", "_run$", "--backend", "rust",
                                f"--seed={SEED}", "--out-itf", f"{traces}/submit-{{test}}.itf.json"])
run("quint-submit-invariant", ["quint", "run", submit_spec, "--invariant=safe", "--max-samples=10000",
                               "--max-steps=30", f"--seed={SEED}", "--backend", "rust", "--verbosity=1"])

# 6. Replay through production, then mutants that must each diverge.
def build_replay(label, mode, mutant=None):
    exe = RUN / f"replay-{label}"
    cmd = ["odin", "build", "odin/directrun/replay", "-vet", "-vet-packages:main,directrun", f"-o:{mode}",
           f"-out:{exe}"]
    if mutant:
        cmd.append(f"-define:DIRECTRUN_MUTANT={mutant}")
    built, _ = run(f"replay-build-{label}", cmd)
    return exe if built else None


named = [traces / f"{n}_run.itf.json" for n in RUNS]
if require(all(p.is_file() for p in named), "a named trace is missing"):
    for mode in check_modes.select(("none", "speed")):
        exe = build_replay(f"production-{mode}", mode)
        if not exe:
            continue
        run(f"replay-named-{mode}", [exe, *named])
        if simulated:
            files = sorted(simulated.glob("*.itf.json"))
            require(len(files) == 100, f"expected 100 simulated traces, found {len(files)}")
            run(f"replay-simulated-{mode}", [exe, *files])
    for mutant, witness in MUTANTS.items() if faults else ():
        exe = build_replay(mutant, "none", mutant)
        if not exe:
            continue
        ok, out = run(f"replay-reject-{mutant}", [exe, traces / f"{witness}_run.itf.json"], expect=(1,))
        require(ok and "STATE_MISMATCH" in out, f"mutant {mutant} did not diverge")

# 7. Real executables, checked and optimized, then the command acceptance.
SCRATCH = private_scratch()
modes = check_modes.select(("none", "speed"))
binaries = {}
for mode in modes:
    exe = RUN / f"noko-{mode}"
    cmd = ["odin", "build", "odin/cmd/noko", "-vet", "-vet-packages:main,directrun,callstep,decide", f"-o:{mode}",
           f"-out:{exe}"]
    if mode == "none":
        cmd.append("-debug")
    ok, _ = run(f"cli-build-{mode}", cmd)
    if ok:
        binaries[mode] = exe
        ok, text = run(f"cli-linkage-{mode}", ["otool", "-L", exe])
        require("libsqlite3" not in text and "turso" not in text.lower(), f"{mode} links a foreign SQLite")
if require(len(binaries) == len(modes), "a noko build failed, so the CLI acceptance did not run"):
    run("cli-acceptance", [sys.executable, "-B", "tests/direct_run/acceptance.py", SCRATCH, binaries["none"],
                           check_modes.path(binaries, "speed")])

print(f"checked {COUNTER[0]} stages, logs in {RUN}", flush=True)
if FAILURES:
    print("FAILURES:", flush=True)
    for f in FAILURES:
        print(" -", f, flush=True)
    sys.exit(1)
print("direct run gate ok", flush=True)
