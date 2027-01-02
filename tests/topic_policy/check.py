"""Gate for repository topic policy and local topic defaults: package boundaries,
the Lean replacement theorems, unit tests of the domain, codec, command and host
in checked and speed modes with fatal bad memory, the Quint model with named
witnesses and fixed seeds, replay through the public production decisions with a
compiled mutant control, and real `noko topic` processes in both modes. Run
through `raven builds run` so RAVEN_RUN_DIR is a private scratch directory.
Evidence and complete logs stay under .raven.
"""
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

ROOT = Path(__file__).resolve().parents[2]
TESTS = ROOT / "tests/topic_policy"
SEEDS = 20
EXTRA_SEEDS = (5162887,)
STEPS = 20
MUTANT = "omitted_to_bundle"
MUTANT_TEST = "repository_mode_is_retained_replaced_and_refused_without_partial_edits"
MUTANT_FIELD = "cur.mode"
WITNESSES = ["modes_run", "retention_run", "reset_run", "incompatible_run", "legacy_run", "remote_run", "stale_run",
             "admit_before_edit_run", "edit_before_admit_run", "lifecycle_run", "invalid_run"]
THEOREMS = ["accepted_exact", "omitted_keeps_mode", "named_mode_needs_repository", "remote_ref_refused",
            "accepted_well_formed", "refusal_identity", "old_key_excluded"]
HOST_TESTS = ["main.topic_paths_resolve_against_the_invocation_directory",
              "main.topic_probe_refuses_missing_and_non_repository_roots",
              "main.topic_child_is_collected_once_and_never_signalled_afterwards",
              "main.topic_failed_signal_polls_for_an_exit_within_a_bound"]


def main():
    faults = fault_controls.wanted("verify:topic-repository-policy", fault_controls.defines(
        "TOPICS_MUTANT", (MUTANT,), "odin/topics"))
    os.chdir(ROOT)
    scratch_root = os.environ.get("RAVEN_RUN_DIR")
    if not scratch_root:
        sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
    scratch_root = os.path.realpath(scratch_root)
    (ROOT / ".raven").mkdir(exist_ok=True)
    evidence = Path(tempfile.mkdtemp(prefix="topicpolicy-check.", dir=ROOT / ".raven"))
    work = Path(tempfile.mkdtemp(prefix="topicpolicy-bin.", dir=scratch_root))
    print("evidence", evidence.relative_to(ROOT), flush=True)
    summary = {"steps": []}

    def run(name, argv, env=None, expect_fail=False):
        log = evidence / (name + ".log")
        with log.open("x") as output:
            result = subprocess.run([str(a) for a in argv], stdout=output, stderr=subprocess.STDOUT,
                                    timeout=3600, env=dict(os.environ, **(env or {})), cwd=ROOT)
        text = log.read_text(errors="replace")
        summary["steps"].append({"name": name, "exit": result.returncode, "expected_failure": expect_fail,
                                 "log": str(log.relative_to(ROOT))})
        print(name, "exit", result.returncode, "(expected failure)" if expect_fail else "", flush=True)
        if (result.returncode != 0) != expect_fail:
            raise RuntimeError(name + " failed:\n" + text[-2000:])
        return text

    def require(condition, detail):
        if not condition:
            raise ValueError(detail)

    deps = ROOT / ".agents/skills/odin-package-design/scripts/deps.py"
    run("deps-topics", [sys.executable, "-B", deps, "odin/topics", "--forbid", "odin/topiccli",
                        "--forbid", "odin/topics/store", "--forbid", "odin/cmd", "--forbid", "vendor/raven"])
    run("deps-store", [sys.executable, "-B", deps, "odin/topics/store", "--require", "odin/topics",
                       "--forbid", "odin/topiccli", "--forbid", "odin/cmd"])
    run("deps-topiccli", [sys.executable, "-B", deps, "odin/topiccli", "--require", "odin/topics/store",
                          "--forbid", "odin/cmd", "--forbid", "vendor/raven"])
    run("deps-replay", [sys.executable, "-B", deps, TESTS / "replay", "--require", "odin/topics",
                        "--require", "odin/topics/store", "--forbid", "odin/topiccli", "--forbid", "odin/cmd"])

    lean = TESTS / "Policy.lean"
    code = "\n".join(line for line in lean.read_text().splitlines() if not line.lstrip().startswith("--"))
    for banned in ("sorry", "admit", "axiom", "native_decide"):
        require(re.search(r"\b" + banned + r"\b", code) is None, "proof uses " + banned)
    for theorem in THEOREMS:
        require("theorem " + theorem in code, "missing theorem " + theorem)
    proof = run("lean", [sys.executable, "-B", ROOT / "scripts/migration/formal.py",
                         "--input", Path(__file__), ".raven/raven", "lean", "prove", lean])
    require("sorryAx" not in proof, "proof depends on sorryAx")

    strict = ["-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", "-define:ODIN_TEST_THREADS=1"]
    for mode in check_modes.select(("none", "speed")):
        for name, package in (("domain", "odin/topics"), ("codec", "odin/topics/store"), ("command", "odin/topiccli")):
            run(f"{name}-{mode}", ["odin", "test", package, "-vet", f"-o:{mode}", "-debug", *strict,
                                   f"-out:{work}/{name}-{mode}"])
        text = run(f"host-{mode}", ["odin", "test", "odin/cmd/noko", "-vet", "-vet-packages:main", f"-o:{mode}", *strict,
                                    "-define:ODIN_TEST_NAMES=" + ",".join(HOST_TESTS), f"-out:{work}/host-{mode}"])
        require(f"{len(HOST_TESTS)} test" in text, "a host test did not run")
    if faults:
        text = run("unit-control", ["odin", "test", "odin/topics", "-vet", "-o:none", f"-define:TOPICS_MUTANT={MUTANT}",
                                    "-define:ODIN_TEST_THREADS=1", f"-out:{work}/unit-control"], expect_fail=True)
        require(MUTANT_TEST in text, f"control did not fail {MUTANT_TEST}")

    model = TESTS / "model.qnt"
    formal = (sys.executable, "-B", ROOT / "scripts/migration/formal.py", "--input", Path(__file__))
    run("quint-check", [*formal, ".raven/raven", "quint", "check", model])
    witnesses = run("quint-witnesses", [*formal, "quint", "test", model, "--backend", "rust", "--match", "_run$",
                                         "--out-itf", str(evidence / "{test}.itf.json")])
    require("passing" in witnesses and "failing" not in witnesses, "witness runs did not all pass")
    traces = sorted(evidence.glob("*_run*.itf.json"))
    for name in WITNESSES:
        require(any(t.name.startswith(name) for t in traces), f"missing witness trace {name}")
    for seed in (*range(1, SEEDS + 1), *EXTRA_SEEDS):
        target = evidence / f"seed-{seed}.itf.json"
        run(f"quint-seed-{seed}", [*formal, "quint", "run", model, "--backend", "rust", "--invariant", "safe",
                                    "--max-steps", str(STEPS), "--max-samples", "1", "--seed", str(seed),
                                    "--out-itf", str(target)])
        traces.append(target)

    env = {"RAVEN_RUN_DIR": str(work)}
    clean, mutated = work / "replay-clean", work / "replay-mutant"
    run("replay-build-clean", ["odin", "build", TESTS / "replay", "-vet", check_modes.tool(), f"-out:{clean}"])
    run("replay-clean", [clean, *traces], env=env)
    if faults:
        run("replay-build-mutant", ["odin", "build", TESTS / "replay", "-vet", check_modes.tool(),
                                    f"-define:TOPICS_MUTANT={MUTANT}", f"-out:{mutated}"])
        failing = next((t for t in traces if t.name.startswith("retention_run")), None)
        require(failing is not None, "no retention trace")
        log = run("replay-mutant", [mutated, failing], env=env, expect_fail=True)
        require(MUTANT_FIELD in log, "the mutant failed for another reason")
        minimized = evidence / "minimized.itf.json"
        run("shrink", [ROOT / ".raven" / "raven", "quint", "shrink", failing, minimized, "--runner", mutated],
            env={"RAVEN_RUNNER_BIN": str(mutated), **env})
        run("minimized-fails", [mutated, minimized], env=env, expect_fail=True)
        run("minimized-clean", [clean, minimized], env=env)
        run("replay-clean-final", [clean, *traces], env=env)

    for mode, extra in check_modes.select((("none", ["-debug"]), ("speed", []))):
        binary, driver = work / f"noko-{mode}", work / f"driver-{mode}"
        run(f"noko-build-{mode}", ["python", "-IB", str(ROOT / "scripts/noko_artifact.py"), "build", "--", "odin", "build", "odin/cmd/noko", "-vet", "-vet-packages:main,topiccli,topics,topicstore",
                                   f"-o:{mode}", *extra, f"-out:{binary}"])
        run(f"driver-build-{mode}", ["odin", "build", "tests/topiccli/driver", "-vet", f"-o:{mode}", *extra,
                                     f"-out:{driver}"])
        scratch = work / f"cli-{mode}"
        scratch.mkdir(mode=0o700)
        os.chmod(scratch, 0o700)
        out = run(f"cli-{mode}", [sys.executable, "-B", TESTS / "cli_check.py", binary, driver, scratch])
        require("repository topic CLI checks ok" in out, "CLI checks did not finish")

    (evidence / "summary.json").write_text(json.dumps(summary, indent=2))
    print("topic repository policy check passed", (evidence / "summary.json").relative_to(ROOT))


if __name__ == "__main__":
    try:
        main()
    except (RuntimeError, ValueError) as error:
        print(error, file=sys.stderr)
        sys.exit(1)
