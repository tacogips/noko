"""Gate for the R5 knowledge store: package boundaries, Lean, Quint, unit tests in
checked and speed modes with fatal bad memory, the typed consumer on real files
in debug and speed builds, wrong-ID compile failures, trace replay with
fresh-handle comparison and seeded negative controls (clean baseline first,
mutants next, restored production last). Run through `raven builds run` so
RAVEN_RUN_DIR is a private scratch directory. Evidence and complete logs stay
under .raven."""
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
PKG = ROOT / "odin/knowledge"
TESTS = ROOT / "tests/knowledge"
SEEDS = 20
STEPS = 30
CONTROLS = {
    # mutant: (unit test that must fail or None, consumer must fail, replay field that must differ)
    "stale_bypass": ("stale_version_wins_and_changes_nothing", True, "status"),
    "stale_revision": ("stale_revision_rejects", True, "status"),
    "early_publish": (None, True, "cur.ver"),
}


def main():
    os.chdir(ROOT)
    scratch_root = os.environ.get("RAVEN_RUN_DIR")
    if not scratch_root:
        sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
    (ROOT / ".raven").mkdir(exist_ok=True)
    evidence = Path(tempfile.mkdtemp(prefix="knowledge-check.", dir=ROOT / ".raven"))
    work = Path(tempfile.mkdtemp(prefix="knowledge-bin.", dir=scratch_root))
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
              "--forbid", "odin/planhost", "--forbid", "odin/workboard", "--forbid", "vendor/raven"]
    run("deps-pure", [sys.executable, "-B", deps, PKG, "--forbid", PKG / "store", *shared])
    run("deps-store", [sys.executable, "-B", deps, PKG / "store", "--require", PKG, *shared])
    run("deps-consumer", [sys.executable, "-B", deps, TESTS / "consumer", "--require", PKG / "store",
                          "--require", PKG, *shared])
    run("deps-replay", [sys.executable, "-B", deps, PKG / "replay", "--require", PKG / "store",
                        "--require", "vendor/raven/quint-odin", "--forbid", "odin/workboard"])
    for source in sorted(PKG.glob("*.odin")):
        text = source.read_text()
        require(re.search(r"^\s*foreign\s+(import|\w+\s*\{)", text, re.M) is None,
                f"{source.name} imports foreign code")
        require(re.search(r'^\s*import\s+(\w+\s+)?"(core:(os|sys|time)|vendor:|base:intrinsics)', text, re.M) is None,
                f"{source.name} imports host facilities")
    # One storage authority: no database, network or ambient path in the package.
    for source in sorted(PKG.rglob("*.odin")):
        if "replay" in source.relative_to(PKG).parts:
            continue  # the replay driver reads only the runner's scratch variable
        text = source.read_text()
        require(re.search(r'getenv|"HOME"|core:net|sqlite', text) is None, f"{source} reaches ambient state")

    # Lean proofs: no holes and no new axioms.
    lean = PKG / "proofs/Knowledge.lean"
    code = "\n".join(line for line in lean.read_text().splitlines() if not line.lstrip().startswith("--"))
    for banned in ("sorry", "admit", "axiom", "native_decide"):
        require(re.search(r"\b" + banned + r"\b", code) is None, "proof uses " + banned)
    run("lean", [ROOT / ".raven/raven", "lean", "prove", lean])

    # Unit tests of the pure package, checked and speed modes, bad memory fatal.
    for mode in check_modes.select(("none", "speed")):
        run("pure-" + mode, ["odin", "test", PKG, "-vet", f"-o:{mode}",
                             "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
                             "-define:ODIN_TEST_THREADS=1", f"-out:{work}/pure-{mode}"])
    # Seeded defects make exactly the intended unit test fail.
    for mutant, (test, _, _) in CONTROLS.items():
        if test is None:
            continue
        text = run("pure-control-" + mutant,
                   ["odin", "test", PKG, "-vet", "-o:none", f"-define:KNOWLEDGE_MUTANT={mutant}",
                    "-define:ODIN_TEST_THREADS=1", f"-out:{work}/pure-{mutant}"], expect_fail=True)
        require(test in text, f"control {mutant} did not fail {test}")

    # Typed consumer on real private directories, debug and speed builds.
    def consumer(mode, extra, name, defines=()):
        binary = work / name
        run("consumer-build-" + name, ["odin", "build", TESTS / "consumer", "-vet",
                                       "-vet-packages:main,knowledge,store", f"-o:{mode}", *extra, *defines,
                                       f"-out:{binary}"])
        private = work / ("scratch-" + name)
        private.mkdir(mode=0o700)
        os.chmod(private, 0o700)
        return binary, private

    for mode, extra in check_modes.select((("none", ["-debug"]), ("speed", []))):
        binary, private = consumer(mode, extra, "consumer-" + mode)
        out = run("consumer-run-" + mode, [binary, private])
        require("knowledge consumer ok" in out, "consumer did not finish")
    # Store-level seeded defects must be caught by the consumer as well.
    for mutant, (_, by_consumer, _) in CONTROLS.items():
        if not by_consumer:
            continue
        binary, private = consumer("none", ["-debug"], "consumer-" + mutant,
                                   (f"-define:KNOWLEDGE_MUTANT={mutant}",))
        run("consumer-control-" + mutant, [binary, private], expect_fail=True)

    # Wrong identifiers do not compile; the typed companion does.
    cases = {"revision_as_note": ("Revision", "Note_ID"), "cursor_as_version": ("Cursor", "Version"),
             "raw_integer_as_note": ("u64", "Note_ID"), "string_as_content": ("string", "Content_ID")}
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
    for mutant, (_, _, field) in CONTROLS.items():
        binary = work / ("replay-" + mutant)
        run("replay-build-" + mutant, ["odin", "build", PKG / "replay", "-vet", check_modes.tool(),
                                         f"-define:KNOWLEDGE_MUTANT={mutant}", f"-out:{binary}"])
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
        run("shrink-" + mutant, [sys.executable, "-B", ROOT / "vendor/raven/quint-odin/shrink.py", failing, minimized],
            env={"RAVEN_RUNNER_BIN": str(binary), "RAVEN_RUN_DIR": str(work)})
        # The minimized trace still fails the mutant and passes the clean build.
        run("minimized-" + mutant + "-fails", [binary, minimized], expect_fail=True, env={"RAVEN_RUN_DIR": str(work)})
        run("minimized-" + mutant + "-clean", [clean, minimized], env={"RAVEN_RUN_DIR": str(work)})
        summary.setdefault("controls", {})[mutant] = {"trace": failing.name, "seed_or_witness": failing.stem,
                                                       "minimized": str(minimized.relative_to(ROOT))}
    # Restored production passes again after all controls.
    run("replay-clean-final", [clean, *traces], env={"RAVEN_RUN_DIR": str(work)})
    summary["coverage"] = {"witnesses": len(traces) - SEEDS, "seeds": SEEDS, "steps_per_seed": STEPS}
    (evidence / "summary.json").write_text(json.dumps(summary, indent=2))
    print("knowledge check passed", (evidence / "summary.json").relative_to(ROOT))


def git(*args):
    return subprocess.run(["git", *args], capture_output=True, text=True, cwd=ROOT).stdout.strip()


if __name__ == "__main__":
    try:
        main()
    except (RuntimeError, ValueError) as error:
        print(error, file=sys.stderr)
        sys.exit(1)
