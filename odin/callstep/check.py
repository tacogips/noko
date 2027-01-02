#!/usr/bin/env python3
"""Gate for the catalog step call (docs/migration/noko-catalog-single-step.md).

Run through `.raven/raven builds run -- python -B odin/callstep/check.py` so
RAVEN_RUN_DIR names private scratch. Every stage is a foreground command run to
exit with its status and complete log path printed. Stages: package boundaries,
public API probes, product source guards, Lean proof, counted native tests and
an external consumer in both modes, Quint witnesses, invariant and simulation,
production replay with seven built mutants, and real CLI acceptance on checked
and optimized executables. Standard library only.
"""
import atexit
import json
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
PKG = ROOT / "odin" / "callstep"
sys.path.insert(0, str(ROOT / "scripts"))
from noko_simulation import run_dir, simulation_dir  # noqa: E402
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

if not os.environ.get("RAVEN_RUN_DIR"):
    sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
os.chdir(ROOT)
RUN = Path(os.path.realpath(run_dir(ROOT))) / "callstep-check"
RUN.mkdir(mode=0o700)
DEPS = ".agents/skills/odin-package-design/scripts/deps.py"
SEED = "12345"
DECIDE_TESTS = 3
CALLSTEP_TESTS = 14
RUNS = ["success", "refusal", "stale", "reuse", "cancel", "expiry"]
FAILURES = []
MUTANTS = {
    "entry_substitution": "refusal",
    "ignored_instance": "stale",
    "missing_grant": "refusal",
    "second_issue": "reuse",
    "deadline_equality": "refusal",
    "late_success": "cancel",
    "route_reuse": "reuse",
}

faults = fault_controls.wanted("verify:single-step", fault_controls.defines(
    "CALLSTEP_MUTANT", MUTANTS, "odin/callstep/replay"))
COUNTER = [0]


def ancestors_private(path):
    """The rule the CLI applies to a receipt root: no ancestor others can write."""
    for directory in path.parents:
        info = os.stat(directory)
        if info.st_uid not in (0, os.geteuid()) or stat.S_IMODE(info.st_mode) & 0o022:
            return False
    return True


def private_scratch():
    """Scratch below the Raven run directory when the CLI accepts receipts there.

    A volume with a writable ancestor is refused by the product. The fallback
    keeps the same checkout-hashed build root layout below the per-user
    temporary directory. No permission is changed. Only the new run directory
    is removed at exit.
    """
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


def run(label, cmd, expect=(0,), timeout=1800, env=None):
    COUNTER[0] += 1
    log = RUN / f"{COUNTER[0]:02d}-{label}.log"
    cmd = [str(c) for c in cmd]
    started = time.monotonic()
    try:
        p = subprocess.run(cmd, cwd=ROOT, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL,
                           timeout=timeout, env=env)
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
OUTER = ["odin/cmd", "odin/catalog", "odin/flowrun", "odin/flowplan", "odin/planhost", "odin/adapter", "odin/runhost",
         "vendor/miko"]
deps("deps-decide", "odin/callstep/decide", forbid=["vendor/hako", "vendor/raven", *OUTER])
deps("deps-callinputs", "odin/callinputs", forbid=["odin/callstep", "vendor", *OUTER[:-1]])
deps("deps-callstep", "odin/callstep", ["odin/callstep/decide", "odin/callinputs"], OUTER)
deps("deps-replay", "odin/callstep/replay", ["odin/callstep/decide", "vendor/raven/quint-odin"], ["vendor/hako", *OUTER])
deps("deps-consumer", "odin/callstep/consumer", ["odin/callstep", "odin/callstep/decide"], OUTER)
deps("deps-cli", "odin/cmd/noko", ["odin/callstep", "odin/callstep/decide"])

# 2. Public API. Store internals stay private.
PROBE = RUN / "probes"
PROBE.mkdir()
for name, line in {
    "private-reserve": "_ = cs.store_reserve",
    "private-open": "_ = cs.open_store",
    "private-row": "r: cs.Row",
}.items():
    directory = PROBE / name
    directory.mkdir()
    (directory / "main.odin").write_text(f'package main\nimport cs "sk:callstep"\nmain :: proc() {{\n\t{line}\n}}\n')
    ok, text = run(f"api-negative-{name}", ["odin", "check", directory, f"-collection:sk={ROOT / 'odin'}"], expect=(1,))
    require(ok and re.search(r"not exported|undeclared|private", text, re.I) is not None,
            f"probe {name} did not fail on a private name")

# 3. Product source guards.
products = [p for p in [*PKG.glob("*.odin"), *(PKG / "decide").glob("*.odin")] if not p.name.endswith("_test.odin")]
products += [ROOT / "odin/cmd/noko/call_step_darwin.odin", ROOT / "odin/flowplan/local/single.odin",
             ROOT / "odin/flowrun/seeded.odin", ROOT / "odin/planhost/cli/step_host_darwin.odin"]
for source in products:
    text = source.read_text()
    for word in ("SENTINEL", "PROBE", "MUTANT", "CALLSTEP_TEST_ROOT", "fake_claude", "/Users", "/Volumes", "turso"):
        require(word not in text, f"{source.name} mentions {word}")
require(any("libhako_sqlite.a" in p.read_text() for p in PKG.glob("*.odin")), "callstep does not link Hako")
main_text = (ROOT / "odin/cmd/noko/main.odin").read_text()
require(main_text.count('args[1] == "call-step"') == 1 and main_text.count("call_step_main(") == 1,
        "exactly one exact call-step route")
# Each marker is the condition of the branch itself. A bare word also matches
# longer prefixes, such as `node search` or `workflow package`.
ORDER = [*(f'args[1] == "{word}" {{' for word in ("search", "events")),
         'args[1] == "session" && args[2] == "health"',
         *(f'args[1] == "{word}" {{' for word in ("worker", "tui")),
         '(args[1] == "work" || args[1] == "board")',
         *(f'len(args) >= 2 && args[1] == "{word}" {{' for word in
           ("workflow", "pdf", "knowledge", "memory", "topic", "document", "service")),
         'args[1] == "ai" && args[2] == "quota"', 'args[1] == "call-step" {', "aicli.process_main(args)"]
positions = [main_text.find(marker) for marker in ORDER]
require(-1 not in positions and positions == sorted(positions), "prior dispatch order changed")
# Only the `workflow package` spelling claims `workflow` ahead of the older commands.
early = main_text[:main_text.find('args[1] == "work" ||')]
require(early.count('args[1] == "workflow"') == early.count('args[1] == "workflow" && args[2] == "package"'),
        "a workflow branch moved ahead of the older commands")
tasks = (ROOT / "mise.toml").read_text()
require(tasks.count('[tasks."verify:single-step"]') == 1, "exactly one verify:single-step task")
aggregate = re.search(r'^\[tasks\.test\]\ndepends = \[(.*)\]$', tasks, re.M)
require(aggregate is not None and aggregate[1].count('"verify:single-step"') == 1, "the aggregate runs verify:single-step once")

# 4. Lean, and no proof hole.
lean = PKG / "proofs" / "CallStep.lean"
ok, text = run("lean", [".raven/raven", "lean", "prove", lean])
require(ok and "axiom audit ok" in text.lower() and "sorryAx" not in text, "the proof did not pass the axiom audit")
source = re.sub(r"/-.*?-/", "", lean.read_text(), flags=re.S)
source = re.sub(r"--[^\n]*", "", source)
for hole in ("sorry", "axiom", "native_decide", "unsafe", "implemented_by", "extern"):
    require(not re.search(rf"\b{hole}\b", source), f"proof mentions {hole}")

# 5. Native tests and the consumer, both modes, bad memory failing the run.
SCRATCH = private_scratch()
for mode in check_modes.select(("none", "speed")):
    flags = ["-vet", f"-o:{mode}", "-define:ODIN_TEST_THREADS=1", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true"]
    ok, text = run(f"unit-decide-{mode}", ["odin", "test", "odin/callstep/decide", *flags, f"-out:{RUN}/decide-{mode}"])
    require(ok and re.search(rf"Finished {DECIDE_TESTS} tests", text), f"decide {mode}: expected {DECIDE_TESTS} tests")
    fixtures = SCRATCH / f"native-{mode}"
    fixtures.mkdir(mode=0o700)
    ok, text = run(f"unit-callinputs-{mode}", ["odin", "test", "odin/callinputs", *flags,
                                                   f"-out:{RUN}/callinputs-{mode}"])
    require(ok and re.search(r"Finished 3 tests", text), f"callinputs {mode}: expected 3 tests")
    ok, text = run(f"unit-callstep-{mode}", ["odin", "test", "odin/callstep", *flags,
                                             f"-define:CALLSTEP_TEST_ROOT={fixtures}", f"-out:{RUN}/callstep-{mode}"])
    require(ok and re.search(rf"Finished {CALLSTEP_TESTS} tests", text), f"callstep {mode}: expected {CALLSTEP_TESTS} tests")
    consumer = RUN / f"consumer-{mode}"
    run(f"consumer-build-{mode}", ["odin", "build", "odin/callstep/consumer", "-vet", f"-o:{mode}", f"-out:{consumer}"])
    ok, text = run(f"consumer-{mode}", [consumer])
    require(ok and "callstep consumer ok" in text, f"consumer {mode} did not finish")

# 6. Model.
spec = "odin/callstep/callstep.qnt"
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


# 7. Replay through production, then mutants that must each diverge.
def build_replay(label, mode, mutant=None):
    exe = RUN / f"replay-{label}"
    cmd = ["odin", "build", "odin/callstep/replay", "-vet", "-vet-packages:main,decide", f"-o:{mode}", f"-out:{exe}"]
    if mutant:
        cmd.append(f"-define:CALLSTEP_MUTANT={mutant}")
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
    kept = RUN / "divergences"
    kept.mkdir()
    for mutant, witness in MUTANTS.items() if faults else ():
        exe = build_replay(mutant, "none", mutant)
        if not exe:
            continue
        trace = traces / f"{witness}_run.itf.json"
        ok, out = run(f"replay-reject-{mutant}", [exe, trace], expect=(1,))
        require(ok and "STATE_MISMATCH" in out, f"mutant {mutant} did not diverge")
        shutil.copy(trace, kept / f"{mutant}.{witness}.seed{SEED}.itf.json")

# 8. Real executables, checked and optimized.
modes = check_modes.select(("none", "speed"))
binaries = {}
for mode in modes:
    exe = RUN / f"noko-{mode}"
    cmd = ["odin", "build", "odin/cmd/noko", "-vet",
           "-vet-packages:main,aicli,pdfcli,flowgraph,flowapi,flowrun,operator,searchcli,workcli,workplan,workview,catalog,planhost,callstep,decide",
           f"-o:{mode}", f"-out:{exe}"]
    if mode == "none":
        cmd.append("-debug")
    ok, _ = run(f"cli-build-{mode}", cmd)
    if ok:
        binaries[mode] = exe
        ok, text = run(f"cli-linkage-{mode}", ["otool", "-L", exe])
        require("libsqlite3" not in text and "turso" not in text.lower(), f"{mode} links a foreign SQLite")
if require(len(binaries) == len(modes), "a noko build failed, so the CLI acceptance did not run"):
    run("cli-acceptance", [sys.executable, "-B", "tests/callstep/check.py", SCRATCH, binaries["none"],
                           check_modes.path(binaries, "speed")])

print(f"checked {COUNTER[0]} stages, logs in {RUN}", flush=True)
if FAILURES:
    print("FAILURES:", flush=True)
    for f in FAILURES:
        print(" -", f, flush=True)
    sys.exit(1)
print("callstep gate ok", flush=True)
