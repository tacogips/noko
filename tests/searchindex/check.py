"""Gate for the R5 persistent search index (odin/searchindex, `noko search-index`).

Usage (through `.raven/raven builds run -- python -B tests/searchindex/check.py NOKO`):
NOKO is the speed build of the root binary. A debug build is made here.

Stages: package boundaries, Lean proofs with a negative control, unit tests in
checked and speed modes with fatal bad-memory detection and seeded policy
defects, the operator registry and its consumer, Quint model checking and real
ITF replay through the shipped decisions with mutant controls shrunk to minimal
traces, then the built root binary in debug and speed on private stores:
rebuild, sync, status, query, idempotent retries, deletion, revocation, stale
snapshots, corruption, refusal with no output and a comparison with disposable
search and a brute-force eligible-corpus reference. Plain search stays no-write.
Logs and metrics stay under .raven. Scratch is private (RAVEN_RUN_DIR)."""
import atexit
import collections
from contextlib import contextmanager, ExitStack
from concurrent.futures import ThreadPoolExecutor
import importlib.util
import json
import os
from pathlib import Path
import re
import select
import shutil
import subprocess
import sys
import tempfile
import time
import types

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
from local_quint import build_argv, stop_on_signal, verify as verify_quint  # noqa: E402
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402
sys.path.append(str(Path(__file__).resolve().parents[1]))
import transcripts  # noqa: E402

PKG = ROOT / "odin/searchindex"
POLICY = PKG / "policy"
TESTS = ROOT / "tests/searchindex"
HAKO = ROOT / "vendor/hako"
SEEDS = 20
STEPS = 30
MUTANTS = ("partial_swap", "early_advance", "skip_grant", "premature_reclaim", "ignored_tombstone")
# The unit tests of each counted package, and the ones each policy mutant fails.
UNIT_TESTS = {"policy": 8, "package": 8, "searchcli": 48, "retrieval": 8, "operator": 50}
FAILED_TESTS = {"partial_swap": ("publish_requires_every_guard",),
                "early_advance": ("publish_requires_every_guard", "only_a_publish_verdict_moves_the_head"),
                "skip_grant": ("reads_need_head_scope_authority_and_fresh_vector",),
                "premature_reclaim": ("cleanup_never_touches_head_pinned_or_foreign",),
                "ignored_tombstone": ("deleted_keys_are_not_live",)}
# The replay field that must differ per mutant.
# A tombstone carried into either mode makes verification reject publication.
# The first difference is the published key set, before a query can run.
FIELD = {"partial_swap": "head_gen", "early_advance": "head_gen", "skip_grant": "status",
         "premature_reclaim": "gens", "ignored_tombstone": "head_keys"}
GOALS = ("neverPublish", "neverIncomplete", "neverBase", "neverGrant", "neverRevoked", "neverStale",
         "neverRefused", "neverSeen")

# Directed witnesses whose exact terminal observations must reach replay.
DIRECTED = {
    "flushed_install_run": ("Ok", 2, []),
    "uncertain_install_run": ("Uncertain", 2, []),
    "uncertain_reopen_run": ("Ok", 2, [1, 2, 3]),
    "uncertain_prior_run": ("Ok", 1, []),
    "uncertain_new_run": ("Ok", 2, []),
    "uncertain_absent_run": ("Ok", 0, []),
    "fault_refused_run": ("Incomplete", 1, []),
    "principal_switch_run": ("Ok", 1, [1, 2, 3]),
    "uncovered_source_run": ("Ok", 1, [1]),
    "missing_current_source_run": ("Ok", 1, [1]),
    "zero_version_source_run": ("Stale", 1, []),
}


def itf_number(value):
    return int(value["#bigint"])


def legacy_projection_controls(evidence, require):
    def state(name, step):
        return json.loads((evidence / f"{name}.itf.json").read_text())["states"][step]

    flushed = state("flushed_install_run", 9)
    unflushed = state("uncertain_install_run", 9)
    require(flushed["prev"] == unflushed["prev"], "flush controls used different preinstall states")
    require(flushed["inp"] == dict(unflushed["inp"], a={"#bigint": "0"}), "flush is not the sole input difference")
    # The old transition ignored publish operands and assigned Ok to any installation.
    def publication(row):
        return {key: value for key, value in row["cur"].items() if key not in ("pending", "prior")}

    require(publication(flushed) == publication(unflushed) and flushed["status"] == "Ok"
            and unflushed["status"] == "Uncertain", "old publish observation did not hide the flush failure")
    observations = {"publication": {"old": ["Ok", "Ok"], "new": [flushed["status"], unflushed["status"]]}}

    # Before principal and source presence were recorded, the read decision used
    # existence, active, epoch, requested cursors and their version/image pairs.
    def read_inputs(head, world):
        def cursors(vector):
            return [(src["ver"], src["img"]) for src in vector["s"]]

        return head["exists"], world["active"], head["epoch"] == world["epoch"], cursors(head), cursors(world)

    for name, step, wanted in (("principal_switch_run", 7, "Stale"),
                               ("uncovered_source_run", 8, "Widening"),
                               ("missing_current_source_run", 7, "Stale")):
        row = state(name, step)
        head, world = row["cur"]["head"], row["cur"]["w"]
        fixed_head, fixed_world = head, world
        if name == "principal_switch_run":
            require(head["principal"] != world["principal"], "principal control did not change identity")
            fixed_world = dict(world, principal=head["principal"])
        else:
            require(head["s"][1]["available"] != world["s"][1]["available"], "source control did not change presence")
            if name == "uncovered_source_run":
                fixed_head = dict(head, s=[head["s"][0], dict(head["s"][1], available=True)])
            else:
                fixed_world = dict(world, s=[world["s"][0], dict(world["s"][1], available=True)])
        projected = read_inputs(head, world)
        require(projected == read_inputs(fixed_head, fixed_world) and all(projected[:3])
                and projected[3] == projected[4], f"old read inputs differ for {name}")
        require(row["status"] == wanted and row["cur"]["visible"] == [], f"wrong new refusal for {name}")
        observations[name] = {"step": step, "old_inputs": projected, "old": ["Allow", "Allow"], "new": wanted}
    (evidence / "legacy-projections.json").write_text(json.dumps(observations, indent=2))


def load_cases():
    spec = importlib.util.spec_from_file_location("searchcli_check", ROOT / "tests/searchcli/check.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def publication_control(exit_code, output, control):
    """Match the complete pinned Lean diagnostic, including each false proposition."""
    fields = ("literalDone", "wordDone", "verified", "pinsSame")
    expected = []
    for field, line, column in zip(fields, (17, 18, 19), (69, 66, 66)):
        update = ", ".join(f"{name} := " + ("false" if name == field else "__src." + name)
                           for name in fields)
        expected.append(
            f"{control}:{line}:{column}: error: Tactic `decide` proved that the proposition\n"
            f"  publishes\n      (let __src := fine;\n      {{ {update} }}) =\n    false\nis false\n"
        )
    return exit_code == 1 and output == "".join(expected)


def from_anywhere(model, invariant, depth, port):
    return [*build_argv(model, invariant, depth, port), "--init", "anywhere"]


def prove_model(model, work, evidence, sink, require, faults):
    """`safe` through depth eight with nine available generation IDs, by one-step induction.

    The solver establishes the initial state separately,
    and one step from any state that satisfies it keeps it. The control forgets
    that an open build is not the head, so its step must break."""
    jobs = [("quint-induction-step", model, "inductive", 1, "safe", from_anywhere),
            ("quint-induction-base", model, "inductive", 0, "safe", build_argv)]
    if faults:
        text = model.read_text()
        require(text.count(INDUCTION_GUARD) == 1, "the induction control must match one place")
        weak = work / "weak.qnt"
        weak.write_text(text.replace(INDUCTION_GUARD, ""))
        counterexample = (evidence / "induction-control.itf.json").resolve()

        def control_argv(source, invariant, depth, port):
            return [*from_anywhere(source, invariant, depth, port), "--out-itf", str(counterexample)]

        jobs.append(("quint-induction-control", weak.resolve(), "inductive", 1, "reachable", control_argv))

    def one(job):
        name, source, invariant, depth, expect, argv = job
        started = time.monotonic()
        verify_quint(source, invariant, depth, expect, work, evidence, name, sink=sink, argv_builder=argv)
        print(f"{name} accepted in {time.monotonic() - started:.1f}s", flush=True)

    # Each checker is one JVM with its own solver.
    with ThreadPoolExecutor(max_workers=2) as pool:
        for future in [pool.submit(one, job) for job in jobs]:
            future.result()
    if faults:
        states = json.loads(counterexample.read_text())["states"]
        require(len(states) == 2, "the induction control did not exhibit a one-step counterexample")
        first = states[0]
        cur = first["cur"]
        require(first["inp"]["op"] == "init" and first["status"] == "Ok" and first["prev"] == cur
                and cur["head"]["exists"] and cur["sh"]["on"] and cur["head"]["gen"] == cur["sh"]["gen"],
                "the induction control did not start in the weakened frame")
    accepted = {r["step"] for r in sink if r["accepted"]}
    require(accepted == {job[0] for job in jobs}, "not all Quint checks accepted")


def git(*args):
    return subprocess.run(["git", *args], capture_output=True, text=True, cwd=ROOT).stdout.strip()


def main():
    # The induction takes most of the time, so it runs beside every other stage.
    with stop_on_signal(), ThreadPoolExecutor(max_workers=1) as pool:
        gate(pool)


INDUCTION_GUARD = " and (s.head.exists implies s.head.gen != s.sh.gen)"
PUBLISH_GUARD = "c.literalDone && c.wordDone && c.verified && c.pinsSame"
PIN_GUARD = "retire owned false false = true ∧ ¬isHead s id ∧ ¬referenced s id"
INSTALL_HEAD = "return Head{exists = true, generation = generation, vector = target}"
NATIVE_TOMBSTONE = "if !policy.live_after(true, false) {"
OLD_REPLAY_PROJECTION = "if after == sh.target.binding {"


def gate(pool):
    faults = fault_controls.wanted("verify:search-index", [
        *fault_controls.defines("SEARCHINDEX_MUTANT", MUTANTS, POLICY),
        ("Quint induction", PKG / "model.qnt", INDUCTION_GUARD),
        ("Lean publication", TESTS / "negative/Baseline.lean", PUBLISH_GUARD),
        ("Lean retention", PKG / "proofs/Searchindex.lean", PIN_GUARD),
        ("native tombstone", PKG / "engine/writer_darwin.odin", NATIVE_TOMBSTONE),
        ("old projection", PKG / "replay/main.odin", OLD_REPLAY_PROJECTION),
        *((f"head {field}", POLICY / "policy.odin", INSTALL_HEAD, 2)
          for field in ("generation", "image", "principal", "presence", "epoch", "version", "existence")),
        ("flush acknowledgement", POLICY / "policy.odin", "return flushed"),
        ("current principal", POLICY / "policy.odin", "head.vector.principal != now.principal || "),
        ("scope coverage", POLICY / "policy.odin", "if want[i] && !head.vector.present[i] {return .Widening}"),
        ("current presence", POLICY / "policy.odin", "!now.present[i] || "),
    ])
    os.chdir(ROOT)
    noko = Path(sys.argv[1]).resolve() if len(sys.argv) > 1 else check_modes.noko()
    scratch_root = os.environ.get("RAVEN_RUN_DIR")
    if not scratch_root:
        sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
    (ROOT / ".raven").mkdir(exist_ok=True)
    evidence = Path(tempfile.mkdtemp(prefix="searchindex-check.", dir=ROOT / ".raven"))
    work = Path(os.path.realpath(tempfile.mkdtemp(prefix="searchindex-bin.", dir=scratch_root)))
    print("evidence", evidence.relative_to(ROOT), "initial load", os.getloadavg(), flush=True)
    summary = {"revision": git("rev-parse", "HEAD"), "steps": [], "quint_verify": []}

    atexit.register(lambda: (evidence / "summary.json").write_text(json.dumps(summary, indent=2)))

    def run(name, argv, env=None, expect_fail=False, cwd=None):
        log = evidence / (name + ".log")
        merged = dict(os.environ, **(env or {}))
        started = time.monotonic()
        with log.open("x") as output:
            result = subprocess.run([str(a) for a in argv], stdout=output, stderr=subprocess.STDOUT,
                                    timeout=3600, env=merged, cwd=cwd or ROOT)
        text = log.read_text(errors="replace")
        ok = (result.returncode != 0) if expect_fail else (result.returncode == 0)
        elapsed = round(time.monotonic() - started, 2)
        summary["steps"].append({"name": name, "exit": result.returncode, "seconds": elapsed,
                                 "expected_failure": expect_fail, "argv": list(map(str, argv)), "log": str(log.relative_to(ROOT))})
        print(name, "exit", result.returncode, f"in {elapsed:.2f}s",
              "(expected failure)" if expect_fail else "", flush=True)
        if not ok:
            raise RuntimeError(name + " failed:\n" + text[-3000:])
        return text

    def exit_of_last():
        return summary["steps"][-1]["exit"]

    def require(ok, detail):
        if not ok:
            raise ValueError(detail)

    transcripts.controls(require)
    judgement_controls(require)
    require((HAKO / "lib/libhako_sqlite.a").exists(), "pinned SQLite archive missing (build:hako-sqlite)")

    run("parallel-quint-supervisor", [sys.executable, "-B", ROOT / "tests/retrieval/test_parallel_quint.py"])

    # --- package boundaries ------------------------------------------------------------
    deps = ROOT / ".agents/skills/odin-package-design/scripts/deps.py"
    shared = ["--forbid", "odin/adapter", "--forbid", "vendor/miko", "--forbid", "odin/cmd",
              "--forbid", "odin/aicli", "--forbid", "odin/flowapi", "--forbid", "odin/runhost",
              "--forbid", "odin/runstore", "--forbid", "odin/runstate", "--forbid", "odin/tui",
              "--forbid", "odin/planhost", "--forbid", "odin/pdfcli", "--forbid", "odin/flowrun",
              "--forbid", "odin/searchcli", "--forbid", "odin/knowledge"]
    # The pure policy never reaches workboard. The package reuses odin/retrieval, which
    # legitimately imports workboard, so only the policy keeps that forbid.
    run("deps-policy", [sys.executable, "-B", deps, POLICY, *shared, "--forbid", "odin/workboard",
                        "--forbid", HAKO / "search"])
    run("deps-package", [sys.executable, "-B", deps, PKG, "--require", POLICY, "--require", HAKO / "search",
                         "--require", "odin/retrieval", *shared])
    run("deps-replay", [sys.executable, "-B", deps, PKG / "replay", "--require", POLICY,
                        "--require", "vendor/raven/quint-odin", "--forbid", "odin/retrieval",
                        "--forbid", "odin/workboard", "--forbid", HAKO / "search"])
    # The compiler closure cannot forbid PKG because policy and replay live below it, so
    # reject an import of the parent package text directly.
    for source in sorted((PKG / "replay").glob("*.odin")):
        require(re.search(r'^\s*import\s+(\w+\s+)?"(\.\./?|\.\./\.\./searchindex/?)"', source.read_text(), re.M) is None,
                f"{source.name} imports the storage package")
    run("deps-operator", [sys.executable, "-B", deps, ROOT / "odin/operator", "--forbid", "odin/searchcli",
                          "--forbid", "odin/searchindex", "--forbid", "odin/aicli", "--forbid", "odin/adapter",
                          "--forbid", "vendor"])
    run("deps-root", [sys.executable, "-B", deps, ROOT / "odin/cmd/noko", "--require", "odin/operator",
                      "--require", "odin/searchcli"])
    for source in sorted(POLICY.glob("*.odin")):
        text = source.read_text()
        if source.name.endswith("_test.odin"):
            continue
        require(re.search(r"\b(core:os|core:sys|core:c|foreign|posix|sqlite3_\w+|getenv|get_env)\b", text) is None,
                f"{source.name} reaches IO or the environment")
    for source in sorted(PKG.glob("*.odin")):
        text = source.read_text()
        require(not re.search(r"\b(sqlite3_\w+|exec_sql|\"SELECT|\"INSERT)", text), f"{source.name} contains SQL")
        require(re.search(r"\b(http|https|socket|connect|getenv|get_env|system\()", text) is None,
                f"{source.name} reaches the network or environment")

    # --- Lean ----------------------------------------------------------------------------
    lean = PKG / "proofs/Searchindex.lean"
    code = "\n".join(line for line in lean.read_text().splitlines() if not line.lstrip().startswith("--"))
    for banned in ("sorry", "admit", "axiom", "native_decide", "unsafe", "implemented_by", "extern"):
        require(re.search(r"\b" + banned + r"\b", code) is None, "proof uses " + banned)
    require(code.count("theorem") >= 10 and code.count("example") >= 15, "proof file lost theorems or witnesses")
    run("lean", [ROOT / ".raven/raven", "lean", "prove", lean])
    baseline = TESTS / "negative/Baseline.lean"
    control = TESTS / "negative/Control.lean"
    good_definition = PUBLISH_GUARD
    bad_definition = "(c.literalDone || c.wordDone) && c.pinsSame"
    baseline_body = baseline.read_text().split("namespace Control\n", 1)[1]
    control_body = control.read_text().split("namespace Control\n", 1)[1]
    require(baseline_body.count(good_definition) == 1
            and baseline_body.replace(good_definition, bad_definition) == control_body,
            "publication control differs outside the intended definition")
    lean_argv = [ROOT / ".raven/raven", "lean", "prove"]
    run("lean-negative-baseline", [*lean_argv, baseline])
    if faults:
        diagnostic = run("lean-negative-control", [*lean_argv, control], expect_fail=True)
        require(publication_control(exit_of_last(), diagnostic, control), "wrong publication-control diagnostic")
        for label, altered in (("location", diagnostic.replace(":17:69:", ":17:68:", 1)),
                               ("omitted", diagnostic[diagnostic.index(f"{control}:18:"):]),
                               ("duplicate", diagnostic + diagnostic)):
            require(not publication_control(1, altered, control), f"accepted {label} diagnostic")
        require(not publication_control(0, diagnostic, control), "accepted control with exit zero")
        for label, source in (("unrelated", control.read_text().replace(bad_definition, good_definition)),
                              ("mixed", control.read_text())):
            scratch = evidence / label
            scratch.mkdir()
            unrelated = scratch / "Control.lean"
            unrelated.write_text(source + "\n#check unknown_publication_control_identifier\n")
            output = run(f"lean-negative-{label}", [*lean_argv, unrelated], expect_fail=True)
            require(exit_of_last() == 1 and "Unknown identifier `unknown_publication_control_identifier`" in output,
                    f"{label} did not run its intended Lean error")
            require(not publication_control(exit_of_last(), output, unrelated),
                    f"accepted {label} Lean failure")
    retention = evidence / "LiveDeletion.lean"
    proof_prefix = lean.read_text().split("\ninductive LiveStep ", 1)[0]
    pin_guard = PIN_GUARD
    require(proof_prefix.count(pin_guard) == 1, "live pin control anchor")
    retention.write_text(proof_prefix + "\nend Searchindex\n")
    run("lean-live-deletion-clean", [*lean_argv, retention])
    if faults:
        retention.write_text(proof_prefix.replace(pin_guard, pin_guard.replace("¬referenced s id", "True"))
                             + "\nend Searchindex\n")
        output = run("lean-live-deletion-control", [*lean_argv, retention], expect_fail=True)
        obligation_line = next(i for i, line in enumerate(proof_prefix.splitlines(), 1) if "exact fun same => allow.2.2" in line)
        require(exit_of_last() == 1 and output.count(": error") == 1
                and f"{retention}:{obligation_line}:" in output and "Function expected" in output,
                f"unrelated live-deletion proof failure: {output}")

    # --- unit tests: checked and speed builds, bad memory fatal --------------------------
    env = {"TMPDIR": str(work)}
    flags = ["-vet", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", "-define:ODIN_TEST_THREADS=1"]
    for label, pkg in (("policy", POLICY), ("package", PKG), ("searchcli", ROOT / "odin/searchcli")):
        for mode in check_modes.select(("none", "speed")):
            text = run(f"unit-{label}-{mode}", ["odin", "test", pkg, *flags, f"-o:{mode}", f"-out:{work}/unit-{label}-{mode}"],
                       env=env)
            require(transcripts.unit_verdict(exit_of_last(), text, UNIT_TESTS[label]), f"{label} did not pass exactly {UNIT_TESTS[label]} tests")
    for mutant in MUTANTS if faults else ():
        text = run("unit-control-" + mutant,
                   ["odin", "test", POLICY, *flags, "-o:none", f"-define:SEARCHINDEX_MUTANT={mutant}",
                    f"-out:{work}/unit-{mutant}"], expect_fail=True, env=env)
        require(transcripts.unit_verdict(exit_of_last(), text, UNIT_TESTS["policy"], FAILED_TESTS[mutant]),
                f"control {mutant} did not fail exactly {FAILED_TESTS[mutant]}")
    if faults:
        native_publication_controls(run, exit_of_last, require, evidence, flags, env)
    for pkg in ("odin/retrieval", "odin/operator"):
        label = pkg.split("/")[-1]
        text = run("unit-" + label, ["odin", "test", pkg, *flags, "-o:none", f"-out:{work}/{label}"], env=env)
        require(transcripts.unit_verdict(exit_of_last(), text, UNIT_TESTS[label]), f"{label} did not pass exactly {UNIT_TESTS[label]} tests")
    run("operator-consumer-build", ["odin", "build", ROOT / "tests/operator_consumer", "-vet", "-vet-packages:main",
                                    check_modes.tool(), f"-out:{work}/operator-consumer"])
    run("operator-consumer", [work / "operator-consumer"])

    # --- Quint model and replay through the shipped decisions ------------------------
    model = PKG / "model.qnt"
    run("quint-check", [ROOT / ".raven/raven", "quint", "check", model])
    witnesses = run("quint-witnesses", ["quint", "test", model, "--backend", "rust", "--match", "_run$",
                                         "--out-itf", str(evidence / "{test}.itf.json")])
    require("passing" in witnesses and "failing" not in witnesses, "witness runs did not all pass")
    traces = sorted(evidence.glob("*_run*.itf.json")) or sorted(evidence.glob("*.itf.json"))
    names = set(re.findall(r"^  run (\w+_run)\s*=", model.read_text(), re.M))
    require(len(names) == 22 + len(DIRECTED), "named witness count changed")
    require({trace.name for trace in traces} == {f"{name}.itf.json" for name in names},
            "expected a trace for every named witness")
    for name, (verdict, generation, visible) in DIRECTED.items():
        terminal = json.loads((evidence / f"{name}.itf.json").read_text())["states"][-1]
        require((terminal["status"], itf_number(terminal["cur"]["head"]["gen"]),
                 list(map(itf_number, terminal["cur"]["visible"]))) == (verdict, generation, visible),
                f"unexpected terminal state for {name}")
    legacy_projection_controls(evidence, require)
    proof = pool.submit(prove_model, model.resolve(), work, evidence, summary["quint_verify"], require, faults)
    # One process writes every seeded trace: {seq} counts from zero.
    run("quint-seeds", ["quint", "run", model, "--backend", "rust", "--invariant", "inductive", "--max-steps", str(STEPS),
                        "--max-samples", str(SEEDS), "--n-traces", str(SEEDS), "--seed", "1", "--verbosity", "1",
                        "--out-itf", str(evidence / "seed-{seq}.itf.json")])
    seeded = [evidence / f"seed-{seq}.itf.json" for seq in range(SEEDS)]
    runs = [json.loads(p.read_text())["states"] for p in seeded]
    require(all(len(states) == STEPS + 1 for states in runs), "a seeded trace is short")
    require(len({json.dumps(states, sort_keys=True) for states in runs}) == SEEDS, "two seeded traces are equal")
    traces += seeded
    # Each goal state is reachable: a simulated run of at most eight steps from
    # the start ends in it. The trace is evidence itself and is replayed too.
    for goal in GOALS:
        target = evidence / f"reach-{goal}.itf.json"
        text = run("quint-reach-" + goal, ["quint", "run", model, "--backend", "rust", "--invariant", goal,
                                           "--step", "reachStep", "--max-steps", "8", "--max-samples", "200000", "--seed", "12345",
                                           "--verbosity", "1", "--out-itf", str(target)], expect_fail=True)
        require(re.search(r"^\[violation\] Found an issue", text, re.M) and re.search(rf"❌ {goal}$", text, re.M),
                f"{goal} was not reached")
        require(2 <= len(json.loads(target.read_text())["states"]) <= 9, f"{goal} has no trace")
        traces.append(target)
    traces.extend(sorted((TESTS / "regression").glob("*.itf.json")))
    clean = work / "replay-clean"
    run("replay-build-clean", ["odin", "build", PKG / "replay", "-vet", check_modes.tool(), f"-out:{clean}"])
    run("replay-clean", [clean, *traces], env={"RAVEN_RUN_DIR": str(work)})
    for mutant in MUTANTS if faults else ():
        binary = work / ("replay-" + mutant)
        run("replay-build-" + mutant, ["odin", "build", PKG / "replay", "-vet", check_modes.tool(),
                                         f"-define:SEARCHINDEX_MUTANT={mutant}", f"-out:{binary}"])
        failing = None
        candidates = [evidence / "tombstone_run.itf.json"] if mutant == "ignored_tombstone" else traces
        for trace in candidates:
            log = evidence / f"control-{mutant}-{trace.stem}.log"
            with log.open("x") as output:
                result = subprocess.run([str(binary), str(trace)], stdout=output, stderr=subprocess.STDOUT,
                                        env=dict(os.environ, RAVEN_RUN_DIR=str(work)), timeout=900)
            output = log.read_bytes()
            if (result.returncode == 1 and b"STATE_MISMATCH" in output
                    and f"field {FIELD[mutant]}:".encode() in output):
                failing = trace
                break
        require(failing is not None, f"control {mutant} never failed the {FIELD[mutant]} comparison")
        minimized = evidence / f"minimized-{mutant}.itf.json"
        run("shrink-" + mutant, [ROOT / ".raven" / "raven", "quint", "shrink", failing, minimized, "--runner", binary],
            env={"RAVEN_RUNNER_BIN": str(binary), "RAVEN_RUN_DIR": str(work)})
        mismatch = run("minimized-" + mutant + "-fails", [binary, minimized],
                       expect_fail=True, env={"RAVEN_RUN_DIR": str(work)})
        require(exit_of_last() == 1 and "STATE_MISMATCH" in mismatch and f"field {FIELD[mutant]}:" in mismatch,
                f"minimizing changed the diagnostic for {mutant}")
        if mutant == "ignored_tombstone":
            for field, values in (("status", ("Ok", "Incomplete")),
                                  ("head_gen", ("2", "1")),
                                  ("head_keys", ("[true, false, true]", "[true, true, true]"))):
                require(transcripts.mismatch(exit_of_last(), mismatch, minimized, field, (None, "publish"), values),
                        f"tombstone lacks exact {field} comparison: {mismatch}")
        run("minimized-" + mutant + "-clean", [clean, minimized], env={"RAVEN_RUN_DIR": str(work)})
        summary.setdefault("controls", {})[mutant] = {"trace": failing.name, "minimized": str(minimized.relative_to(ROOT))}
    if faults:
        replay_tuple_controls(run, exit_of_last, require, evidence, work)
        run("replay-clean-final", [clean, *traces], env={"RAVEN_RUN_DIR": str(work)})

    # --- built binaries: debug and speed -----------------------------------------------------
    debug = work / "noko-debug"
    run("build-noko-debug", ["odin", "build", ROOT / "odin/cmd/noko", "-vet", "-vet-packages:main,searchcli,operator,searchindex",
                             "-o:none", "-debug", f"-out:{debug}"])
    fixture = work / "fixture"
    run("build-fixture", ["odin", "build", ROOT / "tests/searchcli/fixture", "-vet", check_modes.tool(), f"-out:{fixture}"])
    run("operator-discovery", [sys.executable, "-B", ROOT / "odin/operator/tests/check.py", noko])
    host = work / "search-host"
    run("host-build", ["odin", "build", TESTS / "host", "-vet", check_modes.tool(), f"-out:{host}"])
    flush_cli = work / "noko-final-flush-fault"
    run("build-noko-final-flush-fault", ["odin", "build", ROOT / "odin/cmd/noko", "-vet",
                                       check_modes.tool(), "-define:SEARCHINDEX_TEST_PARENT_FLUSH=true",
                                       f"-out:{flush_cli}"])
    deleted_cli = None
    if faults:
        deleted_cli = work / "noko-ignored-tombstone"
        run("build-noko-ignored-tombstone", ["odin", "build", ROOT / "odin/cmd/noko", "-vet",
                                           check_modes.tool(), "-define:SEARCHINDEX_MUTANT=ignored_tombstone",
                                           f"-out:{deleted_cli}"])
    base = load_cases()
    host_cases(base, debug, fixture, host, flush_cli, deleted_cli, work, evidence)
    metrics = {"binaries": {}}
    topic_tests = ROOT / "tests/topic_memory"
    topic_consumer = work / "topic-memory-consumer"
    run("topic-memory-consumer-build", ["odin", "build", topic_tests / "consumer", check_modes.tool(),
                                       "-vet-nil-deref", "-vet-uninitialized", "-vet-atomic-access",
                                       f"-out:{topic_consumer}"])
    for label, binary in check_modes.select((("debug", debug), ("speed", noko))):
        cases = IndexCases(base, binary, fixture, work / ("cases-" + label), evidence)
        cases.run_all()
        stray_write_control(base, binary, fixture, work / ("stray-" + label), evidence, require)
        metrics["binaries"][label] = cases.metrics
        require(not cases.fails, f"{label} CLI failures:\n" + "\n".join(cases.fails))
        topic_work = work / ("topic-memory-" + label)
        topic_work.mkdir(mode=0o700)
        out = run("topic-memory-search-" + label, [sys.executable, "-B", topic_tests / "check.py",
                                                   "search", topic_work, binary, topic_consumer, fixture])
        require("topic-memory search completed 1 case" in out, "topic-memory search case did not finish")
    proof.result()
    summary["metrics"] = metrics
    (evidence / "summary.json").write_text(json.dumps(summary, indent=2))
    print("SEARCHINDEX_METRICS", json.dumps(metrics))
    print("searchindex check passed", (evidence / "summary.json").relative_to(ROOT))


def native_publication_controls(run, exit_of_last, require, evidence, flags, env):
    native_test = "released_generation_is_retired_however_far_the_head_moved"
    for label, connected, mutant in (("tombstone-disconnected", False, "ignored_tombstone"),
                                     ("tombstone-shipped", True, "ignored_tombstone"),
                                     ("flush-false-success", True, None)):
        root = evidence / label
        pkg = root / "odin/searchindex"
        shutil.copytree(PKG, pkg)
        (root / "vendor").symlink_to(ROOT / "vendor", target_is_directory=True)
        for sibling in PKG.parent.iterdir():
            if sibling.is_dir() and sibling != PKG:
                (root / "odin" / sibling.name).symlink_to(sibling, target_is_directory=True)
        if not connected:
            writer = pkg / "engine/writer_darwin.odin"
            text = writer.read_text()
            guard = NATIVE_TOMBSTONE
            require(text.count(guard) == 1, "native tombstone anchor")
            writer.write_text(text.replace(guard, "{"))
        if mutant is None:
            policy = pkg / "policy/policy.odin"
            text = policy.read_text()
            require(text.count("return flushed") == 1, "native flush acknowledgement anchor")
            policy.write_text(text.replace("return flushed", "return true"))
        defines = [] if mutant is None else [f"-define:SEARCHINDEX_MUTANT={mutant}"]
        output = run(label, ["odin", "test", pkg, *flags, check_modes.tool(), *defines,
                             f"-define:ODIN_TEST_NAMES={native_test}", f"-out:{root}/unit"],
                     expect_fail=connected, env=env)
        expected = (native_test,) if connected else ()
        require(transcripts.unit_verdict(exit_of_last(), output, 1, expected), f"wrong {label} verdict")
        if mutant is None:
            require("final parent flush acknowledgement" in output, "flush control did not acknowledge failure")
        elif connected:
            for mode in ("Literal", "Word"):
                require(f"{mode} shadow tombstone retained record=true posting=true" in output,
                        f"{mode} native removal was not observed in the reopened shadow")
            require("retained record and posting disagree" not in output, "only half the tombstone survived")


def replay_tuple_controls(run, exit_of_last, require, evidence, work):
    source = (POLICY / "policy.odin").read_text()
    install = INSTALL_HEAD

    def prepare(label, policy_source):
        scratch = evidence / ("source-" + label)
        pkg = scratch / "odin/searchindex"
        shutil.copytree(PKG / "replay", pkg / "replay")
        (pkg / "policy").mkdir()
        (scratch / "vendor").symlink_to(ROOT / "vendor", target_is_directory=True)
        (pkg / "policy/policy.odin").write_text(policy_source)
        return pkg / "replay"

    def old_replay(label, path, trace):
        replay = path / "main.odin"
        text = replay.read_text()
        anchor = OLD_REPLAY_PROJECTION
        require(text.count(anchor) == 1, "old projection anchor")
        replay.write_text(text.replace(anchor, "if after != before.binding {"))
        binary = work / f"old-replay-{label}"
        run("old-replay-build-" + label, ["odin", "build", path, "-vet", check_modes.tool(), f"-out:{binary}"])
        run("old-replay-control-" + label, [binary, trace])

    def notes_cursor(version, last=0):
        return f"Cursor{{version = {version}, image = {[1, *([0] * 30), last]}}}"

    cases = [
        ("wrong-generation", install, install.replace("generation = generation", "generation = generation + 1"),
         "publish_run", 4, "publish", "head_gen", ("1", "2")),
        ("wrong-image", install, "v := target; v.image[1][31] = 1; " + install.replace("vector = target", "vector = v"),
         "publish_run", 4, "publish", "cursor_notes", (notes_cursor(1), notes_cursor(1, 1))),
        ("wrong-principal", install, "v := target; v.principal += 1; " + install.replace("vector = target", "vector = v"),
         "publish_run", 4, "publish", "head_principal", ("1", "2")),
        ("wrong-presence", install, "v := target; v.present[1] = false; " + install.replace("vector = target", "vector = v"),
         "publish_run", 4, "publish", "head_presence", ("[true, true]", "[true, false]")),
        ("wrong-epoch", install, "v := target; v.epoch += 1; " + install.replace("vector = target", "vector = v"),
         "publish_run", 4, "publish", "head_epoch", ("1", "2")),
        ("wrong-version", install, "v := target; v.version[1] += 1; " + install.replace("vector = target", "vector = v"),
         "publish_run", 4, "publish", "cursor_notes", (notes_cursor(1), notes_cursor(2))),
        ("wrong-existence", install, install.replace("exists = true", "exists = false"),
         "publish_run", 4, "publish", "head_exists", ("true", "false")),
        ("false-ack", "return flushed", "return true",
         "uncertain_reopen_run", 9, "publish", "status", ("Uncertain", "Ok")),
        ("ignore-principal", "head.vector.principal != now.principal || ", "",
         "principal_switch_run", 7, "query", "status", ("Stale", "Ok")),
        ("ignore-coverage", "if want[i] && !head.vector.present[i] {return .Widening}",
         "if false && want[i] && !head.vector.present[i] {return .Widening}",
         "uncovered_source_run", 8, "query", "status", ("Widening", "Ok")),
        ("ignore-current-presence", "!now.present[i] || ", "",
         "missing_current_source_run", 7, "query", "status", ("Stale", "Ok")),
    ]
    old_replay("clean", prepare("old-clean", source), evidence / "publish_run.itf.json")
    for label, before, after, trace, step, action, field, values in cases:
        require(source.count(before) == (2 if before == install else 1), f"mutation anchor {label}")
        prior, anchor, end = source.rpartition(before)
        path = prepare(label, prior + after + end)
        binary = work / f"replay-{label}"
        run("replay-build-" + label, ["odin", "build", path, "-vet",
                                     check_modes.tool(), f"-out:{binary}"])
        original = evidence / f"{trace}.itf.json"
        output = run("replay-control-" + label, [binary, original], expect_fail=True)
        headers = re.findall(r"^.* step \d+ action \S+ kind \S+$", output, re.M)
        require(len(headers) == 1 and transcripts.mismatch(exit_of_last(), output, original, field,
                                                            (step, action), values),
                f"wrong {label} failure: {output}")
        require(not transcripts.MEMORY.search(output) and f"  replay: {binary} {original}" in output,
                f"incomplete or unrelated {label} failure: {output}")
        minimized = evidence / f"minimized-{label}.itf.json"
        run("shrink-" + label, [ROOT / ".raven" / "raven", "quint", "shrink",
                                original, minimized, "--runner", binary],
            env={"RAVEN_RUNNER_BIN": str(binary), "RAVEN_RUN_DIR": str(work)})
        output = run("minimized-" + label + "-fails", [binary, minimized], expect_fail=True)
        require(transcripts.mismatch(exit_of_last(), output, minimized, field, (None, action), values),
                f"minimizing changed {label} failure")
        run("minimized-" + label + "-clean", [work / "replay-clean", minimized])
        if before == install:
            # Reproduce the former head substitution on the same schema and mutant.
            old_replay(label, path, original)


@contextmanager
def held_process(host, mode, args, env, evidence):
    ready_read, ready_write = os.pipe()
    release_read, release_write = os.pipe()
    argv = [str(host), mode, str(ready_write), str(release_read), *map(str, args)]
    with ExitStack() as fds:
        ready = fds.enter_context(os.fdopen(ready_read, "rb", buffering=0))
        release = fds.enter_context(os.fdopen(release_write, "wb", buffering=0))
        child_ready = fds.enter_context(os.fdopen(ready_write, "wb", buffering=0))
        child_release = fds.enter_context(os.fdopen(release_read, "rb", buffering=0))
        with subprocess.Popen(argv, pass_fds=(ready_write, release_read), stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE, stdin=subprocess.DEVNULL, env=env) as process:
            child_ready.close()
            child_release.close()
            try:
                if not select.select([ready], [], [], 30)[0] or ready.read(1) != b"R":
                    raise RuntimeError(f"{mode} did not reach its barrier")
                yield process
            finally:
                try:
                    release.write(b"G")
                except BrokenPipeError:
                    pass
                try:
                    stdout, stderr = process.communicate(timeout=30)
                except subprocess.TimeoutExpired:
                    process.kill()
                    stdout, stderr = process.communicate()
                evidence.write_text(json.dumps({"argv": argv, "exit": process.returncode,
                    "stdout": stdout.decode(errors="replace"), "stderr": stderr.decode(errors="replace")}))
                if process.returncode != 0:
                    raise RuntimeError(f"{mode} exited {process.returncode}: {stdout!r} {stderr!r}")


def host_cases(base, noko, fixture, host, flush_cli, deleted_cli, work, evidence):
    cases = IndexCases(base, noko, fixture, work / "host-cases", evidence)
    cases.standard()
    cases.adopt_stores()
    c = cases.c
    idx = cases.idx("host")
    build = ["--index", str(idx), *cases.stores(), "--output", "json"]
    query = ["query", *build, "quartzneedle"]
    mismatch = b"noko search-index: error: the index does not match the stores or the request, rebuild or sync it\n"
    uncertain = b"noko search-index: error: publication is uncertain, run status and retry\n"
    corrupt_index = b"noko search-index: error: a store is corrupt\n"

    def record(done):
        with (evidence / "host-invocations.jsonl").open("a") as log:
            log.write(json.dumps({"argv": done.args, "exit": done.returncode, "stdout": done.stdout.decode(),
                                  "stderr": done.stderr.decode()}) + "\n")
        return done

    real_noko_run = c.noko_run
    c.noko_run = lambda *args, **kwargs: record(real_noko_run(*args, **kwargs))

    def invoke(binary, *args):
        return record(subprocess.run([str(binary), *args], stdin=subprocess.DEVNULL, capture_output=True,
                                     env=c.env, cwd=c.cwd, timeout=120))

    case = cases.check
    case(cases.index("rebuild", idx).returncode == 0, "host fixture rebuild")
    expected = sorted([cases.std_task, cases.std_note])
    case(result_keys(invoke(host, "matching", *query)) == expected, "matching authority before switch")
    refused = invoke(host, "principal", *query)
    case(refused.returncode == 1 and refused.stdout == b"" and refused.stderr == mismatch,
         "same epoch different principal refuses before ranking")
    changed = invoke(host, "switch", *query)
    case(changed.returncode == 1 and changed.stdout == b"" and changed.stderr ==
         b"noko search-index: error: a store changed while searching\n", "authority switch at release")
    case(result_keys(invoke(host, "matching", *query)) == expected, "matching authority after switch")

    narrow_idx = cases.idx("narrow")
    case(cases.noko(["search-index", "rebuild", "--index", str(narrow_idx), *c.board_args()]).returncode == 0,
         "board-only index")
    broad = cases.query(narrow_idx, "quartzneedle")
    case(broad.returncode == 1 and broad.stdout == b"" and broad.stderr == mismatch, "cannot widen board-only index")
    case(result_keys(cases.narrow_query(narrow_idx, "quartzneedle")) == [cases.std_task], "board-only key")
    missing = invoke(noko, "search-index", "query", "--index", str(idx), *c.board_args(),
                     "--knowledge", str(c.base / "missing-notes"), "--note-scope", "lib", "book", "ops", "quartzneedle")
    case(missing.returncode == 1 and missing.stdout == b"" and missing.stderr ==
         b"noko search-index: error: a store, topic or committed image is missing\n", "missing source refuses at capture")

    # A process stays in the production Locked callback while the fixture attempts the write.
    search = [*c.board_args(), "--scope", "tasks", "--output", "json", "quartzneedle"]
    spec = c.base / "locked.tsv"
    spec.write_text("task\ttopic:ops\tlockedwriter task\n")
    with held_process(host, "locked", search, c.env, evidence / "host-locked.json"):
        busy = invoke(fixture, str(c.board), str(c.know), str(spec))
        case(busy.returncode == 1 and busy.stdout == b"Busy\n" and not busy.stderr, "in-flight writer precommit busy")
    locked = json.loads((evidence / "host-locked.json").read_text())
    case([r["doc_key"] for r in json.loads(locked["stdout"])["results"]] == [cases.std_task],
         "barrier-held read returned the exact old task")
    written = cases.edit(["task\ttopic:ops\tlockedwriter task"])
    case(len(written) == 1, "writer retry after read release")
    if len(written) != 1:
        raise RuntimeError("barrier fixture did not report one committed task")
    written_key = f"item:{written[0]:020d}"

    prior = (idx / "head").read_bytes()
    with held_process(host, "pin", (idx, cases.std_task), c.env, evidence / "host-pin-second.json"):
        with held_process(host, "pin", (idx, cases.std_task), c.env, evidence / "host-pin-first.json"):
            done = invoke(flush_cli, "search-index", "sync", *build)
            case(done.returncode == 1 and done.stdout == b"" and done.stderr == uncertain,
                 "final flush reports uncertainty without output")
            new_query = cases.query(idx, "lockedwriter")
            case(result_keys(new_query) == [written_key], "installed generation query")
            installed = (idx / "head").read_bytes()
            status = cases.index("status", idx, "--output", "json")
            case(status.returncode == 0 and json.loads(status.stdout)["generation"] == 2
                 and json.loads(status.stdout)["fresh"], "flush fault installed generation 2")
            retry = cases.index("sync", idx, "--output", "json")
            case(retry.returncode == 0 and json.loads(retry.stdout)["unchanged"]
                 and (idx / "head").read_bytes() == installed, "retry observes exact installed head")
            (idx / "head").write_bytes(prior)
            status = cases.index("status", idx, "--output", "json")
            case(status.returncode == 0 and json.loads(status.stdout)["generation"] == 1,
                 "intact prior head wins over higher orphan")
            (idx / "head").write_bytes(b"corrupt")
            corrupt = cases.query(idx, "quartzneedle")
            case(corrupt.returncode == 1 and corrupt.stdout == b"" and corrupt.stderr == corrupt_index,
                 "corrupt recovery candidate refused")
            (idx / "head").write_bytes(installed)
        cases.edit(["task\ttopic:ops\tthirdgeneration task"])
        case(cases.index("sync", idx).returncode == 0 and (idx / "gen-1").is_dir(), "second pin keeps first generation")
    cases.edit(["task\ttopic:ops\tfourthgeneration task"])
    case(cases.index("sync", idx).returncode == 0 and not (idx / "gen-1").exists(), "released generation swept")

    crash_idx = cases.idx("crash")
    crashed = invoke(host, "crash", "rebuild", "--index", str(crash_idx), *cases.stores())
    case(crashed.returncode == 1 and crashed.stdout == b"" and crashed.stderr == uncertain, "crash boundary after rename")
    case(result_keys(cases.query(crash_idx, "quartzneedle")) == expected, "reopen after rename crash")
    prior = (idx / "head").read_bytes()
    cases.edit(["delete\t1\t1\tops"])
    if deleted_cli is not None:
        kept = invoke(deleted_cli, "search-index", "sync", *build)
        case(kept.returncode == 1 and kept.stdout == b"" and kept.stderr == corrupt_index
             and (idx / "head").read_bytes() == prior,
             "surviving tombstone refuses sync and preserves the old head")
    stale = invoke(noko, "search-index", *query)
    case(stale.returncode == 1 and stale.stdout == b"" and stale.stderr == mismatch,
         "the current CLI refuses the stale prior head")
    clean_retry = invoke(noko, "search-index", "sync", *build)
    case(clean_retry.returncode == 0 and json.loads(clean_retry.stdout)["removed"] == 1,
         "clean retry removes the tombstone")
    for mode in ("literal", "word"):
        broad = invoke(noko, "search-index", *query, "--mode", mode)
        case(result_keys(broad) == [cases.std_task], f"{mode} surviving CLI key after tombstone")
    if cases.fails:
        raise RuntimeError("host observations failed:\n" + "\n".join(cases.fails))

    display = IndexCases(base, noko, fixture, work / "display-cases", evidence)
    client = display.c
    client.board, client.know = client.world("display")
    prefix = "é検🦉á" * 20
    needle = "q" * 150 + "尾"
    title = prefix + needle + "🦉検éá" * 50
    ids = client.apply(client.board, client.know, [f"task\ttopic:ops\t{title}"])
    display.adopt_stores()
    idx = display.idx("display")
    rebuilt = display.noko(["search-index", "rebuild", "--index", str(idx), *client.board_args()])
    (evidence / "display-rebuild.json").write_text(json.dumps(
        {"argv": rebuilt.args, "exit": rebuilt.returncode, "stderr": rebuilt.stderr.decode(),
         "stdout": rebuilt.stdout.decode()}))
    display.check(rebuilt.returncode == 0, "rebuild the board-only display fixture")
    wanted = {"results": [{"doc_key": f"item:{ids[0]:020d}", "rank": 1,
                           "snippet": prefix[-49:] + needle, "title": title[:200]}]}
    for label, done in (
            ("disposable", client.search(*client.board_args(), "--scope", "tasks", "--output", "json", needle)),
            ("indexed", display.narrow_query(idx, needle))):
        (evidence / f"display-{label}.json").write_text(json.dumps(
            {"argv": done.args, "exit": done.returncode, "stderr": done.stderr.decode(), "stdout": done.stdout.decode()},
            ensure_ascii=False))
        display.check(done.returncode == 0 and json.loads(done.stdout) == wanted,
                      f"{label} exact fitting literal window")
    if display.fails:
        raise RuntimeError("display observations failed:\n" + "\n".join(display.fails))


def build_cases(base):
    return base.Cases


def result_keys(done):
    """The document keys of one successful query as a sorted multiset, or None."""
    if done.returncode != 0:
        return None
    try:
        keys = [hit["doc_key"] for hit in json.loads(done.stdout)["results"]]
    except (ValueError, KeyError, TypeError):
        return None
    return sorted(keys) if all(isinstance(key, str) for key in keys) else None


def recall_judgement(reference, outputs):
    """(exact, missing, extra) of every output against the reference keys,
    whatever order the results are ranked in."""
    wanted = collections.Counter(reference)
    missing, extra, exact = collections.Counter(), collections.Counter(), True
    for done in outputs:
        keys = result_keys(done)
        if keys is None:
            missing |= wanted
            exact = False
            continue
        got = collections.Counter(keys)
        missing |= wanted - got
        extra |= got - wanted
        exact = exact and got == wanted
    return exact, sorted(missing.elements()), sorted(extra.elements())


def narrowing_judgement(task, note, broad, narrow):
    """The same generation serves both rows to both sources and the task alone
    to the board."""
    return result_keys(broad) == sorted([task, note]) and result_keys(narrow) == [task]


def judgement_controls(require):
    # Independently reviewed counts of the direct native tests in each package.
    reviewed_counts = {"policy": 8, "package": 8, "searchcli": 48, "retrieval": 8, "operator": 50}
    require(UNIT_TESTS == reviewed_counts,
            f"unit test counts differ from the reviewed inventory: {UNIT_TESTS} != {reviewed_counts}")
    summary = "Finished {} tests in 1ms. All tests were successful.\n"
    for label, count in reviewed_counts.items():
        expected = UNIT_TESTS[label]
        require(transcripts.unit_verdict(0, summary.format(count), expected),
                f"{label} refused the exact count of {count} tests")
        for variant, reported in (("N-1", count - 1), ("N+1", count + 1)):
            require(not transcripts.unit_verdict(0, summary.format(reported), expected),
                    f"{label} accepted {variant} ({reported} tests)")

    for variant, output in (
            ("stale count of 48", summary.format(48)),
            ("omitted count", "Finished tests in 1ms. All tests were successful.\n"),
            ("missing summary", "")):
        require(not transcripts.unit_verdict(0, output, UNIT_TESTS["operator"]),
                f"operator accepted a {variant}")

    def done(keys, code=0):
        body = json.dumps({"results": [{"doc_key": key} for key in keys]}).encode()
        return types.SimpleNamespace(returncode=code, stdout=body)

    right = ["item:1", "item:2", "item:3"]
    ranked = done(["item:3", "item:1", "item:2"])
    require(recall_judgement(right, [done(right), ranked]) == (True, [], []), "shuffled correct results were refused")
    replaced = done(["item:1", "item:2", "item:4"])
    require(recall_judgement(right, [replaced, replaced]) == (False, ["item:3"], ["item:4"]),
            "the same replaced key in both outputs passed")
    doubled = done(["item:1", "item:2", "item:2"])
    require(recall_judgement(right, [doubled, doubled]) == (False, ["item:3"], ["item:2"]),
            "a duplicate at unchanged length passed")
    require(not recall_judgement(right, [done(right), done(right, 1)])[0], "a failed exit passed")
    require(not recall_judgement([], [types.SimpleNamespace(returncode=0, stdout=b"no json")])[0], "invalid JSON passed")

    broad = done(["note:1", "item:1"])
    require(narrowing_judgement("item:1", "note:1", broad, done(["item:1"])), "a narrowed read was refused")
    for what, narrow in (("exit 1", done([], 1)), ("empty success", done([])), ("the broad result", broad)):
        require(not narrowing_judgement("item:1", "note:1", broad, narrow), "narrow query returning " + what + " passed")


def stray_write_control(base, binary, fixture, path, evidence, require):
    """A write beside the stores during one sync is reported for that action alone,
    although later fixture edits move the expected state past it."""
    cases = IndexCases(base, binary, fixture, path, evidence)
    real = cases.c.noko_run
    written = []

    def tampering(args, **kw):
        done = real(args, **kw)
        if args[:2] == ["search-index", "sync"] and not written:
            written.append(cases.c.board.parent / "stray")
            written[0].write_bytes(b"not a fixture edit")
        return done

    cases.c.noko_run = tampering
    cases.standard()
    cases.adopt_stores()
    idx = cases.idx("main")
    cases.rebuild_query_equal(idx)
    cases.sync_cycle(idx)
    require(written and cases.fails == ["search-index sync changed the stores"],
            f"stray write control: {cases.fails}")


class IndexCases:
    """Wraps the shared store fixture helpers with the search-index commands."""

    def __init__(self, base, noko, fixture, path, evidence):
        self.base = base
        self.c = base.Cases(noko, fixture, path, evidence)
        self.fails = self.c.fails
        self.metrics = self.c.metrics
        self.metrics.update({"recall": None, "query_ms": [], "index_bytes": None})

    def check(self, cond, what):
        self.c.check(cond, what)

    def idx(self, name):
        path = self.c.base / ("idx-" + name)
        path.mkdir(mode=0o700, exist_ok=True)
        os.chmod(path, 0o700)
        return path

    def stores(self):
        return [*self.c.board_args(), *self.c.know_args()]

    def standard(self):
        """The shared two-document store, keeping the ids the fixture reported."""
        apply, reported = self.c.apply, []

        def recording(*args):
            reported.extend(apply(*args))
            return reported

        self.c.apply = recording
        try:
            self.c.standard()
        finally:
            del self.c.apply
        # The note is the fixture's note 1; the task id is the board's choice.
        self.check(len(reported) == 2 and reported[0] > 0, f"standard fixture ids {reported}")
        self.std_task = f"item:{reported[0]:020d}" if reported else ""
        self.std_note = f"note:{1:020d}"

    def adopt_stores(self):
        """The stores as the fixture left them. Only a fixture edit moves this."""
        self.expected = self.base.tree(self.c.board.parent)

    def unchanged(self, what):
        current = self.base.tree(self.c.board.parent)
        self.check(current == self.expected, what)
        # One change is reported once, against the action that made it.
        self.expected = current

    def noko(self, args):
        """One search-index invocation, with the active stores checked around it."""
        what = " ".join(args[:2])
        self.unchanged(f"the stores changed before {what}")
        done = self.c.noko_run(args)
        self.unchanged(f"{what} changed the stores")
        return done

    def edit(self, lines):
        """A fixture edit, returning the ids it reported. A failed one leaves
        the expected state as it was."""
        self.unchanged("the stores changed before a fixture edit")
        failed = len(self.fails)
        ids = self.c.apply(self.c.board, self.c.know, lines)
        if len(self.fails) == failed:
            self.adopt_stores()
        return ids

    def index(self, action, idx, *extra, stores=True):
        args = ["search-index", action, "--index", str(idx)]
        if stores:
            args += self.stores()
        return self.noko([*args, *extra])

    def query(self, idx, *words, output="json"):
        start = time.monotonic()
        done = self.index("query", idx, "--output", output, *words)
        self.metrics["query_ms"].append((time.monotonic() - start) * 1000)
        return done

    def keys_of(self, done):
        try:
            return sorted(h["doc_key"] for h in json.loads(done.stdout)["results"])
        except (ValueError, KeyError):
            return None

    def disposable(self, *words):
        done = self.c.search(*self.stores(), "--output", "json", *words)
        return self.keys_of(done)

    def run_all(self):
        c = self.c
        self.standard()
        self.adopt_stores()
        idx = self.idx("main")
        self.help_and_grammar()
        self.status_before_build(idx)
        self.rebuild_query_equal(idx)
        self.sync_cycle(idx)
        self.refusals(idx)
        self.corruption(idx)
        original = self.expected
        self.differential()
        self.check(self.base.tree(c.base / "std") == original, "index actions changed the original stores")
        self.check(os.listdir(c.cwd) == [] and os.listdir(c.home) == [], "search-index wrote into cwd or HOME")
        c.finish_metrics() if hasattr(c, "finish_metrics") else None

    def help_and_grammar(self):
        done = self.noko(["search-index", "--help"])
        self.check(done.returncode == 0 and b"search-index" in done.stdout, "search-index help")
        done = self.noko(["search-index"])
        self.check(done.returncode == 2 and done.stdout == b"", "missing action is a usage error")
        done = self.noko(["search-index", "rebuild"])
        self.check(done.returncode == 2 and done.stdout == b"", "missing --index is a usage error")
        done = self.c.noko_run(["search", "--index", str(self.idx("g")), "quartzneedle"])
        self.check(done.returncode == 2 and done.stdout == b"", "plain search must reject --index")
        done = self.index("rebuild", self.idx("g"), "quartzneedle")
        self.check(done.returncode == 2 and done.stdout == b"", "rebuild must reject query words")

    def status_before_build(self, idx):
        done = self.index("status", idx)
        self.check(done.returncode == 1 and done.stdout == b"", "status of an empty index fails with no output")
        done = self.query(idx, "quartzneedle")
        self.check(done.returncode == 1 and done.stdout == b"", "query of an empty index never falls back")

    def rebuild_query_equal(self, idx):
        done = self.index("rebuild", idx, "--output", "json")
        self.check(done.returncode == 0, f"rebuild: {done.returncode} {done.stderr!r}")
        try:
            report = json.loads(done.stdout)
        except ValueError:
            report = {}
        self.check(report.get("generation") == 1 and report.get("docs", 0) >= 2, f"rebuild report {report}")
        self.check(report.get("unchanged") is False, "first rebuild is not unchanged")
        for words in (["quartzneedle"], ["日本"], ["日本語の検索"], ["note"]):
            got = self.keys_of(self.query(idx, *words))
            want = self.disposable(*words)
            self.check(got is not None and got == want, f"query {words} differs from disposable search: {got} {want}")
        status = self.index("status", idx, "--output", "json")
        try:
            info = json.loads(status.stdout)
        except ValueError:
            info = {}
        self.check(status.returncode == 0 and info.get("fresh") is True, f"status after rebuild {status.stdout[:200]!r}")
        total = sum(f.stat().st_size for f in idx.rglob("*") if f.is_file())
        self.metrics["index_bytes"] = total
        raw = status.stdout + done.stdout
        self.check(b"quartzneedle" not in raw and str(idx).encode() not in raw, "reports leak data or paths")

    def sync_cycle(self, idx):
        c = self.c
        done = self.index("sync", idx, "--output", "json")
        self.check(done.returncode == 0 and json.loads(done.stdout).get("unchanged") is True,
                   f"sync of a fresh index is an idempotent no-op: {done.stdout[:200]!r}")
        self.edit(["task\ttopic:ops\tpurpleharbor task"])
        stale = self.query(idx, "purpleharbor")
        self.check(stale.returncode == 1 and stale.stdout == b"", "query against stale index refuses with no output")
        done = self.index("sync", idx, "--output", "json")
        self.check(done.returncode == 0 and json.loads(done.stdout).get("generation") == 2, "sync publishes generation 2")
        got = self.keys_of(self.query(idx, "purpleharbor"))
        self.check(got == self.disposable("purpleharbor") and got, "synced query sees the new task")
        # One generation holds both sources: a board-only read narrows it.
        broad = self.query(idx, "quartzneedle")
        narrow = self.narrow_query(idx, "quartzneedle")
        self.check(narrowing_judgement(self.std_task, self.std_note, broad, narrow),
                   f"scope narrowing: {broad.stdout[:300]!r} then {narrow.returncode} {narrow.stdout[:300]!r}")
        self.check(result_keys(narrow) == self.disposable_board("quartzneedle"), "narrow query differs from a board search")
        for mode in ("literal", "word"):
            self.check(result_keys(self.query(idx, "--mode", mode, "note")) == [self.std_note],
                       f"{mode} deleted-only term initially identifies the note")
        self.edit(["delete\t1\t1\tops"])
        stale = self.query(idx, "日本語")
        self.check(stale.returncode == 1 and stale.stdout == b"", "deleted note leaves the index stale")
        done = self.index("sync", idx, "--output", "json")
        self.check(done.returncode == 0 and json.loads(done.stdout)["removed"] == 1, "sync after delete")
        for mode in ("literal", "word"):
            deleted = self.query(idx, "--mode", mode, "note")
            self.check(result_keys(deleted) == [], f"{mode} deleted-only results: {deleted.stdout!r}")
            survivor = self.query(idx, "--mode", mode, "purpleharbor")
            self.check(result_keys(survivor) == got, f"{mode} survivor identity after delete")
        self.check(result_keys(self.query(idx, "日本語")) == self.disposable("日本語") == [], "tombstoned note is gone")
        retry = self.index("sync", idx, "--output", "json")
        self.check(retry.returncode == 0 and json.loads(retry.stdout).get("unchanged") is True, "retry is idempotent")
        done = self.index("rebuild", idx, "--output", "json")
        self.check(done.returncode == 0 and json.loads(done.stdout).get("generation", 0) >= 3, "rebuild advances")

    def narrow_query(self, idx, word):
        c = self.c
        return self.noko(["search-index", "query", "--index", str(idx), "--board", str(c.board), "--board-topic", "ops",
                          "--output", "json", word])

    def refusals(self, idx):
        c = self.c
        # A narrower caller scope never sees rows of a wider build.
        done = self.narrow_query(idx, "purpleharbor")
        expected = self.disposable_board("purpleharbor")
        self.check(done.returncode == 0 and expected and result_keys(done) == expected,
                   f"narrow query returns the board rows alone: {done.returncode} {done.stdout[:200]!r}")
        other = self.idx("other-binding")
        done = self.noko(["search-index", "sync", "--index", str(other), *self.stores()])
        self.check(done.returncode == 1 and done.stdout == b"", "sync without a base refuses")
        # The index directory may never be a store directory.
        done = self.noko(["search-index", "rebuild", "--index", str(c.board), *self.stores()])
        self.check(done.returncode != 0 and done.stdout == b"", "index inside a store is refused")
        loose = self.idx("loose")
        os.chmod(loose, 0o755)
        done = self.index("rebuild", loose)
        self.check(done.returncode != 0 and done.stdout == b"", "non-private index directory refused")

    def disposable_board(self, *words):
        done = self.c.search(*self.c.board_args(), "--output", "json", *words)
        return self.keys_of(done)

    def corruption(self, idx):
        heads = idx / "head"
        if not heads.exists():
            self.check(False, "head missing after rebuild")
            return
        original = heads.read_bytes()
        heads.write_bytes(original[:-3] + b"zzz")
        done = self.index("status", idx)
        self.check(done.returncode == 1 and done.stdout == b"", "corrupt head is refused")
        done = self.query(idx, "quartzneedle")
        self.check(done.returncode == 1 and done.stdout == b"", "corrupt head never ranks")
        heads.write_bytes(original)
        gens = sorted(p for p in idx.iterdir() if p.name.startswith("gen-"))
        live = None
        for gen in gens:
            if (gen / "literal.db").exists():
                live = gen / "literal.db"
        if live is not None:
            data = live.read_bytes()
            live.write_bytes(data[:-1] + bytes([data[-1] ^ 1]))
            done = self.query(idx, "quartzneedle")
            self.check(done.returncode == 1 and done.stdout == b"", "flipped database byte is refused")
            live.write_bytes(data)
        self.check(self.query(idx, "quartzneedle").returncode == 0, "restored index serves again")

    def differential(self):
        """Independent corpus: brute-force substring reference against the persistent index."""
        c = self.c
        c.board, c.know = c.world("diff")
        self.adopt_stores()
        # Both granted stores must be initialized. Leave the knowledge source
        # empty of live notes so the reference corpus stays the authored tasks.
        self.edit(["note\t1\tops\t-\tinitial note", "delete\t1\t1\tops"])
        lines, texts = [], []
        words = ["alpha", "beta", "gammaray", "日本語", "検索", "éclair", "naïve", "zeta"]
        for i in range(1, 13):
            text = " ".join(words[(i * 3 + j) % len(words)] for j in range(3)) + f" token{i}"
            lines.append("task\ttopic:ops\t" + text)
            texts.append(text)
        # Combining marks: decomposed and precomposed forms are distinct literal text.
        for extra in ("café combiningmark", "café precomposedmark", "ka゙na combiningkana"):
            lines.append("task\ttopic:ops\t" + extra)
            texts.append(extra)
        ids = self.edit(lines)
        self.check(len(ids) == len(lines) and len(set(ids)) == len(ids) and min(ids, default=0) > 0,
                   f"fixture task ids {ids}")
        docs = {f"item:{task:020d}": text for task, text in zip(ids, texts)}
        idx = self.idx("diff")
        done = self.index("rebuild", idx)
        self.check(done.returncode == 0, f"differential rebuild: {done.returncode} {done.stderr!r}")
        hits = total = 0
        for word in ("alpha", "gammaray", "日本", "検索", "token7", "zeta", "naïve",
                     "café", "café", "ka゙", "combiningmark"):
            reference = sorted(key for key, text in docs.items() if word in text)
            indexed = self.query(idx, word)
            scanned = self.c.search(*self.stores(), "--output", "json", word)
            exact, missing, extra = recall_judgement(reference, [indexed, scanned])
            total += 1
            hits += 1 if exact else 0
            self.check(exact, f"differential {word}: missing {missing} extra {extra}")
        self.metrics["recall"] = hits / total if total else None
        self.check(hits == total, f"recall {hits}/{total} against the brute-force reference")
        if self.metrics["query_ms"]:
            ordered = sorted(self.metrics["query_ms"])
            self.metrics["query_p95_ms"] = ordered[min(len(ordered) - 1, int(len(ordered) * 0.95))]


if __name__ == "__main__":
    main()
