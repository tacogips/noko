#!/usr/bin/env python3
"""Gate for `noko workflow register|self-improve` (`mise run verify:workflow-register`).

Runs inside `.raven/raven builds run` so RAVEN_RUN_DIR names private scratch.
TMPDIR is a private root whose ancestors others cannot write. Every stage is a
foreground command run to exit with its complete log kept.
"""
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402
sys.path.append(str(Path(__file__).resolve().parents[1]))
from workflow_process import ScriptedTests, test_build, test_launches, test_run  # noqa: E402
sys.path.append(str(Path(__file__).resolve().parents[1] / "web_editor"))
from judgments import Verdicts, one_summary, unit_controls  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
if not os.environ.get("RAVEN_RUN_DIR") or not os.environ.get("TMPDIR"):
    sys.exit("run through mise run verify:workflow-register")
os.chdir(ROOT)
RUN = Path(tempfile.mkdtemp(prefix="workflow-register.", dir=os.environ["RAVEN_RUN_DIR"])).resolve()
DEPS = ".agents/skills/odin-package-design/scripts/deps.py"
PACKAGE = "odin/workflowregister"
SPEC = f"{PACKAGE}/model.qnt"
PROOF = f"{PACKAGE}/proofs/WorkflowRegister.lean"
REPLAY = "tests/workflow_register/replay"
FLAGS = ["-define:ODIN_TEST_THREADS=1", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true"]
WITNESSES = ["overwrite", "duplicate", "ownership", "deleted", "proposal", "missing_session",
             "digest_mismatch", "apply_replay", "conflict"]
MUTANTS = (("allow_duplicate_without_overwrite", "duplicate"), ("mutate_on_dry_run", "proposal"),
           ("skip_digest_pin_check", "digest_mismatch"), ("skip_session_evidence_check", "missing_session"))

faults = fault_controls.wanted("verify:workflow-register", fault_controls.defines(
    "REGISTER_MUTANT", (row[0] for row in MUTANTS), "tests/workflow_register/replay"))

HOST_TESTS = ["main." + name for name in (
    "lifecycle_dispatch_takes_register_and_self_improve_exactly",
    "workflow_register_limits_match_production",
    "workflow_register_candidate_renames_only_the_root_id",
    "workflow_register_facts_tell_deleted_from_absent")]
COUNTER = [0]


def require(cond, what):
    if not cond:
        raise SystemExit(f"FAIL {what} (logs in {RUN})")


def run(label, cmd, expect=(0,)):
    COUNTER[0] += 1
    log = RUN / f"{COUNTER[0]:02d}-{label}.log"
    cmd = [str(c) for c in cmd]
    p = subprocess.run(cmd, cwd=ROOT, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                       timeout=1800)
    log.write_bytes(b"$ " + " ".join(cmd).encode() + b"\n" + p.stdout + f"\n[exit {p.returncode}]\n".encode())
    out = p.stdout.decode("utf-8", "replace")
    print(f"{label}: exit {p.returncode} log {log}", flush=True)
    if p.returncode not in expect:
        print(out[-8000:])
        require(False, label)
    return out


# -- unit stage and its controls ----------------------------------------------

def unit_stage(run=run, root=RUN):
    """Checked native tests with exact counts and the real executable of each mode."""
    binaries = []
    for mode in check_modes.select(("none", "speed")):
        for label, source, names, count in (
                (f"unit-{mode}", PACKAGE, (), 6),
                (f"host-{mode}", "odin/cmd/noko", tuple(HOST_TESTS), len(HOST_TESTS))):
            vet = [] if source == PACKAGE else ["-vet-packages:main,workflowregister"]
            test_build(run, f"build-{label}", source, root / label, ["-vet", *vet, f"-o:{mode}", *FLAGS])
            text, _ = test_run(run, label, root / label, names, count)
            require(one_summary(text, count), f"{label} did not finish exactly {count} tests")
        noko = root / f"noko-{mode}"
        run(f"noko-build-{mode}", ["odin", "build", "odin/cmd/noko", "-vet", "-vet-packages:main,workflowregister",
                                   f"-o:{mode}", f"-out:{noko}"])
        binaries.append(noko)
    return binaries


def check_units():
    """The unit stage launches the listed tests and refuses what it must, and a
    clean one reaches the product build of each mode. Nothing is compiled."""
    modes = check_modes.select(("none", "speed"))
    labels = [f"{kind}-{mode}" for mode in modes for kind in ("unit", "host")]
    counts = {f"unit-{mode}": 6 for mode in modes}
    root = RUN / "controls"

    def scripted(**faults):
        return Verdicts(ScriptedTests(require, counts, **faults))

    expected = {}
    for mode in modes:
        expected[(PACKAGE, f"-o:{mode}")] = [()]
        expected[("odin/cmd/noko", f"-o:{mode}")] = [tuple(HOST_TESTS)]
    require(len(HOST_TESTS) == 4, "the host tests changed in number")
    unit_controls(require, lambda run: unit_stage(run, root), scripted, expected, test_launches, labels)
    good = scripted()
    require(unit_stage(good, root) == [root / f"noko-{mode}" for mode in modes]
            and [c[2] for c in good.commands if c[:2] == ["odin", "build"] and "-build-mode:test" not in c]
            == ["odin/cmd/noko"] * len(modes), "a clean unit stage did not build each executable")


check_units()

# Package boundaries.
run("deps-policy", ["python", "-B", DEPS, PACKAGE, "--forbid", "odin/catalog", "--forbid", "odin/runhost",
                    "--forbid", "odin/cmd", "--forbid", "vendor"])
run("deps-host", ["python", "-B", DEPS, "odin/cmd/noko", "--require", PACKAGE, "--require", "odin/catalog",
                  "--require", "odin/runhost", "--require", "odin/workflowcopy"])
run("deps-replay", ["python", "-B", DEPS, REPLAY, "--require", PACKAGE, "--require", "vendor/raven/quint-odin",
                    "--forbid", "odin/catalog", "--forbid", "odin/runhost", "--forbid", "odin/cmd"])

# Lean with an axiom audit.
proof = (ROOT / PROOF).read_text()
body = proof.split("namespace WorkflowRegister", 1)[1]
require(re.search(r"\b(sorry|admit|axiom|native_decide|unsafe)\b", body) is None, "unchecked proof construct")
run("lean", [".raven/raven", "lean", "prove", PROOF])
theorems = re.findall(r"^theorem (\w+)", proof, re.M)
require(theorems == ["dry_run_immutable", "overwrite_gating", "digest_pinned_apply"], f"theorems {theorems}")
audit = RUN / "Axioms.lean"
audit.write_text(proof + "".join(f"#print axioms WorkflowRegister.{t}\n" for t in theorems))
where = run("lean-where", ["mise", "where", "github:leanprover/lean4"]).strip().splitlines()
install = Path(where[-1] if where else "")
require(install.is_absolute() and install.is_dir(), "missing pinned lean install")
lean = next((p for p in (install / ".mise-bins" / "lean", install / "bin" / "lean") if p.is_file()), None)
require(lean is not None, "missing pinned lean executable")
out = run("lean-axioms", [lean, audit])
found = set()
for group in re.findall(r"depends on axioms: \[([^\]]*)\]", out):
    found |= {a.strip() for a in group.split(",") if a.strip()}
require(found <= {"propext", "Classical.choice", "Quot.sound"}, f"unexpected axioms {found}")
require(all(f"WorkflowRegister.{t}" in out for t in theorems), "a theorem has no axiom report")

# Model, witnesses, production replay and failure controls.
traces = RUN / "traces"
traces.mkdir()
run("quint-check", [".raven/raven", "quint", "check", SPEC])
run("quint-witnesses", ["quint", "test", SPEC, "--match", "_run$", "--backend", "rust", "--seed=12345",
                        "--out-itf", f"{traces}/{{test}}.itf.json"])
run("quint-invariant", ["quint", "run", SPEC, "--invariant=safe", "--max-samples=1000", "--max-steps=8",
                        "--seed=12345", "--backend", "rust", "--verbosity=1"])
named = [traces / f"{w}_run.itf.json" for w in WITNESSES]
require(all(p.is_file() for p in named) and len(list(traces.glob("*.itf.json"))) == len(named),
        "the witness traces are not exactly the named set")
replay = RUN / "replay"
run("replay-build", ["odin", "build", REPLAY, *check_modes.plain(), "-vet", "-vet-packages:main,workflowregister", f"-out:{replay}"])
run("replay", [replay, *named])
if faults:
    for mutant, witness in MUTANTS:
        exe = RUN / f"replay-{mutant}"
        run(f"build-{mutant}", ["odin", "build", REPLAY, *check_modes.plain(), f"-define:REGISTER_MUTANT={mutant}", f"-out:{exe}"])
        out = run(f"mutant-{mutant}", [exe, traces / f"{witness}_run.itf.json"], expect=(1,))
        require("step 2 action" in out and "STATE_MISMATCH" in out, f"mutant {mutant} did not diverge at step 2")

# Checked native tests with exact counts, then the real executables.
binaries = unit_stage()
run("cli", ["python", "-B", "tests/workflow_register/check.py", *binaries])
print(f"workflow register gate ok, logs in {RUN}")
