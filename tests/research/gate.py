"""Gate for native research threads: package boundaries, Lean, checked unit
tests, a Quint model replayed against the production decisions with targeted
mutants, and the real debug and speed noko CLIs. Run through
`raven builds run` so RAVEN_RUN_DIR is a private scratch directory. Logs,
traces and seeds stay under .raven."""
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "tests"))
from private_scratch import private_scratch  # noqa: E402
import native_tests  # noqa: E402
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402
PKG = ROOT / "odin/research"
TESTS = ROOT / "tests/research"
SEEDS = 20
STEPS = 30
WITNESSES = ["askRun", "refusalRun", "overflowRun", "closeRun", "archivedRun", "promoteRun", "adoptRun",
             "replaceRun", "indeterminateRun", "corruptRun", "receiptRun", "retrievalRun", "claimRun", "completionRun",
             "replacedRun", "staleClaimRun", "bytesRun"]
CONTROLS = {
    "owner_omitted": "refusalRun",
    "archived_append": "archivedRun",
    "seq_overflow": "overflowRun",
    "early_success": "receiptRun",
    "duplicate_promotion": "promoteRun",
    "title_only_adoption": "replaceRun",
    "skip_recheck": "retrievalRun",
    "blind_claim": "claimRun",
    "stale_completion": "completionRun",
    "target_only_completion": "replacedRun",
    "prior_tag_ignored": "staleClaimRun",
    "transcript_overflow": "bytesRun",
}
PAGE_WITNESSES = ("ownerPageRun", "exclusivePageRun", "stalePageRun", "lostPageRun")
PAGE_STORE_TESTS = ("page_reads_bounded_indexed_summaries", "page_rejects_corrupt_lookahead_and_schema",
                    "page_allocation_cut_releases_the_full_owner", "page_reader_pins_snapshot_until_commit",
                    "page_refuses_replacement_and_wal")
PAGE_CLI_TESTS = ("list_is_a_first_token_read_form", "page_renderer_survives_every_growth_cut")
PAGE_REPLAY_CONTROLS = {"page_owner_omitted": "ownerPageRun", "page_inclusive": "exclusivePageRun"}
PAGE_SQL_CONTROLS = {"owner": "first", "inclusive": "second"}
CONTROL_STORE_TESTS = ("control_cancellation_and_publication_serialize", "control_expiry_removal_and_retained_keys",
                       "control_v1_reads_and_upgrade_rollback", "control_failed_database_sync_rolls_back",
                       "control_partial_schema_is_never_admitted")
CONTROL_CLI_TESTS = ("tool_requires_one_exact_typed_request", "run_source_requires_one_exact_key",
                     "run_reply_with_plan_cannot_publish", "run_cancel_callback_observes_terminal_attempt")
CONTROL_WITNESSES = ("cancelFirstRun", "publishFirstRun", "changedEvidenceRun", "staleControlRun", "removedRun")
CONTROL_MUTANTS = {"evidence": ("changedEvidenceRun", 3, "publish", "outcome"),
                   "cancel_fence": ("cancelFirstRun", 3, "publish", "outcome"),
                   "visibility": ("removedRun", 3, "remove", "visible")}

UNIT_TESTS = {
    "research": ["admission_compares_every_field_and_the_exact_bound", "promotion_recovery_covers_every_row",
                 "archive_recovery_and_receipts_fail_closed", "values_keep_the_native_text_shapes",
                 "rounds_stop_at_three_turns_and_two_drones", "batches_of_one_to_four_turns_keep_the_exact_bound",
                 "intent_writers_compare_before_they_write",
                 "the_transcript_is_sized_by_the_pieces_it_renders"],
    "researchcli": ["five_forms_parse_with_each_pair_once", "parser_diagnostics_keep_their_order",
                    "handover_parser_requires_the_exact_pair", "handover_refuses_truncated_and_extended_frames",
                    "handover_recovery_decision_refuses_unknown_or_unauthorized_effects",
                    "handover_cuts_all_capture_allocations_and_releases_the_fence"],
}


def require(ok, detail):
    if not ok:
        raise ValueError(detail)


def page_model(run, evidence, work, faults):
    model = TESTS / "page.qnt"
    run("page-quint-check", [ROOT / ".raven/raven", "quint", "check", model])
    run("page-quint-witnesses", ["quint", "test", model, "--backend", "rust", "--match", "Run$",
                                 "--out-itf", str(evidence / "page-{test}.itf.json")])
    witnesses = {}
    for name in PAGE_WITNESSES:
        files = sorted(evidence.glob(f"page-{name}*.itf.json"))
        require(files, f"page witness {name} produced no trace")
        witnesses[name] = files[0]
    traces = [TESTS / "page-exclusive-regression.itf.json", *witnesses.values()]
    for seed in range(1, SEEDS + 1):
        target = evidence / f"page-seed-{seed}.itf.json"
        run(f"page-quint-seed-{seed}", ["quint", "run", model, "--backend", "rust", "--invariant", "safe",
                                       "--max-steps", STEPS, "--max-samples", 1, "--seed", seed, "--out-itf", target])
        traces.append(target)
    clean = work / "page-replay-clean"
    build = ["odin", "build", TESTS / "page_replay", "-vet", check_modes.tool()]
    run("page-replay-build-clean", [*build, f"-out:{clean}"])
    run("page-replay-clean", [clean, *traces])
    for mutant, witness in PAGE_REPLAY_CONTROLS.items() if faults else ():
        binary = work / f"page-replay-{mutant}"
        run("page-replay-build-" + mutant, [*build, f"-define:RESEARCH_MUTANT={mutant}", f"-out:{binary}"])
        text = run("page-replay-control-" + mutant, [binary, witnesses[witness]], expect_fail=True)
        step, op = (1, "first") if mutant == "page_owner_omitted" else (3, "next")
        require(f"step {step} op {op}" in text and "divergence" in text,
                f"page mutant {mutant} failed for another reason")
    if faults:
        run("page-replay-restored", [clean, *(witnesses[name] for name in PAGE_REPLAY_CONTROLS.values())])


def control_model(run, evidence, work, faults):
    model = TESTS / "control.qnt"
    run("control-quint-check", [ROOT / ".raven/raven", "quint", "check", model])
    run("control-quint-witnesses", ["quint", "test", model, "--backend", "rust", "--seed", "12345",
                                    "--match", "Run$", "--out-itf", str(evidence / "control-{test}.itf.json")])
    witnesses = {}
    for name in CONTROL_WITNESSES:
        files = sorted(evidence.glob(f"control-{name}*.itf.json"))
        require(files, f"control witness {name} produced no trace")
        witnesses[name] = files[0]
    traces = list(witnesses.values())
    for seed in (12345, 67890, 24680, 13579):
        target = evidence / f"control-seed-{seed}.itf.json"
        run(f"control-quint-seed-{seed}", ["quint", "run", model, "--backend", "rust", "--invariant", "safe",
                                           "--max-steps", STEPS, "--max-samples", 1, "--seed", seed, "--out-itf", target])
        traces.append(target)
    run("control-quint-invariant", ["quint", "run", model, "--backend", "rust", "--invariant", "safe",
                                    "--max-steps", STEPS, "--max-samples", 1000, "--seed", 12345])
    clean = work / "control-replay"
    build = ["odin", "build", TESTS / "control_replay", "-vet", check_modes.tool()]
    run("control-replay-build", [*build, f"-out:{clean}"])
    run("control-replay", [clean, *traces])
    corrupted = json.loads(witnesses["cancelFirstRun"].read_text())
    corrupted["states"][2]["outcome"] = "injected"
    bad = evidence / "control-corrupt.itf.json"
    bad.write_text(json.dumps(corrupted))
    rejected = run("control-corrupt-rejected", [clean, bad], expect_fail=True)
    require("step 2 op cancel field outcome" in rejected, "control replay diverged before corrupted state")
    for mutant, (witness, step, op, field) in CONTROL_MUTANTS.items() if faults else ():
        binary = work / f"control-replay-{mutant}"
        run(f"control-build-{mutant}", [*build, f"-define:RESEARCH_CONTROL_MUTANT={mutant}", f"-out:{binary}"])
        rejected = run(f"control-diverges-{mutant}", [binary, witnesses[witness]], expect_fail=True)
        require(f"step {step} op {op} field {field}" in rejected, f"control mutant {mutant} diverged at the wrong state")
    if faults:
        run("control-replay-restored", [clean, *(witnesses[case[0]] for case in CONTROL_MUTANTS.values())])


def main():
    faults = fault_controls.wanted("verify:research-threads", [
        *fault_controls.defines("RESEARCH_MUTANT", [*CONTROLS, *PAGE_REPLAY_CONTROLS], "odin/research", "tests/research/replay"),
        *fault_controls.defines("RESEARCH_CONTROL_MUTANT", CONTROL_MUTANTS, "odin/research"),
        *fault_controls.defines("RESEARCH_PAGE_SQL_MUTANT", PAGE_SQL_CONTROLS, "odin/research/store"),
    ])
    os.chdir(ROOT)
    scratch_root = os.environ.get("RAVEN_RUN_DIR")
    if not scratch_root:
        sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
    scratch_root = Path(os.path.realpath(scratch_root))
    for prerequisite in (ROOT / ".raven/raven", ROOT / "vendor/hako/lib/libhako_sqlite.a"):
        if not prerequisite.exists():
            sys.exit(f"missing prerequisite {prerequisite.relative_to(ROOT)}, run its mise task first")
    evidence = Path(tempfile.mkdtemp(prefix="research-check.", dir=ROOT / ".raven"))
    work = Path(tempfile.mkdtemp(prefix="research-bin.", dir=scratch_root))
    print("evidence", evidence.relative_to(ROOT), flush=True)

    def run(name, argv, env=None, expect_fail=False):
        log = evidence / (name + ".log")
        with log.open("x") as output:
            result = subprocess.run([str(a) for a in argv], stdout=output, stderr=subprocess.STDOUT,
                                    timeout=1800, env=dict(os.environ, **(env or {})), cwd=ROOT)
            output.write(f"\n[exit {result.returncode}]\n")
        text = log.read_text(errors="replace")
        ok = (result.returncode != 0) if expect_fail else (result.returncode == 0)
        print(name, "exit", result.returncode, "(expected failure)" if expect_fail else "", flush=True)
        if not ok:
            raise RuntimeError(f"{name} failed, complete log {log}\n" + text[-4000:])
        return text

    deps = ROOT / ".agents/skills/odin-package-design/scripts/deps.py"

    def boundary(name, entry, require_=(), forbid=()):
        argv = [sys.executable, "-B", deps, entry]
        for path in require_:
            argv += ["--require", path]
        for path in forbid:
            argv += ["--forbid", path]
        run("deps-" + name, argv)

    host = ["odin/cmd", "odin/adapter", "vendor/miko"]
    boundary("pure", "odin/research", require_=["odin/workboard"],
             forbid=["odin/research/store", "odin/researchcli", "odin/workboard/store", *host])
    boundary("handover", "odin/knowledgesink", require_=["odin/knowledge"],
             forbid=["odin/knowledge/store", "odin/knowledgecli", "odin/research", "odin/researchcli", *host])
    boundary("store", "odin/research/store", require_=["odin/research"], forbid=["odin/researchcli", *host])
    boundary("cli", "odin/researchcli",
             require_=["odin/research/store", "odin/adapter", "odin/knowledge/store", "odin/workboard/store",
                       "odin/topics/store", "vendor/hako/search"],
             forbid=["odin/cmd", "odin/retrieval", "odin/searchcli", "odin/runhost"])
    boundary("noko", "odin/cmd/noko", require_=["odin/researchcli"])
    boundary("replay", TESTS / "replay", require_=["odin/research"], forbid=["odin/research/store", *host])

    boundary("page-replay", TESTS / "page_replay", require_=["odin/research"],
             forbid=["odin/research/store", "odin/researchcli", *host])

    boundary("control-replay", TESTS / "control_replay", require_=["odin/research"],
             forbid=["odin/research/store", "odin/researchcli", *host])

    probe = run("probe-private", ["odin", "check", TESTS / "probe_private", "-vet"],
                expect_fail=True)
    for name in ("open_conn", "gather"):
        require(f"'{name}' is not exported" in probe, f"probe did not refuse {name}")

    # No fixture reply or path may reach production sources.
    production = [*PKG.glob("*.odin"), *(PKG / "store").glob("*.odin"), *(ROOT / "odin/researchcli").glob("*.odin")]
    for source in production:
        if source.name.endswith("_test.odin"):
            continue
        text = source.read_text()
        for banned in ("evidence found", "claude_fixture", "/Users/", "/Volumes/", "/tmp/"):
            require(banned not in text, f"{source.name} contains {banned}")

    for name, label in (("Research", "lean"), ("Page", "page-lean"), ("RunTurn", "control-lean")):
        lean = PKG / f"proofs/{name}.lean"
        code = re.sub(r"/-.*?-/", "", lean.read_text(), flags=re.S)
        for banned in ("sorry", "admit", "axiom", "native_decide"):
            require(re.search(r"\b" + banned + r"\b", code) is None, f"{name} proof uses {banned}")
        proof = run(label, [ROOT / ".raven/raven", "lean", "prove", lean])
        require("warning:" not in proof, f"{name} proof has warnings")

    handover = ROOT / "tests/knowledge_handover"
    proof = run("handover-lean", [ROOT / ".raven/raven", "lean", "prove", handover / "Handover.lean"])
    require("warning:" not in proof, "handover proof has warnings")
    run("handover-quint-witnesses", ["quint", "test", handover / "handover.qnt", "--backend", "rust",
                                     "--match", "Run$", "--out-itf", evidence / "handover-{test}.itf.json"])
    for witness in ("lostAckRun", "unknownRun", "replacementRun", "fencedRun"):
        require(list(evidence.glob(f"handover-{witness}*.itf.json")), f"missing handover witness {witness}")
    run("handover-quint-invariant", ["quint", "run", handover / "handover.qnt", "--backend", "rust",
                                     "--invariant", "safe", "--max-steps", STEPS, "--max-samples", SEEDS,
                                     "--seed", "1", "--out-itf", evidence / "handover-safe.itf.json"])

    selection = [sys.executable, "-B", ROOT / "tests/native_tests_check.py"]
    run("native-selection", selection)
    # Its verdicts must survive optimization: a runner that refuses nothing fails.
    text = run("native-selection-control", [*selection, "--accept-everything"], env={"PYTHONOPTIMIZE": "1"},
               expect_fail=True)
    require("native test selection failed: empty selection" not in text, "selection control refused too early")
    require("native test selection failed: unknown name" in text, "selection control failed for another reason")
    binaries = native_tests.Binaries(work, run)
    for package, tests in UNIT_TESTS.items():
        for mode in check_modes.select(("none", "speed")):
            flags = ["-vet", f"-o:{mode}", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", "-define:ODIN_TEST_THREADS=1"]
            binaries.select(f"unit-{package}-{mode}", f"odin/{package}", flags,
                            [f"{package}.{name}" for name in tests])

    store_names = [f"researchstore.{name}" for name in (*PAGE_STORE_TESTS, *CONTROL_STORE_TESTS)]
    cli_names = [f"researchcli.{name}" for name in (*PAGE_CLI_TESTS, *CONTROL_CLI_TESTS)]
    vetted = ["-vet", "-vet-nil-deref", "-vet-uninitialized", "-vet-atomic-access",
              "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", "-define:ODIN_TEST_THREADS=1"]
    for mode in check_modes.select(("none", "speed")):
        binaries.select(f"page-store-{mode}", "odin/research/store",
                        [*vetted, "-vet-packages:researchstore", f"-o:{mode}"], store_names)
        binaries.select(f"page-cli-{mode}", "odin/researchcli",
                        [*vetted, "-vet-packages:researchcli", f"-o:{mode}"], cli_names)
    for sanitizer in ("address", "thread"):
        shim = ["-define:RESEARCH_PAGE_STORE_ASAN_SHIM=true"] if sanitizer == "address" else []
        binaries.select(f"page-store-{sanitizer}", "odin/research/store",
                        [*vetted, "-vet-packages:researchstore", "-debug", *check_modes.plain(),
                         f"-sanitize:{sanitizer}", *shim], store_names,
                        env={"ASAN_OPTIONS": "detect_stack_use_after_return=1"})

        cli_shim = ["-define:RESEARCH_TURN_CLI_ASAN_SHIM=true"] if sanitizer == "address" else []
        binaries.select(f"control-cli-{sanitizer}", "odin/researchcli",
                        [*vetted, "-vet-packages:researchcli", "-debug", *check_modes.plain(),
                         f"-sanitize:{sanitizer}", *cli_shim],
                        [f"researchcli.{name}" for name in CONTROL_CLI_TESTS],
                        env={"ASAN_OPTIONS": "detect_stack_use_after_return=1"})

    control_model(run, evidence, work, faults)
    page_model(run, evidence, work, faults)
    model = PKG / "research.qnt"
    run("quint-check", [ROOT / ".raven/raven", "quint", "check", model])
    run("quint-witnesses", ["quint", "test", model, "--backend", "rust", "--match", "Run$",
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

    clean = work / "replay-clean"
    run("replay-build-clean", ["odin", "build", TESTS / "replay", "-vet", check_modes.tool(), f"-out:{clean}"])
    run("replay-clean", [clean, *traces])
    for mutant, witness in CONTROLS.items() if faults else ():
        binary = work / ("replay-" + mutant)
        run("replay-build-" + mutant, ["odin", "build", TESTS / "replay", "-vet", check_modes.tool(),
                                       f"-define:RESEARCH_MUTANT={mutant}", f"-out:{binary}"])
        text = run("control-" + mutant, [binary, witnesses[witness]], expect_fail=True)
        require("divergence" in text, f"mutant {mutant} failed for another reason")

    # Real executables over private stores, debug and optimized.
    fixtures = private_scratch(work)
    for mode, extra in check_modes.select((("none", ["-debug"]), ("speed", []))):
        noko, cut_noko, seed_tool = work / f"noko-{mode}", work / f"noko-cuts-{mode}", work / f"seed-{mode}"
        run("build-noko-" + mode, ["python", "-IB", str(ROOT / "scripts/noko_artifact.py"), "build", "--", "odin", "build", "odin/cmd/noko", "-vet", "-vet-packages:main,research,researchcli,researchstore,sqlitefile",
                                   f"-o:{mode}", *extra, f"-out:{noko}"])
        run("build-cuts-" + mode, ["odin", "build", "odin/cmd/noko", "-vet", f"-o:{mode}", *extra,
                                   "-define:RESEARCH_CUTS=true", f"-out:{cut_noko}"])
        run("build-seed-" + mode, ["odin", "build", TESTS / "seed", "-vet", f"-o:{mode}", *extra, f"-out:{seed_tool}"])
        private = Path(tempfile.mkdtemp(prefix=f"fixtures-{mode}.", dir=fixtures))
        output = run("cli-" + mode, [sys.executable, "-B", TESTS / "check.py", noko, cut_noko, seed_tool, private])
        require("case scoped_handover_sink passed" in output, "selected handover consumer case did not run")
        for mutant, witness in PAGE_SQL_CONTROLS.items() if faults else ():
            binary = work / f"page-sql-{mode}-{mutant}"
            run(f"page-sql-build-{mode}-{mutant}", ["odin", "build", "odin/cmd/noko", "-vet",
                f"-o:{mode}", *extra, f"-define:RESEARCH_PAGE_SQL_MUTANT={mutant}", f"-out:{binary}"])
            mutant_private = Path(tempfile.mkdtemp(prefix=f"page-{mode}-{mutant}.", dir=fixtures))
            text = run(f"page-sql-control-{mode}-{mutant}", [sys.executable, "-B", TESTS / "check.py",
                       binary, cut_noko, seed_tool, mutant_private, witness], expect_fail=True)
            failed = (f"AssertionError: clean page {witness} exit 1: noko: research store is corrupt",
                      f"AssertionError: clean page {witness} rows diverged")
            require(any(message in text for message in failed), f"page SQL {mutant} failed for another reason")
            restored = Path(tempfile.mkdtemp(prefix=f"page-{mode}-restored-{mutant}.", dir=fixtures))
            run(f"page-sql-restored-{mode}-{mutant}", [sys.executable, "-B", TESTS / "check.py",
                noko, cut_noko, seed_tool, restored, witness])

    summary = {"witnesses": WITNESSES, "seeds": SEEDS, "steps_per_seed": STEPS,
               "page_witnesses": PAGE_WITNESSES, "control_witnesses": CONTROL_WITNESSES}
    if faults:
        summary.update(mutants=CONTROLS, page_mutants=PAGE_REPLAY_CONTROLS,
                       page_sql_mutants=PAGE_SQL_CONTROLS, control_mutants=CONTROL_MUTANTS)
    (evidence / "summary.json").write_text(json.dumps(summary, indent=2))
    print("research thread check passed", (evidence / "summary.json").relative_to(ROOT))


if __name__ == "__main__":
    try:
        main()
    except (RuntimeError, ValueError, native_tests.Rejected) as error:
        print(error, file=sys.stderr)
        sys.exit(1)
