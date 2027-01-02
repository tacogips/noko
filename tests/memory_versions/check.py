"""Gate for workflow record versions.

Package boundaries, the Lean proof without holes, counted unit tests in checked
and speed modes with fatal bad memory, the external consumer and private import
probe, Quint witnesses and fixed-seed traces replayed through the production
decisions with targeted mutants, and real `noko memory` processes.

Run through `.raven/raven builds run` so RAVEN_RUN_DIR is private scratch.
Complete logs stay under .raven.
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

ROOT = Path(__file__).resolve().parents[2]
PKG = ROOT / "odin/memoryrecords"
STORE = PKG / "store"
CLI = ROOT / "odin/memoryrecordcli"
REPLAY = PKG / "versions_replay"
TESTS = ROOT / "tests/memory_versions"
UNIT_COUNT = 5
TOPIC_TESTS = ROOT / "tests/topic_memory"
TOPIC_VET = ["-vet-nil-deref", "-vet-uninitialized", "-vet-atomic-access"]
WITNESSES = ["undo_redo_run", "branch_run", "restore_run", "partial_run", "stale_run", "missing_run", "owner_run",
             "page_run", "retire_run", "preview_run", "anytag_run", "rollback_run"]
# mutant: (witness that must diverge, replay field that must differ)
CONTROLS = {
    "fence": ("undo_redo_run", "status"),
    "redo": ("branch_run", "items"),
    "append": ("restore_run", "items"),
    "partial": ("partial_run", "items"),
    "anytag": ("anytag_run", "status"),
    "preview": ("preview_run", "items"),
}
FAULTS = ["commit", "projection", "edges", "exit_before_commit"]
SEEDS = 20
STEPS = 25


def require(ok, detail):
    if not ok:
        raise ValueError(detail)


def main():
    faults = fault_controls.wanted("verify:record-versions", fault_controls.defines(
        "RECORDS_MUTANT", CONTROLS, "odin/memoryrecords"))
    os.chdir(ROOT)
    scratch = os.environ.get("RAVEN_RUN_DIR")
    if not scratch:
        sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
    (ROOT / ".raven").mkdir(exist_ok=True)
    evidence = Path(tempfile.mkdtemp(prefix="record-versions-check.", dir=ROOT / ".raven"))
    work = Path(tempfile.mkdtemp(prefix="record-versions-bin.", dir=os.path.realpath(scratch)))
    print("evidence", evidence.relative_to(ROOT), flush=True)

    def private(name):
        path = work / name
        path.mkdir(mode=0o700)
        os.chmod(path, 0o700)
        return path

    def run(name, argv, env=None, expect_fail=False):
        log = evidence / (name + ".log")
        with log.open("x") as output:
            result = subprocess.run([str(a) for a in argv], stdout=output, stderr=subprocess.STDOUT,
                                    timeout=1800, env=dict(os.environ, **(env or {})), cwd=ROOT)
        text = log.read_text(errors="replace")
        print(name, "exit", result.returncode, "(expected failure)" if expect_fail else "", flush=True)
        if (result.returncode == 0) == expect_fail:
            raise RuntimeError(f"{name} failed, complete log {log}\n{text[-3000:]}")
        return text

    require((ROOT / ".raven/raven").exists(), ".raven/raven is missing, run noko:raven")
    deps = ROOT / ".agents/skills/odin-package-design/scripts/deps.py"
    run("deps-replay", [sys.executable, "-B", deps, REPLAY, "--require", PKG, "--require", "vendor/raven/quint-odin",
                        "--forbid", STORE, "--forbid", CLI])
    run("deps-consumer", [sys.executable, "-B", deps, TESTS / "consumer", "--require", PKG, "--require", STORE,
                          "--forbid", CLI, "--forbid", "odin/memory", "--forbid", "odin/memorycli"])

    lean = PKG / "proofs/Versions.lean"
    code = "\n".join(text for text in lean.read_text().splitlines() if not text.lstrip().startswith("--"))
    for banned in ("sorry", "admit", "axiom", "native_decide", "unsafe", "implemented_by", "opaque"):
        require(re.search(r"\b" + banned + r"\b", code) is None, "proof uses " + banned)
    run("lean", [ROOT / ".raven/raven", "lean", "prove", lean])

    for mode in check_modes.select(("none", "speed")):
        out = run(f"unit-{mode}", ["odin", "test", TESTS / "unit", "-vet", f"-o:{mode}",
                                   "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", "-define:ODIN_TEST_THREADS=1",
                                   f"-out:{work}/unit-{mode}"])
        require(re.search(rf"Finished {UNIT_COUNT} tests", out), f"unit did not run exactly {UNIT_COUNT} tests")
        consumer = work / f"consumer-{mode}"
        run("consumer-build-" + mode, ["odin", "build", TESTS / "consumer", "-vet", f"-o:{mode}", f"-out:{consumer}"])
        out = run("consumer-run-" + mode, [consumer, private("consumer-data-" + mode)])
        require("memory versions consumer ok" in out, "consumer did not finish")

    out = run("negative", ["odin", "check", TESTS / "negative/private_fetch_version.odin", "-file"], expect_fail=True)
    require("fetch_version" in out, "the private probe failed for the wrong reason")

    model = PKG / "versions.qnt"
    run("quint-check", [ROOT / ".raven/raven", "quint", "check", model])
    out = run("quint-witnesses", ["quint", "test", model, "--backend", "rust", "--match", "_run$", "--seed=12345",
                                  "--out-itf", str(evidence / "{test}.itf.json")])
    require("passing" in out and "failing" not in out, "witness runs did not all pass")
    traces = {}
    for name in WITNESSES:
        found = sorted(evidence.glob(f"*{name}*.itf.json"))
        require(found, f"missing deterministic witness trace {name}")
        traces[name] = found[0]
    seeded = []
    for seed in range(1, SEEDS + 1):
        target = evidence / f"seed-{seed}.itf.json"
        run(f"quint-seed-{seed}", ["quint", "run", model, "--backend", "rust", "--invariant", "safe", "--max-steps",
                                   str(STEPS), "--max-samples", "1", "--seed", str(seed), "--out-itf", str(target)])
        seeded.append(target)

    replay_env = {"RAVEN_RUN_DIR": str(private("replay-scratch"))}
    clean = work / "replay-clean"
    run("replay-build-clean", ["odin", "build", REPLAY, "-vet", check_modes.tool(), f"-out:{clean}"])
    run("replay-clean", [clean, *traces.values(), *seeded], env=replay_env)
    for mutant, (witness, field) in CONTROLS.items() if faults else ():
        binary = work / ("replay-" + mutant)
        run("replay-build-" + mutant, ["odin", "build", REPLAY, check_modes.tool(),
                                       f"-define:RECORDS_MUTANT={mutant}", f"-out:{binary}"])
        out = run("control-" + mutant, [binary, traces[witness]], env=replay_env, expect_fail=True)
        require("field " + field in out, f"control {mutant} did not differ in {field}")
        minimized = evidence / f"minimized-{mutant}.itf.json"
        run("shrink-" + mutant, [ROOT / ".raven" / "raven", "quint", "shrink", traces[witness], minimized, "--runner", binary],
            env={"RAVEN_RUNNER_BIN": str(binary), **replay_env})
        run("minimized-" + mutant + "-fails", [binary, minimized], env=replay_env, expect_fail=True)
        run("minimized-" + mutant + "-clean", [clean, minimized], env=replay_env)

    topic_lean = TOPIC_TESTS / "History.lean"
    topic_code = "\n".join(line for line in topic_lean.read_text().splitlines() if not line.lstrip().startswith("--"))
    require(not re.search(r"\b(sorry|admit|axiom|native_decide|unsafe|implemented_by|opaque)\b", topic_code),
            "topic-memory proof bypass")
    run("topic-memory-lean", [ROOT / ".raven/raven", "lean", "prove", topic_lean])
    topic_model = TOPIC_TESTS / "history.qnt"
    run("topic-memory-quint-check", [ROOT / ".raven/raven", "quint", "check", topic_model])
    run("topic-memory-quint-invariant", ["quint", "run", topic_model, "--backend", "typescript", "--invariant", "safe",
                                       "--max-steps", "25", "--max-samples", "50", "--seed", "12345",
                                       "--out-itf", str(evidence / "topic-memory-seed.itf.json")])
    witness_dir = evidence / "topic-memory-witness"
    witness_dir.mkdir()
    out = run("topic-memory-quint-witness", ["quint", "test", topic_model, "--backend", "typescript", "--match", "^scoped_run$",
                                            "--seed=12345", "--out-itf", str(witness_dir / "{test}.itf.json")])
    witnesses = list(witness_dir.glob("*.itf.json"))
    require(len(witnesses) == 1 and "1 passing" in out and "failing" not in out,
            "topic-memory model did not produce exactly one successful witness")

    faulted = []
    for fault in FAULTS:
        binary = work / ("noko-fault-" + fault)
        run("fault-build-" + fault, ["odin", "build", "odin/cmd/noko", "-o:none",
                                     f"-define:RECORDS_FAULT={fault}", f"-out:{binary}"])
        faulted.append(binary)
    for mode, extra in check_modes.select((("none", ["-debug"]), ("speed", []))):
        binary = work / f"noko-{mode}"
        run("noko-build-" + mode, ["python", "-IB", str(ROOT / "scripts/noko_artifact.py"), "build", "--", "odin", "build", "odin/cmd/noko", "-vet",
                                   "-vet-packages:main,memorycli,memoryrecords,memoryrecordstore,memoryrecordcli",
                                   f"-o:{mode}", *extra, f"-out:{binary}"])
        out = run("cli-" + mode, [sys.executable, "-B", TESTS / "cli_check.py", binary, *faulted, private("cli-" + mode)])
        require("memory version CLI checks ok" in out, "CLI checks did not finish")

        consumer = work / f"topic-memory-consumer-{mode}"
        run(f"topic-memory-consumer-build-{mode}", ["odin", "build", TOPIC_TESTS / "consumer", *TOPIC_VET,
                                                   f"-o:{mode}", f"-out:{consumer}"])
        out = run(f"topic-memory-allocations-{mode}", ["odin", "test", TOPIC_TESTS / "unit", *TOPIC_VET,
                                                       f"-o:{mode}", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
                                                       f"-out:{evidence / ('topic-memory-unit-' + mode)}"])
        require(re.search(r"Finished 1 test\b", out), "topic-memory allocator case did not finish")
        out = run(f"topic-memory-history-{mode}", [sys.executable, "-B", TOPIC_TESTS / "check.py",
                                                  "history", private("topic-memory-" + mode), binary, consumer])
        require("topic-memory history completed 3 cases" in out, "topic-memory history cases did not finish")
        out = run(f"topic-memory-replay-{mode}", [sys.executable, "-B", TOPIC_TESTS / "check.py",
                                                 "replay", private("topic-memory-replay-" + mode), binary, consumer,
                                                 witnesses[0]])
        require("topic-memory replay completed 18 states" in out, "topic-memory replay did not finish")

    print("record versions check passed", evidence.relative_to(ROOT))


if __name__ == "__main__":
    try:
        main()
    except (RuntimeError, ValueError) as error:
        print(error, file=sys.stderr)
        sys.exit(1)
