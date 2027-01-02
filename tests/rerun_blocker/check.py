#!/usr/bin/env python3
"""Gate for the blocked rerun receipt (verify:rerun-blocker).

Run through `.raven/raven builds run -- python -B tests/rerun_blocker/check.py`
so RAVEN_RUN_DIR names private scratch. Stages are foreground commands run to
exit with their log path printed: import boundaries, Lean proof with an axiom
audit, counted native tests, the Quint model with production replay and mutants,
then the real debug and speed CLI cases. Standard library only. No network.
"""
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
HERE = ROOT / "tests/rerun_blocker"
sys.path.insert(0, str(ROOT / "odin/rerunevidence"))
sys.path.insert(0, str(ROOT / "scripts"))
from model_check import make_gate  # noqa: E402
from noko_simulation import simulation_dir  # noqa: E402
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

SCRATCH, run, require, FAILURES = make_gate(ROOT, "rerun-blocker")
DEPS = ".agents/skills/odin-package-design/scripts/deps.py"
ATTR = "-custom-attribute:raven_checked,raven_wrap"
SPEC = "tests/rerun_blocker/Blocker.qnt"
SEED = "12345"
NAMED = ["shadow", "sibling", "hidden", "repair", "reuse"]
# Mutant, the witness that must expose it and the field it must diverge at.
MUTANTS = [("stale_fallback", "shadow", "admit"), ("swapped_item", "sibling", "blk"),
           ("erased_reason", "shadow", "reason"), ("ignored_authority", "hidden", "reason")]
TEST = ["-define:ODIN_TEST_THREADS=1", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true"]
MODES = check_modes.select({"none": ["-debug", "-o:none"], "speed": ["-o:speed"]})
RUNHOST_TESTS = ("rerun_blocked_line_is_bounded_and_fixed", "rerun_blocked_disclosure_needs_every_visibility_check",
                 "native_blocked_agent_wave_fixture", "rerun_blocked_allocation_failures_release_no_stale_detail",
                 "selection_fold_lets_a_newer_failed_attempt_shadow_an_older_success",
                 "selection_names_the_failed_producer_and_regenerates_from_it",
                 "rerun_blocked_long_uptime_parent_reopens",
                 "rerun_blocked_linear_failure_names_the_producer_under_both_spellings")


def private_dir(prefix):
    return Path(tempfile.mkdtemp(prefix=prefix, dir=SCRATCH))


def boundaries():
    run("deps-evidence", ["python", "-B", DEPS, "odin/rerunevidence", "--forbid", "odin/runhost", "--forbid", "odin/runstore"])
    run("deps-runhost", ["python", "-B", DEPS, "odin/runhost", "--require", "odin/rerunevidence", "--forbid", "odin/cmd"])
    run("deps-replay", ["python", "-B", DEPS, "tests/rerun_blocker/replay", "--require", "odin/rerunevidence",
                        "--require", "vendor/raven/quint-odin", "--forbid", "odin/runhost"])
    ok, out = run("probe-private", ["odin", "check", "tests/rerun_blocker/probe_private", "-vet", "-max-error-count:20"], expect=(1,))
    if ok:
        for name in ("blocked_line", "BLOCKED_LINE_BYTES", "select_disclose", "select_blocker_admitted",
                     "rerun_grant_matches", "rerun_blocked_report"):
            require(f"'{name}' is not exported by 'runhost'" in out, f"{name} is visible outside runhost")


def proof():
    source = ROOT / "odin/rerunevidence/proofs/Carry.lean"
    text = source.read_text()
    code = re.sub(r"/-.*?-/", "", re.sub(r"--[^\n]*", "", text), flags=re.S)
    require(not re.search(r"\b(sorry|admit|axiom|native_decide)\b", code), "Carry.lean has a placeholder or axiom")
    run("lean", [".raven/raven", "lean", "prove", "odin/rerunevidence/proofs/Carry.lean"])
    # A lean found on PATH may be an unpinned toolchain proxy.
    ok, out = run("lean-path", ["mise", "where", "github:leanprover/lean4"])
    lean = Path(out.strip()) / "bin/lean"
    if not require(ok and lean.is_file(), "pinned lean is not installed"):
        return
    names = ["newer_failure_blocks", "newer_failure_carries_nothing", "disclosed_blocker_is_exact",
             "hidden_discloses_nothing"]
    audit = private_dir("axioms-") / "Audit.lean"
    audit.write_text(text + "".join(f"#print axioms RerunEvidence.{n}\n" for n in names))
    ok, out = run("lean-axioms", [lean, audit])
    if ok:
        for name in names:
            require(f"'RerunEvidence.{name}'" in out, f"no axiom report for {name}")
        used = {a.strip() for group in re.findall(r"depends on axioms: \[([^\]]*)\]", out) for a in group.split(",")}
        require(used <= {"propext", "Quot.sound", "Classical.choice"}, f"unexpected axioms {sorted(used)}")


def native():
    selected = ",".join(f"runhost.{n}" for n in RUNHOST_TESTS)
    for mode, flags in MODES.items():
        ok, out = run(f"evidence-{mode}", ["odin", "test", "odin/rerunevidence", "-vet", *flags, ATTR, *TEST,
                                           f"-out:{SCRATCH}/evidence-{mode}"])
        require(ok and "Finished 13 tests" in out, f"evidence-{mode} did not finish all 13 tests")
        fixture = private_dir(f"runhost-{mode}-")
        (fixture / ".raven").mkdir()
        binary = SCRATCH / f"runhost-{mode}"
        built, _ = run(f"runhost-build-{mode}", ["odin", "build", "odin/runhost", "-build-mode:test", "-vet", *flags, *TEST,
                                                 f"-define:ODIN_TEST_NAMES={selected}", f"-out:{binary}"])
        if built:
            # The stores live below the fixture directory, never in the checkout.
            ok, out = run(f"runhost-{mode}", ["python", "-B", "-c",
                                              "import os,sys;os.chdir(sys.argv[1]);os.execv(sys.argv[2],[sys.argv[2]])",
                                              fixture, binary])
            require(ok and f"Finished {len(RUNHOST_TESTS)} tests" in out, f"runhost-{mode} did not finish the named tests")


def model():
    faults = fault_controls.wanted("verify:rerun-blocker", fault_controls.defines(
        "RB_MUTANT", (row[0] for row in MUTANTS), "tests/rerun_blocker/replay"))
    traces = private_dir("traces-")
    run("quint-check", [".raven/raven", "quint", "check", SPEC])
    run("quint-named", ["quint", "test", SPEC, "--match", "_run$", "--backend", "rust", f"--seed={SEED}",
                        "--out-itf", f"{traces}/{{test}}.itf.json"])
    run("quint-invariant", ["quint", "run", SPEC, "--invariant=safe", "--max-samples=1000", "--max-steps=30",
                            f"--seed={SEED}", "--backend", "rust", "--verbosity=1"])
    ok, text = run("quint-simulate", [".raven/raven", "quint", "simulate", SPEC, "safe", "100", "30", SEED])
    replay = ["odin", "build", "tests/rerun_blocker/replay", *check_modes.plain(), "-vet", "-vet-packages:main,rerunevidence", ATTR]
    exe = SCRATCH / "replay"
    built, _ = run("replay-build", [*replay, f"-out:{exe}"])
    named = {n: traces / f"{n}_run.itf.json" for n in NAMED}
    retained = HERE / "traces/stale_fallback.itf.json"
    if not built or not require(all(p.is_file() for p in named.values()), "a named trace is missing"):
        return
    run("replay-named", [exe, *named.values(), retained])
    if ok:
        try:
            files = sorted(simulation_dir(ROOT, text).glob("*.itf.json"))
            require(len(files) == 100, f"expected 100 simulated traces, found {len(files)}")
            run("replay-simulated", [exe, *files])
        except (ValueError, OSError) as exc:
            require(False, f"simulation validation: {exc}")
    for name, witness, field in MUTANTS if faults else ():
        mutant = SCRATCH / f"replay-{name}"
        built, _ = run(f"mutant-build-{name}", [*replay, f"-define:RB_MUTANT={name}", f"-out:{mutant}"])
        if not built:
            continue
        for trace in [named[witness], *([retained] if name == "stale_fallback" else [])]:
            rejected, out = run(f"mutant-{name}", [mutant, trace], expect=(1,))
            if rejected:
                require("STATE_MISMATCH" in out and f"field {field}: expected" in out,
                        f"mutant {name} was rejected but not at field {field}")
    if faults:
        run("replay-restored", [exe, *named.values(), retained])


def processes():
    for mode, flags in MODES.items():
        out = private_dir(f"cli-{mode}-")
        cli, fixture = out / "noko", out / "fixture"
        built, _ = run(f"cli-build-{mode}", ["python", "-IB", str(ROOT / "scripts/noko_artifact.py"), "build", "--", "odin", "build", "odin/cmd/noko", "-vet", "-vet-packages:main,operator",
                                             *flags, f"-out:{cli}"])
        exported, _ = run(f"fixture-build-{mode}", ["odin", "build", "odin/runhost", "-build-mode:test", "-vet", *flags,
                                                    *TEST, "-define:ODIN_TEST_NAMES=runhost.native_blocked_agent_wave_fixture",
                                                    f"-out:{fixture}"])
        if built and exported:
            run(f"cli-{mode}", ["python", "-B", HERE / "cli.py", cli, fixture])


boundaries()
proof()
native()
model()
processes()
if FAILURES:
    print("\n".join(["FAILED"] + FAILURES))
    sys.exit(1)
print(f"rerun blocker gate passed, logs in {SCRATCH}")
