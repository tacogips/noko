"""Gate for the local note operator (`noko knowledge`, odin/knowledgecli).

Package boundaries and the absence of any wider authority, Lean admission
proofs, unit tests in checked and speed modes with fatal bad memory and an
allocation-failure sweep, seeded defects that must fail named tests, the
separate API consumer on real files in debug and speed builds, wrong-type
compile failures, the Quint model with named witnesses and fixed-seed traces,
independent replay against the compiled operator with per-mutant witness
mismatches (clean baseline first, minimized replay, restored baseline last)
and real `noko knowledge` child processes against debug and speed builds of
the composed executable.

Run through `.raven/raven builds run` so RAVEN_RUN_DIR is a private scratch
directory. Evidence and complete logs stay under .raven; nothing is deleted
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
PKG = ROOT / "odin/knowledgecli"
TESTS = ROOT / "tests/knowledgecli"
SEEDS = 20
STEPS = 30
CONTROLS = {
    # mutant: (unit test that must fail, replay field that must differ)
    "consent_skip": ("consent_mismatch_refuses_each_field", "status"),
    "stale_version_skip": ("stale_and_hidden_state_refuses", "read"),
    "stale_revision_skip": ("stale_and_hidden_state_refuses", "read"),
    "peer_visible_skip": ("link_checks_peer_visibility_before_revision", "status"),
}
# Words that would give the operator authority it must not have.
FORBIDDEN_SOURCE = [
    "System_Grant", "apply_ingest", "ingest", "indexing = true", "changes_since", "tombstone_of", "store.tombstone",
    "Chat_Log", "Provenance.AI", "Actor.AI", "core:os", "core:c/libc", "core:net", "getenv", "sqlite",
    "execvp", "fork(", "popen", "posix_spawn", "system(", "/tmp", "/Users", "/Volumes",
]


SOURCE_WITNESSES = (
    "topicless_source_run", "east_source_run", "stale_rotation_source_run",
    "revoke_read_source_run", "isolated_read_source_run", "lost_reply_source_run",
)
SOURCE_CONTROLS = {
    "source_generation_skip": (
        "source_requested_generation_is_checked", "expected source-stale in",
        "stale_rotation_source_run", "field status: expected source-stale actual ok",
    ),
    "source_topic_skip": (
        "source_east_selection_has_exact_ids", "wrong IDs:",
        "east_source_run", "field ids: expected [8] actual [7]",
    ),
}


def main():
    faults = fault_controls.wanted("verify:knowledge-operator", fault_controls.defines(
        "KNOWLEDGECLI_MUTANT", [*CONTROLS, *SOURCE_CONTROLS], PKG))
    os.chdir(ROOT)
    scratch_root = os.environ.get("RAVEN_RUN_DIR")
    if not scratch_root:
        sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
    scratch_root = os.path.realpath(scratch_root)
    (ROOT / ".raven").mkdir(exist_ok=True)
    evidence = Path(tempfile.mkdtemp(prefix="knowledgecli-check.", dir=ROOT / ".raven"))
    work = Path(tempfile.mkdtemp(prefix="knowledgecli-bin.", dir=scratch_root))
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
        (evidence / "summary.json").write_text(json.dumps(summary, indent=2))
        print(name, "exit", result.returncode, "(expected failure)" if expect_fail else "", flush=True)
        if not ok:
            raise RuntimeError(name + " failed:\n" + text[-2000:])
        return text

    def require(ok, detail):
        if not ok:
            raise ValueError(detail)

    # Package boundaries, including everything reachable transitively.
    deps = ROOT / ".agents/skills/odin-package-design/scripts/deps.py"
    shared = ["--forbid", "odin/adapter", "--forbid", "vendor/miko", "--forbid", "odin/cmd", "--forbid", "odin/aicli",
              "--forbid", "odin/flowapi", "--forbid", "odin/runhost", "--forbid", "odin/runstore", "--forbid", "odin/runstate",
              "--forbid", "odin/tui", "--forbid", "odin/planhost", "--forbid", "odin/workboard", "--forbid", "odin/operator",
              "--forbid", "vendor/raven"]
    run("deps-package", [sys.executable, "-B", deps, PKG, "--require", ROOT / "odin/knowledge",
                         "--require", ROOT / "odin/knowledge/store", *shared])
    run("deps-consumer", [sys.executable, "-B", deps, TESTS / "consumer", "--require", PKG, *shared])
    run("deps-replay", [sys.executable, "-B", deps, PKG / "replay", "--require", PKG,
                        "--require", "vendor/raven/quint-odin", "--forbid", "odin/workboard"])
    # No wider authority is reachable from the operator sources.
    for source in sorted(PKG.glob("*.odin")):
        if source.name.endswith("_test.odin"):
            continue
        text = source.read_text()
        for word in FORBIDDEN_SOURCE:
            require(word not in text, f"{source.name} mentions {word}")
        require(re.search(r"^\s*foreign\s+import\s+(?!kc_libc)", text, re.M) is None, f"{source.name} imports foreign code")
    grants = [line for source in sorted(PKG.glob("*.odin")) if not source.name.endswith("_test.odin")
              for line in source.read_text().splitlines() if "kn.Grant{" in line]
    require(len(grants) == 1 and "actor = .User" in grants[0] and "indexing = false" in grants[0] and "ops = ops" in grants[0],
            "exactly one User grant with caller-chosen minimal operations and no indexing")

    # Lean admission proofs: no holes and no new axioms.
    lean = PKG / "proofs/Admission.lean"
    code = "\n".join(line for line in lean.read_text().splitlines() if not line.lstrip().startswith("--"))
    for banned in ("sorry", "admit_", "axiom", "native_decide", "unsafe", "implemented_by"):
        require(re.search(r"\b" + banned + r"\b", code) is None, "proof uses " + banned)
    run("lean", [ROOT / ".raven/raven", "lean", "prove", lean])

    # Unit tests of the operator: checked and speed modes, bad memory fatal.
    unit_tmp = private("unit-tmp")
    for mode in check_modes.select(("none", "speed")):
        run("unit-" + mode, ["odin", "test", PKG, "-vet", f"-o:{mode}", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
                             "-define:ODIN_TEST_THREADS=1", f"-out:{work}/unit-{mode}"],
            env={"TMPDIR": str(unit_tmp)})
    # Seeded defects make exactly the named unit test fail.
    for mutant, (test, _) in CONTROLS.items() if faults else ():
        text = run("unit-control-" + mutant,
                   ["odin", "test", PKG, "-vet", "-o:none", f"-define:KNOWLEDGECLI_MUTANT={mutant}",
                    "-define:ODIN_TEST_THREADS=1", f"-out:{work}/unit-{mutant}"],
                   env={"TMPDIR": str(unit_tmp)}, expect_fail=True)
        require(test in text, f"control {mutant} did not fail {test}")

    # Separate API consumer on real files, debug and speed builds.
    for mode, extra in check_modes.select((("none", ["-debug"]), ("speed", []))):
        binary = work / f"consumer-{mode}"
        run("consumer-build-" + mode, ["odin", "build", TESTS / "consumer", "-vet", "-vet-packages:main,knowledgecli",
                                       f"-o:{mode}", *extra, f"-out:{binary}"])
        scratch = private("consumer-scratch-" + mode)
        out = run("consumer-run-" + mode, [binary, scratch])
        require("knowledgecli consumer ok" in out, "consumer did not finish")
    # Wrong types do not compile; the typed companion does.
    for name, (have, want) in {"raw_integer_as_note_id": ("u64", "Note_ID"), "string_as_digest": ("string", "Content_ID")}.items():
        text = run("negative-" + name, ["odin", "check", TESTS / "negative" / (name + ".odin"), "-file", "-vet"], expect_fail=True)
        require(have in text and want in text, f"{name} failed for the wrong reason")
    run("negative-typed-ok", ["odin", "check", TESTS / "negative/typed_ok.odin", "-file", "-vet"])

    # Quint: model check, named witnesses, fixed-seed traces.
    model = PKG / "model.qnt"
    run("quint-check", [ROOT / ".raven/raven", "quint", "check", model])
    witnesses = run("quint-witnesses", ["quint", "test", model, "--backend", "rust", "--match", "_run$",
                                         "--out-itf", str(evidence / "{test}.itf.json")])
    require("passing" in witnesses and "failing" not in witnesses, "witness runs did not all pass")
    traces = sorted(evidence.glob("*_run*.itf.json")) or sorted(evidence.glob("*.itf.json"))
    require(len(traces) >= 9, "expected a trace per named witness")
    for seed in range(1, SEEDS + 1):
        target = evidence / f"seed-{seed}.itf.json"
        run(f"quint-seed-{seed}", ["quint", "run", model, "--backend", "rust", "--invariant", "safe",
                                    "--max-steps", str(STEPS), "--max-samples", "1", "--seed", str(seed),
                                    "--out-itf", str(target)])
        traces.append(target)

    # Replay against the compiled operator; clean first, then each control.
    clean = work / "replay-clean"
    env = {"RAVEN_RUN_DIR": str(private("replay-scratch"))}
    run("replay-build-clean", ["odin", "build", PKG / "replay", "-vet", check_modes.tool(), f"-out:{clean}"])
    run("replay-clean", [clean, *traces], env=env)
    for mutant, (_, field) in CONTROLS.items() if faults else ():
        binary = work / ("replay-" + mutant)
        run("replay-build-" + mutant, ["odin", "build", PKG / "replay", "-vet", check_modes.tool(),
                                         f"-define:KNOWLEDGECLI_MUTANT={mutant}", f"-out:{binary}"])
        failing = None
        for trace in traces:
            log = evidence / f"control-{mutant}-{trace.stem}.log"
            with log.open("x") as output:
                result = subprocess.run([str(binary), str(trace)], stdout=output, stderr=subprocess.STDOUT,
                                        env=dict(os.environ, **env), timeout=900)
            if result.returncode != 0 and field in log.read_text(errors="replace"):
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
    if faults:
        run("replay-clean-final", [clean, *traces], env=env)
    summary["coverage"] = {"witnesses": len(traces) - SEEDS, "seeds": SEEDS, "steps_per_seed": STEPS}

    source_clean = source_checks(run, require, private, evidence, deps, shared, faults)
    summary["source_coverage"] = {"witnesses": list(SOURCE_WITNESSES), "seeds": SEEDS, "steps_per_seed": STEPS}

    # Real CLI children against debug and speed builds of the composed executable.
    packages = "main,aicli,pdfcli,flowgraph,flowapi,flowrun,operator,knowledgecli"
    for mode, extra in check_modes.select((("none", ["-debug"]), ("speed", []))):
        binary = work / f"noko-{mode}"
        run("noko-build-" + mode, ["python", "-IB", str(ROOT / "scripts/noko_artifact.py"), "build", "--", "odin", "build", ROOT / "odin/cmd/noko", "-vet", f"-vet-packages:{packages}",
                                    f"-o:{mode}", *extra, f"-out:{binary}"])
        cli_scratch = private("cli-" + mode)
        out = run("cli-" + mode, [sys.executable, "-B", TESTS / "cli_check.py", binary, cli_scratch, source_clean])
        require("knowledge CLI checks ok" in out, "CLI checks did not finish")

    (evidence / "summary.json").write_text(json.dumps(summary, indent=2))
    print("knowledge operator check passed", (evidence / "summary.json").relative_to(ROOT))


def source_checks(run, require, private, evidence, deps, shared, faults):
    replay = TESTS / "source_replay"
    define = "-define:KNOWLEDGECLI_SOURCE_REPLAY=true"
    replay_exclusions = shared[:-2]  # The replay alone imports the existing Raven ITF reader.
    run("deps-source-replay", [sys.executable, "-B", deps, replay, "--define", define.split(":", 1)[1],
                               "--require", PKG, "--require", "vendor/raven/quint-odin", *replay_exclusions])

    tests = [f"knowledgecli.{test}" for test in (
        "source_parser_and_exact_consent", "source_transition_limits_and_tombstones",
        "source_codec_rejects_corrupt_and_noncanonical_images", "source_requested_generation_is_checked",
        "source_east_selection_has_exact_ids", "source_disclosure_rechecks_after_real_mutations",
        "source_publication_cuts_reconcile_distinct_whole_images", "source_unsafe_leaves_and_replacement_fail_closed",
        "source_abandoned_stage_is_never_promoted", "source_operations_fail_each_allocation",
    )]
    unit = ["odin", "test", PKG, "-vet", "-vet-nil-deref", "-vet-uninitialized", "-vet-atomic-access",
            check_modes.tool(), "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", "-define:ODIN_TEST_THREADS=1"]
    for sanitizer in ("address", "thread"):
        scratch = str(private("source-" + sanitizer))
        env = dict(TMPDIR=scratch, TMP=scratch, TEMP=scratch,
                   ASAN_OPTIONS="detect_stack_use_after_return=1")
        shim = ["-define:KNOWLEDGECLI_SOURCE_ASAN_SHIM=true"] if sanitizer == "address" else []
        run("source-" + sanitizer, [*unit, "-debug", f"-sanitize:{sanitizer}",
                                    *shim,
                                    "-define:ODIN_TEST_NAMES=" + ",".join(tests),
                                    f"-out:{evidence}/source-{sanitizer}"], env=env)

    model = PKG / "sources.qnt"
    run("source-quint-check", [ROOT / ".raven/raven", "quint", "check", model])
    text = run("source-quint-witnesses", ["quint", "test", model, "--backend", "rust",
                                        "--match", "_source_run$", "--out-itf", str(evidence / "{test}.itf.json")])
    require("failing" not in text and all(f"{w} passed" in text for w in SOURCE_WITNESSES),
            "source model did not reach all named witnesses")
    witnesses = {w: evidence / f"{w}.itf.json" for w in SOURCE_WITNESSES}
    traces = list(witnesses.values())
    for seed in range(1, SEEDS + 1):
        target = evidence / f"source-seed-{seed}.itf.json"
        run(f"source-quint-seed-{seed}", ["quint", "run", model, "--backend", "rust", "--invariant", "safe",
                                        "--max-steps", str(STEPS), "--max-samples", "1", "--seed", str(seed),
                                        "--out-itf", str(target)])
        require(len(json.loads(target.read_text())["states"]) >= STEPS,
                f"source seed {seed} did not complete {STEPS} steps")
        traces.append(target)
    build = ["odin", "build", replay, "-vet", check_modes.tool(), define]
    scratch = str(private("source-replay"))
    env = dict(RAVEN_RUN_DIR=scratch, TMPDIR=scratch, TMP=scratch, TEMP=scratch)
    clean = evidence / "source-replay-clean"
    run("source-replay-build", [*build, f"-out:{clean}"])
    run("source-replay-clean", [clean, *traces], env=env)
    for mutant, (test, assertion, witness, difference) in SOURCE_CONTROLS.items() if faults else ():
        switch = f"-define:KNOWLEDGECLI_MUTANT={mutant}"
        unit_text = run(f"unit-control-{mutant}", [*unit, switch, f"-define:ODIN_TEST_NAMES=knowledgecli.{test}",
                        f"-out:{evidence}/unit-{mutant}"], env=env, expect_fail=True)
        selected_failure = re.search(rf"^ - knowledgecli\.{re.escape(test)}\s", unit_text, re.M)
        single_test_failed = re.search(r"^Finished 1 test in [^\n]+\. The test failed\.$", unit_text, re.M)
        require(selected_failure and single_test_failed and assertion in unit_text,
                f"{mutant} did not fail the selected unit assertion")
        binary = evidence / f"replay-{mutant}"
        run(f"replay-build-{mutant}", [*build, switch, f"-out:{binary}"])
        observed = run(f"replay-control-{mutant}", [binary, witnesses[witness]], env=env, expect_fail=True)
        require(difference in observed and "kind STATE_MISMATCH" in observed, f"{mutant} failed for the wrong reason")
        minimized = evidence / f"minimized-{mutant}.itf.json"
        run(f"shrink-{mutant}", [ROOT / ".raven" / "raven", "quint", "shrink",
                                 witnesses[witness], minimized, "--runner", binary], env=dict(env, RAVEN_RUNNER_BIN=str(binary)))
        regression = TESTS / "regressions" / f"{mutant}.itf.json"
        for case, trace in (("minimized", minimized), ("regression", regression)):
            observed = run(f"{case}-{mutant}-fails", [binary, trace], env=env, expect_fail=True)
            require(difference in observed and "kind STATE_MISMATCH" in observed, f"{case} {mutant} changed the divergence")
            run(f"{case}-{mutant}-clean", [clean, trace], env=env)
    regressions = [TESTS / "regressions" / f"{name}.itf.json"
                   for name in ("source_generation_skip", "source_topic_skip")]
    if faults:
        run("source-replay-clean-final", [clean, *traces, *regressions], env=env)
    else:
        run("source-replay-regressions", [clean, *regressions], env=env)
    return clean


def git(*args):
    return subprocess.run(["git", *args], capture_output=True, text=True, cwd=ROOT).stdout.strip()


if __name__ == "__main__":
    try:
        main()
    except (RuntimeError, ValueError) as error:
        print(error, file=sys.stderr)
        sys.exit(1)
