#!/usr/bin/env python3
"""Gate for odin/servingadmission, the pure generation admission state machine.

Run through `.raven/raven builds run -- python -B odin/servingadmission/check.py`
so RAVEN_RUN_DIR names private scratch. Every stage is a foreground command run
to exit; its command line, exit status and complete log path are printed. The
stages: package boundary and import scan, public API positive and negative
access probes, Raven Lean proof with a scan for proof holes, checked and speed
unit tests (checked allocator, exhaustive reachability), Quint typecheck,
named witnesses, the invariant, simulation, ITF replay through the public
production procedures from a separate package, replay negative controls and
seven built mutants that must each diverge from a correct trace. A build error
never counts as a rejected mutant. Standard library only; no network, no
account, no desktop.
"""
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parents[2]
PKG = ROOT / "odin" / "servingadmission"
sys.path.insert(0, str(ROOT / "scripts"))
from noko_simulation import run_dir, simulation_dir  # noqa: E402
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

if not os.environ.get("RAVEN_RUN_DIR"):
    sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
os.chdir(ROOT)
RUN = run_dir(ROOT) / "servingadmission-check"
RUN.mkdir()
DEPS = ".agents/skills/odin-package-design/scripts/deps.py"
SEED = "12345"
TESTS = 10
FAILURES = []
MUTANTS = {
    "stale_ack": "stale_generation",
    "wrong_counts": "close_blocks_start",
    "late_expiry": "lease_expiry_edge",
    "unchecked_start": "close_blocks_start",
    "second_read": "close_blocks_start",
    "eof_survival": "eof",
    "old_slot_release": "duplicate_and_wrong_ticket",
}

faults = fault_controls.wanted("verify:service-generation", fault_controls.defines(
    "SA_MUTANT", MUTANTS, "odin/servingadmission/replay"))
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


# 1. Boundary: the exact gate of the design, plus a scan of the package's own imports.
FORBID = ["odin/flowapi", "odin/runtimesession", "odin/runhost", "odin/runstore", "odin/operator", "odin/cmd",
          "odin/pdfcli", "vendor/odin-graphql", "vendor/miko", "vendor/hako", "vendor/neko", "vendor/odin-pdf",
          "vendor/odin-http-client"]
cmd = ["python", "-B", DEPS, "odin/servingadmission"]
for item in FORBID:
    cmd += ["--forbid", item]
run("deps-package", cmd)
run("deps-replay", ["python", "-B", DEPS, "odin/servingadmission/replay", "--require", "odin/servingadmission",
                    "--forbid", "odin/cmd", "--forbid", "odin/runhost", "--forbid", "odin/flowapi"])
IMPORT = re.compile(r'^\s*import\s+(?:\w+\s+)?"([^"]+)"', re.M)
for source in sorted(PKG.glob("*.odin")):
    for imp in IMPORT.findall(source.read_text()):
        allowed = source.name.endswith("_test.odin") and imp == "core:testing"
        require(allowed, f"{source.name} imports {imp}")
production = "".join(p.read_text() for p in sorted(PKG.glob("*.odin")) if not p.name.endswith("_test.odin"))
for banned in ("core:os", "core:net", "core:time", "core:mem", "core:fmt", "context.allocator", "make(", "new(", "free("):
    require(banned not in production, f"production source mentions {banned}")
# The replay drives the public surface only and never the host or the proofs.
replay = (PKG / "replay/main.odin").read_text()
require('import sa ".."' in replay and "core:sync" not in replay, "replay imports more than the public package")

# 2. Public API: an external consumer compiles, and private names do not.
PROBE = RUN / "probes"
PROBE.mkdir()
POSITIVE = '''package main
import sa "sa:servingadmission"
main :: proc() {
	s, ok := sa.init(1)
	e := sa.control(&s, sa.Control{kind = .Close, generation = 1, request = 2}, 0)
	buf: [sa.MAX_LINE]u8
	n := sa.format_ack(buf[:], 1, e)
	_ = sa.queue(&s, 1, 1, 0)
	_ = sa.start(&s, 1, 1, 0)
	_ = sa.read(&s, 1, 1)
	_ = sa.finish(&s, 1, 1)
	_ = sa.invariant(&s)
	_, _ = sa.parse_control("OPEN 1 1")
	_ = ok
	_ = n
}
'''
NEGATIVE = {
    "private-ack": "_ = sa.ack",
    "private-writer": "w: sa.Writer",
    "private-text": "_ = sa.w_text",
}
(PROBE / "positive").mkdir()
(PROBE / "positive" / "main.odin").write_text(POSITIVE)
run("api-positive", ["odin", "check", PROBE / "positive", "-vet", f"-collection:sa={ROOT / 'odin'}"])
for name, line in NEGATIVE.items():
    d = PROBE / name
    d.mkdir()
    (d / "main.odin").write_text(f'package main\nimport sa "sa:servingadmission"\nmain :: proc() {{\n\t{line}\n}}\n')
    ok, text = run(f"api-negative-{name}", ["odin", "check", d, f"-collection:sa={ROOT / 'odin'}"], expect=(1,))
    require(ok and re.search(r"not exported|undeclared|private", text, re.I) is not None,
            f"probe {name} did not fail on a private name")

# 3. Lean, and no proof hole.
lean = PKG / "proofs" / "Admission.lean"
run("lean", [".raven/raven", "lean", "prove", lean])
source = lean.read_text()
for hole in ("sorry", "admit", "axiom", "native_decide", "unsafe", "implemented_by", "extern"):
    require(not re.search(rf"\b{hole}\b", re.sub(r"--[^\n]*", "", source)), f"proof mentions {hole}")

# 4. Native tests in both optimization modes, with bad memory failing the run.
for mode in check_modes.select(("none", "speed")):
    ok, text = run(f"unit-{mode}", ["odin", "test", "odin/servingadmission", "-vet", f"-o:{mode}",
                                    "-define:ODIN_TEST_THREADS=1", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
                                    f"-out:{RUN}/unit-{mode}"])
    require(ok and re.search(rf"Finished {TESTS} tests", text), f"unit-{mode}: expected exactly {TESTS} tests")

# 5. Model: typecheck, named runs, invariant and simulation.
spec = "odin/servingadmission/servingadmission.qnt"
traces = RUN / "traces"
traces.mkdir()
run("quint-version", ["quint", "--version"])
run("raven-quint-check", [".raven/raven", "quint", "check", spec])
NAMED = ["cold_start", "close_confirm_open", "lease_replacement", "stale_generation", "lease_expiry_edge",
         "late_confirm_after_expiry", "close_blocks_start", "retire_between_queue_and_start", "retire_during_run",
         "eof", "eof_while_running", "duplicate_and_wrong_ticket", "wrong_generation_slot", "seconds_clamp"]
run("quint-named-runs", ["quint", "test", spec, "--match", "_run$", "--backend", "rust", f"--seed={SEED}",
                         "--out-itf", f"{traces}/{{test}}.itf.json"])
run("quint-invariant", ["quint", "run", spec, "--invariant=safe", "--max-samples=1000", "--max-steps=60",
                        f"--seed={SEED}", "--backend", "rust", "--verbosity=1"])
ok, text = run("raven-simulate", [".raven/raven", "quint", "simulate", spec, "safe", "100", "60", SEED])
simulated = None
if ok:
    try:
        simulated = simulation_dir(ROOT, text)
    except (ValueError, OSError) as exc:
        require(False, f"simulation validation: {exc}")

# 6. Replay through production, from a separate package.
def build_replay(label, mutant=None):
    exe = RUN / f"replay-{label}"
    cmd = ["odin", "build", "odin/servingadmission/replay", *check_modes.plain(), "-vet", "-vet-packages:main,servingadmission",
           f"-out:{exe}"]
    if mutant:
        cmd.append(f"-define:SA_MUTANT={mutant}")
    built, _ = run(f"replay-build-{label}", cmd)
    return exe if built else None


exe = build_replay("production")
named = [traces / f"{n}_run.itf.json" for n in NAMED]
if exe:
    require(all(p.is_file() for p in named), "a named trace is missing")
    run("replay-named", [exe, *named])
    if simulated:
        files = sorted(simulated.glob("*.itf.json"))
        require(len(files) == 100, f"expected 100 simulated traces, found {len(files)}")
        run("replay-simulated", [exe, *files])

    def mutate(src, name, edit):
        data = json.loads((traces / src).read_text())
        edit(data["states"])
        path = RUN / name
        path.write_text(json.dumps(data))
        return path

    def reject(runner, path, *needles):
        COUNTER[0] += 1
        p = subprocess.run([str(runner), str(path)], capture_output=True, text=True, timeout=60)
        out = p.stdout + p.stderr
        (RUN / f"{COUNTER[0]:02d}-reject-{Path(path).name}.log").write_text(out)
        good = p.returncode == 1 and all(n in out for n in needles) and "SYNTHETIC-ADMISSION-MARKER" not in out
        print(f"{'ok  ' if good else 'FAIL'} negative control {Path(path).name}: exit {p.returncode}", flush=True)
        if not good:
            FAILURES.append(f"negative control {Path(path).name} was not rejected as expected")
        return out

    big = lambda n: {"#bigint": str(n)}
    reject(exe, mutate("stale_generation_run.itf.json", "m-outcome.json",
                       lambda s: s[1].__setitem__("outcome", "ack")), "STATE_MISMATCH", "outcome")
    reject(exe, mutate("close_blocks_start_run.itf.json", "m-count.json",
                       lambda s: s[2].__setitem__("ackQueued", big(0))), "STATE_MISMATCH", "ackQueued")
    reject(exe, mutate("cold_start_run.itf.json", "m-running.json",
                       lambda s: s[-1].__setitem__("running", big(1))), "STATE_MISMATCH", "running")
    reject(exe, mutate("cold_start_run.itf.json", "m-op.json",
                       lambda s: s[1].__setitem__("op", "SYNTHETIC-ADMISSION-MARKER")), "DECODE")
    reject(exe, mutate("cold_start_run.itf.json", "m-outcome-name.json",
                       lambda s: s[2].__setitem__("outcome", "SYNTHETIC-ADMISSION-MARKER")), "DECODE")
    reject(exe, mutate("cold_start_run.itf.json", "m-input.json",
                       lambda s: s[1].__setitem__("inR", big(3))), "DECODE")
    reject(exe, mutate("cold_start_run.itf.json", "m-range.json",
                       lambda s: s[1].__setitem__("inG", big(99))), "DECODE")
    run("replay-restored", [exe, traces / "cold_start_run.itf.json"])

    # 7. Built mutants. Each must build, then diverge from the one trace that exercises it. Divergences
    # are kept with their seed under the run directory as regression material.
    kept = RUN / "divergences"
    kept.mkdir()
    for mutant, witness in MUTANTS.items() if faults else ():
        mutant_exe = build_replay(mutant, mutant)
        if not mutant_exe:
            continue  # a build error is a failure, never a rejection
        trace = traces / f"{witness}_run.itf.json"
        out = reject(mutant_exe, trace, "STATE_MISMATCH")
        shutil.copy(trace, kept / f"{mutant}.{witness}.seed{SEED}.itf.json")
        (kept / f"{mutant}.diff.txt").write_text(out)
        # The correct build accepts the very same trace.
        run(f"replay-correct-{mutant}", [exe, trace])

print(f"checked {COUNTER[0]} stages", flush=True)
if FAILURES:
    print("FAILURES:", flush=True)
    for f in FAILURES:
        print(" -", f, flush=True)
    sys.exit(1)
print("servingadmission gate ok", flush=True)
