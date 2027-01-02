"""Gate for scope bound memory snapshots (odin/memory snapshot.odin, odin/memory/store
snapshot_darwin.odin, odin/memorycli snapshot commands).

Package and import boundaries, the pinned Hako SQLite linkage, the Lean epoch
proof with an axiom audit, unit and store tests in checked and speed modes with
fatal bad memory (with and without the fault barriers), seeded decision defects
that must fail named tests, public import probes, and real `noko memory
snapshot` and `noko memory restore` children against debug and -o:speed builds.

Open contract. The Quint model with ITF witnesses and the production replay with
targeted mutants are not part of this gate yet. The gate prints and records
that fact and never reports it as covered. Bounded replay would also not prove
SQLite durability or all interleavings.

Run through `.raven/raven builds run` so RAVEN_RUN_DIR is a private scratch
directory. Evidence and complete logs stay under .raven. Nothing is deleted
here, the owner of the run reclaims scratch.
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
PKG = ROOT / "odin/memory"
STORE = PKG / "store"
CLI = ROOT / "odin/memorycli"
TESTS = ROOT / "tests/memory"
ARCHIVE = ROOT / "vendor/hako/lib/libhako_sqlite.a"
CONTROLS = {
    # mutant: unit test that must fail
    "stale_epoch_accept": "stale_restore_conflicts",
    "epoch_rewind": "next_epoch_is_strictly_greater",
    "inclusive_expiry": "expiry_is_exclusive",
    "omit_delete": "restore_walks_the_sorted_union",
}
FORBIDDEN_PURE = ["core:os", "core:sys", "core:net", "core:c/", "foreign", "sqlite", "getenv", "/tmp", "/Users", "/Volumes"]
FORBIDDEN_SHARED = ["odin/adapter", "vendor/miko", "odin/cmd", "odin/aicli", "odin/flowapi", "odin/runhost", "odin/runstore",
                    "odin/runstate", "odin/tui", "odin/planhost", "odin/workboard", "odin/operator", "vendor/raven",
                    "odin/knowledge", "odin/knowledgecli", "odin/topics", "odin/catalog", "odin/connectors"]
ALLOWED_AXIOMS = {"propext", "Classical.choice", "Quot.sound"}


def main():
    faults = fault_controls.wanted("verify:memory-snapshots", fault_controls.defines(
        "MEMORY_MUTANT", CONTROLS, "odin/memory"))
    os.chdir(ROOT)
    scratch_root = os.environ.get("RAVEN_RUN_DIR")
    if not scratch_root:
        sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
    scratch_root = os.path.realpath(scratch_root)
    (ROOT / ".raven").mkdir(exist_ok=True)
    evidence = Path(tempfile.mkdtemp(prefix="memory-snapshots-check.", dir=ROOT / ".raven"))
    work = Path(tempfile.mkdtemp(prefix="memory-snapshots-bin.", dir=scratch_root))
    print("evidence", evidence.relative_to(ROOT), flush=True)
    summary = {"steps": [], "open": ["quint model and ITF witnesses", "production replay with targeted mutants",
                                     "kill harness for restore publication barriers", "real purge integration"]}

    def private(name):
        path = work / name
        path.mkdir(mode=0o700)
        os.chmod(path, 0o700)
        return path

    def run(name, argv, env=None, expect_fail=False):
        log = evidence / (name + ".log")
        with log.open("x") as output:
            result = subprocess.run([str(a) for a in argv], stdout=output, stderr=subprocess.STDOUT,
                                    timeout=3600, env=dict(os.environ, **(env or {})), cwd=ROOT)
        text = log.read_text(errors="replace")
        good = (result.returncode != 0) if expect_fail else (result.returncode == 0)
        summary["steps"].append({"name": name, "exit": result.returncode, "expected_failure": expect_fail,
                                 "log": str(log.relative_to(ROOT))})
        print(name, "exit", result.returncode, "(expected failure)" if expect_fail else "", flush=True)
        if not good:
            raise RuntimeError(name + " failed:\n" + text[-2000:])
        return text

    def require(ok, detail):
        if not ok:
            raise ValueError(detail)

    require(ARCHIVE.is_file() and ARCHIVE.stat().st_size > 0, "the pinned Hako SQLite archive is missing, run build:hako-sqlite")
    require((ROOT / ".raven/raven").exists(), ".raven/raven is missing, run noko:raven")
    for needed in (PKG / "snapshot.odin", PKG / "snapshot_test.odin", STORE / "snapshot_darwin.odin", STORE / "snapshot_test.odin",
                   CLI / "snapshot_darwin.odin", PKG / "proofs/Snapshot.lean", TESTS / "snapshot_cli_check.py"):
        require(needed.is_file(), f"{needed} is missing")

    # Package boundaries, including everything reachable transitively.
    deps = ROOT / ".agents/skills/odin-package-design/scripts/deps.py"
    forbid = []
    for path in (*FORBIDDEN_SHARED, "odin/memory/store", "odin/memorycli", "vendor/hako"):
        forbid += ["--forbid", path]
    run("deps-memory", [sys.executable, "-B", deps, PKG, *forbid])
    shared = []
    for path in (*FORBIDDEN_SHARED, "odin/memorycli"):
        shared += ["--forbid", path]
    run("deps-store", [sys.executable, "-B", deps, STORE, "--require", PKG, *shared])
    cli = []
    for path in FORBIDDEN_SHARED:
        cli += ["--forbid", path]
    run("deps-cli", [sys.executable, "-B", deps, CLI, "--require", PKG, "--require", STORE, *cli])
    for source in sorted(PKG.glob("*.odin")):
        if source.name.endswith("_test.odin"):
            continue
        text = source.read_text()
        for word in FORBIDDEN_PURE:
            require(word not in text, f"{source.name} mentions {word}")
    for source in sorted(STORE.glob("*.odin")) + sorted(CLI.glob("*.odin")):
        text = source.read_text()
        words = ["system:sqlite", "libsqlite3", "turso", "libsql", "core:net", "execvp", "posix_spawn", "popen"]
        if not source.name.endswith("_test.odin"):
            words.append("getenv")
        for word in words:
            require(word not in text, f"{source.name} mentions {word}")
    for source in sorted(CLI.glob("*.odin")):
        require("sqlite3_" not in source.read_text(), f"{source.name} touches SQLite directly")
    # The clock override and fault hook exist only in fault builds.
    store_text = (STORE / "snapshot_darwin.odin").read_text()
    require("when FAULTS" in store_text and "clock_override" in store_text, "test clock must sit behind FAULTS")
    require("clock_override" not in (CLI / "snapshot_darwin.odin").read_text(), "the CLI must not expose a clock")
    # The shared schema edits keep the revisions table text unmodified.
    base_schema = subprocess.run(["git", "show", "HEAD:odin/memory/store/store_darwin.odin"], capture_output=True, text=True, cwd=ROOT).stdout
    line = next(l for l in base_schema.splitlines() if l.startswith("SCHEMA_REVISIONS ::"))
    require(line in (STORE / "store_darwin.odin").read_text().splitlines(), "SCHEMA_REVISIONS changed")

    # Lean epoch proof: no holes, no new axioms.
    lean = PKG / "proofs/Snapshot.lean"
    code = "\n".join(l for l in lean.read_text().splitlines() if not l.lstrip().startswith("--"))
    for banned in ("sorry", "admit", "axiom", "native_decide", "unsafe", "implemented_by", "opaque"):
        require(re.search(r"\b" + banned + r"\b", code) is None, "proof uses " + banned)
    text = run("lean", [ROOT / ".raven/raven", "lean", "prove", lean])
    used = set()
    for match in re.finditer(r"depends on axioms: \[([^\]]*)\]", text):
        used |= {a.strip() for a in match.group(1).split(",") if a.strip()}
    require(used <= ALLOWED_AXIOMS, f"unexpected axioms {sorted(used - ALLOWED_AXIOMS)}")
    require(text.count("axioms") >= 4, "the axiom audit did not print")

    # Unit tests of the decision layer and the CLI parser, checked and speed.
    unit_tmp = private("unit-tmp")
    for mode in check_modes.select(("none", "speed")):
        for label, package in (("memory", PKG), ("cli", CLI)):
            run(f"unit-{label}-{mode}", ["odin", "test", package, "-vet", f"-o:{mode}", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
                                         "-define:ODIN_TEST_THREADS=1", f"-out:{work}/unit-{label}-{mode}"], env={"TMPDIR": str(unit_tmp)})
    if faults:
        for mutant, test in CONTROLS.items():
            text = run("unit-control-" + mutant, ["odin", "test", PKG, "-o:none", f"-define:MEMORY_MUTANT={mutant}",
                                                  "-define:ODIN_TEST_THREADS=1", f"-out:{work}/unit-{mutant}"],
                       env={"TMPDIR": str(unit_tmp)}, expect_fail=True)
            require(test in text, f"control {mutant} did not fail {test}")
    # The store on real private files, with and without the fault barriers and test clock.
    for mode in check_modes.select(("none", "speed")):
        for faults in ("false", "true"):
            run(f"store-{mode}-faults-{faults}", ["odin", "test", STORE, "-vet", f"-o:{mode}", f"-define:MEMORY_FAULTS={faults}",
                                                  "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", "-define:ODIN_TEST_THREADS=1",
                                                  f"-out:{work}/store-{mode}-{faults}"], env={"TMPDIR": str(unit_tmp)})

    # Public import boundary probes.
    text = run("negative-private-snapshot-heads", ["odin", "check", TESTS / "negative/private_snapshot_heads.odin", "-file", "-vet"], expect_fail=True)
    require("load_heads" in text, "the private head loader probe failed for the wrong reason")
    run("negative-snapshot-typed-ok", ["odin", "check", TESTS / "negative/snapshot_typed_ok.odin", "-file", "-vet"])

    # Real CLI children against debug and speed builds of the composed executable.
    packages = "main,aicli,pdfcli,flowgraph,flowapi,flowrun,operator,knowledgecli,memorycli"
    for mode, extra in check_modes.select((("none", ["-debug"]), ("speed", []))):
        binary = work / f"noko-{mode}"
        run("noko-build-" + mode, ["python", "-IB", str(ROOT / "scripts/noko_artifact.py"), "build", "--", "odin", "build", ROOT / "odin/cmd/noko", "-vet", f"-vet-packages:{packages}",
                                   f"-o:{mode}", *extra, f"-out:{binary}"])
        symbols = run("symbols-" + mode, ["nm", binary])
        require("sqlite3_open_v2" in symbols, "the pinned SQLite is not linked in")
        scratch = private("cli-" + mode)
        out = run("cli-snapshot-" + mode, [sys.executable, "-B", TESTS / "snapshot_cli_check.py", binary, scratch])
        require("memory snapshot CLI checks ok" in out, "snapshot CLI checks did not finish")
        # The history contract keeps passing against the same binary.
        scratch2 = private("cli-history-" + mode)
        harness = work / "harness"
        if not harness.exists():
            run("harness-build", ["odin", "build", TESTS / "harness", *check_modes.plain(), "-vet", "-vet-packages:main", "-define:MEMORY_FAULTS=true", f"-out:{harness}"])
        out = run("cli-history-" + mode, [sys.executable, "-B", TESTS / "cli_check.py", binary, harness, scratch2])
        require("memory CLI checks ok" in out, "history CLI checks did not finish")

    print("OPEN CONTRACT", "; ".join(summary["open"]), flush=True)
    (evidence / "summary.json").write_text(json.dumps(summary, indent=2))
    print("memory snapshots check passed with open contracts", (evidence / "summary.json").relative_to(ROOT))


if __name__ == "__main__":
    try:
        main()
    except (RuntimeError, ValueError) as error:
        print(error, file=sys.stderr)
        sys.exit(1)
