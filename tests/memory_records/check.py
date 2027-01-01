"""Gate for workflow memory records (odin/memoryrecords, its store and CLI).

Package boundaries, linkage to the pinned Hako SQLite archive, the Lean update
proof without holes, counted unit tests in checked and speed modes with fatal
bad memory, the external consumer and private import probes, Quint witnesses
and fixed-seed traces replayed through the production decisions with one
targeted mutant each, and real `noko memory` processes over private files.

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
TESTS = ROOT / "tests/memory_records"
ARCHIVE = ROOT / "vendor/hako/lib/libhako_sqlite.a"
UNIT_COUNTS = {"records": (PKG, 11), "cli": (CLI, 7)}
WITNESSES = ["success_run", "owner_run", "link_run", "missing_run", "keep_files_run", "clear_files_run",
             "high_water_run", "tie_run", "filtered_budget_run", "rows_budget_run", "early_stop_run", "rollback_run"]
# mutant: (witness that must diverge, replay field that must differ)
CONTROLS = {
    "owner": ("owner_run", "status"),
    "files": ("keep_files_run", "items"),
    "reuse": ("high_water_run", "items"),
    "ties": ("tie_run", "picked"),
    "charge": ("filtered_budget_run", "status"),
}
FAULTS = ["commit", "access", "exit_before_commit", "publish", "exit_before_publish"]
SEEDS = 20
STEPS = 25
FORBIDDEN = ["odin/adapter", "vendor/miko", "odin/cmd", "odin/aicli", "odin/flowapi", "odin/flowrun", "odin/runhost",
             "odin/runstore", "odin/runstate", "odin/operator", "odin/knowledge", "odin/topics", "odin/catalog"]


def require(ok, detail):
    if not ok:
        raise ValueError(detail)


def main():
    faults = fault_controls.wanted("verify:memory-records", fault_controls.defines(
        "RECORDS_MUTANT", CONTROLS, "odin/memoryrecords"))
    os.chdir(ROOT)
    scratch = os.environ.get("RAVEN_RUN_DIR")
    if not scratch:
        sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
    (ROOT / ".raven").mkdir(exist_ok=True)
    evidence = Path(tempfile.mkdtemp(prefix="memory-records-check.", dir=ROOT / ".raven"))
    work = Path(tempfile.mkdtemp(prefix="memory-records-bin.", dir=os.path.realpath(scratch)))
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

    require(ARCHIVE.is_file() and ARCHIVE.stat().st_size > 0, "the pinned Hako SQLite archive is missing")
    require((ROOT / ".raven/raven").exists(), ".raven/raven is missing, run noko:raven")

    deps = ROOT / ".agents/skills/odin-package-design/scripts/deps.py"

    def boundary(name, entry, require_dirs=(), forbid_dirs=()):
        argv = [sys.executable, "-B", deps, entry]
        for path in require_dirs:
            argv += ["--require", path]
        for path in (*FORBIDDEN, *forbid_dirs):
            argv += ["--forbid", path]
        run(name, argv)

    boundary("deps-records", PKG, forbid_dirs=["odin/memoryrecords/store", "odin/memoryrecordcli", "odin/memory",
                                                "odin/memorycli", "vendor/hako"])
    boundary("deps-store", STORE, [PKG], ["odin/memoryrecordcli", "odin/memory", "odin/memorycli"])
    boundary("deps-cli", CLI, [PKG, STORE, "odin/memorycli"])
    boundary("deps-consumer", TESTS / "consumer", [PKG, STORE], ["odin/memory", "odin/memorycli", "odin/memoryrecordcli"])
    run("deps-replay", [sys.executable, "-B", deps, PKG / "replay", "--require", PKG, "--require", "vendor/raven/quint-odin",
                        "--forbid", STORE, "--forbid", CLI])
    run("deps-noko", [sys.executable, "-B", deps, "odin/cmd/noko", "--require", CLI, "--require", "odin/memorycli"])
    for source in sorted(PKG.glob("*.odin")):
        if not source.name.endswith("_test.odin"):
            text = source.read_text()
            for word in ["core:os", "core:sys", "core:net", "core:c/", "foreign ", "sqlite", "getenv"]:
                require(word not in text, f"{source.name} mentions {word}")
    for source in sorted(STORE.glob("*.odin")) + sorted(CLI.glob("*.odin")):
        text = source.read_text()
        for word in ["system:sqlite", "libsqlite3", "turso", "libsql", "core:net", "execvp", "posix_spawn", "getenv"]:
            require(word not in text, f"{source.name} mentions {word}")
    require("libhako_sqlite.a" in (STORE / "sqlite_darwin.odin").read_text(), "the store must link the pinned archive")

    lean = PKG / "proofs/Records.lean"
    code = "\n".join(line for line in lean.read_text().splitlines() if not line.lstrip().startswith("--"))
    for banned in ("sorry", "admit", "axiom", "native_decide", "unsafe", "implemented_by", "opaque"):
        require(re.search(r"\b" + banned + r"\b", code) is None, "proof uses " + banned)
    run("lean", [ROOT / ".raven/raven", "lean", "prove", lean])

    for mode in check_modes.select(("none", "speed")):
        for label, (package, count) in UNIT_COUNTS.items():
            out = run(f"unit-{label}-{mode}", ["odin", "test", package, "-vet", f"-o:{mode}",
                                               "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
                                               "-define:ODIN_TEST_THREADS=1", f"-out:{work}/unit-{label}-{mode}"])
            require(re.search(rf"Finished {count} tests", out), f"{label} did not run exactly {count} tests")

        consumer = work / f"consumer-{mode}"
        run("consumer-build-" + mode, ["odin", "build", TESTS / "consumer", "-vet", f"-o:{mode}", f"-out:{consumer}"])
        out = run("consumer-run-" + mode, [consumer, private("consumer-data-" + mode)])
        require("memory records consumer ok" in out, "consumer did not finish")

    for name, needle in {"private_open_root": "open_root", "private_sql_helper": "exec"}.items():
        out = run("negative-" + name, ["odin", "check", TESTS / "negative" / (name + ".odin"), "-file"], expect_fail=True)
        require(needle in out, f"{name} failed for the wrong reason")

    model = PKG / "model.qnt"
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
    run("replay-build-clean", ["odin", "build", PKG / "replay", "-vet", check_modes.tool(), f"-out:{clean}"])
    run("replay-clean", [clean, *traces.values(), *seeded], env=replay_env)
    for mutant, (witness, field) in CONTROLS.items() if faults else ():
        binary = work / ("replay-" + mutant)
        run("replay-build-" + mutant, ["odin", "build", PKG / "replay", check_modes.tool(),
                                       f"-define:RECORDS_MUTANT={mutant}", f"-out:{binary}"])
        out = run("control-" + mutant, [binary, traces[witness]], env=replay_env, expect_fail=True)
        require("field " + field in out, f"control {mutant} did not differ in {field}")
        minimized = evidence / f"minimized-{mutant}.itf.json"
        run("shrink-" + mutant, [ROOT / ".raven" / "raven", "quint", "shrink", traces[witness], minimized, "--runner", binary],
            env={"RAVEN_RUNNER_BIN": str(binary), **replay_env})
        run("minimized-" + mutant + "-fails", [binary, minimized], env=replay_env, expect_fail=True)
        run("minimized-" + mutant + "-clean", [clean, minimized], env=replay_env)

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
        require("sqlite" not in run("linkage-" + mode, ["otool", "-L", binary]).lower(),
                "the executable loads a SQLite library")
        require("sqlite3_open_v2" in run("symbols-" + mode, ["nm", binary]), "the pinned SQLite is not linked in")
        out = run("cli-" + mode, [sys.executable, "-B", TESTS / "cli_check.py", binary, *faulted, private("cli-" + mode)])
        require("memory record CLI checks ok" in out, "CLI checks did not finish")

    print("memory records check passed", evidence.relative_to(ROOT))


if __name__ == "__main__":
    try:
        main()
    except (RuntimeError, ValueError) as error:
        print(error, file=sys.stderr)
        sys.exit(1)
