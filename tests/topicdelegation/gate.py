"""Gate for local specialist delegation: package and public import boundaries,
Lean, checked unit tests, a Quint model replayed against the production
decision with targeted mutants, and the real debug and speed noko CLIs. Run
through `raven builds run` so RAVEN_RUN_DIR is a private scratch directory.
Logs, traces and seeds stay under .raven."""
import json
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
import native_tests  # noqa: E402
from turn_proposals import model as turn_model, mutations as turn_mutations  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
PKG = ROOT / "odin/workboard"
TESTS = ROOT / "tests/topicdelegation"
SEEDS = 20
STEPS = 30
WITNESSES = ["success_run", "review_run", "expiry_run", "adoption_run", "names_run", "binding_run", "epoch_run",
             "snapshot_run", "owner_run", "drift_run", "cancel_run", "answer_run", "replay_run"]
# mutant: witness whose replay must diverge in the reported status
CONTROLS = {
    "lease_name": "names_run",
    "lease_epoch": "epoch_run",
    "lease_snapshot": "snapshot_run",
    "lease_owner": "owner_run",
    "lease_inclusive": "expiry_run",
    "lease_double_answer": "answer_run",
    "lease_duplicate": "replay_run",
}
UNIT_TESTS = [
    "lease_expiry_is_exclusive_and_takeover_issues_a_new_epoch",
    "every_fence_alone_refuses_and_leaves_the_board_unchanged",
    "one_name_holds_one_live_lease",
    "repeats_return_the_receipt_and_changed_bytes_conflict",
    "delivery_review_and_retry_keep_the_lease_rules",
    "a_question_resolves_once_and_cancel_revokes_continuation",
    "inactive_or_changed_policy_blocks_work_but_not_revocation",
    "broken_predecessors_and_clock_regression_refuse",
    "bare_requests_cannot_touch_a_delegated_task",
    "lean_vectors_match_the_production_transition",
    "clock_and_ttl_limits_are_exact",
    "committed_entries_do_not_borrow_request_bytes",
    "a_full_history_refuses_without_a_change",
]
PRIVATE = ["new_lease", "name_busy", "scope_check", "scope_commit", "graph_check", "repeated", "apply_signed"]


def main():
    faults = fault_controls.wanted("verify:topic-delegation", fault_controls.defines(
        "WORKBOARD_MUTANT", CONTROLS, "odin/workboard"))
    os.chdir(ROOT)
    scratch_root = os.environ.get("RAVEN_RUN_DIR")
    if not scratch_root:
        sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
    scratch_root = os.path.realpath(scratch_root)
    for prerequisite in (ROOT / ".raven/raven", ROOT / "vendor/hako/lib/libhako_sqlite.a"):
        if not prerequisite.exists():
            sys.exit(f"missing prerequisite {prerequisite.relative_to(ROOT)}, run its mise task first")
    (ROOT / ".raven").mkdir(exist_ok=True)
    evidence = Path(tempfile.mkdtemp(prefix="topicdelegation-check.", dir=ROOT / ".raven"))
    work = Path(tempfile.mkdtemp(prefix="topicdelegation-bin.", dir=scratch_root))
    print("evidence", evidence.relative_to(ROOT), flush=True)

    def run(name, argv, env=None, expect_fail=False):
        log = evidence / (name + ".log")
        with log.open("x") as output:
            result = subprocess.run([str(a) for a in argv], stdout=output, stderr=subprocess.STDOUT,
                                    timeout=1800, env=dict(os.environ, **(env or {})), cwd=ROOT)
        text = log.read_text(errors="replace")
        ok = (result.returncode != 0) if expect_fail else (result.returncode == 0)
        print(name, "exit", result.returncode, "(expected failure)" if expect_fail else "", flush=True)
        if not ok:
            raise RuntimeError(f"{name} failed, complete log {log}\n" + text[-3000:])
        return text

    def require(ok, detail):
        if not ok:
            raise ValueError(detail)

    # Package boundaries, including everything reachable transitively.
    deps = ROOT / ".agents/skills/odin-package-design/scripts/deps.py"

    def boundary(name, entry, require_=(), forbid=()):
        argv = [sys.executable, "-B", deps, entry]
        for path in require_:
            argv += ["--require", path]
        for path in forbid:
            argv += ["--forbid", path]
        run("deps-" + name, argv)

    host = ["odin/cmd", "odin/flowrun", "odin/adapter", "vendor/miko"]
    pure = ["odin/workboard/store", "odin/workcli", *host]
    boundary("workboard", "odin/workboard", forbid=pure)
    boundary("turnproposal", "odin/turnproposal", forbid=[*pure, "odin/workboard", "odin/catalog"])
    boundary("turnproposal-replay", ROOT / "tests/turn_proposals/replay",
             require_=["odin/turnproposal", "odin/workboard", "vendor/raven/quint-odin"], forbid=pure)
    boundary("workplan", "odin/workplan", require_=["odin/workboard"], forbid=pure)
    boundary("store", "odin/workboard/store", require_=["odin/workboard", "odin/topics/store"],
             forbid=["odin/workcli", *host])
    boundary("workcli", "odin/workcli", require_=["odin/workboard/store", "odin/topics/store"], forbid=host)
    boundary("noko", "odin/cmd/noko", require_=["odin/workcli", "odin/flowrun"])
    boundary("replay", TESTS / "replay", require_=["odin/workboard", "vendor/raven/quint-odin"], forbid=pure)
    boundary("forge", TESTS / "forge", require_=["odin/workboard"], forbid=pure)
    boundary("cuts", TESTS / "cuts", require_=["odin/workboard/store"], forbid=["odin/workcli", *host])

    # Public import boundary. The replay and forge are the accepted consumers.
    probe = run("probe-private", ["odin", "check", TESTS / "probe_private", "-vet", "-max-error-count:40"], expect_fail=True)
    for name in PRIVATE:
        require(f"'{name}' is not exported by 'workboard'" in probe, f"probe did not refuse {name}")
    typed = run("negative-name", ["odin", "check", TESTS / "negative/text_as_name.odin", "-file", "-vet"],
                expect_fail=True)
    require("Name" in typed and "string" in typed, "text passed as a name failed for the wrong reason")

    # Lean: no holes and no new axioms.
    lean = PKG / "proofs/Delegation.lean"
    code = "\n".join(line for line in lean.read_text().splitlines() if not line.lstrip().startswith("--"))
    code = re.sub(r"/-.*?-/", "", code, flags=re.S).replace("#print axioms", "")
    for banned in ("sorry", "admit", "axiom", "native_decide"):
        require(re.search(r"\b" + banned + r"\b", code) is None, "proof uses " + banned)
    run("lean", [ROOT / ".raven/raven", "lean", "prove", lean])

    # Unit tests in checked and speed modes, bad memory fatal, exact names.
    binaries = native_tests.Binaries(work, run)
    for mode in check_modes.select(("none", "speed")):
        binaries.select("unit-" + mode, PKG,
                        ["-vet", f"-o:{mode}", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
                         "-define:ODIN_TEST_THREADS=1"], ["workboard." + name for name in UNIT_TESTS])

    # Quint: model check, deterministic witnesses and seeded traces.
    model = PKG / "delegation.qnt"
    run("quint-check", [ROOT / ".raven/raven", "quint", "check", model])
    run("quint-witnesses", ["quint", "test", model, "--backend", "rust", "--match", "_run$",
                            "--out-itf", str(evidence / "{test}.itf.json")])
    witnesses = {}
    for name in WITNESSES:
        found = sorted(evidence.glob(name + "*.itf.json"))
        require(found, f"witness {name} produced no trace")
        witnesses[name] = found[0]
    traces = list(witnesses.values())
    for seed in range(1, SEEDS + 1):
        target = evidence / f"seed-{seed}.itf.json"
        run(f"quint-seed-{seed}", ["quint", "run", model, "--backend", "rust", "--invariant", "safe",
                                   "--max-steps", STEPS, "--max-samples", 1, "--seed", seed, "--out-itf", target])
        traces.append(target)

    # Replay the production decision. Clean first, then each mutant.
    replay_env = {"RAVEN_RUN_DIR": str(work)}
    clean = work / "replay-clean"
    run("replay-build-clean", ["odin", "build", TESTS / "replay", "-vet", check_modes.tool(), f"-out:{clean}"])
    run("replay-clean", [clean, *traces], env=replay_env)
    controls = {}
    if faults:
        for mutant, witness in CONTROLS.items():
            binary = work / ("replay-" + mutant)
            run("replay-build-" + mutant, ["odin", "build", TESTS / "replay", "-vet", check_modes.tool(),
                                           f"-define:WORKBOARD_MUTANT={mutant}", f"-out:{binary}"])
            failing = witnesses[witness]
            text = run("control-" + mutant, [binary, failing], env=replay_env, expect_fail=True)
            require("status" in text, f"mutant {mutant} did not diverge in status")
            minimized = evidence / f"minimized-{mutant}.itf.json"
            run("shrink-" + mutant, [ROOT / ".raven" / "raven", "quint", "shrink", failing, minimized, "--runner", binary],
                env={"RAVEN_RUNNER_BIN": str(binary), **replay_env})
            run("minimized-" + mutant + "-fails", [binary, minimized], env=replay_env, expect_fail=True)
            run("minimized-" + mutant + "-clean", [clean, minimized], env=replay_env)
            controls[mutant] = {"witness": witness, "minimized": str(minimized.relative_to(ROOT))}

    turn_model.check(run, evidence, work)

    # Real executables over private stores, debug and optimized.
    for mode, extra in check_modes.select((("none", ["-debug"]), ("speed", []))):
        noko, forge = work / f"noko-{mode}", work / f"forge-{mode}"
        run("build-noko-" + mode, ["python", "-IB", str(ROOT / "scripts/noko_artifact.py"), "build", "--", "odin", "build", "odin/cmd/noko", "-vet",
                                   "-vet-packages:main,operator,workcli,workplan,workview", f"-o:{mode}", *extra,
                                   f"-out:{noko}"])
        run("build-forge-" + mode, ["odin", "build", TESTS / "forge", "-vet", f"-o:{mode}", *extra, f"-out:{forge}"])
        cuts = work / f"cuts-{mode}"
        run("build-cuts-" + mode, ["odin", "build", TESTS / "cuts", "-vet", f"-o:{mode}", *extra, f"-out:{cuts}"])
        run("cli-" + mode, [sys.executable, "-B", TESTS / "check.py", noko, forge, cuts], env=replay_env)
        consumer = work / f"turn-catalog-{mode}"
        run("turn-build-consumer-" + mode, ["odin", "build", ROOT / "tests/definition_edits/consumer", "-vet",
                                           f"-o:{mode}", *extra, f"-out:{consumer}"])
        probe = work / f"turn-noko-{mode}"
        run("turn-build-probe-" + mode, ["odin", "build", ROOT / "odin/cmd/noko", "-vet", "-vet-packages:main",
                                        f"-o:{mode}", *extra, "-define:NOKO_CATALOG_DURABILITY_PROBE=true", f"-out:{probe}"])
        run("turn-cli-" + mode, [sys.executable, "-B", ROOT / "tests/turn_proposals/check.py", "local",
                                evidence, probe, forge, consumer], env=replay_env)
        if mode == "none":
            turn_mutations.check(run, evidence, work, probe, forge, consumer)

    summary = {"witnesses": WITNESSES, "seeds": SEEDS, "steps_per_seed": STEPS, "controls": controls}
    (evidence / "summary.json").write_text(json.dumps(summary, indent=2))
    print("topic delegation check passed", (evidence / "summary.json").relative_to(ROOT))


if __name__ == "__main__":
    try:
        main()
    except (RuntimeError, ValueError, native_tests.Rejected) as error:
        print(error, file=sys.stderr)
        sys.exit(1)
