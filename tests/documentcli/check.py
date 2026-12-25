"""Gate for the document operator: connector catalog, operator projection, `noko document`.

Package boundaries (transitive), Raven Lean, unit tests in checked and optimized builds,
an independent catalog consumer, private-symbol compile controls, Quint exploration with
ITF replay through production resolve, execute and advance, the shipped CLI run from an
isolated working directory and HOME against exact oracles in both compile modes (and the
build:noko binary), and targeted negative controls between pristine passes. Run through
`.raven/raven builds run` so RAVEN_RUN_DIR is private scratch. Complete logs and a summary
stay under .raven. No shell, no network, no account, no desktop."""
import importlib.util
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
sys.path.append(str(ROOT / "tests/parallel"))
import pool  # noqa: E402
CATALOG = ROOT / "odin/connectors/catalog"
CLI = ROOT / "odin/documentcli"
OPERATOR = ROOT / "odin/operator"
TESTS = ROOT / "tests/documentcli"
SEEDS = 20
STEPS = 14
VET = "-vet-packages:main,aicli,pdfcli,flowgraph,flowapi,flowrun,operator,documentcli,connector_catalog"

UNIT_CONTROLS = {
    # (package, mutant): unit test that must fail
    ("catalog", "grant_bypass"): "refusals_have_distinct_causes",
    ("catalog", "kib_off_by_one"): "boundary_vectors",
    ("cli", "touch_on_refusal"): "catalog_refusals_touch_nothing",
    ("cli", "failure_exit_zero"): "exact_json_and_exit_codes",
}
REPLAY_CONTROLS = {
    # mutant define: trace field that must differ
    "DOCUMENTCLI_MUTANT=touch_on_refusal": "admission.reached_host",
    "CATALOG_MUTANT=grant_bypass": "st.refusal",
}
CLI_CONTROLS = {
    # mutant define: (sections, text a failure must contain)
    "CATALOG_MUTANT=grant_bypass": (("refusals",), "no_grant"),
    "DOCUMENTCLI_MUTANT=failure_exit_zero": (("policy", "convert"), "exit 0 want 1"),
}


def noko_builds(work):
    """The four builds of the shipped command, in summary order: (step name, argument vector)."""
    builds = []
    for label, mode, extra in check_modes.select((("none", "none", ["-debug"]), ("speed", "speed", []))):
        builds.append(("noko-build-" + label, ["python", "-IB", str(ROOT / "scripts/noko_artifact.py"), "build", "--", "odin", "build", ROOT / "odin/cmd/noko", "-vet", VET, f"-o:{mode}", *extra, f"-out:{work / ('noko-' + label)}"]))
    for define in CLI_CONTROLS:
        slug = define.split("=")[1]
        builds.append(("noko-build-" + slug, ["odin", "build", ROOT / "odin/cmd/noko", "-vet", VET, check_modes.tool(), f"-define:{define}", f"-out:{work / ('noko-' + slug)}"]))
    return builds


def build_together(builds, run, logs, summary):
    """Run the builds at most NOKO_CHECK_WORKERS at a time. Summary steps keep plan order."""
    first = len(summary["steps"])

    errors = []

    def job(name, argv):
        def body():
            try:
                run(name, argv)
            except (RuntimeError, ValueError) as error:
                errors.append(error)
                return 1
            return 0

        return pool.Job(name, body)

    with pool.Control() as control:
        result = pool.run_jobs(
            [job(name, argv) for name, argv in builds],
            pool.worker_count(), control, logs=logs, emit=pool.line,
        )
        if control.received:
            sys.exit(128 + control.received[0])
    order = {name: at for at, (name, _) in enumerate(builds)}
    summary["steps"][first:] = sorted(summary["steps"][first:], key=lambda step: order[step["name"]])
    if errors:
        raise errors[0]
    if result.status:
        raise RuntimeError(f"builds did not pass: {result.outcomes}")


def main():
    os.chdir(ROOT)
    scratch_root = os.environ.get("RAVEN_RUN_DIR")
    if not scratch_root:
        sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
    (ROOT / ".raven").mkdir(exist_ok=True)
    evidence = Path(tempfile.mkdtemp(prefix="documentcli-check.", dir=ROOT / ".raven"))
    work = Path(tempfile.mkdtemp(prefix="documentcli-bin.", dir=scratch_root))
    print("evidence", evidence.relative_to(ROOT), flush=True)
    summary = {"steps": [], "cli": {}}
    sys.path.insert(0, str(TESTS))
    import cli_oracle

    def run(name, argv, env=None, expect_fail=False, timeout=1800):
        log = evidence / (name + ".log")
        merged = dict(os.environ, **(env or {}))
        with log.open("x") as output:
            try:
                code = pool.call([str(a) for a in argv], stdout=output, stderr=subprocess.STDOUT,
                                 timeout=timeout, env=merged, cwd=ROOT)
            except subprocess.TimeoutExpired:
                code = None
        text = log.read_text(errors="replace")
        if code is None:
            raise RuntimeError(name + " timed out (a timeout is never a passing negative control)\n" + text[-1500:])
        ok = (code != 0) if expect_fail else (code == 0)
        summary["steps"].append({"name": name, "exit": code, "expected_failure": expect_fail,
                                 "log": str(log.relative_to(ROOT))})
        pool.say(f"{name} exit {code} {'(expected failure)' if expect_fail else ''}")
        if not ok:
            raise RuntimeError(name + " failed:\n" + text[-2500:])
        return text

    def require(ok, detail):
        if not ok:
            raise ValueError(detail)

    def fresh_dir(label):
        d = work / label
        d.mkdir(mode=0o700)
        return d

    # The oracle's cancellation child is killed and reaped on every exceptional exit.
    reaping = cli_oracle.check_interrupted()
    require(not reaping, "the cancellation child is not owned: " + "; ".join(reaping))

    # ---- the pinned EPUB reader, checked by the one shared gate ---------------------------------------
    gate_spec = importlib.util.spec_from_file_location("anydoc_gate", ROOT / "tests/anydoc/check.py")
    gate = importlib.util.module_from_spec(gate_spec)
    gate_spec.loader.exec_module(gate)
    gate.check_epub_pin(run, require)

    # ---- package boundaries, everything reachable transitively --------------------------------------
    deps =ROOT / ".agents/skills/odin-package-design/scripts/deps.py"
    host_side = ["--forbid", "odin/anydoc/local", "--forbid", "odin/documentcli", "--forbid", "odin/cmd",
                 "--forbid", "odin/adapter", "--forbid", "vendor", "--forbid", "odin/aicli", "--forbid", "odin/pdfcli",
                 "--forbid", "odin/flowapi", "--forbid", "odin/flowrun", "--forbid", "odin/runhost",
                 "--forbid", "odin/runstore", "--forbid", "odin/planhost", "--forbid", "odin/tui"]
    run("deps-catalog", [sys.executable, "-B", deps, CATALOG, "--require", "odin/anydoc", "--forbid", "odin/operator",
                         "--forbid-tests-under", CATALOG, *host_side])
    run("deps-operator", [sys.executable, "-B", deps, OPERATOR, "--require", CATALOG, "--require", "odin/anydoc",
                          "--forbid", "odin/anydoc/local", "--forbid", "odin/documentcli", "--forbid", "vendor",
                          "--forbid", "odin/pdfcli", "--forbid", "odin/aicli", "--forbid", "odin/flowapi",
                          "--forbid", "odin/runhost", "--forbid", "odin/tui"])
    run("deps-documentcli", [sys.executable, "-B", deps, CLI, "--require", CATALOG, "--require", OPERATOR,
                             "--require", "odin/anydoc/local", "--require", "vendor/odin-pdf",
                             "--require", "vendor/odin-epub", "--forbid", "vendor/raven", "--forbid", "odin/adapter", "--forbid", "vendor/miko",
                             "--forbid", "odin/aicli", "--forbid", "odin/flowapi", "--forbid", "odin/runhost",
                             "--forbid", "odin/runstore", "--forbid", "odin/planhost", "--forbid", "odin/tui",
                             "--forbid", "odin/pdfcli", "--forbid-tests-under", CLI])
    run("deps-consumer", [sys.executable, "-B", deps, TESTS / "consumer", "--require", CATALOG, "--require", "odin/anydoc",
                          "--forbid", "odin/anydoc/local", "--forbid", "odin/documentcli", "--forbid", "odin/operator",
                          "--forbid", "vendor", "--forbid-tests-under", CATALOG])
    run("deps-replay", [sys.executable, "-B", deps, CLI / "replay", "--require", CLI, "--require", CATALOG,
                        "--require", "odin/anydoc", "--require", "vendor/raven/quint-odin"])
    run("deps-noko", [sys.executable, "-B", deps, ROOT / "odin/cmd/noko", "--require", CLI, "--require", OPERATOR,
                      "--require", "vendor/odin-epub"])

    # ---- source rules: no foreign code in the pure packages, a narrow host surface ----------------------------
    pure_allowed = {CATALOG: {"../../anydoc"}, OPERATOR: {"../connectors/catalog", "../catalog/clispec"}}
    for package, allowed in pure_allowed.items():
        for source in sorted(package.glob("*.odin")):
            if source.name.endswith("_test.odin"):
                continue
            text = source.read_text()
            require(re.search(r"^\s*foreign\s+(import|\w+\s*\{)", text, re.M) is None, f"{source.name} imports foreign code")
            for imported in re.findall(r'^\s*import\s+(?:\w+\s+)?"([^"]+)"', text, re.M):
                require(imported in allowed, f"{source.name} imports {imported}")
    cli_pure = {"base:runtime", "core:unicode/utf8", "../anydoc", "../connectors/catalog", "../operator"}
    cli_host = cli_pure | {"base:intrinsics", "core:c", "core:sys/posix", "../anydoc/local"}
    banned = ("posix.system", "posix.exec", "posix.fork", "posix.popen", "getenv", "unlink", "rmdir", "rename", "mkdir",
              "ftruncate", "truncate(", "chmod", "chown", "posix.write", "posix.creat", ".CREAT", ".WRONLY", ".RDWR", ".TRUNC", ".APPEND",
              "execv", "posix_spawn", "system(")
    for source in sorted(CLI.glob("*.odin")):
        if source.name.endswith("_test.odin"):
            continue
        text = source.read_text()
        code = "\n".join(line.split("//")[0] for line in text.splitlines())
        host = source.name.endswith("_darwin.odin")
        if not host:
            require(re.search(r"^\s*foreign\s+(import|\w+\s*\{)", text, re.M) is None, f"{source.name} imports foreign code")
        for imported in re.findall(r'^\s*import\s+(?:\w+\s+)?"([^"]+)"', text, re.M):
            require(imported in (cli_host if host else cli_pure), f"{source.name} imports {imported}")
        for word in banned:
            require(word not in code, f"{source.name} uses {word}")
        if host:
            require(re.search(r"\bcore:(os|c/libc)\b", code) is None, f"{source.name} uses a wider host surface")

    # ---- independent evaluation of the shared KiB vectors ------------------------------------------------------------
    check_vectors(CATALOG / "proofs/vectors.txt", require)

    # ---- Lean: no holes, no axioms, a false theorem and a broken proof are rejected, pristine rerun -------------------
    lean = CATALOG / "proofs/Document.lean"
    source = "\n".join(line for line in lean.read_text().splitlines() if not line.lstrip().startswith("--"))
    for word in ("sorry", "admit", "axiom", "native_decide", "partial", "unsafe"):
        require(re.search(r"\b" + word + r"\b", source) is None, "proof uses " + word)
    run("lean", [ROOT / ".raven/raven", "lean", "prove", lean])
    false_dir = fresh_dir("lean-false")
    false_copy = false_dir / "DocumentFalse.lean"
    false_copy.write_text(lean.read_text().replace("end Document", "example : Document.kibOk 256000000 250001 = true := by decide\n\nend Document"))
    text = run("lean-false-theorem", [ROOT / ".raven/raven", "lean", "prove", false_copy], expect_fail=True)
    require("error" in text.lower() and "kibOk" in text, "false theorem was not rejected by the prover")
    broken = false_dir / "DocumentBroken.lean"
    broken.write_text(lean.read_text().replace("theorem kib_exact", "theorem kib_gone", 1).replace("kib_within_ceiling c n h", "kib_exact c n h", 1))
    text = run("lean-broken-proof", [ROOT / ".raven/raven", "lean", "prove", broken], expect_fail=True)
    require("error" in text.lower(), "a broken proof was accepted")

    # ---- unit tests, both modes, bad memory fatal; seeded defects must fail the named test -----------------------------
    for mode in check_modes.select(("none", "speed")):
        for label, package in (("catalog", CATALOG), ("cli", CLI)):
            run(f"unit-{label}-{mode}", ["odin", "test", package, "-vet", f"-o:{mode}",
                                         "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", "-define:ODIN_TEST_THREADS=1",
                                         f"-out:{work}/unit-{label}-{mode}"])
    for (label, mutant), test in UNIT_CONTROLS.items():
        package = CATALOG if label == "catalog" else CLI
        define = "CATALOG_MUTANT" if label == "catalog" else "DOCUMENTCLI_MUTANT"
        text = run(f"unit-control-{label}-{mutant}", ["odin", "test", package, "-vet", "-o:none", f"-define:{define}={mutant}",
                                                       "-define:ODIN_TEST_THREADS=1", f"-out:{work}/unit-control-{mutant}"], expect_fail=True)
        require(test in text, f"control {mutant} did not fail {test}")

    # ---- independent consumer, checked and optimized, plus private-symbol compile controls ---------------------------------
    for label, extra, mode in check_modes.select((("none", ["-debug"], "none"), ("speed", [], "speed"))):
        binary = work / ("consumer-" + label)
        run("consumer-build-" + label, ["odin", "build", TESTS / "consumer", "-vet", "-vet-packages:main,catalog",
                                        f"-o:{mode}", *extra, f"-out:{binary}"])
        out = run("consumer-run-" + label, [binary])
        require("catalog consumer ok" in out, "consumer did not finish")
    cases = {"private_table": ("TABLE",), "private_resolve": ("resolve_table",), "bad_tag": ("string", "Request_Tag")}
    for name, tokens in cases.items():
        text = run("negative-" + name, ["odin", "check", TESTS / "negative" / (name + ".odin"), "-file", "-vet"], expect_fail=True)
        require(any(token in text for token in tokens), f"{name} failed for the wrong reason")
    run("negative-public-ok", ["odin", "check", TESTS / "negative/public_ok.odin", "-file", "-vet"])
    run("operator-consumer", ["odin", "check", ROOT / "tests/operator_consumer", "-vet", "-vet-packages:main,operator,catalog"])

    # ---- Quint: model check, named witnesses, coverage, counterexamples ----------------------------------------------------------
    model = CLI / "model.qnt"
    run("quint-check", [ROOT / ".raven/raven", "quint", "check", model])
    witnesses = run("quint-witnesses", ["quint", "test", model, "--backend", "rust", "--match", "_run$",
                                         "--out-itf", str(evidence / "{test}.itf.json")])
    require("passing" in witnesses and "failing" not in witnesses, "witness runs did not all pass")
    traces = sorted(evidence.glob("*_run*.itf.json"))
    require(len(traces) >= 40, f"expected a trace per named witness, found {len(traces)}")
    witness_count = len(traces)
    for seed in range(1, SEEDS + 1):
        target = evidence / f"seed-{seed}.itf.json"
        run(f"quint-seed-{seed}", ["quint", "run", model, "--backend", "rust", "--invariant", "safe",
                                    "--max-steps", str(STEPS), "--max-samples", "1", "--seed", str(seed),
                                    "--out-itf", str(target)])
        traces.append(target)
    coverage(traces, require)
    for bad in ("neverRefused", "neverRootFailed", "neverCancelled", "neverDispatched"):
        text = run("quint-false-" + bad, ["quint", "run", model, "--backend", "rust", "--invariant", bad,
                                           "--max-steps", "12", "--max-samples", "2000", "--seed", "7"],
                   expect_fail=True, timeout=900)
        low = text.lower()
        require("violat" in low and re.search(r"QNT\d+", text) is None and "syntax" not in low,
                f"{bad}: expected a real counterexample, got:\n{text[-800:]}")

    # ---- replay through production resolve, execute and advance; every control fails on its field ------------------------------------
    clean = work / "replay-clean"
    run("replay-build-clean", ["odin", "build", CLI / "replay", "-vet", check_modes.tool(), f"-out:{clean}"])
    run("replay-clean", [clean, *traces], env={"RAVEN_RUN_DIR": str(work)})
    for define, field in REPLAY_CONTROLS.items():
        slug = define.split("=")[1]
        binary = work / ("replay-" + slug)
        run("replay-build-" + slug, ["odin", "build", CLI / "replay", "-vet", check_modes.tool(), f"-define:{define}", f"-out:{binary}"])
        failing = None
        for trace in traces[:witness_count]:
            log = evidence / f"control-{slug}-{trace.stem}.log"
            with log.open("x") as output:
                result = subprocess.run([str(binary), str(trace)], stdout=output, stderr=subprocess.STDOUT,
                                        env=dict(os.environ, RAVEN_RUN_DIR=str(work)), timeout=900)
            if result.returncode != 0 and field in log.read_text(errors="replace"):
                failing = trace
                break
        require(failing is not None, f"replay control {define} never failed the {field} comparison")
        run("replay-control-" + slug + "-clean", [clean, failing], env={"RAVEN_RUN_DIR": str(work)})
    changed = work / "changed.itf.json"
    source_trace = next(t for t in traces if t.name.startswith("refuse_grant_run"))
    doc = json.loads(source_trace.read_text())
    doc["states"][-1]["st"]["refusal"] = "bad_value"
    changed.write_text(json.dumps(doc))
    text = run("replay-changed-expectation", [clean, changed], expect_fail=True, env={"RAVEN_RUN_DIR": str(work)})
    require("st.refusal" in text, "changed expectation failed for the wrong reason")
    run("replay-clean-final", [clean, *traces], env={"RAVEN_RUN_DIR": str(work)})

    # ---- the shipped command, from an isolated cwd and HOME: three binaries ----------------------------------------------------------------
    build_logs = fresh_dir("build-logs")
    build_together(noko_builds(work), run, build_logs, summary)
    binaries = {label: work / ("noko-" + label) for label in check_modes.select(("none", "speed"))}
    shipped = check_modes.noko()
    require(shipped.exists(), f"build:noko-check has not produced {shipped.relative_to(ROOT)}")
    binaries["shipped"] = shipped
    for label, binary in binaries.items():
        # The cancellation run writes about 190 MB of synthetic input: once, on the last built mode.
        sections = None if label == check_modes.last() else tuple(s for s in cli_oracle.SECTIONS if s != "cancel")
        with (evidence / f"cli-{label}.log").open("x") as log:
            fails = cli_oracle.suite(binary, work, label, only=sections, log=log)
        summary["cli"][label] = fails
        print("cli", label, "failures", len(fails), flush=True)
        require(not fails, f"{label} CLI suite failed:\n" + "\n".join(fails[:12]))

    # ---- seeded defects must break the shipped command for the stated reason ------------------------------------------------------------------
    for define, (sections, needle) in CLI_CONTROLS.items():
        slug = define.split("=")[1]
        binary = work / ("noko-" + slug)
        with (evidence / f"cli-control-{slug}.log").open("x") as log:
            fails = cli_oracle.suite(binary, work, "ctl-" + slug, only=sections, log=log)
        require(fails and any(needle in f for f in fails), f"control {define} did not fail with {needle!r}: {fails[:3]}")
    # A changed golden byte must fail the oracle.
    shadow = work / "golden-shadow"
    shutil.copytree(ROOT / "tests/anydoc/golden", shadow)
    (shadow / "basic.out").write_bytes((shadow / "basic.out").read_bytes().replace(b"alpha", b"alphb"))
    original = cli_oracle.ANYDOC
    cli_oracle.ANYDOC = shadow.parent / "anydoc-shadow"
    (cli_oracle.ANYDOC).mkdir()
    shutil.copytree(shadow, cli_oracle.ANYDOC / "golden")
    shutil.copy(original / "cases.txt", cli_oracle.ANYDOC / "cases.txt")
    try:
        fails = cli_oracle.suite(binaries[check_modes.last()], work, "ctl-golden", only=("convert",))
    finally:
        cli_oracle.ANYDOC = original
    require(fails and any("basic.csv" in f or "convert basic" in f for f in fails), f"changed golden was not rejected: {fails[:3]}")

    # ---- pristine reruns after every control ------------------------------------------------------------------------------------------------------
    run("lean-final", [ROOT / ".raven/raven", "lean", "prove", lean])
    for label, package in (("catalog", CATALOG), ("cli", CLI)):
        run(f"unit-{label}-final", ["odin", "test", package, "-vet", check_modes.tool(), "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
                                    "-define:ODIN_TEST_THREADS=1", f"-out:{work}/unit-{label}-final"])
    with (evidence / "cli-final.log").open("x") as log:
        fails = cli_oracle.suite(binaries[check_modes.last()], work, "final", only=("help", "refusals", "convert", "policy", "kib"), log=log)
    require(not fails, "pristine CLI rerun failed:\n" + "\n".join(fails[:12]))
    summary["coverage"] = {"witnesses": witness_count, "seeds": SEEDS, "steps_per_seed": STEPS}
    (evidence / "summary.json").write_text(json.dumps(summary, indent=2))
    print("document operator check passed", (evidence / "summary.json").relative_to(ROOT))


def int_of(value):
    return int(value["#bigint"]) if isinstance(value, dict) else int(value)


def coverage(traces, require):
    scenarios, roots, phases, policies, ops, totals = set(), set(), set(), set(), set(), set()
    cancelled_at = set()
    for trace in traces:
        for state in json.loads(trace.read_text())["states"]:
            st = state["st"]
            scenarios.add(st["scenario"])
            roots.add(st["root"])
            phases.add(st["phase"])
            policies.add(st["policy"])
            ops.add(st["op"])
            totals.add(int_of(st["total"]))
            if st["phase"] == "Cancelled":
                cancelled_at.add(int_of(st["completed"]) > 0)
    want_scenarios = {"ok", "id", "version", "tags", "platform", "scope", "grant", "unknown", "duplicate", "override",
                      "wrong_op", "value", "length", "count", "name", "dup_name", "directory", "usage"}
    require(scenarios >= want_scenarios, f"scenarios not witnessed: {sorted(want_scenarios - scenarios)}")
    want_roots = {"ok", "open", "alias", "not_local", "acl", "indeterminate", "child_alias", "child_acl"}
    require(roots >= want_roots, f"root outcomes not witnessed: {sorted(want_roots - roots)}")
    want_phases = {"Start", "Refused", "Admitted", "Root_Failed", "Idle", "Busy", "Done", "Stopped", "Cancelled"}
    require(phases >= want_phases, f"phases reached: {sorted(phases)}")
    require(policies == {"Stop", "Continue"} and ops == {"Detect", "Convert"}, "both policies and both routes are required")
    require(totals >= {1, 2, 3}, f"batch sizes reached: {sorted(totals)}")
    require(cancelled_at == {True, False}, "cancellation was not witnessed both before and after progress")


def check_vectors(path, require):
    """Python evaluation of the vector file with its own arithmetic, never the Odin code."""
    ceilings = {"input": 256_000_000, "output": 8_000_000}
    count = 0
    for raw in path.read_text().splitlines():
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        f = line.split()
        require(len(f) == 4 and f[0] == "kib" and f[1] in ceilings, "unknown vector " + line)
        n = int(f[2])
        accepted = 1 <= n <= ceilings[f[1]] // 1024
        require(accepted == (f[3] == "true"), "vector " + line)
        if accepted:
            require(n * 1024 <= ceilings[f[1]] < 2 ** 64, "overflow in " + line)
        count += 1
    require(count >= 14, "too few vectors")


if __name__ == "__main__":
    try:
        main()
    except (RuntimeError, ValueError) as error:
        print(error, file=sys.stderr)
        sys.exit(1)
