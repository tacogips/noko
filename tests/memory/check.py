"""Gate for versioned durable memory (odin/memory, odin/memory/store, odin/memorycli).

Package and import boundaries, native linkage to the pinned Hako SQLite
archive, the Lean publication proof without holes, unit and store tests in
checked and speed modes with fatal bad memory (plus the deterministic fault
barriers), seeded decision defects that must fail named tests, an external
public consumer with negative probes, the Quint model with named witnesses and
fixed-seed traces, replay of every trace through the production decision with
per-mutant mismatches (clean baseline first, minimized replay, restored
baseline last), and real `noko memory` child processes against debug and
-o:speed builds including a crash harness for publication barriers.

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
SEEDS = 20
STEPS = 30
WITNESSES = ["stage_run", "append_run", "busy_run", "crash_before_run", "crash_after_run", "stale_run",
             "duplicate_run", "changed_run", "scope_run", "delete_run", "recreate_run"]
CONTROLS = {
    # mutant: (unit test that must fail, replay field that must differ)
    "stale_accept": ("stale_write_conflicts", "status"),
    "append_retry": ("retry_replays_after_advance", "status"),
    "reuse_any_delivery": ("changed_delivery_conflicts", "status"),
    "tombstone_reset": ("recreation_continues_version", "cur.pend"),
    "select_early": ("select_binds_pair_and_parent", "status"),
    "scope_leak": ("select_binds_pair_and_parent", "status"),
    "reopen_promote": ("reopen_discards_pending", "cur.pend"),
}
# The pure package may not reach files, SQLite, processes or the network.
FORBIDDEN_PURE = ["core:os", "core:sys", "core:net", "core:c/", "foreign", "sqlite", "getenv", "/tmp", "/Users", "/Volumes"]
FORBIDDEN_SHARED = ["odin/adapter", "vendor/miko", "odin/cmd", "odin/aicli", "odin/flowapi", "odin/runhost", "odin/runstore",
                    "odin/runstate", "odin/tui", "odin/planhost", "odin/workboard", "odin/operator", "vendor/raven",
                    "odin/knowledge", "odin/knowledgecli", "odin/topics", "odin/catalog", "odin/connectors"]


def main():
    faults = fault_controls.wanted("verify:memory-history", fault_controls.defines(
        "MEMORY_MUTANT", CONTROLS, "odin/memory"))
    os.chdir(ROOT)
    scratch_root = os.environ.get("RAVEN_RUN_DIR")
    if not scratch_root:
        sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
    scratch_root = os.path.realpath(scratch_root)
    (ROOT / ".raven").mkdir(exist_ok=True)
    evidence = Path(tempfile.mkdtemp(prefix="memory-check.", dir=ROOT / ".raven"))
    work = Path(tempfile.mkdtemp(prefix="memory-bin.", dir=scratch_root))
    print("evidence", evidence.relative_to(ROOT), flush=True)
    summary = {"revision": git("rev-parse", "HEAD"), "steps": []}

    def private(name):
        path = work / name
        path.mkdir(mode=0o700)
        os.chmod(path, 0o700)
        return path

    def run(name, argv, env=None, expect_fail=False, cwd=None):
        log = evidence / (name + ".log")
        merged = dict(os.environ, **(env or {}))
        with log.open("x") as output:
            result = subprocess.run([str(a) for a in argv], stdout=output, stderr=subprocess.STDOUT,
                                    timeout=3600, env=merged, cwd=cwd or ROOT)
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

    # Native prerequisites fail closed.
    require(ARCHIVE.is_file() and ARCHIVE.stat().st_size > 0, "the pinned Hako SQLite archive is missing, run build:hako-sqlite")
    for tool in (ROOT / ".raven/raven",):
        require(tool.exists(), f"{tool} is missing, run noko:raven")

    # Package boundaries, including everything reachable transitively.
    deps = ROOT / ".agents/skills/odin-package-design/scripts/deps.py"

    def forbids(*extra):
        out = []
        for path in (*FORBIDDEN_SHARED, *extra):
            out += ["--forbid", path]
        return out

    run("deps-memory", [sys.executable, "-B", deps, PKG, *forbids("odin/memory/store", "odin/memorycli", "vendor/hako")])
    run("deps-store", [sys.executable, "-B", deps, STORE, "--require", PKG, *forbids("odin/memorycli")])
    run("deps-cli", [sys.executable, "-B", deps, CLI, "--require", PKG, "--require", STORE, *forbids()])
    run("deps-replay", [sys.executable, "-B", deps, PKG / "replay", "--require", PKG, "--require", "vendor/raven/quint-odin",
                        "--forbid", "odin/memory/store", "--forbid", "odin/memorycli", "--forbid", "odin/knowledge", "--forbid", "odin/topics"])
    run("deps-consumer", [sys.executable, "-B", deps, TESTS / "consumer", "--require", PKG, "--require", STORE, *forbids("odin/memorycli")])
    # Topics and knowledge stay independent of memory.
    for other in ("odin/knowledge", "odin/knowledge/store", "odin/topics", "odin/topics/store", "odin/knowledgecli"):
        run("deps-isolated-" + other.replace("/", "-"), [sys.executable, "-B", deps, other, "--forbid", "odin/memory",
                                                         "--forbid", "odin/memory/store", "--forbid", "odin/memorycli"])
    for source in sorted(PKG.glob("*.odin")):
        if source.name.endswith("_test.odin"):
            continue
        text = source.read_text()
        for word in FORBIDDEN_PURE:
            require(word not in text, f"{source.name} mentions {word}")
    # SQLite is only the pinned archive, never a system library or another engine.
    for source in sorted(STORE.glob("*.odin")) + sorted(CLI.glob("*.odin")):
        text = source.read_text()
        # Only test fixtures may read the isolated TMPDIR of the run.
        words = ["system:sqlite", "libsqlite3", "turso", "libsql", "core:net", "execvp", "posix_spawn", "popen"]
        if not source.name.endswith("_test.odin"):
            words.append("getenv")
        for word in words:
            require(word not in text, f"{source.name} mentions {word}")
    require("libhako_sqlite.a" in (STORE / "sqlite_darwin.odin").read_text(), "the store must link the pinned archive")
    for source in sorted(CLI.glob("*.odin")):
        require("sqlite3_" not in source.read_text(), f"{source.name} touches SQLite directly")

    # Lean publication proof: no holes and no new axioms.
    lean = PKG / "proofs/Memory.lean"
    code = "\n".join(line for line in lean.read_text().splitlines() if not line.lstrip().startswith("--"))
    for banned in ("sorry", "admit", "axiom", "native_decide", "unsafe", "implemented_by", "opaque"):
        require(re.search(r"\b" + banned + r"\b", code) is None, "proof uses " + banned)
    run("lean", [ROOT / ".raven/raven", "lean", "prove", lean])

    # Unit tests of the decision layer and the CLI parser, checked and speed.
    unit_tmp = private("unit-tmp")
    for mode in check_modes.select(("none", "speed")):
        for label, package in (("memory", PKG), ("cli", CLI)):
            run(f"unit-{label}-{mode}", ["odin", "test", package, "-vet", f"-o:{mode}", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
                                         "-define:ODIN_TEST_THREADS=1", f"-out:{work}/unit-{label}-{mode}"],
                env={"TMPDIR": str(unit_tmp)})
    # Seeded decision defects make exactly the named unit test fail.
    if faults:
        for mutant, (test, _) in CONTROLS.items():
            text = run("unit-control-" + mutant,
                       ["odin", "test", PKG, "-o:none", f"-define:MEMORY_MUTANT={mutant}",
                        "-define:ODIN_TEST_THREADS=1", f"-out:{work}/unit-{mutant}"],
                       env={"TMPDIR": str(unit_tmp)}, expect_fail=True)
            require(test in text, f"control {mutant} did not fail {test}")
    # The store on real private files: bad memory is fatal, with and without fault barriers.
    for mode in check_modes.select(("none", "speed")):
        for faults in ("false", "true"):
            run(f"store-{mode}-faults-{faults}", ["odin", "test", STORE, "-vet", f"-o:{mode}", f"-define:MEMORY_FAULTS={faults}",
                                                  "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", "-define:ODIN_TEST_THREADS=1",
                                                  f"-out:{work}/store-{mode}-{faults}"],
                env={"TMPDIR": str(unit_tmp)})

    # External public consumer on real files, debug and speed builds.
    for mode, extra in check_modes.select((("none", ["-debug"]), ("speed", []))):
        binary = work / f"consumer-{mode}"
        run("consumer-build-" + mode, ["odin", "build", TESTS / "consumer", "-vet", "-vet-packages:main,memory,store",
                                       f"-o:{mode}", *extra, f"-out:{binary}"])
        scratch = private("consumer-scratch-" + mode)
        out = run("consumer-run-" + mode, [binary, scratch])
        require("memory consumer ok" in out, "consumer did not finish")
    # Private helpers are not reachable. The typed companion compiles.
    for name, needle in {"private_sql_helper": "exec", "private_open_conn": "open_conn", "private_sqlite_symbol": "sqlite3_libversion_number",
                         "raw_version": "version"}.items():
        text = run("negative-" + name, ["odin", "check", TESTS / "negative" / (name + ".odin"), "-file", "-vet"], expect_fail=True)
        require(needle in text, f"{name} failed for the wrong reason")
    run("negative-typed-ok", ["odin", "check", TESTS / "negative/typed_ok.odin", "-file", "-vet"])

    # Quint: model check, named witnesses, fixed-seed traces.
    model = PKG / "model.qnt"
    run("quint-check", [ROOT / ".raven/raven", "quint", "check", model])
    witnesses = run("quint-witnesses", ["quint", "test", model, "--backend", "rust", "--match", "_run$",
                                         "--out-itf", str(evidence / "{test}.itf.json")])
    require("passing" in witnesses and "failing" not in witnesses, "witness runs did not all pass")
    traces = []
    for name in WITNESSES:
        found = sorted(evidence.glob(f"*{name}*.itf.json"))
        require(found, f"missing deterministic witness trace {name}")
        traces += found
    for seed in range(1, SEEDS + 1):
        target = evidence / f"seed-{seed}.itf.json"
        run(f"quint-seed-{seed}", ["quint", "run", model, "--backend", "rust", "--invariant", "safe",
                                    "--max-steps", str(STEPS), "--max-samples", "1", "--seed", str(seed),
                                    "--out-itf", str(target)])
        traces.append(target)

    # Replay through the production decision; clean first, then each control.
    clean = work / "replay-clean"
    env = {"RAVEN_RUN_DIR": str(private("replay-scratch"))}
    run("replay-build-clean", ["odin", "build", PKG / "replay", "-vet", check_modes.tool(), f"-out:{clean}"])
    run("replay-clean", [clean, *traces], env=env)
    if faults:
        for mutant, (_, field) in CONTROLS.items():
            binary = work / ("replay-" + mutant)
            # No vet here, a seeded defect may leave a helper unused. Clean builds keep vet.
            run("replay-build-" + mutant, ["odin", "build", PKG / "replay", check_modes.tool(),
                                             f"-define:MEMORY_MUTANT={mutant}", f"-out:{binary}"])
            failing = None
            for trace in traces:
                log = evidence / f"control-{mutant}-{trace.stem}.log"
                with log.open("x") as output:
                    result = subprocess.run([str(binary), str(trace)], stdout=output, stderr=subprocess.STDOUT,
                                            env=dict(os.environ, **env), timeout=900)
                if result.returncode != 0 and ("field " + field) in log.read_text(errors="replace"):
                    failing = trace
                    break
            require(failing is not None, f"control {mutant} never failed the {field} comparison")
            minimized = evidence / f"minimized-{mutant}.itf.json"
            run("shrink-" + mutant, [ROOT / ".raven" / "raven", "quint", "shrink", failing, minimized, "--runner", binary],
                env={"RAVEN_RUNNER_BIN": str(binary), **env})
            run("minimized-" + mutant + "-fails", [binary, minimized], expect_fail=True, env=env)
            run("minimized-" + mutant + "-clean", [clean, minimized], env=env)
            summary.setdefault("controls", {})[mutant] = {"trace": failing.name, "field": field,
                                                           "minimized": str(minimized.relative_to(ROOT))}
    run("replay-clean-final", [clean, *traces], env=env)
    summary["coverage"] = {"witnesses": len(WITNESSES), "seeds": SEEDS, "steps_per_seed": STEPS}

    # Real CLI children against debug and speed builds of the composed executable.
    packages = "main,aicli,pdfcli,flowgraph,flowapi,flowrun,operator,knowledgecli,memorycli"
    harness = work / "harness"
    run("harness-build", ["odin", "build", TESTS / "harness", *check_modes.plain(), "-vet", "-vet-packages:main", "-define:MEMORY_FAULTS=true", f"-out:{harness}"])
    for mode, extra in check_modes.select((("none", ["-debug"]), ("speed", []))):
        binary = work / f"noko-{mode}"
        run("noko-build-" + mode, ["python", "-IB", str(ROOT / "scripts/noko_artifact.py"), "build", "--", "odin", "build", ROOT / "odin/cmd/noko", "-vet", f"-vet-packages:{packages}",
                                    f"-o:{mode}", *extra, f"-out:{binary}"])
        # Native linkage: the pinned archive is inside, no system SQLite is loaded.
        linked = run("linkage-" + mode, ["otool", "-L", binary])
        require("sqlite" not in linked.lower(), "the executable loads a SQLite library")
        symbols = run("symbols-" + mode, ["nm", binary])
        require("sqlite3_open_v2" in symbols and "sqlite3_busy_timeout" in symbols, "the pinned SQLite is not linked in")
        cli_scratch = private("cli-" + mode)
        out = run("cli-" + mode, [sys.executable, "-B", TESTS / "cli_check.py", binary, harness, cli_scratch])
        require("memory CLI checks ok" in out, "CLI checks did not finish")

    (evidence / "summary.json").write_text(json.dumps(summary, indent=2))
    print("memory history check passed", (evidence / "summary.json").relative_to(ROOT))


def git(*args):
    return subprocess.run(["git", *args], capture_output=True, text=True, cwd=ROOT).stdout.strip()


if __name__ == "__main__":
    try:
        main()
    except (RuntimeError, ValueError) as error:
        print(error, file=sys.stderr)
        sys.exit(1)
