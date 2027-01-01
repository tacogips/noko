#!/usr/bin/env python3
"""Gate for odin/workcontrol, the pure write authority of `work serve --write-once`.

Run through `.raven/raven builds run -- python -B odin/workcontrol/check.py`
so RAVEN_RUN_DIR names private scratch. Every stage is a foreground command run
to exit; its command line, exit status and complete log path are printed. The
stages: package boundary and import scan, an external consumer, the Raven Lean
proof with two negative controls, checked and speed unit tests with an exact
count, Quint typecheck, named witnesses, the invariant, simulation, ITF replay
through the production wc_* procedures, replay negative controls and five
targeted controls, each on the replay runner and on the model: an ignored
signature, an ignored revision, an ignored expiry, a repeated spend and a
confirmation without an apply call. Standard library only; no network, no
account, no desktop.
"""
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parents[2]
PKG = ROOT / "odin" / "workcontrol"
sys.path.insert(0, str(ROOT / "scripts"))
from noko_simulation import run_dir, simulation_dir  # noqa: E402
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

if not os.environ.get("RAVEN_RUN_DIR"):
    sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
os.chdir(ROOT)
RUN = run_dir(ROOT) / "workcontrol-check"
RUN.mkdir()
ATTR = "-custom-attribute:raven_checked,raven_wrap"
DEPS = ".agents/skills/odin-package-design/scripts/deps.py"
UNIT_TESTS = 11
FAILURES = []
COUNTER = [0]


REPLAY_MUTANTS = (("signature", "invalid_proof"), ("revision", "stale_revision"), ("expiry", "expiry_boundary"),
                        ("spend", "repeat_dispatch"), ("confirmation", "confirm_without_apply"))
MODEL_MUTANTS = {
    "signature": ("and e == 1 and sc and pf)", "and e == 1 and sc)"),
    "revision": ("and r == 3 and e == 1 and sc", "and e == 1 and sc"),
    "expiry": ('n >= 10)\n      expire("dispatch"', 'n >= 99)\n      expire("dispatch"'),
    "spend": ("attempts == 1 and dispatches == 0 and a ==", "attempts == 1 and dispatches < 2 and a =="),
    "confirmation": ("and (not(ok) or applies == 1))", "and true)"),
}
faults = fault_controls.wanted("verify:graphql-work-control", [
    *((f"Lean {name}", PKG / "proofs/WorkControl.lean", "end WorkControl\n") for name in ("Revision", "Spend")),
    *fault_controls.defines("WC_MUTANT", (name for name, _ in REPLAY_MUTANTS), PKG / "replay"),
    *((f"model {name}", PKG / "workcontrol.qnt", old) for name, (old, _) in MODEL_MUTANTS.items()),
])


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


# 1. Boundary: no host, store, cli, cmd or vendor dependency, and an import scan of the package itself.
run("deps", ["python", "-B", DEPS, "odin/workcontrol", "--forbid", "odin/workcli", "--forbid", "odin/workboard",
             "--forbid", "odin/workplan", "--forbid", "odin/workview", "--forbid", "odin/runtimesession",
             "--forbid", "odin/runhost", "--forbid", "odin/flowapi", "--forbid", "odin/operator", "--forbid", "odin/cmd",
             "--forbid", "vendor/miko", "--forbid", "vendor/hako", "--forbid", "vendor/neko", "--forbid", "vendor/raven",
             "--forbid", "vendor/odin-pdf", "--forbid", "vendor/odin-http-client", "--forbid", "vendor/odin-graphql"])
IMPORT = re.compile(r'^\s*import\s+(?:\w+\s+)?"([^"]+)"', re.M)
for source in sorted(PKG.glob("*.odin")):
    for imp in IMPORT.findall(source.read_text()):
        require(source.name.endswith("_test.odin") and imp == "core:testing", f"{source.name} imports {imp}")
# workcli never reaches the host, the engine or the pure decisions' adapters.
for source in sorted((ROOT / "odin" / "workcli").glob("*.odin")):
    text = source.read_text()
    for banned in ("odin-graphql", "odin/cmd", "runtimesession", "workcontrol"):
        require(not re.search(rf'^\s*import\s+(?:\w+\s+)?"[^"]*{banned}[^"]*"', text, re.M), f"workcli/{source.name} imports {banned}")
# An external consumer compiles against the public procedures only.
consumer = RUN / "consumer"
consumer.mkdir()
rel = os.path.relpath(PKG, consumer)
(consumer / "main.odin").write_text(
    f'package main\nimport wc "{rel}"\n'
    'main :: proc() {\n\tg: wc.Grant\n\tif !wc.wc_init(&g, .Accept, 1, 1, 1, wc.Digest{0 = 1}, 0, wc.MIN_TTL_NS) || !wc.wc_reserve(&g, 1) { panic("grant") }\n}\n')
run("consumer", ["odin", "check", consumer, "-vet"])
# A consumer that touches a private procedure must be rejected.
private = RUN / "private"
private.mkdir()
(private / "main.odin").write_text(
    f'package main\nimport wc "{rel}"\n'
    'main :: proc() {\n\tg: wc.Grant\n\t_ = wc.wc_live(&g, 1)\n}\n')
run("consumer-private-rejected", ["odin", "check", private, "-vet"], expect=(1,))

# 2. Lean, with two negative controls that must fail for the intended theorem.
proof = (PKG / "proofs/WorkControl.lean").read_text()
require(re.search(r"\b(sorry|axiom|admit)\b", proof) is None, "the proof uses sorry, axiom or admit")
run("lean", [".raven/raven", "lean", "prove", "odin/workcontrol/proofs/WorkControl.lean"])
if faults:
    controls = RUN / "lean-controls"
    controls.mkdir()
    base = proof.replace("end WorkControl\n", "")
    (controls / "Revision.lean").write_text(
        base + "def Match.okNoRev (m : Match) : Bool :=\n"
        "  m.live && m.scope && m.proof && m.action && m.version && m.entry && m.fresh\n"
        "theorem control_revision (m : Match) (h : m.okNoRev = true) : m.revision = true := by\n"
        "  unfold Match.okNoRev at h\n  simp only [Bool.and_eq_true] at h\n  exact h.1.1.2\nend WorkControl\n")
    (controls / "Spend.lean").write_text(
        base + "def stepNoSpend (s : St) : St :=\n"
        "  if s.attempts = 1 then { s with dispatches := s.dispatches + 1 } else s\n"
        "theorem control_spend (s : St) (h : inv s) : (stepNoSpend s).dispatches ≤ 1 := by\n"
        "  unfold inv at h\n  unfold stepNoSpend\n  split <;> simp_all <;> omega\nend WorkControl\n")
    for name, theorem in (("Revision", "control_revision"), ("Spend", "control_spend")):
        ok, out = run(f"lean-control-{name.lower()}", [".raven/raven", "lean", "prove", controls / f"{name}.lean"], expect=(1, 2))
        text = (controls / f"{name}.lean").read_text()
        line = text[:text.index(f"theorem {theorem}")].count("\n") + 1
        hit = theorem in out or any(int(n) >= line for n in re.findall(rf"{name}\.lean:(\d+)", out))
        require(ok and hit, f"the {name} control did not fail on {theorem}")

# 3. Native tests in both optimization modes, with bad memory failing the run and an exact count.
for mode in check_modes.select(("none", "speed")):
    ok, out = run(f"unit-{mode}", ["odin", "test", "odin/workcontrol", "-vet", f"-o:{mode}", ATTR,
                                   "-define:ODIN_TEST_THREADS=1", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
                                   f"-out:{RUN}/unit-{mode}"])
    require(ok and re.search(rf"Finished {UNIT_TESTS} tests", out) is not None, f"unit-{mode} did not run exactly {UNIT_TESTS} tests")

# 4. Model: typecheck, witnesses, invariant and simulation.
spec = "odin/workcontrol/workcontrol.qnt"
traces = RUN / "traces"
traces.mkdir()
run("quint-version", ["quint", "--version"])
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

# 5. Replay through production.
NAMED = ["success", "wrong_action", "stale_version", "stale_revision", "wrong_entry", "invalid_proof", "scope_mismatch",
         "expiry_boundary", "last_instant", "expiry_before_apply", "stale_generation", "repeat_dispatch",
         "retired_before_dispatch", "owner_refusal", "confirm_without_apply", "lost_confirmation", "late_success"]
exe = RUN / "replay"
built, _ = run("replay-build", ["odin", "build", "odin/workcontrol/replay", *check_modes.plain(), "-vet", "-vet-packages:main,workcontrol",
                                ATTR, f"-out:{exe}"])
if built:
    named = [traces / f"{n}_run.itf.json" for n in NAMED]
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

    def reject(path, *needles):
        COUNTER[0] += 1
        p = subprocess.run([str(exe), str(path)], capture_output=True, text=True, timeout=60)
        out = p.stdout + p.stderr
        (RUN / f"{COUNTER[0]:02d}-reject-{Path(path).name}.log").write_text(out)
        good = p.returncode == 1 and all(n in out for n in needles) and "SYNTHETIC-CONTROL-MARKER" not in out
        print(f"{'ok  ' if good else 'FAIL'} negative control {Path(path).name}: exit {p.returncode}", flush=True)
        if not good:
            FAILURES.append(f"negative control {Path(path).name} was not rejected as expected")

    big = lambda n: {"#bigint": str(n)}
    reject(mutate("success_run.itf.json", "m-replies.json", lambda s: s[-1].__setitem__("replies", big(0))),
           "STATE_MISMATCH", "replies")
    reject(mutate("success_run.itf.json", "m-applies.json", lambda s: s[-1].__setitem__("applies", big(2))),
           "STATE_MISMATCH", "applies")
    reject(mutate("stale_revision_run.itf.json", "m-accepted.json",
                  lambda s: s[2].__setitem__("accepted", not s[2]["accepted"])), "STATE_MISMATCH")
    reject(mutate("success_run.itf.json", "m-op.json", lambda s: s[1].__setitem__("op", "SYNTHETIC-CONTROL-MARKER")), "DECODE")
    reject(mutate("success_run.itf.json", "m-act.json", lambda s: s[2].__setitem__("inAct", "SYNTHETIC-CONTROL-MARKER")), "DECODE")
    run("replay-restored", [exe, traces / "success_run.itf.json"])

    # 5a. Targeted controls on the replay runner. Each mutant must diverge on its witness.
    for name, trace in REPLAY_MUTANTS if faults else ():
        mutant_exe = RUN / f"replay-mutant-{name}"
        mb, _ = run(f"replay-mutant-build-{name}", ["odin", "build", "odin/workcontrol/replay", *check_modes.plain(), "-vet",
                                                    "-vet-packages:main,workcontrol", ATTR,
                                                    f"-define:WC_MUTANT={name}", f"-out:{mutant_exe}"])
        if mb:
            ok, out = run(f"replay-mutant-diverges-{name}", [mutant_exe, traces / f"{trace}_run.itf.json"], expect=(1,))
            require("STATE_MISMATCH" in out, f"the {name} replay mutant did not report a state mismatch")
    if faults:
        run("replay-restored-again", [exe, traces / "invalid_proof_run.itf.json", traces / "stale_revision_run.itf.json",
                                      traces / "expiry_boundary_run.itf.json", traces / "repeat_dispatch_run.itf.json",
                                      traces / "confirm_without_apply_run.itf.json"])

# 5b. Targeted controls on the model: the named runs must fail for each mutated guard.
text = (PKG / "workcontrol.qnt").read_text()

for name, (old, new) in MODEL_MUTANTS.items() if faults else ():
    if not require(text.count(old) == 1, f"the {name} guard is not unique in the model"):
        continue
    mutant_dir = RUN / f"mutant-{name}"
    mutant_dir.mkdir()
    (mutant_dir / "workcontrol.qnt").write_text(text.replace(old, new))
    ok, out = run(f"quint-mutant-fails-{name}", ["quint", "test", mutant_dir / "workcontrol.qnt", "--match", "_run$",
                                                 "--backend", "rust", "--seed=12345"], expect=(1,))
    require("fail" in out.lower(), f"the {name} model mutant did not fail a named run")
if faults:
    run("quint-restored", ["quint", "test", spec, "--match", "_run$", "--backend", "rust", "--seed=12345"])

if FAILURES:
    print("\nFAILED:", *FAILURES, sep="\n  ")
    sys.exit(1)
print("workcontrol gate ok")
