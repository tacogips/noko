#!/usr/bin/env python3
"""Gate for the rerun decision of odin/controlsession (docs/migration/noko-graphql-rerun.md).

Run through `.raven/raven builds run -- python -B odin/controlsession/rerun_check.py`
so RAVEN_RUN_DIR names private scratch. Every stage is a foreground command run
to exit; its command line, exit status and complete log path are printed. The
stages: package boundary and import scan, public consumer and private symbol
probe, Raven Lean proof with an axiom and placeholder audit, checked and speed
unit tests, Quint typecheck, the named witnesses, the invariant, simulation, ITF
replay through the production cs_rerun_* procedures, replay negative controls
and the targeted mutants on the replay runner and on the model. Standard
library only; no network, no account, no desktop.
"""
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parents[2]
PKG = ROOT / "odin" / "controlsession"
sys.path.insert(0, str(ROOT / "scripts"))
from noko_simulation import run_dir, simulation_dir  # noqa: E402
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

if not os.environ.get("RAVEN_RUN_DIR"):
    sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
os.chdir(ROOT)
RUN = run_dir(ROOT) / "rerun-decision-check"
RUN.mkdir()
ATTR = "-custom-attribute:raven_checked,raven_wrap"
DEPS = ".agents/skills/odin-package-design/scripts/deps.py"
FAILURES = []
ADMIT = 'g == 7 and rq == "ok" and ob == "ok" and sr and fr and lv and not(retired) and dispatches == 1 and admissions == 0'
REPLY = "g == 7 and not(retired) and settlements == 1 and replies == 0"
mutants = {
    "requested": (ADMIT, ADMIT.replace('rq == "ok" and ', ""), "foreign_parent_run"),
    "observed": (ADMIT, ADMIT.replace('ob == "ok" and ', ""), "foreign_parent_run"),
    "facts": (ADMIT, ADMIT.replace("sr and fr and lv and ", ""), "unverified_source_run"),
    "twice": (ADMIT, ADMIT.replace("admissions == 0", "admissions < 2"), "duplicate_run"),
    "uncertain": (REPLY, "g == 7 and not(retired) and closed and replies == 0", "ambiguous_commit_run"),
}
REPLAY_CASES = (("parent", "foreign_parent"), ("child", "grant_mismatch"), ("rev", "stale_revision"),
                        ("step", "wrong_entry"), ("grant", "grant_mismatch"), ("twice", "duplicate"),
                        ("uncertain", "ambiguous_commit"))
faults = fault_controls.wanted("verify:graphql-rerun", [
    *((f"model {name}", PKG / "rerun.qnt", case[0]) for name, case in mutants.items()),
    *fault_controls.defines("RR_MUTANT", (row[0] for row in REPLAY_CASES), "odin/controlsession/replay_rerun"),
])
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


# 1. Boundary. The pure package keeps its forbidden imports. Replay imports it.
run("deps", ["python", "-B", DEPS, "odin/controlsession", "--forbid", "odin/runhost", "--forbid", "odin/runstore",
             "--forbid", "odin/flowapi", "--forbid", "odin/operator", "--forbid", "odin/cmd", "--forbid", "vendor/miko",
             "--forbid", "vendor/hako", "--forbid", "vendor/neko", "--forbid", "vendor/raven",
             "--forbid", "vendor/odin-pdf", "--forbid", "vendor/odin-http-client", "--forbid", "vendor/odin-graphql"])
run("deps-replay", ["python", "-B", DEPS, "odin/controlsession/replay_rerun", "--require", "odin/controlsession",
                    "--forbid", "odin/runhost", "--forbid", "odin/cmd", "--forbid", "vendor/odin-graphql"])
IMPORT = re.compile(r'^\s*import\s+(?:\w+\s+)?"([^"]+)"', re.M)
for source in sorted(PKG.glob("*.odin")):
    for imp in IMPORT.findall(source.read_text()):
        require(source.name.endswith("_test.odin") and imp == "core:testing", f"{source.name} imports {imp}")
# GraphQL and controlsession stay out of the owner and the store.
for pkg, banned in (("runhost", "odin-graphql"), ("runhost", "controlsession"), ("runstore", "odin-graphql"),
                    ("runstore", "controlsession")):
    for source in sorted((ROOT / "odin" / pkg).glob("*.odin")):
        text = source.read_text()
        require(not re.search(rf'^\s*import\s+(?:\w+\s+)?"[^"]*{banned}[^"]*"', text, re.M), f"{pkg}/{source.name} imports {banned}")
# An external consumer compiles against the public rerun procedures only.
consumer = RUN / "consumer"
consumer.mkdir()
rel = os.path.relpath(PKG, consumer)
(consumer / "main.odin").write_text(
    f'package main\nimport cs "{rel}"\n'
    'main :: proc() {\n'
    '\tc: cs.Control\n'
    '\tt := cs.Rerun_Tuple{parent = 1, child = 2, revision = 3, step = "s"}\n'
    '\tf := cs.Rerun_Facts{true, true, true}\n'
    '\tif !cs.cs_rerun_init(&c, 1, t) || !cs.cs_reserve(&c, 1) || !cs.cs_dispatch(&c, 1) { panic("rerun") }\n'
    '\tif !cs.cs_rerun_admit(&c, 1, t, t, t, f) { panic("admit") }\n'
    '\tslot: [cs.RERUN_ID_SLOT]u8\n'
    '\tif !cs.cs_fill_id_slot(slot[:], 2) { panic("slot") }\n}\n')
run("consumer", ["odin", "check", consumer, "-vet"])
# The private probe must fail on the private liveness helper.
private = RUN / "private"
private.mkdir()
(private / "main.odin").write_text(
    f'package main\nimport cs "{os.path.relpath(PKG, private)}"\n'
    'main :: proc() {\n\tc: cs.Control\n\t_ = cs.cs_live(&c, 1)\n}\n')
ok, text = run("private-probe", ["odin", "check", private, "-vet", "-max-error-count:20"], expect=(1,))
# Odin names the import alias or the package here, so accept both.
require(re.search(r"'cs_live' is not exported by '(cs|controlsession)'", text) is not None,
        "the private probe was not refused for cs_live")

# 2. Lean: the proof, then an audit of axioms and placeholders.
lean_src = PKG / "proofs" / "Rerun.lean"
lean_text = lean_src.read_text()
code_only = re.sub(r"--.*", "", lean_text)
require(not re.search(r"\b(sorry|axiom|native_decide)\b|^\s+admit\s*$", code_only, re.M), "Rerun.lean contains a placeholder or axiom")
ok, out = run("lean", [".raven/raven", "lean", "prove", "odin/controlsession/proofs/Rerun.lean"])
require("sorryAx" not in out, "the Lean proof depends on sorryAx")
for line in re.findall(r"depends on axioms: \[([^\]]*)\]", out):
    extra = {a.strip() for a in line.split(",") if a.strip()} - {"propext", "Classical.choice", "Quot.sound"}
    require(not extra, f"the Lean proof uses added axioms {sorted(extra)}")
run("lean-control", [".raven/raven", "lean", "prove", "odin/controlsession/proofs/Control.lean"])

# 3. Native tests in both optimization modes, with bad memory failing the run.
for mode in check_modes.select(("none", "speed")):
    ok, out = run(f"unit-{mode}", ["odin", "test", "odin/controlsession", "-vet", f"-o:{mode}", ATTR,
                                   "-define:ODIN_TEST_THREADS=1", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
                                   f"-out:{RUN}/unit-{mode}"])
    require(ok and re.search(r"Finished (\d+) tests", out) and int(re.search(r"Finished (\d+) tests", out).group(1)) >= 6,
            f"unit-{mode} did not run the rerun tests")
    # The rerun tests by exact name and count.
    names = ",".join(f"controlsession.{n}" for n in (
        "test_rerun_admits_three_equal_tuples", "test_rerun_refuses_each_binding",
        "test_rerun_refuses_missing_facts_and_bad_generation", "test_rerun_tuple_bounds",
        "test_rerun_ambiguous_settlement_never_replies", "test_rerun_id_slot_keeps_its_size"))
    ok, out = run(f"unit-rerun-{mode}", ["odin", "test", "odin/controlsession", "-vet", f"-o:{mode}", ATTR,
                                         "-define:ODIN_TEST_THREADS=1", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
                                         f"-define:ODIN_TEST_NAMES={names}", f"-out:{RUN}/unit-rerun-{mode}"])
    require(ok and "Finished 6 tests" in out, f"unit-rerun-{mode} did not finish exactly 6 tests")

# 4. Model: typecheck, named runs, invariant and simulation.
spec = "odin/controlsession/rerun.qnt"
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
NAMED = ["success", "foreign_parent", "wrong_entry", "stale_revision", "grant_mismatch", "unverified_source",
         "duplicate", "retirement", "ambiguous_commit", "failed_reopen", "late_success"]
REPLAY = "odin/controlsession/replay_rerun"
exe = RUN / "replay"
built, _ = run("replay-build", ["odin", "build", REPLAY, *check_modes.plain(), "-vet", "-vet-packages:main,controlsession", ATTR, f"-out:{exe}"])
if built:
    named = [traces / f"{n}_run.itf.json" for n in NAMED]
    require(all(p.is_file() for p in named), "a named witness trace is missing")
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
    reject(mutate("success_run.itf.json", "m-admissions.json", lambda s: s[3].__setitem__("admissions", big(2))),
           "STATE_MISMATCH", "admissions")
    reject(mutate("foreign_parent_run.itf.json", "m-accepted.json",
                  lambda s: s[3].__setitem__("accepted", not s[3]["accepted"])), "STATE_MISMATCH")
    reject(mutate("success_run.itf.json", "m-op.json", lambda s: s[1].__setitem__("op", "SYNTHETIC-CONTROL-MARKER")), "DECODE")
    reject(mutate("success_run.itf.json", "m-kind.json", lambda s: s[3].__setitem__("inRq", "SYNTHETIC-CONTROL-MARKER")), "DECODE")
    run("replay-restored", [exe, traces / "success_run.itf.json"])

    # 6a. Targeted mutants on the replay runner. Each must diverge on its own witness.
    for name, trace in REPLAY_CASES if faults else ():
        mutant_exe = RUN / f"replay-mutant-{name}"
        mb, _ = run(f"replay-mutant-build-{name}", ["odin", "build", REPLAY, *check_modes.plain(), "-vet", "-vet-packages:main,controlsession",
                                                    ATTR, f"-define:RR_MUTANT={name}", f"-out:{mutant_exe}"])
        if mb:
            ok, out = run(f"replay-mutant-diverges-{name}", [mutant_exe, traces / f"{trace}_run.itf.json"], expect=(1,))
            require("STATE_MISMATCH" in out, f"the {name} replay mutant did not report a state mismatch")
    if faults:
        run("replay-restored-again", [exe, *named])

# 6b. Targeted controls on the model: the named run must fail for each mutated guard.
text = (PKG / "rerun.qnt").read_text()
for name, (old, new, witness) in mutants.items() if faults else ():
    if not require(text.count(old) == 1, f"the {name} guard is not unique in the model"):
        continue
    mutant_dir = RUN / f"mutant-{name}"
    mutant_dir.mkdir()
    (mutant_dir / "rerun.qnt").write_text(text.replace(old, new))
    ok, out = run(f"quint-mutant-fails-{name}", ["quint", "test", mutant_dir / "rerun.qnt", "--match", "_run$",
                                                 "--backend", "rust", "--seed=12345"], expect=(1,))
    require("fail" in out.lower() and witness in out, f"the {name} model mutant did not fail {witness}")
if faults:
    run("quint-restored", ["quint", "test", spec, "--match", "_run$", "--backend", "rust", "--seed=12345"])

if FAILURES:
    print("\nFAILED:", *FAILURES, sep="\n  ")
    sys.exit(1)
print("rerun decision gate ok")
