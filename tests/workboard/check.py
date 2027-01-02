"""Gate for the R5 workboard: package boundaries, Lean, Quint, unit tests in
checked and speed modes, the typed consumer on real files, wrong-ID compile
failures, trace replay with fresh-handle comparison and seeded negative
controls. Run through `raven builds run` so RAVEN_RUN_DIR is a private scratch
directory. Evidence and complete logs stay under .raven."""
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
sys.path.append(str(Path(__file__).resolve().parents[1]))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402
import native_tests  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
PKG = ROOT / "odin/workboard"
TESTS = ROOT / "tests/workboard"
SEEDS = 20
STEPS = 30
# Store cases over the real codec and private directories. The barrier define
# gives the replacement case its content.
STORE_CASES = ("store.dependency_history_codec_needs_no_temporary_growth",
               "store.a_newer_image_is_a_replacement_and_nothing_else_is")
CONTROLS = {
    # mutant: (unit test that must fail, replay field that must differ)
    "stale_bypass": ("stale_version_wins_and_changes_nothing", "status"),
    "secondary_cycle": ("cycle_through_secondary_edge_is_rejected", "status"),
    "lost_promotion": ("links_comments_and_single_promotion", "comment"),
    "reverse_order": ("children_follow_placement_order", "order.children"),
}


def main():
    faults = fault_controls.wanted("verify:workboard", fault_controls.defines(
        "WORKBOARD_MUTANT", CONTROLS, PKG))
    os.chdir(ROOT)
    scratch_root = os.environ.get("RAVEN_RUN_DIR")
    if not scratch_root:
        sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
    (ROOT / ".raven").mkdir(exist_ok=True)
    evidence = Path(tempfile.mkdtemp(prefix="workboard-check.", dir=ROOT / ".raven"))
    work = Path(tempfile.mkdtemp(prefix="workboard-bin.", dir=scratch_root))
    print("evidence", evidence.relative_to(ROOT), flush=True)
    summary = {"revision": git("rev-parse", "HEAD"), "steps": []}

    def run(name, argv, env=None, expect_fail=False, cwd=None):
        log = evidence / (name + ".log")
        merged = dict(os.environ, **(env or {}))
        with log.open("x") as output:
            result = subprocess.run([str(a) for a in argv], stdout=output, stderr=subprocess.STDOUT,
                                    timeout=1800, env=merged, cwd=cwd or ROOT)
        text = log.read_text(errors="replace")
        ok = (result.returncode != 0) if expect_fail else (result.returncode == 0)
        summary["steps"].append({"name": name, "exit": result.returncode,
                                 "expected_failure": expect_fail, "log": str(log.relative_to(ROOT))})
        print(name, "exit", result.returncode, "(expected failure)" if expect_fail else "", flush=True)
        if not ok:
            raise RuntimeError(name + " failed:\n" + text[-2000:])
        return text

    def require(ok, detail):
        if not ok:
            raise ValueError(detail)

    # Package boundaries, including everything reachable transitively.
    deps = ROOT / ".agents/skills/odin-package-design/scripts/deps.py"
    shared = ["--forbid", "odin/adapter", "--forbid", "vendor/miko", "--forbid", "odin/cmd",
              "--forbid", "odin/aicli", "--forbid", "odin/flowapi", "--forbid", "odin/runhost",
              "--forbid", "odin/runstore", "--forbid", "odin/runstate", "--forbid", "odin/tui",
              "--forbid", "odin/planhost", "--forbid", "vendor/raven"]
    run("deps-pure", [sys.executable, "-B", deps, PKG, "--forbid", PKG / "store", *shared])
    run("deps-store", [sys.executable, "-B", deps, PKG / "store", "--require", PKG, *shared])
    run("deps-consumer", [sys.executable, "-B", deps, TESTS / "consumer", "--require", PKG / "store",
                          "--require", PKG, *shared])
    run("deps-replay", [sys.executable, "-B", deps, PKG / "replay", "--require", PKG / "store",
                        "--require", "vendor/raven/quint-odin"])
    for source in sorted(PKG.glob("*.odin")):
        text = source.read_text()
        require(re.search(r"^\s*foreign\s+(import|\w+\s*\{)", text, re.M) is None,
                f"{source.name} imports foreign code")
        require(re.search(r'^\s*import\s+(\w+\s+)?"(core:(os|sys|time)|vendor:|base:intrinsics)', text, re.M) is None,
                f"{source.name} imports host facilities")

    # Lean proofs: no holes and no new axioms.
    lean = PKG / "proofs/Workboard.lean"
    code = "\n".join(line for line in lean.read_text().splitlines() if not line.lstrip().startswith("--"))
    for banned in ("sorry", "admit", "axiom", "native_decide"):
        require(re.search(r"\b" + banned + r"\b", code) is None, "proof uses " + banned)
    run("lean", [ROOT / ".raven/raven", "lean", "prove", lean])

    # Unit tests of the pure package, checked and speed modes, bad memory fatal.
    for mode in check_modes.select(("none", "speed")):
        run("pure-" + mode, ["odin", "test", PKG, "-vet", f"-o:{mode}",
                             "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
                             "-define:ODIN_TEST_THREADS=1", f"-out:{work}/pure-{mode}"])
    binaries = native_tests.Binaries(work, run)
    for mode in check_modes.select(("none", "speed")):
        binaries.select("store-" + mode, PKG / "store",
                        ["-vet", f"-o:{mode}", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
                         "-define:ODIN_TEST_THREADS=1", "-define:WORKBOARD_READ_BARRIER=true"], STORE_CASES)
    # Seeded defects make exactly the intended unit test fail.
    if faults:
        for mutant, (test, _) in CONTROLS.items():
            text = run("pure-control-" + mutant,
                       ["odin", "test", PKG, "-vet", "-o:none", f"-define:WORKBOARD_MUTANT={mutant}",
                        "-define:ODIN_TEST_THREADS=1", f"-out:{work}/pure-{mutant}"], expect_fail=True)
            require(test in text, f"control {mutant} did not fail {test}")

    # Typed consumer on real private directories, both modes.
    for mode, extra in check_modes.select((("none", ["-debug"]), ("speed", []))):
        binary = work / ("consumer-" + mode)
        run("consumer-build-" + mode, ["odin", "build", TESTS / "consumer", "-vet",
                                       "-vet-packages:main,workboard,store", f"-o:{mode}", *extra,
                                       f"-out:{binary}"])
        private = work / ("consumer-scratch-" + mode)
        private.mkdir(mode=0o700)
        os.chmod(private, 0o700)
        out = run("consumer-run-" + mode, [binary, private])
        require("workboard consumer ok" in out, "consumer did not finish")

    # Wrong identifiers do not compile; the typed companion does.
    cases = {"comment_as_task": ("Comment_ID", "Task_ID"), "link_as_comment": ("Link_ID", "Comment_ID"),
             "raw_integer_as_task": ("u64", "Task_ID"), "string_as_topic": ("string", "Topic_ID")}
    for name, (have, want) in cases.items():
        text = run("negative-" + name, ["odin", "check", TESTS / "negative" / (name + ".odin"), "-file", "-vet"],
                   expect_fail=True)
        require(have in text and want in text, f"{name} failed for the wrong reason")
    run("negative-typed-ok", ["odin", "check", TESTS / "negative/typed_ids_ok.odin", "-file", "-vet"])

    # Quint: model check and named witnesses.
    model = PKG / "model.qnt"
    run("quint-check", [ROOT / ".raven/raven", "quint", "check", model])
    witnesses = run("quint-witnesses", ["quint", "test", model, "--backend", "rust", "--match", "_run$",
                                         "--out-itf", str(evidence / "{test}.itf.json")])
    require("passing" in witnesses and "failing" not in witnesses, "witness runs did not all pass")
    traces = sorted(evidence.glob("*_run*.itf.json")) or sorted(evidence.glob("*.itf.json"))
    require(len(traces) >= 10, "expected a trace per named witness")
    for seed in range(1, SEEDS + 1):
        target = evidence / f"seed-{seed}.itf.json"
        run(f"quint-seed-{seed}", ["quint", "run", model, "--backend", "rust", "--invariant", "safe",
                                    "--max-steps", str(STEPS), "--max-samples", "1", "--seed", str(seed),
                                    "--out-itf", str(target)])
        traces.append(target)

    # Replay against the real implementation; clean first, then each control.
    clean = work / "replay-clean"
    run("replay-build-clean", ["odin", "build", PKG / "replay", "-vet", check_modes.tool(), f"-out:{clean}"])
    run("replay-clean", [clean, *traces], env={"RAVEN_RUN_DIR": str(work)})
    if faults:
        for mutant, (_, field) in CONTROLS.items():
            binary = work / ("replay-" + mutant)
            run("replay-build-" + mutant, ["odin", "build", PKG / "replay", "-vet", check_modes.tool(),
                                             f"-define:WORKBOARD_MUTANT={mutant}", f"-out:{binary}"])
            failing = None
            for trace in traces:
                log = evidence / f"control-{mutant}-{trace.stem}.log"
                with log.open("x") as output:
                    result = subprocess.run([str(binary), str(trace)], stdout=output, stderr=subprocess.STDOUT,
                                            env=dict(os.environ, RAVEN_RUN_DIR=str(work)), timeout=900)
                if result.returncode != 0 and field in log.read_text(errors="replace"):
                    failing = trace
                    break
            require(failing is not None, f"control {mutant} never failed the {field} comparison")
            minimized = evidence / f"minimized-{mutant}.itf.json"
            run("shrink-" + mutant, [ROOT / ".raven" / "raven", "quint", "shrink", failing, minimized, "--runner", binary],
                env={"RAVEN_RUNNER_BIN": str(binary), "RAVEN_RUN_DIR": str(work)})
            # The minimized trace still fails the mutant and passes the clean build.
            run("minimized-" + mutant + "-fails", [binary, minimized], expect_fail=True, env={"RAVEN_RUN_DIR": str(work)})
            run("minimized-" + mutant + "-clean", [clean, minimized], env={"RAVEN_RUN_DIR": str(work)})
            summary.setdefault("controls", {})[mutant] = {"trace": failing.name, "seed_or_witness": failing.stem,
                                                           "minimized": str(minimized.relative_to(ROOT))}
        # Clean replay again after all controls.
        run("replay-clean-final", [clean, *traces], env={"RAVEN_RUN_DIR": str(work)})
    summary["coverage"] = {"witnesses": len(traces) - SEEDS, "seeds": SEEDS, "steps_per_seed": STEPS}
    (evidence / "summary.json").write_text(json.dumps(summary, indent=2))
    print("workboard check passed", (evidence / "summary.json").relative_to(ROOT))


def git(*args):
    return subprocess.run(["git", *args], capture_output=True, text=True, cwd=ROOT).stdout.strip()


if __name__ == "__main__":
    try:
        main()
    except (RuntimeError, ValueError) as error:
        print(error, file=sys.stderr)
        sys.exit(1)
