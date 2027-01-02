"""Gate for the local workflow cache (odin/cachepolicy, odin/cache,
odin/workflowcache, odin/cachecli).

Package boundaries, the Lean retention comparisons without holes, counted unit
tests in checked and speed modes, an external consumer of the public packages,
private access probes, the Quint model with named witnesses and fixed seeds,
replay through the production decisions with targeted mutants, and real
`noko cache` processes against debug and -o:speed builds.

Run through `.raven/raven builds run` so RAVEN_RUN_DIR is private scratch.
Evidence and complete logs stay under .raven. Nothing is deleted here.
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
sys.path.append(str(Path(__file__).resolve().parents[1]))
import transcripts  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
PURE = ROOT / "odin/cachepolicy"
STORE = ROOT / "odin/cache"
WORKFLOW = ROOT / "odin/workflowcache"
CLI = ROOT / "odin/cachecli"
TESTS = ROOT / "tests/cache_maintenance"
ARCHIVE = ROOT / "vendor/hako/lib/libhako_sqlite.a"
SEEDS = 20
STEPS = 30
WITNESSES = ["commit_run", "scope_run", "stale_run", "partial_run", "boundary_run", "tie_run",
             "protected_run", "lru_run", "crash_run", "busy_run", "exchange_run", "identity_run",
             "refusal_run", "ambiguous_run"]
# mutant: (the unit tests that must fail, replay field that must differ, the
# witness that shows it, the action at which it differs, the step or None)
CONTROLS = {
    "expiry_equality": (("expiry_boundary",), "cur", "boundary_run", "lookup", None),
    "reversed_ties": (("victim_order",), "cur", "tie_run", "configure", None),
    "ignore_protection": (("victim_order",), "cur", "protected_run", "configure", None),
    "accept_stale": (("revision_checks",), "status", "stale_run", "remove", None),
    "partial_commit": (("revision_checks",), "cur", "partial_run", "remove", None),
    "fresh_revision": (("revision_identity",), "cur", "identity_run", "store", 2),
}
UNIT_TESTS = {"policy": (PURE, 14), "cli": (CLI, 8)}
FORBIDDEN_SHARED = ["odin/memory", "odin/memorycli", "odin/knowledge", "odin/knowledgecli", "odin/topics",
                    "odin/adapter", "odin/cmd", "odin/aicli", "odin/flowapi", "odin/runhost", "odin/runstore",
                    "odin/runstate", "odin/planhost", "odin/operator", "vendor/miko"]


def main():
    faults = fault_controls.wanted("verify:cache-maintenance", fault_controls.defines(
        "CACHE_MUTANT", CONTROLS, "odin/cachepolicy"))
    os.chdir(ROOT)
    scratch_root = os.environ.get("RAVEN_RUN_DIR")
    if not scratch_root:
        sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
    scratch_root = os.path.realpath(scratch_root)
    (ROOT / ".raven").mkdir(exist_ok=True)
    evidence = Path(tempfile.mkdtemp(prefix="cache-check.", dir=ROOT / ".raven"))
    work = Path(tempfile.mkdtemp(prefix="cache-bin.", dir=scratch_root))
    print("evidence", evidence.relative_to(ROOT), flush=True)
    summary = {"steps": []}

    def private(name):
        path = work / name
        path.mkdir(mode=0o700)
        os.chmod(path, 0o700)
        return path

    temporary = private("tmp")
    base_env = dict(os.environ, TMPDIR=str(temporary), TMP=str(temporary), TEMP=str(temporary))

    def run(name, argv, env=None, expect_fail=False):
        log = evidence / (name + ".log")
        with log.open("x") as output:
            result = subprocess.run([str(a) for a in argv], stdout=output, stderr=subprocess.STDOUT,
                                    timeout=1800, env=dict(base_env, **(env or {})), cwd=ROOT)
        text = log.read_text(errors="replace")
        ok = (result.returncode != 0) if expect_fail else (result.returncode == 0)
        summary["steps"].append({"name": name, "exit": result.returncode,
                                 "expected_failure": expect_fail, "log": str(log.relative_to(ROOT))})
        print(name, "exit", result.returncode, "(expected failure)" if expect_fail else "", flush=True)
        if not ok:
            raise RuntimeError(name + " failed, log " + str(log.relative_to(ROOT)) + ":\n" + text[-3000:])
        return text

    def exit_of_last():
        return summary["steps"][-1]["exit"]

    def require(ok, detail):
        if not ok:
            raise ValueError(detail)

    transcripts.controls(require)

    require(ARCHIVE.is_file() and ARCHIVE.stat().st_size > 0, "the pinned Hako SQLite archive is missing, run build:hako-sqlite")
    require((ROOT / ".raven/raven").exists(), ".raven/raven is missing, run noko:raven")

    deps = ROOT / ".agents/skills/odin-package-design/scripts/deps.py"

    def boundary(name, entry, require_paths=(), forbid=()):
        argv = [sys.executable, "-B", deps, entry]
        for path in require_paths:
            argv += ["--require", path]
        for path in forbid:
            argv += ["--forbid", path]
        run("deps-" + name, argv)

    boundary("policy", PURE, forbid=[*FORBIDDEN_SHARED, "odin/cache", "odin/cachecli", "odin/workflowcache", "vendor/hako"])
    boundary("store", STORE, [PURE], [*FORBIDDEN_SHARED, "odin/cachecli", "odin/workflowcache"])
    boundary("workflow", WORKFLOW, [STORE, PURE], [*FORBIDDEN_SHARED, "odin/cachecli"])
    boundary("cli", CLI, [STORE, PURE], [*FORBIDDEN_SHARED, "odin/workflowcache"])
    boundary("replay", PURE / "replay", [PURE, "vendor/raven/quint-odin"], ["odin/cache", "odin/cachecli", "odin/workflowcache"])
    boundary("consumer", TESTS / "consumer", [STORE, WORKFLOW], [*FORBIDDEN_SHARED, "odin/cachecli"])
    boundary("noko", "odin/cmd/noko", [CLI, STORE])
    for other in ("odin/memory/store", "odin/knowledge/store", "odin/memorycli", "odin/knowledgecli"):
        boundary("isolated-" + other.replace("/", "-"), other, forbid=["odin/cache", "odin/cachepolicy"])
    for source in sorted(PURE.glob("*.odin")):
        if source.name.endswith("_test.odin"):
            continue
        text = source.read_text()
        for word in ("core:os", "core:sys", "core:net", "foreign", "sqlite", "getenv", "/tmp", "/Users", "/Volumes"):
            require(word not in text, f"{source.name} mentions {word}")
    for package in (STORE, WORKFLOW, CLI):
        for source in sorted(package.glob("*.odin")):
            text = source.read_text()
            for word in ("system:sqlite", "libsqlite3", "turso", "libsql", "core:net", "execvp", "posix_spawn",
                         "popen", "/tmp", "/Users", "/Volumes"):
                require(word not in text, f"{source.name} mentions {word}")
            if package != STORE:
                require("sqlite3_" not in text, f"{source.name} touches SQLite directly")

    lean = PURE / "proofs/Cache.lean"
    code = "\n".join(line for line in lean.read_text().splitlines() if not line.lstrip().startswith("--"))
    for banned in ("sorry", "admit", "axiom", "native_decide", "unsafe", "implemented_by", "opaque"):
        require(re.search(r"\b" + banned + r"\b", code) is None, "proof uses " + banned)
    lean_log = run("lean", [ROOT / ".raven/raven", "lean", "prove", lean])
    require("warning:" not in lean_log, "proof has warnings")

    for mode in check_modes.select(("none", "speed")):
        for label, (package, count) in UNIT_TESTS.items():
            text = run(f"unit-{label}-{mode}", ["odin", "test", package, "-vet", f"-o:{mode}",
                                                "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
                                                "-define:ODIN_TEST_THREADS=1", f"-out:{work}/unit-{label}-{mode}"])
            require(transcripts.unit_verdict(exit_of_last(), text, count), f"{label} did not pass exactly {count} tests")
    if faults:
        for mutant, (tests, _, _, _, _) in CONTROLS.items():
            text = run("unit-control-" + mutant, ["odin", "test", PURE, *check_modes.plain(), f"-define:CACHE_MUTANT={mutant}",
                                                  "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
                                                  "-define:ODIN_TEST_THREADS=1", f"-out:{work}/unit-{mutant}"],
                       expect_fail=True)
            require(transcripts.unit_verdict(exit_of_last(), text, UNIT_TESTS["policy"][1], tests), f"control {mutant} did not fail exactly {tests}")

    for mode, extra in check_modes.select((("none", ["-debug"]), ("speed", []))):
        binary = work / f"consumer-executable-{mode}"
        run("consumer-build-" + mode, ["odin", "build", TESTS / "consumer", "-vet",
                                       "-vet-packages:main,cache,cachepolicy,workflowcache",
                                       f"-o:{mode}", *extra, f"-out:{binary}"])
        out = run("consumer-run-" + mode, [binary, "scenarios", private("consumer-fixture-" + mode)])
        require("cache consumer ok" in out, "consumer did not finish")
    for name, needle in {"private_open_conn": "open_conn", "private_execute": "execute",
                         "private_sqlite_symbol": "sqlite3_create_function_v2"}.items():
        text = run("negative-" + name, ["odin", "check", TESTS / "negative" / (name + ".odin"), "-file", "-vet"],
                   expect_fail=True)
        require(needle in text, f"{name} failed for the wrong reason")
    run("negative-typed-ok", ["odin", "check", TESTS / "negative/typed_ok.odin", "-file", "-vet"])

    model = PURE / "model.qnt"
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

    clean = work / "replay-clean"
    env = {"RAVEN_RUN_DIR": str(private("replay-scratch"))}
    run("replay-build-clean", ["odin", "build", PURE / "replay", "-vet", check_modes.tool(), f"-out:{clean}"])
    run("replay-clean", [clean, *traces], env=env)
    if faults:
        for mutant, (_, field, witness, action, step) in CONTROLS.items():
            binary = work / ("replay-" + mutant)
            run("replay-build-" + mutant, ["odin", "build", PURE / "replay", check_modes.tool(),
                                           f"-define:CACHE_MUTANT={mutant}", f"-out:{binary}"])
            def differs(name, trace):
                text = run(name, [binary, trace], expect_fail=True, env=env)
                require(transcripts.mismatch(exit_of_last(), text, trace, field, (step, action)),
                        f"control {mutant}: {name} is not a {field} difference at {action}")

            found = sorted(evidence.glob(f"*{witness}*.itf.json"))
            require(len(found) == 1, f"one trace for {witness}: {found}")
            failing = found[0]
            differs("control-" + mutant, failing)
            minimized = evidence / f"minimized-{mutant}.itf.json"
            run("shrink-" + mutant, [ROOT / ".raven" / "raven", "quint", "shrink", failing, minimized, "--runner", binary],
                env={"RAVEN_RUNNER_BIN": str(binary), **env})
            # The shrunk trace must still fail for the same cause.
            differs("minimized-" + mutant + "-fails", minimized)
            run("minimized-" + mutant + "-clean", [clean, minimized], env=env)
    # A revision left in an absent row differs, durable or candidate. The altered
    # copies stay out of the clean set.
    for name, status, holder, action in (("durable", "Stored", (), "store"),
                                         ("candidate", "RolledBack", ("txn",), "rollback")):
        witness = "identity_run" if name == "durable" else "refusal_run"
        found = sorted(evidence.glob(f"*{witness}*.itf.json"))
        require(len(found) == 1, f"one trace for {witness}: {found}")
        trace = json.loads(found[0].read_text())
        step = next((i for i, state in enumerate(trace["states"]) if state["status"] == status), None)
        require(step is not None, f"{witness} has no {status} state")
        row = trace["states"][step]["cur"]
        for key in holder:
            row = row[key]
        row = row["rows"][3]
        was = row["rev"]
        require(not row["live"] and int(was["#bigint"] if isinstance(was, dict) else was) == 0,
                f"{name} slot is not absent and zero")
        row["rev"] = {"#bigint": "5"} if isinstance(was, dict) else 5
        altered = work / f"altered-{name}.itf.json"
        altered.write_text(json.dumps(trace))
        text = run("replay-altered-" + name, [clean, altered], expect_fail=True, env=env)
        require(transcripts.mismatch(exit_of_last(), text, altered, "cur", (step, action)),
                f"a leftover {name} revision was not seen")
    run("replay-clean-final", [clean, *traces], env=env)

    harness = work / "harness"
    run("harness-build", ["odin", "build", TESTS / "consumer", *check_modes.plain(), "-vet", "-vet-packages:main",
                          "-define:CACHE_FAULTS=true", f"-out:{harness}"])
    linked = run("harness-linkage", ["otool", "-L", harness])
    require("sqlite" not in linked.lower(), "the cache harness loads a SQLite library")
    symbols = run("harness-symbols", ["nm", harness])
    require("_sqlite3_open_v2" in symbols and "_sqlite3_sourceid" in symbols,
            "the cache harness is missing pinned SQLite symbols")
    # The scratch array refusals need the fault hooks, so they run on the harness.
    out = run("harness-refusals", [harness, "fault-refusals", private("refusals-fixture")])
    require("cache refusals ok" in out, "the scratch refusals did not finish")
    packages = "main,aicli,pdfcli,flowgraph,flowapi,flowrun,operator,knowledgecli,memorycli,cachecli,cache,cachepolicy"
    for mode, extra in check_modes.select((("none", ["-debug"]), ("speed", []))):
        binary = work / f"noko-{mode}"
        run("noko-build-" + mode, ["python", "-IB", str(ROOT / "scripts/noko_artifact.py"), "build", "--", "odin", "build", ROOT / "odin/cmd/noko", "-vet", f"-vet-packages:{packages}",
                                   f"-o:{mode}", *extra, f"-out:{binary}"])
        linked = run("linkage-" + mode, ["otool", "-L", binary])
        require("sqlite" not in linked.lower(), "the executable loads a SQLite library")
        symbols = run("symbols-" + mode, ["nm", binary])
        require("sqlite3_open_v2" in symbols and "sqlite3_create_function_v2" in symbols, "the pinned SQLite is not linked in")
        out = run("cli-" + mode, [sys.executable, "-B", TESTS / "cli_check.py", binary, harness, private("cli-" + mode)])
        require("cache CLI checks ok" in out, "CLI checks did not finish")

    summary["coverage"] = {"witnesses": len(WITNESSES), "seeds": SEEDS, "steps_per_seed": STEPS}
    (evidence / "summary.json").write_text(json.dumps(summary, indent=2))
    print("cache maintenance check passed", (evidence / "summary.json").relative_to(ROOT))


if __name__ == "__main__":
    try:
        main()
    except (RuntimeError, ValueError) as error:
        print(error, file=sys.stderr)
        sys.exit(1)
