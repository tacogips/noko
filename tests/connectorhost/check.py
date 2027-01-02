"""Gate for the versioned local connector host.

Package boundaries, immutable pins, Raven Lean, unit tests in checked and optimized builds,
publication-cut fault tests, seeded defects that must fail the named test, an independent public
consumer, private-symbol compile controls, Quint exploration with ITF replay through the production
decisions, the shipped CLI run from an isolated working directory and HOME against an independent
oracle in both compile modes (and the build:noko binary), and pristine reruns after every control.
Run through `.raven/raven builds run` so RAVEN_RUN_DIR is private scratch. Complete logs and a
summary stay under .raven. No shell, no network, no account, no desktop."""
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
CATALOG = ROOT / "odin/connectors/catalog"
HOST = ROOT / "odin/connectors/host"
TESTS = ROOT / "tests/connectorhost"
SEEDS = 20
STEPS = 14
VET = "-vet-packages:main,aicli,pdfcli,flowgraph,flowapi,flowrun,operator,documentcli,connector_catalog,connector_host"

UNIT_CONTROLS = {
    # mutant: tests of which at least one must fail
    "old_pin_unread": ("a_store_with_a_superseded_pin_opens_and_never_runs",),
    "any_stored_pin": ("a_store_with_a_superseded_pin_opens_and_never_runs",),
    "drop_owner": ("admit_binds_every_field",),
    "drop_pin": ("admit_binds_every_field",),
    "drop_generation": ("admit_binds_every_field",),
    "drop_target": ("admit_binds_every_field",),
    "drop_change_generation": ("change_refusals", "lifecycle_generations_and_floor"),
    "equal_expiry": ("admit_binds_every_field", "admit_limits_have_exact_boundaries"),
    "allow_downgrade": ("change_refusals", "lifecycle_generations_and_floor"),
    "retain_grant": ("upgrade_clears_grant", "lifecycle_generations_and_floor"),
    "confirm_cancelled": ("invoke_cancellation_edges",),
    "confirm_unknown": ("unknown_publication_blocks_until_reopen", "invoke_completion_edges"),
}
REPLAY_CONTROLS = {
    # mutant: trace field that must differ
    "drop_owner": "st.reason",
    "drop_pin": "st.reason",
    "drop_generation": "st.reason",
    "drop_target": "st.reason",
    "drop_change_generation": "st.reason",
    "equal_expiry": "st.reason",
    "allow_downgrade": "st.reason",
    "retain_grant": "st.cur.grant",
    "confirm_cancelled": "st.confirmed",
    "confirm_unknown": "st.confirmed",
}
BAD_WORDS = ("sorry", "admit", "axiom", "native_decide", "partial", "unsafe")


def main():
    names = dict.fromkeys([*UNIT_CONTROLS, *REPLAY_CONTROLS])
    faults = fault_controls.wanted("verify:connector-host", [
        ("relaxed expiry", HOST / "proofs/Admission.lean", "decide (r.now < s.grant.expiry)"),
        ("broken proof", HOST / "proofs/Admission.lean", "theorem permits_sound"),
        *fault_controls.defines("HOST_MUTANT", names, HOST),
    ])
    os.chdir(ROOT)
    scratch_root = os.environ.get("RAVEN_RUN_DIR")
    if not scratch_root:
        sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
    (ROOT / ".raven").mkdir(exist_ok=True)
    evidence = Path(tempfile.mkdtemp(prefix="connectorhost-check.", dir=ROOT / ".raven"))
    work = Path(tempfile.mkdtemp(prefix="connectorhost-bin.", dir=scratch_root))
    print("evidence", evidence.relative_to(ROOT), flush=True)
    summary = {"steps": [], "cli": {}}
    sys.path.insert(0, str(TESTS))
    import cli_oracle

    def run(name, argv, env=None, expect_fail=False, timeout=1800):
        log = evidence / (name + ".log")
        merged = dict(os.environ, **(env or {}))
        with log.open("x") as output:
            try:
                result = subprocess.run([str(a) for a in argv], stdout=output, stderr=subprocess.STDOUT,
                                        timeout=timeout, env=merged, cwd=ROOT)
                code = result.returncode
            except subprocess.TimeoutExpired:
                code = None
        text = log.read_text(errors="replace")
        if code is None:
            raise RuntimeError(name + " timed out (a timeout is never a passing negative control)\n" + text[-1500:])
        ok = (code != 0) if expect_fail else (code == 0)
        summary["steps"].append({"name": name, "exit": code, "expected_failure": expect_fail,
                                 "log": str(log.relative_to(ROOT))})
        print(name, "exit", code, "(expected failure)" if expect_fail else "", flush=True)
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

    # ---- immutable pins: recomputed here, never read back from the binary -------------------------------------------
    vendor = subprocess.run(["git", "rev-parse", "HEAD:vendor/odin-pdf"], capture_output=True, text=True, cwd=ROOT).stdout.strip()
    require(re.fullmatch("[0-9a-f]{40}", vendor) is not None, "vendor/odin-pdf has no recorded revision")
    want_lock = cli_oracle.expected_lock(vendor)
    have_lock = [line.strip() for line in (HOST / "pins.lock").read_text().splitlines() if line.strip() and not line.startswith("#")]
    require(have_lock == want_lock,
            "odin/connectors/host/pins.lock is stale. The immutable table must read exactly:\n" + "\n".join(want_lock))

    # ---- package boundaries, everything reachable transitively --------------------------------------------------
    deps = ROOT / ".agents/skills/odin-package-design/scripts/deps.py"
    providers = ["--forbid", "odin/aicli", "--forbid", "odin/adapter", "--forbid", "odin/flowapi", "--forbid", "odin/flowrun",
                 "--forbid", "odin/runhost", "--forbid", "odin/runstore", "--forbid", "odin/planhost", "--forbid", "odin/tui",
                 "--forbid", "odin/operator", "--forbid", "odin/documentcli", "--forbid", "vendor/miko",
                 "--forbid", "vendor/raven"]
    run("deps-catalog", [sys.executable, "-B", deps, CATALOG, "--require", "odin/anydoc", "--forbid", "odin/connectors/host",
                         "--forbid", "odin/pdfcli", "--forbid", "vendor/odin-pdf", "--forbid-tests-under", CATALOG, *providers])
    run("deps-host", [sys.executable, "-B", deps, HOST, "--require", CATALOG, "--require", "odin/anydoc",
                      "--require", "odin/pdfcli", "--require", "vendor/odin-pdf", "--forbid", "odin/anydoc/local",
                      "--forbid-tests-under", HOST, *providers])
    run("deps-consumer", [sys.executable, "-B", deps, TESTS / "consumer", "--require", HOST, "--require", CATALOG,
                          "--forbid", "odin/documentcli", "--forbid", "odin/operator", "--forbid-tests-under", HOST])
    run("deps-replay", [sys.executable, "-B", deps, HOST / "replay", "--require", HOST, "--require", CATALOG,
                        "--require", "vendor/raven/quint-odin"])
    run("deps-noko", [sys.executable, "-B", deps, ROOT / "odin/cmd/noko", "--require", HOST, "--require", CATALOG])

    # ---- source rules --------------------------------------------------------------------------------------------
    for source in sorted(CATALOG.glob("*.odin")):
        if source.name.endswith("_test.odin"):
            continue
        text = source.read_text()
        require(re.search(r"^\s*foreign\s+(import|\w+\s*\{)", text, re.M) is None, f"{source.name} imports foreign code")
        for imported in re.findall(r'^\s*import\s+(?:\w+\s+)?"([^"]+)"', text, re.M):
            require(imported == "../../anydoc", f"{source.name} imports {imported}")
    pure_files = ("pure.odin", "codec.odin", "cli.odin", "json.odin")
    # The catalog is the one project package a pure file may use. The loop above proves it pure.
    pure_allowed = {"base:runtime", "core:unicode/utf8", "../catalog"}
    for name in pure_files:
        text = (HOST / name).read_text()
        require(re.search(r"^\s*foreign\s+(import|\w+\s*\{)", text, re.M) is None, f"{name} imports foreign code")
        for imported in re.findall(r'^\s*import\s+(?:\w+\s+)?"([^"]+)"', text, re.M):
            require(imported in pure_allowed or imported.startswith("core:") and imported in ("core:fmt", "core:strings", "core:crypto/hash"),
                    f"{name} imports {imported}")
    banned = ("getenv", "posix.system", "posix.fork", "posix.popen", "execv", "posix_spawn", "system(", "dlopen", "LoadLibrary",
              "core:net", "core:dynlib", "core:os/os2")
    for source in sorted(HOST.glob("*.odin")):
        if source.name.endswith("_test.odin"):
            continue
        code = "\n".join(line.split("//")[0] for line in source.read_text().splitlines())
        for word in banned:
            require(word not in code, f"{source.name} uses {word}")

    # ---- Lean: no holes, no axioms; a false theorem and a relaxed expiry are rejected; pristine rerun ---------------
    lean = HOST / "proofs/Admission.lean"
    lean_text = lean.read_text()
    stripped = "\n".join(line for line in lean_text.splitlines() if not line.lstrip().startswith("--"))
    for word in BAD_WORDS:
        require(re.search(r"\b" + word + r"\b", stripped) is None, "proof uses " + word)
    run("lean", [ROOT / ".raven/raven", "lean", "prove", lean])
    if faults:
        false_dir = fresh_dir("lean-false")
        relaxed = "decide (r.now < s.grant.expiry)"
        require(relaxed in lean_text, "proof no longer states the strict expiry the control relaxes")
        loose = false_dir / "AdmissionRelaxed.lean"
        loose.write_text(lean_text.replace(relaxed, "decide (r.now ≤ s.grant.expiry)", 1))
        text = run("lean-relaxed-expiry", [ROOT / ".raven/raven", "lean", "prove", loose], expect_fail=True)
        # Lean reports a line, not a theorem name. Map each error to the declaration that holds it.
        source_lines = loose.read_text().splitlines()
        failed = set()
        for number in re.findall(r"AdmissionRelaxed\.lean:(\d+):\d+: error", text):
            for line in reversed(source_lines[:int(number)]):
                found = re.match(r"(theorem|def|example)\b\s*(\w*)", line)
                if found:
                    failed.add(found.group(2) or found.group(1))
                    break
        require(failed & {"expiry_strict", "equal_expiry_refused"},
                f"relaxed expiry was not rejected at the expiry theorems: {sorted(failed)}")
        broken = false_dir / "AdmissionBroken.lean"
        broken.write_text(lean_text.replace("theorem permits_sound", "theorem permits_gone", 1))
        text = run("lean-broken-proof", [ROOT / ".raven/raven", "lean", "prove", broken], expect_fail=True)
        require("error" in text.lower(), "a broken proof was accepted")

    # ---- unit tests, both modes, bad memory fatal ------------------------------------------------------------------
    unit = ["-vet", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", "-define:ODIN_TEST_THREADS=1"]
    for mode in check_modes.select(("none", "speed")):
        for label, package in (("catalog", CATALOG), ("host", HOST)):
            run(f"unit-{label}-{mode}", ["odin", "test", package, *unit, f"-o:{mode}", f"-out:{work}/unit-{label}-{mode}"])
    run("unit-host-faults", ["odin", "test", HOST, *unit, "-o:none", "-define:HOST_FAULTS=true", f"-out:{work}/unit-host-faults"])
    if faults:
        for mutant, tests in UNIT_CONTROLS.items():
            text = run(f"unit-control-{mutant}", ["odin", "test", HOST, "-vet", "-o:none", f"-define:HOST_MUTANT={mutant}",
                                                  "-define:ODIN_TEST_THREADS=1", f"-out:{work}/unit-control-{mutant}"], expect_fail=True)
            require(any(test in text for test in tests), f"control {mutant} did not fail any of {tests}")

    # ---- independent consumer and private-symbol compile controls ---------------------------------------------------
    for label, extra, mode in check_modes.select((("none", ["-debug"], "none"), ("speed", [], "speed"))):
        binary = work / ("consumer-" + label)
        run("consumer-build-" + label, ["odin", "build", TESTS / "consumer", "-vet", "-vet-packages:main,connector_host,connector_catalog",
                                        f"-o:{mode}", *extra, f"-out:{binary}"])
        out = run("consumer-run-" + label, [binary], env={"RAVEN_RUN_DIR": str(work)})
        require("connector host consumer ok" in out, "consumer did not finish")
    cases = {"private_handler": ("run_handler",), "private_adapter": ("adapter",), "private_store": ("store",),
             "private_table": ("table", "TABLE")}
    for name, tokens in cases.items():
        text = run("negative-" + name, ["odin", "check", TESTS / "negative" / (name + ".odin"), "-file", "-vet"], expect_fail=True)
        require(any(token in text for token in tokens), f"{name} failed for the wrong reason")
    run("negative-public-ok", ["odin", "check", TESTS / "negative/public_ok.odin", "-file", "-vet"])

    # ---- Quint: model check, named witnesses, coverage, counterexamples ------------------------------------------------
    model = HOST / "model.qnt"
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
    for bad, action in (("neverConfirmed", "admitted"), ("neverUnknown", "step"), ("neverStale", "step"),
                        ("neverDispatched", "admitted")):
        text = run("quint-false-" + bad, ["quint", "run", model, "--backend", "rust", "--step", action, "--invariant", bad,
                                           "--max-steps", "12", "--max-samples", "2000", "--seed", "7"],
                   expect_fail=True, timeout=900)
        low = text.lower()
        require("violat" in low and re.search(r"QNT\d+", text) is None and "syntax" not in low,
                f"{bad}: expected a real counterexample, got:\n{text[-800:]}")

    # ---- replay through production decisions; every control fails on its field ----------------------------------------------
    clean = work / "replay-clean"
    run("replay-build-clean", ["odin", "build", HOST / "replay", "-vet", check_modes.tool(), f"-out:{clean}"])
    run("replay-clean", [clean, *traces], env={"RAVEN_RUN_DIR": str(work)})
    if faults:
        for mutant, field in REPLAY_CONTROLS.items():
            binary = work / ("replay-" + mutant)
            run("replay-build-" + mutant, ["odin", "build", HOST / "replay", "-vet", check_modes.tool(), f"-define:HOST_MUTANT={mutant}", f"-out:{binary}"])
            failing = None
            for trace in traces[:witness_count]:
                log = evidence / f"control-{mutant}-{trace.stem}.log"
                with log.open("x") as output:
                    result = subprocess.run([str(binary), str(trace)], stdout=output, stderr=subprocess.STDOUT,
                                            env=dict(os.environ, RAVEN_RUN_DIR=str(work)), timeout=900)
                if result.returncode != 0 and field in log.read_text(errors="replace"):
                    failing = trace
                    break
            require(failing is not None, f"replay control {mutant} never failed the {field} comparison")
            run("replay-control-" + mutant + "-clean", [clean, failing], env={"RAVEN_RUN_DIR": str(work)})
    changed = work / "changed.itf.json"
    doc = json.loads(traces[0].read_text())
    doc["states"][-1]["st"]["reason"] = "bad_value"
    changed.write_text(json.dumps(doc))
    text = run("replay-changed-expectation", [clean, changed], expect_fail=True, env={"RAVEN_RUN_DIR": str(work)})
    require("st.reason" in text, "changed expectation failed for the wrong reason")
    if faults:
        run("replay-clean-final", [clean, *traces], env={"RAVEN_RUN_DIR": str(work)})

    # ---- the shipped command, from an isolated cwd and HOME: three binaries ---------------------------------------------------
    binaries = {}
    for label, mode, extra in check_modes.select((("none", "none", ["-debug"]), ("speed", "speed", []))):
        binary = work / ("noko-" + label)
        run("noko-build-" + label, ["python", "-IB", str(ROOT / "scripts/noko_artifact.py"), "build", "--", "odin", "build", ROOT / "odin/cmd/noko", "-vet", VET, f"-o:{mode}", *extra, f"-out:{binary}"])
        binaries[label] = binary
    shipped = check_modes.noko()
    require(shipped.exists(), f"build:noko-check has not produced {shipped.relative_to(ROOT)}")
    binaries["shipped"] = shipped
    for label, binary in binaries.items():
        with (evidence / f"cli-{label}.log").open("x") as log:
            fails = cli_oracle.suite(binary, work, label, log=log)
        summary["cli"][label] = fails
        print("cli", label, "failures", len(fails), flush=True)
        require(not fails, f"{label} CLI suite failed:\n" + "\n".join(fails[:12]))

    if faults:
        # Exercise the outer CLI guards as well as defects that reach the command.
        for mutant, first_failure in (
            ("drop_owner", None),
            ("drop_generation", None),
            ("equal_expiry", None),
            ("drop_target", "changed bytes: exit 0 want 1"),
            ("allow_downgrade", "reinstall below the floor: exit 0 want 1"),
            ("retain_grant", "revoke noko.document.detect: exit 1 stderr b'noko: connector: revoke: corrupt"),
        ):
            binary = work / ("noko-" + mutant)
            run("noko-build-" + mutant, ["odin", "build", ROOT / "odin/cmd/noko", "-vet", VET, check_modes.tool(), f"-define:HOST_MUTANT={mutant}", f"-out:{binary}"])
            with (evidence / f"cli-control-{mutant}.log").open("x") as log:
                fails = cli_oracle.suite(binary, work, "ctl-" + mutant, log=log)
            if first_failure is None:
                require(not fails, f"outer CLI guards failed with {mutant}:\n" + "\n".join(fails[:12]))
            else:
                require(fails and fails[0].startswith(first_failure),
                        f"control {mutant}: expected first failure {first_failure!r}, got {fails[:1]!r}")

        # ---- pristine reruns after every control ---------------------------------------------------------------------------------------
        run("lean-final", [ROOT / ".raven/raven", "lean", "prove", lean])
        for label, package in (("catalog", CATALOG), ("host", HOST)):
            run(f"unit-{label}-final", ["odin", "test", package, *unit, check_modes.tool(), f"-out:{work}/unit-{label}-final"])
        with (evidence / "cli-final.log").open("x") as log:
            fails = cli_oracle.suite(binaries[check_modes.last()], work, "final", log=log)
        require(not fails, "pristine CLI rerun failed:\n" + "\n".join(fails[:12]))
    summary["coverage"] = {"witnesses": witness_count, "seeds": SEEDS, "steps_per_seed": STEPS}
    (evidence / "summary.json").write_text(json.dumps(summary, indent=2))
    print("connector host check passed", (evidence / "summary.json").relative_to(ROOT))


def int_of(value):
    return int(value["#bigint"]) if isinstance(value, dict) else int(value)


def coverage(traces, require):
    reasons, modes, states = set(), set(), set()
    confirmed, dispatched = set(), set()
    for trace in traces:
        for state in json.loads(trace.read_text())["states"]:
            st = state["st"]
            reasons.add(st["reason"])
            modes.add(st["mode"])
            states.add(st["cur"]["state"])
            confirmed.add(int_of(st["confirmed"]) > 0)
            dispatched.add(int_of(st["dispatches"]) > 0)
    require(len(reasons) >= 8, f"too few refusal reasons witnessed: {sorted(reasons)}")
    require(len(states) >= 3, f"slot states reached: {sorted(states)}")
    require(confirmed == {True, False} and dispatched == {True, False}, "both confirmed and unconfirmed runs are required")


if __name__ == "__main__":
    try:
        main()
    except (RuntimeError, ValueError) as error:
        print(error, file=sys.stderr)
        sys.exit(1)
