"""Gate for the local topic command (odin/topiccli): package and import boundaries,
the Lean decision theorem, unit tests in checked and speed modes with fatal bad
memory, seeded decision defects that must fail named tests, wrong-type and
private-helper compile failures, the independent Quint model with named
witnesses and fixed-seed traces, replay of every trace through the production
parser and dispatcher against real private stores with targeted mutants (clean
baseline first, minimized replay, restored baseline last), and real `noko topic`
child processes against debug and -o:speed builds of the composed executable
with two independent stores. Run through `raven builds run` so RAVEN_RUN_DIR is
a private scratch directory. Evidence and complete logs stay under .raven.
Nothing is deleted here, the owner of the run reclaims scratch.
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
PKG = ROOT / "odin/topiccli"
TESTS = ROOT / "tests/topiccli"
PERMISSIONS = ROOT / "tests/topic_permissions"
SEEDS = 20
STEPS = 30
WITNESSES = ["wrong_consent_run", "crossed_cursor_run", "activity_pages_run", "stale_edit_run", "competing_order_run",
             "pause_before_admit_run", "admit_before_pause_run", "exact_resume_run", "snooze_bounds_run", "bot_run",
             "lifecycle_run", "duplicate_request_run", "settings_run", "stale_settings_run",
             "archived_settings_run", "settings_before_admit_run", "admit_before_settings_run"]
CONTROLS = {
    # mutant: (unit tests that must fail, replay comparison label that must differ)
    "skip_consent": (["consent_must_match_exactly", "reads_refuse_consent_and_writes_need_all_of_it"], "status"),
    "cursor_scope": (["cursor_must_name_the_same_bot_and_topic"], "status"),
    # Only a real store exposes a substituted revision, so replay is the detector.
    "drop_expected": ([], "status"),
    "collapse_local_only": (["settings_keep_order_and_distinguish_the_three_node_states"], "cur.pol"),
    # The revision fence of the domain, compiled into the same replay.
    "stale_bypass": ([], "status"),
}
# Controls whose seeded defect is configured outside odin/topiccli.
CONTROL_DEFINES = {"stale_bypass": "TOPICS_MUTANT"}
SHARED_FORBID = ["odin/adapter", "vendor/miko", "odin/cmd", "odin/aicli", "odin/connectors", "odin/flowapi", "odin/flowrun",
                 "odin/runhost", "odin/runstore", "odin/runstate", "odin/planhost", "odin/tui", "odin/operator",
                 "odin/localconfig", "odin/workboard/store", "odin/workcli", "odin/memory", "odin/memorycli",
                 "odin/knowledgecli", "vendor/raven"]


PERMISSION_MUTANTS = (("permission_scope", "scope_regression_run", "code"),
                      ("permission_repeat", "projection_regression_run", "latest"))


def main():
    faults = fault_controls.wanted("verify:topic-control", [
        *fault_controls.defines("TOPICCLI_MUTANT", (name for name in CONTROLS if name not in CONTROL_DEFINES), PKG),
        *fault_controls.defines("TOPICS_MUTANT", [*CONTROL_DEFINES, *(row[0] for row in PERMISSION_MUTANTS)],
                                "odin/topics"),
    ])
    os.chdir(ROOT)
    scratch_root = os.environ.get("RAVEN_RUN_DIR")
    if not scratch_root:
        sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
    scratch_root = os.path.realpath(scratch_root)
    raven = ROOT / ".raven/raven"
    archive = ROOT / "vendor/hako/lib/libhako_sqlite.a"
    for prerequisite in (raven, archive):
        if not prerequisite.exists():
            sys.exit(f"missing prerequisite {prerequisite.relative_to(ROOT)}, run its mise task first")
    (ROOT / ".raven").mkdir(exist_ok=True)
    evidence = Path(tempfile.mkdtemp(prefix="topiccli-check.", dir=ROOT / ".raven"))
    work = Path(tempfile.mkdtemp(prefix="topiccli-bin.", dir=scratch_root))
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

    # Package boundaries, including everything reachable transitively.
    deps = ROOT / ".agents/skills/odin-package-design/scripts/deps.py"

    def forbids(*extra):
        out = []
        for path in (*SHARED_FORBID, *extra):
            out += ["--forbid", path]
        return out

    run("deps-topiccli", [sys.executable, "-B", deps, PKG, "--require", "odin/topics/store", "--require", "odin/topics",
                          "--require", "odin/workboard", *forbids()])
    run("deps-driver", [sys.executable, "-B", deps, TESTS / "driver", "--require", PKG, "--require", "odin/topics/store",
                        *forbids()])
    run("deps-replay", [sys.executable, "-B", deps, PKG / "replay", "--require", PKG, "--require", "vendor/raven/quint-odin",
                        "--forbid", "odin/workboard/store", "--forbid", "odin/operator"])
    # The registry, the policy packages and the board stay independent of the command.
    for other in ("odin/operator", "odin/topics", "odin/topics/store", "odin/workboard", "odin/workboard/store", "odin/workcli"):
        run("deps-isolated-" + other.replace("/", "-"), [sys.executable, "-B", deps, other, "--forbid", "odin/topiccli"])
    # Source rules: the command never reads input, the environment, a board or a grant.
    for source in sorted(PKG.glob("*.odin")):
        if source.name.endswith("_test.odin"):
            continue
        text = source.read_text()
        for word in ("core:os", "core:net", "core:c/libc", "getenv", "environ", "stdin", "posix.read(", "read_entire_file",
                     "workboard/store", "odin/grant", "odin/plan", "/tmp", "/Users", "/Volumes"):
            require(word not in text, f"{source.name} mentions {word}")
        if source.name != "run_darwin.odin":
            require(re.search(r"^\s*foreign\s+(import|\w+\s*\{)", text, re.M) is None, f"{source.name} imports foreign code")
            require(re.search(r'^\s*import\s+(\w+\s+)?"(core:(os|sys|time)|vendor:|base:intrinsics)', text, re.M) is None,
                    f"{source.name} imports host facilities")
    main_source = (ROOT / "odin/cmd/noko/main.odin").read_text()
    require(len(re.findall(r'args\[1\] == "topic"', main_source)) == 1, "exactly one exact topic route")
    require("topiccli.process_main(args[2:])" in main_source, "the route calls the command")
    require(sum(1 for line in main_source.splitlines() if "topiccli" in line) == 2,
            "only the import and the one route name the command")

    # Lean decision theorem: no holes and no new axioms.
    lean = PKG / "proofs/TopicCli.lean"
    code = "\n".join(line for line in lean.read_text().splitlines() if not line.lstrip().startswith("--"))
    for banned in ("sorry", "admit", "axiom", "native_decide"):
        require(re.search(r"\b" + banned + r"\b", code) is None, "proof uses " + banned)
    for theorem in ("write_decision_is_exact", "operation_mismatch_denied", "missing_version_denied", "create_requires_zero",
                    "crossed_bot_cannot_select", "crossed_topic_cannot_select", "selection_implies_scope", "command_scope_exact",
                    "permission_projection_requires_evidence", "permission_duplicate_is_inert",
                    "permission_projection_unique", "permission_cursor_independent", "permission_replacement_is_exact"):
        require("theorem " + theorem in code, "missing theorem " + theorem)
    run("lean", [raven, "lean", "prove", lean])

    # Unit tests of the command, checked and speed modes, bad memory fatal.
    for mode in check_modes.select(("none", "speed")):
        run("unit-" + mode, ["odin", "test", PKG, "-vet", f"-o:{mode}", "-debug",
                             "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", "-define:ODIN_TEST_THREADS=1",
                             f"-out:{work}/unit-{mode}"])
    # Seeded defects make exactly the intended unit tests fail.
    for mutant, (tests, _) in CONTROLS.items() if faults else ():
        if not tests:
            continue
        text = run("unit-control-" + mutant, ["odin", "test", PKG, "-vet", "-o:none", f"-define:TOPICCLI_MUTANT={mutant}",
                                              "-define:ODIN_TEST_THREADS=1", f"-out:{work}/unit-{mutant}"], expect_fail=True)
        for test in tests:
            require(test in text, f"control {mutant} did not fail {test}")

    # Wrong identifiers and private helpers do not compile; the typed companion does.
    cases = {"request_as_bot": ("Request_ID", "MainBot_ID"), "revision_as_order": ("Revision", "Order_Version"),
             "string_as_topic": ("string", "Topic_ID"), "private_helper": ("render_page", "")}
    for name, (have, want) in cases.items():
        text = run("negative-" + name, ["odin", "check", TESTS / "negative" / (name + ".odin"), "-file", "-vet"], expect_fail=True)
        require(have in text and want in text, f"{name} failed for the wrong reason")
    run("negative-typed-ok", ["odin", "check", TESTS / "negative/typed_ok.odin", "-file", "-vet"])

    # Quint: model check and named witnesses.
    model = PKG / "model.qnt"
    run("quint-check", [raven, "quint", "check", model])
    witnesses = run("quint-witnesses", ["quint", "test", model, "--backend", "rust", "--match", "_run$",
                                         "--out-itf", str(evidence / "{test}.itf.json")])
    require("passing" in witnesses and "failing" not in witnesses, "witness runs did not all pass")
    traces = sorted(evidence.glob("*_run*.itf.json"))
    require(len(traces) >= len(WITNESSES), "expected a trace per named witness")
    for name in WITNESSES:
        require(any(t.name.startswith(name) for t in traces), f"missing witness trace {name}")
    for seed in list(range(1, SEEDS + 1)) + [5162887]:
        target = evidence / f"seed-{seed}.itf.json"
        run(f"quint-seed-{seed}", ["quint", "run", model, "--backend", "rust", "--invariant", "safe",
                                    "--max-steps", str(STEPS), "--max-samples", "1", "--seed", str(seed),
                                    "--out-itf", str(target)])
        traces.append(target)
    env = {"RAVEN_RUN_DIR": str(work)}

    # Replay through the production parser and dispatcher; clean first, then each control.
    clean = work / "replay-clean"
    run("replay-build-clean", ["odin", "build", PKG / "replay", "-vet", check_modes.tool(), f"-out:{clean}"])
    run("replay-clean", [clean, *traces], env=env)
    for mutant, (_, field) in CONTROLS.items() if faults else ():
        binary = work / ("replay-" + mutant)
        run("replay-build-" + mutant, ["odin", "build", PKG / "replay", "-vet", check_modes.tool(),
                                         f"-define:{CONTROL_DEFINES.get(mutant, 'TOPICCLI_MUTANT')}={mutant}", f"-out:{binary}"])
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
        summary.setdefault("controls", {})[mutant] = {"trace": failing.name, "minimized": str(minimized.relative_to(ROOT))}
    run("replay-clean-final", [clean, *traces], env=env)
    summary["coverage"] = {"witnesses": len(WITNESSES), "seeds": SEEDS + 1, "steps_per_seed": STEPS}

    # The A1 model compares the production transitions after every step.
    permission_model = PKG / "permission.qnt"
    permission_replay = PERMISSIONS / "replay"
    manifest = permission_replay / "raven.model.json"
    run("permission-codegen", [raven, "quint", "check-codegen", manifest])
    run("permission-typecheck", [raven, "quint", "check", permission_model])
    witnesses = run("permission-witnesses", ["quint", "test", permission_model, "--backend", "rust",
                                             "--match", "_run$", "--out-itf", evidence / "permission-{test}.itf.json"])
    require("5 passing" in witnesses, "permission witnesses did not finish")
    permission_traces = sorted(evidence.glob("permission-*_run*.itf.json"))
    require(len(permission_traces) == 5, "expected five permission witness traces")
    for seed in (1, 2, 3, 4, 5):
        trace = evidence / f"permission-seed-{seed}.itf.json"
        run(f"permission-seed-{seed}", ["quint", "run", permission_model, "--backend", "rust",
                                        "--invariant", "safe", "--max-steps", "25", "--max-samples", "1",
                                        "--seed", str(seed), "--out-itf", trace])
        permission_traces.append(trace)
    permission_clean = work / "permission-clean"
    run("permission-build-clean", ["odin", "build", permission_replay, "-vet",
                                     check_modes.tool(), f"-out:{permission_clean}"])
    run("permission-clean", [permission_clean, *permission_traces])
    for mutant, witness, field in PERMISSION_MUTANTS if faults else ():
        mutant_binary = work / mutant
        run(f"build-{mutant}", ["odin", "build", permission_replay, "-vet", check_modes.tool(),
                                f"-define:TOPICS_MUTANT={mutant}", f"-out:{mutant_binary}"])
        trace, = (path for path in permission_traces if witness in path.name)
        text = run(f"kill-{mutant}", [mutant_binary, trace], expect_fail=True)
        require(field in text, f"{mutant} failed for the wrong reason")
        minimized = evidence / f"minimized-{mutant}.itf.json"
        run(f"shrink-{mutant}", [raven, "quint", "shrink", trace, minimized, "--runner", mutant_binary])
        text = run(f"minimized-{mutant}-fails", [mutant_binary, minimized], expect_fail=True)
        require(field in text, f"minimized {mutant} failed for the wrong reason")
        run(f"minimized-{mutant}-clean", [permission_clean, minimized])
        regression = permission_replay / f"{mutant}.itf.json"
        text = run(f"regression-{mutant}-fails", [mutant_binary, regression], expect_fail=True)
        require(field in text, f"checked-in trace for {mutant} failed for the wrong reason")
        permission_traces.append(regression)
    if faults:
        run("permission-clean-final", [permission_clean, *permission_traces])
    else:
        run("permission-regressions", [permission_clean, permission_replay / "permission_scope.itf.json",
                                       permission_replay / "permission_repeat.itf.json"])

    # Real CLI children against debug and speed builds of the composed executable.
    packages = "main,aicli,pdfcli,flowgraph,flowapi,flowrun,operator,knowledgecli,memorycli,topiccli"
    for mode, extra in check_modes.select((("none", ["-debug"]), ("speed", []))):
        binary = work / f"noko-{mode}"
        run("noko-build-" + mode, ["python", "-IB", str(ROOT / "scripts/noko_artifact.py"), "build", "--", "odin", "build", ROOT / "odin/cmd/noko", "-vet", f"-vet-packages:{packages}",
                                    f"-o:{mode}", *extra, f"-out:{binary}"])
        driver = work / f"driver-{mode}"
        run("driver-build-" + mode, ["odin", "build", TESTS / "driver", "-vet", "-vet-packages:main,topiccli",
                                      f"-o:{mode}", *extra, f"-out:{driver}"])
        scratch = private("cli-" + mode)
        out = run("cli-" + mode, [sys.executable, "-B", TESTS / "cli_check.py", binary, driver, scratch, mode])
        require("topic CLI checks ok" in out, "CLI checks did not finish")
        permission_driver = work / f"permission-driver-{mode}"
        run("permission-driver-" + mode, ["odin", "build", ROOT / "odin/cmd/noko", "-vet",
                                         f"-vet-packages:{packages}", f"-o:{mode}", *extra,
                                         "-define:RUNHOST_DRIVER=true", f"-out:{permission_driver}"])
        run("permission-store-" + mode, ["odin", "test", ROOT / "odin/topics/store", "-vet", f"-o:{mode}", *extra,
                                         "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
                                         f"-out:{work}/permission-store-{mode}"])
        out = run("permission-journey-" + mode, [sys.executable, "-B", PERMISSIONS / "check.py", binary,
                                                permission_driver, private("permissions-" + mode)])
        require("topic permission checks ok" in out, "permission journey did not finish")

    (evidence / "summary.json").write_text(json.dumps(summary, indent=2))
    print("topic control check passed", (evidence / "summary.json").relative_to(ROOT))


def git(*args):
    return subprocess.run(["git", *args], capture_output=True, text=True, cwd=ROOT).stdout.strip()


if __name__ == "__main__":
    try:
        main()
    except (RuntimeError, ValueError) as error:
        print(error, file=sys.stderr)
        sys.exit(1)
