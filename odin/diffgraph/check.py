#!/usr/bin/env python3
"""Gate for odin/diffgraph, the pure grant, confirmation and publication decisions
of `noko workflow serve --session-diff`.

Run through `.raven/raven builds run -- python -B odin/diffgraph/check.py` so
RAVEN_RUN_DIR names private scratch. Every stage is a foreground command run to
exit. Its command line, exit status and complete log path are printed. Stages:
package boundary and import scan, the Lean proof with two negative controls,
checked and speed unit tests with exact counts, the external consumer and its
negative private access probe, Quint typecheck, the named witnesses with an exact
count, the invariant, simulation, ITF replay through the production predicates
and the rs_* transitions, trace negative controls and the isolated production
mutants. Standard library only, no network, no desktop.
"""
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parents[2]
# Seconds before a child is given up. A child that times out still fails the check.
CHILD_ALLOWANCE = 1800
PKG = ROOT / "odin" / "diffgraph"
sys.path.insert(0, str(ROOT / "scripts"))
from noko_simulation import run_dir, simulation_dir  # noqa: E402
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402
sys.path.append(str(ROOT / "tests" / "web_editor"))
from judgments import one_summary  # noqa: E402

if not os.environ.get("RAVEN_RUN_DIR"):
    sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
os.chdir(ROOT)
RUN = run_dir(ROOT) / "diffgraph-check"
RUN.mkdir()
ATTR = "-custom-attribute:raven_checked,raven_wrap"
DEPS = ".agents/skills/odin-package-design/scripts/deps.py"
FAILURES = []
COUNTER = [0]

NAMED = ["unequal", "self", "reversed_mismatch", "foreign_side", "stale_side", "zero_revision", "mixed_document",
         "mutation_kind", "wrong_principal", "invalid_scope", "before_identity", "duplicate_dispatch",
         "allocation_failure", "unavailable", "disconnect", "abort_before_publication", "timeout", "hard_exit"]
# Each isolated mutant and the witness that must expose it.
MUTANTS = {"identity": "wrong_principal", "spent": "duplicate_dispatch", "ordered": "reversed_mismatch",
           "confirm": "stale_side"}


faults = fault_controls.wanted("verify:graphql-diff", [
    *((f"Lean {name}", PKG / "proofs/Diff.lean", "end DiffGraph\n")
      for name in ('Identity', 'Ordered')),
    *fault_controls.defines("DG_MUTANT", MUTANTS, PKG / "replay"),
])

def run(label, cmd, expect=(0,), timeout=CHILD_ALLOWANCE):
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


def unit(run, require, mode):
    """The native tests of one mode: a zero exit and one whole success of seven."""
    ok, out = run(f"unit-{mode}", ["odin", "test", "odin/diffgraph", "-vet", f"-o:{mode}", ATTR,
                                   "-define:ODIN_TEST_THREADS=1", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
                                   f"-out:{RUN}/unit-{mode}"])
    require(ok and one_summary(out, 7), f"unit-{mode} did not pass exactly 7 tests")


def check_unit():
    """Before any command: what the unit decision accepts. Its refusals are
    collected apart from the failures of the gate."""
    good = "Finished 7 tests in 1ms. All tests were successful.\n"
    for what, ok, out in (
            ("one run", True, good),
            ("a duplicate", True, good + good),
            ("a conflicting count", True, good + "Finished 9 tests in 1ms. All tests were successful.\n"),
            ("a cut count", True, good + "Finished 9 tests"),
            ("a singular verdict", True, good.replace("All tests were", "The test was")),
            ("an embedded count", True, "x " + good),
            ("a missing verdict", True, "Finished 7 tests in 1ms.\n"),
            ("a failed exit", False, good)):
        refused = []
        unit(lambda label, cmd, ok=ok, out=out: (ok, out),
             lambda cond, message: cond or refused.append(message), "none")
        if bool(refused) == (what == "one run"):
            sys.exit(f"the unit decision failed its control: {what}")


check_unit()

# 1. Boundary. The package is pure and imports nothing but the standard test library.
run("deps", ["python", "-B", DEPS, "odin/diffgraph", "--forbid", "odin/cmd", "--forbid", "odin/runhost",
             "--forbid", "odin/runstore", "--forbid", "odin/operator", "--forbid", "odin/flowapi",
             "--forbid", "odin/runtimesession", "--forbid", "odin/sessiondiff", "--forbid", "vendor"])
IMPORT = re.compile(r'^\s*import\s+(?:\w+\s+)?"([^"]+)"', re.M)
for source in sorted(PKG.glob("*.odin")):
    for imp in IMPORT.findall(source.read_text()):
        require(source.name.endswith("_test.odin") and imp == "core:testing", f"{source.name} imports {imp}")
# The command consumes the pure package and the public runhost comparison only.
run("deps-command", ["python", "-B", DEPS, "odin/cmd/noko", "--require", "odin/diffgraph", "--require", "odin/runhost",
                     "--require", "odin/runtimesession", "--require", "odin/sessiondiff", "--require", "odin/operator"])
command = (ROOT / "odin/cmd/noko/diff_server_darwin.odin").read_text()
require("runhost.session_diff(" in command and "runhost.session_diff_release(" in command,
        "the command does not use the public comparison and its release")
require(len(re.findall(r"runhost\.session_diff\(", command)) == 1, "the command does not call the comparison exactly once")
require("session_diff_main" not in command and "core:os" not in command and "posix." not in command,
        "the command reaches the CLI or a process")
proof = (PKG / "proofs/Diff.lean").read_text()
require(re.search(r"\b(sorry|axiom|admit)\b", proof) is None, "the proof uses sorry, axiom or admit")

# 2. Lean, with two negative controls that must fail for the intended theorem.
run("lean", [".raven/raven", "lean", "prove", "odin/diffgraph/proofs/Diff.lean"])
if faults:
    controls = RUN / "lean-controls"
    controls.mkdir()
    base = proof.replace("end DiffGraph\n", "")
    (controls / "Identity.lean").write_text(
        base + "theorem control_identity (i s q a b : Bool) (d : Nat) (h : grantNoIdentity s q a b d = true) :\n"
        "    i = true := by\n  simpa [grantNoIdentity] using h\nend DiffGraph\n")
    (controls / "Ordered.lean").write_text(
        base + "theorem control_ordered (a b : Nat) (h : a ≠ b) : idsMatchUnordered a b b a = false := by\n"
        "  simp [idsMatchUnordered]\nend DiffGraph\n")
    for name, theorem in (("Identity", "control_identity"), ("Ordered", "control_ordered")):
        ok, out = run(f"lean-control-{name.lower()}", [".raven/raven", "lean", "prove", controls / f"{name}.lean"],
                      expect=(1, 2))
        text = (controls / f"{name}.lean").read_text()
        line = text[:text.index(f"theorem {theorem}")].count("\n") + 1
        hit = theorem in out or any(int(n) >= line for n in re.findall(rf"{name}\.lean:(\d+)", out))
        require(ok and hit, f"the {name} control did not fail on {theorem}")

# 3. Native tests in both optimization modes with an exact count.
for mode in check_modes.select(("none", "speed")):
    unit(run, require, mode)

# 4. Public consumer and the negative private access probe.
run("deps-consumer", ["python", "-B", DEPS, "tests/diffgraph_consumer", "--require", "odin/diffgraph",
                      "--forbid", "odin/cmd", "--forbid", "odin/runhost", "--forbid", "odin/runstore",
                      "--forbid", "odin/operator", "--forbid", "vendor"])
for mode in check_modes.select(("none", "speed")):
    built, _ = run(f"consumer-{mode}", ["odin", "build", "tests/diffgraph_consumer", "-vet", "-vet-packages:main",
                                        f"-o:{mode}", f"-out:{RUN}/consumer-{mode}"])
    if built:
        ok, out = run(f"consumer-run-{mode}", [RUN / f"consumer-{mode}"])
        require(ok and "diffgraph consumer ok" in out, f"consumer-{mode} did not report success")
ok, out = run("private-probe", ["odin", "check", "tests/diffgraph_consumer/private_probe"], expect=(1,))
require(ok and "private_probe" in out, "the private access probe did not fail on the private name")

# 5. Model: typecheck, witnesses, invariant and simulation.
spec = "odin/diffgraph/diffgraph.qnt"
traces = RUN / "traces"
traces.mkdir()
run("quint-version", ["quint", "--version"])
run("raven-quint-check", [".raven/raven", "quint", "check", spec])
run("quint-named-runs", ["quint", "test", spec, "--match", "_run$", "--backend", "rust", "--seed=12345",
                         "--out-itf", f"{traces}/{{test}}.itf.json"])
run("quint-invariant", ["quint", "run", spec, "--invariant=safe", "--max-samples=1000", "--max-steps=60",
                        "--seed=12345", "--backend", "rust", "--verbosity=1"])
ok, text = run("raven-simulate", [".raven/raven", "quint", "simulate", spec, "safe", "100", "60", "12345"])
simulated = None
if ok:
    try:
        simulated = simulation_dir(ROOT, text)
    except (ValueError, OSError) as exc:
        require(False, f"simulation validation: {exc}")

# 6. Replay through production, then the mutation controls.
def build(label, *defines):
    exe = RUN / label
    built, _ = run(f"build-{label}", ["odin", "build", "odin/diffgraph/replay", "-vet", "-vet-packages:main,diffgraph",
                                      ATTR, *check_modes.plain(), *defines, f"-out:{exe}"])
    return exe if built else None


exe = build("replay")
if exe:
    named = [traces / f"{n}_run.itf.json" for n in NAMED]
    require(all(p.is_file() for p in named), "a named witness trace is missing")
    require(len(list(traces.glob("*_run.itf.json"))) == len(NAMED), f"the witness count is not exactly {len(NAMED)}")
    run("replay-named", [exe, *named])
    regressions = sorted((ROOT / "tests" / "graphql_diff").glob("*.itf.json"))
    if regressions:
        run("replay-regressions", [exe, *regressions])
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

    def reject(path, *needles):
        COUNTER[0] += 1
        p = subprocess.run([str(exe), str(path)], capture_output=True, text=True, timeout=CHILD_ALLOWANCE)
        out = p.stdout + p.stderr
        (RUN / f"{COUNTER[0]:02d}-reject-{Path(path).name}.log").write_text(out)
        good = p.returncode == 1 and all(n in out for n in needles) and "SYNTHETIC-DIFF-MARKER" not in out
        print(f"{'ok  ' if good else 'FAIL'} negative control {Path(path).name}: exit {p.returncode}", flush=True)
        if not good:
            FAILURES.append(f"negative control {Path(path).name} was not rejected as expected")

    big = lambda n: {"#bigint": str(n)}
    reject(mutate("unequal_run.itf.json", "m-published.json",
                  lambda s: [st.__setitem__("published", True) for st in s if st["op"] == "read"]),
           "STATE_MISMATCH", "published")
    reject(mutate("unequal_run.itf.json", "m-reads.json",
                  lambda s: [st.__setitem__("reads", big(2)) for st in s if st["op"] == "read"]),
           "STATE_MISMATCH", "reads")
    reject(mutate("reversed_mismatch_run.itf.json", "m-confirmed.json",
                  lambda s: [st.__setitem__("confirmed", True) for st in s if st["op"] == "read"]),
           "STATE_MISMATCH", "confirmed")
    reject(mutate("unequal_run.itf.json", "m-bound.json",
                  lambda s: [st.__setitem__("boundL", big(3)) for st in s if st["op"] == "dispatch"]),
           "STATE_MISMATCH", "boundL")
    reject(mutate("wrong_principal_run.itf.json", "m-admitted.json",
                  lambda s: [st.__setitem__("accepted", True) for st in s if st["op"] == "authorize"]),
           "STATE_MISMATCH")
    reject(mutate("unequal_run.itf.json", "m-op.json", lambda s: s[1].__setitem__("op", "SYNTHETIC-DIFF-MARKER")), "DECODE")
    reject(mutate("unequal_run.itf.json", "m-id.json",
                  lambda s: [st.__setitem__("inOwnL", big(10 ** 9)) for st in s if st["op"] == "read"]), "DECODE")
    run("replay-restored", [exe, traces / "unequal_run.itf.json"])

    # Isolated production mutants. Each must diverge at its named witness.
    for mutant, witness in MUTANTS.items() if faults else ():
        mexe = build(f"mutant-{mutant}", f"-define:DG_MUTANT={mutant}")
        if not mexe:
            continue
        trace = traces / f"{witness}_run.itf.json"
        COUNTER[0] += 1
        p = subprocess.run([str(mexe), str(trace)], capture_output=True, text=True, timeout=CHILD_ALLOWANCE)
        out = p.stdout + p.stderr
        (RUN / f"{COUNTER[0]:02d}-mutant-{mutant}.log").write_text(out)
        good = p.returncode == 1 and "STATE_MISMATCH" in out
        print(f"{'ok  ' if good else 'FAIL'} mutant {mutant} diverges at {witness}: exit {p.returncode}", flush=True)
        if not good:
            FAILURES.append(f"mutant {mutant} was not rejected at {witness}")

if FAILURES:
    print("\nFAILED:\n" + "\n".join(f"  {f}" for f in FAILURES), flush=True)
    sys.exit(1)
print(f"\ndiffgraph gate ok: {COUNTER[0]} commands, logs in {RUN}", flush=True)
