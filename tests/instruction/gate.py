"""Gate for the local instruction inbox: package and public import boundaries,
Lean, checked unit tests, a Quint model replayed against the production
decision with targeted mutants, and the real debug and speed noko CLIs. Run
through `raven builds run` so RAVEN_RUN_DIR is a private scratch directory.
Logs, traces and seeds stay under .raven."""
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
PKG = ROOT / "odin/instruction"
TESTS = ROOT / "tests/instruction"
SEEDS = 20
STEPS = 30
WITNESSES = ["success_run", "conflict_run", "consent_run", "policy_run", "cancel_run", "binding_run", "order_run",
             "expiry_run", "clock_run", "fence_run", "double_run", "crash_run", "evidence_run", "release_run"]
# mutant: witness whose replay must diverge in the reported status
CONTROLS = {
    "no_order": "order_run",
    "no_fence": "fence_run",
    "inclusive_expiry": "expiry_run",
    "no_cancel": "cancel_run",
    "no_started_guard": "double_run",
}
# package: exact number of tests
UNIT_PACKAGES = {"odin/instruction": 5, "odin/instruction/store": 4, "odin/sendcli": 4}
PRIVATE = ["select_grant", "verify", "consume", "run_literal", "exec", "schema"]


def main():
    faults = fault_controls.wanted("verify:instruction-inbox", fault_controls.defines(
        "INSTRUCTION_MUTANT", CONTROLS, "odin/instruction"))
    os.chdir(ROOT)
    scratch_root = os.environ.get("RAVEN_RUN_DIR")
    if not scratch_root:
        sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
    scratch_root = os.path.realpath(scratch_root)
    for prerequisite in (ROOT / ".raven/raven", ROOT / "vendor/hako/lib/libhako_sqlite.a"):
        if not prerequisite.exists():
            sys.exit(f"missing prerequisite {prerequisite.relative_to(ROOT)}, run its mise task first")
    (ROOT / ".raven").mkdir(exist_ok=True)
    evidence = Path(tempfile.mkdtemp(prefix="instruction-check.", dir=ROOT / ".raven"))
    work = Path(tempfile.mkdtemp(prefix="instruction-bin.", dir=scratch_root))
    private = work / "tmp"
    private.mkdir(mode=0o700)
    print("evidence", evidence.relative_to(ROOT), flush=True)

    def run(name, argv, env=None, expect_fail=False):
        log = evidence / (name + ".log")
        temporary = {"TMPDIR": str(private), "TMP": str(private), "TEMP": str(private)}
        with log.open("x") as output:
            result = subprocess.run([str(a) for a in argv], stdout=output, stderr=subprocess.STDOUT,
                                    timeout=1800, env=dict(os.environ, **temporary, **(env or {})), cwd=ROOT)
        text = log.read_text(errors="replace")
        ok = (result.returncode != 0) if expect_fail else (result.returncode == 0)
        print(name, "exit", result.returncode, "(expected failure)" if expect_fail else "", flush=True)
        if not ok:
            raise RuntimeError(f"{name} failed, complete log {log}\n" + text[-3000:])
        return text

    def require(ok, detail):
        if not ok:
            raise ValueError(detail)

    # Package boundaries, including everything reachable transitively.
    deps = ROOT / ".agents/skills/odin-package-design/scripts/deps.py"

    def boundary(name, entry, require_=(), forbid=()):
        argv = [sys.executable, "-B", deps, entry]
        for path in require_:
            argv += ["--require", path]
        for path in forbid:
            argv += ["--forbid", path]
        run("deps-" + name, argv)

    host = ["odin/cmd", "odin/flowrun", "odin/adapter", "vendor/miko"]
    pure = ["odin/instruction/store", "odin/sendcli", "odin/workboard", "odin/topics/store", "odin/workcli", *host]
    boundary("instruction", "odin/instruction", forbid=pure)
    boundary("store", "odin/instruction/store", require_=["odin/instruction"],
             forbid=["odin/sendcli", "odin/workboard", "odin/workcli", *host])
    boundary("sendcli", "odin/sendcli",
             require_=["odin/instruction/store", "odin/workboard/store", "odin/topics/store"], forbid=host)
    boundary("noko", "odin/cmd/noko", require_=["odin/sendcli", "odin/flowrun"])
    boundary("replay", PKG / "replay", require_=["odin/instruction", "vendor/raven/quint-odin"], forbid=pure)
    boundary("enroll", TESTS / "enroll", require_=["odin/instruction"], forbid=pure)
    boundary("driver", TESTS / "driver", require_=["odin/sendcli"], forbid=host)

    # Public import boundary. The driver, replay and enroll are the accepted consumers.
    probe = run("probe-private", ["odin", "check", TESTS / "probe_private", "-vet", "-max-error-count:40"], expect_fail=True)
    for name in PRIVATE:
        require(f"'{name}' is not exported by" in probe, f"probe did not refuse {name}")
    typed = run("negative-id", ["odin", "check", TESTS / "negative/text_as_id.odin", "-file", "-vet"],
                expect_fail=True)
    require("id_format" in typed and "string" in typed, "text passed as an identifier failed for the wrong reason")

    # The product names no test key, sentinel or fixture answer.
    for package in (PKG, ROOT / "odin/instruction/store", ROOT / "odin/sendcli"):
        for source in sorted(package.glob("*.odin")):
            if source.name.endswith("_test.odin"):
                continue
            require(re.search(r"SENTINEL|report ready|topic:alpha", source.read_text()) is None,
                    f"fixture value in {source.relative_to(ROOT)}")

    # Every earlier main route keeps its order and `send` is added once.
    routes = (ROOT / "odin/cmd/noko/main.odin").read_text()
    require(routes.count('args[1] == "send"') == 1, "exactly one send route")
    require(routes.index('args[1] == "send"') < routes.index("aicli.process_main(args)"), "send before fallback")

    # Lean: no holes and no new axioms.
    lean = PKG / "proofs/Instruction.lean"
    code = "\n".join(line for line in lean.read_text().splitlines() if not line.lstrip().startswith("--"))
    code = re.sub(r"/-.*?-/", "", code, flags=re.S).replace("#print axioms", "")
    for banned in ("sorry", "admit", "axiom", "native_decide"):
        require(re.search(r"\b" + banned + r"\b", code) is None, "proof uses " + banned)
    proved = run("lean", [ROOT / ".raven/raven", "lean", "prove", lean])
    require("sorryAx" not in proved, "proof depends on sorry")

    # Unit tests in checked and speed modes, bad memory fatal, exact count.
    for mode in check_modes.select(("none", "speed")):
        for package, count in UNIT_PACKAGES.items():
            tag = f"unit-{package.replace('/', '-')}-{mode}"
            text = run(tag, ["odin", "test", package, "-vet", f"-o:{mode}",
                             "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", "-define:ODIN_TEST_THREADS=1",
                             f"-out:{work}/{tag}"])
            require(f"Finished {count} tests" in text, f"{package} test count changed")

    # Quint: model check, deterministic witnesses and seeded traces.
    model = PKG / "model.qnt"
    run("quint-check", [ROOT / ".raven/raven", "quint", "check", model])
    run("quint-witnesses", ["quint", "test", model, "--backend", "rust", "--match", "_run$",
                            "--out-itf", str(evidence / "{test}.itf.json")])
    witnesses = {}
    for name in WITNESSES:
        found = sorted(evidence.glob(name + "*.itf.json"))
        require(found, f"witness {name} produced no trace")
        witnesses[name] = found[0]
    traces = list(witnesses.values())
    for seed in range(1, SEEDS + 1):
        target = evidence / f"seed-{seed}.itf.json"
        run(f"quint-seed-{seed}", ["quint", "run", model, "--backend", "rust", "--invariant", "safe",
                                   "--max-steps", STEPS, "--max-samples", 1, "--seed", seed, "--out-itf", target])
        traces.append(target)

    # Replay the production decision. Clean first, then each mutant.
    replay_env = {"RAVEN_RUN_DIR": str(work)}
    clean = work / "replay-clean"
    run("replay-build-clean", ["odin", "build", PKG / "replay", "-vet", check_modes.tool(), f"-out:{clean}"])
    run("replay-clean", [clean, *traces], env=replay_env)
    controls = {}
    if faults:
        for mutant, witness in CONTROLS.items():
            binary = work / ("replay-" + mutant)
            run("replay-build-" + mutant, ["odin", "build", PKG / "replay", "-vet", check_modes.tool(),
                                           f"-define:INSTRUCTION_MUTANT={mutant}", f"-out:{binary}"])
            failing = witnesses[witness]
            text = run("control-" + mutant, [binary, failing], env=replay_env, expect_fail=True)
            require("status" in text, f"mutant {mutant} did not diverge in status")
            minimized = evidence / f"minimized-{mutant}.itf.json"
            run("shrink-" + mutant, [ROOT / ".raven" / "raven", "quint", "shrink", failing, minimized, "--runner", binary],
                env={"RAVEN_RUNNER_BIN": str(binary), **replay_env})
            run("minimized-" + mutant + "-fails", [binary, minimized], env=replay_env, expect_fail=True)
            run("minimized-" + mutant + "-clean", [clean, minimized], env=replay_env)
            controls[mutant] = {"witness": witness, "minimized": str(minimized.relative_to(ROOT))}

    # Real executables over private stores, debug and optimized.
    for mode, extra in check_modes.select((("none", ["-debug"]), ("speed", []))):
        noko = work / f"noko-{mode}"
        run("build-noko-" + mode, ["python", "-IB", str(ROOT / "scripts/noko_artifact.py"), "build", "--", "odin", "build", "odin/cmd/noko", "-vet",
                                   "-vet-packages:main,sendcli,instruction,instruction_store,workcli",
                                   f"-o:{mode}", *extra, f"-out:{noko}"])
        tools = {}
        for tool, source in (("forge", ROOT / "tests/topicdelegation/forge"), ("enroll", TESTS / "enroll"),
                             ("driver", TESTS / "driver")):
            tools[tool] = work / f"{tool}-{mode}"
            run(f"build-{tool}-{mode}", ["odin", "build", source, "-vet", f"-o:{mode}", *extra, f"-out:{tools[tool]}"])
        run("cli-" + mode, [sys.executable, "-B", TESTS / "check.py", noko, tools["forge"], tools["enroll"],
                            tools["driver"]], env=replay_env)

    summary = {"witnesses": WITNESSES, "seeds": SEEDS, "steps_per_seed": STEPS, "controls": controls}
    (evidence / "summary.json").write_text(json.dumps(summary, indent=2))
    print("instruction inbox check passed", (evidence / "summary.json").relative_to(ROOT))


if __name__ == "__main__":
    try:
        main()
    except (RuntimeError, ValueError) as error:
        print(error, file=sys.stderr)
        sys.exit(1)
