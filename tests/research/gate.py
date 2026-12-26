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
UNIT_TESTS = {
    "research": ["admission_compares_every_field_and_the_exact_bound", "promotion_recovery_covers_every_row",
                 "archive_recovery_and_receipts_fail_closed", "values_keep_the_native_text_shapes",
                 "rounds_stop_at_three_turns_and_two_drones", "batches_of_one_to_four_turns_keep_the_exact_bound",
                 "intent_writers_compare_before_they_write",
                 "the_transcript_is_sized_by_the_pieces_it_renders"],
    "researchcli": ["five_forms_parse_with_each_pair_once", "parser_diagnostics_keep_their_order"],
}


def require(ok, detail):
    if not ok:
        raise ValueError(detail)


def main():
    os.chdir(ROOT)
    scratch_root = os.environ.get("RAVEN_RUN_DIR")
    if not scratch_root:
        sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
    scratch_root = Path(os.path.realpath(scratch_root))
    for prerequisite in (ROOT / ".raven/raven", ROOT / "vendor/hako/.raven/libhako_sqlite.a"):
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
    boundary("store", "odin/research/store", require_=["odin/research"], forbid=["odin/researchcli", *host])
    boundary("cli", "odin/researchcli",
             require_=["odin/research/store", "odin/adapter", "odin/knowledge/store", "odin/workboard/store",
                       "odin/topics/store", "vendor/hako/search"],
             forbid=["odin/cmd", "odin/retrieval", "odin/searchcli"])
    boundary("noko", "odin/cmd/noko", require_=["odin/researchcli"])
    boundary("replay", TESTS / "replay", require_=["odin/research"], forbid=["odin/research/store", *host])

    probe = run("probe-private", ["odin", "build", TESTS / "probe_private", *check_modes.plain(), "-vet", f"-out:{work}/probe"],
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

    lean = PKG / "proofs/Research.lean"
    code = re.sub(r"/-.*?-/", "", lean.read_text(), flags=re.S)
    for banned in ("sorry", "admit", "axiom", "native_decide"):
        require(re.search(r"\b" + banned + r"\b", code) is None, "proof uses " + banned)
    proof = run("lean", [ROOT / ".raven/raven", "lean", "prove", lean])
    require("warning:" not in proof, "proof has warnings")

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
    for mutant, witness in CONTROLS.items():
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
        run("cli-" + mode, [sys.executable, "-B", TESTS / "check.py", noko, cut_noko, seed_tool, private])

    summary = {"witnesses": WITNESSES, "seeds": SEEDS, "steps_per_seed": STEPS, "mutants": CONTROLS}
    (evidence / "summary.json").write_text(json.dumps(summary, indent=2))
    print("research thread check passed", (evidence / "summary.json").relative_to(ROOT))


if __name__ == "__main__":
    try:
        main()
    except (RuntimeError, ValueError, native_tests.Rejected) as error:
        print(error, file=sys.stderr)
        sys.exit(1)
