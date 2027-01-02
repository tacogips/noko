"""Gate for local agent hook receipts: package and public import boundaries, a
source audit, Lean, checked unit tests in two modes, a Quint model replayed
against the production decision with targeted mutants, and the real debug and
speed noko CLIs. Run through `raven builds run` so RAVEN_RUN_DIR is a private
scratch directory. Logs, traces and seeds stay under .raven."""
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
PKG = ROOT / "odin/agenthook"
HOST = ROOT / "odin/hookcli"
TESTS = ROOT / "tests/agenthook"
SEEDS = 20
STEPS = 40
UNIT_COUNTS = {"agenthook": 8, "hookcli": 10}
WITNESSES = ["preview_run", "off_run", "strict_run", "append_run", "edge_run", "refusal_run", "vendor_run"]
# mutant: the witness whose replay must diverge
CONTROLS = {
    "cap_equality": "edge_run",
    "off_priority": "off_run",
    "strict_failure": "strict_run",
    "preview_write": "preview_run",
    "wrong_vendor": "vendor_run",
    "early_ack": "append_run",
}
PRIVATE_NAMES = {
    "agenthook": ["scan_payload", "context_complete"],
    "hookcli": ["append_with", "open_root", "open_input", "run"],
}


def require(ok, detail):
    if not ok:
        raise ValueError(detail)


def main():
    faults = fault_controls.wanted("verify:agent-hook-events", fault_controls.defines(
        "AGENTHOOK_MUTANT", CONTROLS, PKG / "replay"))
    os.chdir(ROOT)
    scratch_root = os.environ.get("RAVEN_RUN_DIR")
    if not scratch_root:
        sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
    scratch_root = os.path.realpath(scratch_root)
    for prerequisite in (ROOT / ".raven/raven", ROOT / "vendor/hako/lib/libhako_sqlite.a"):
        if not prerequisite.exists():
            sys.exit(f"missing prerequisite {prerequisite.relative_to(ROOT)}, run its mise task first")
    evidence = Path(tempfile.mkdtemp(prefix="agenthook-check.", dir=ROOT / ".raven"))
    work = Path(tempfile.mkdtemp(prefix="agenthook-bin.", dir=scratch_root))
    print("evidence", evidence.relative_to(ROOT), flush=True)
    # The gate's own settings never reach a test or a fixture child.
    for name in [name for name in os.environ if name.startswith("NOKO_")]:
        del os.environ[name]

    def run(name, argv, env=None, expect_fail=False):
        log = evidence / (name + ".log")
        with log.open("x") as output:
            done = subprocess.run([str(a) for a in argv], stdout=output, stderr=subprocess.STDOUT,
                                  stdin=subprocess.DEVNULL, timeout=1800,
                                  env=dict(os.environ, **(env or {})), cwd=ROOT)
        text = log.read_text(errors="replace")
        ok = (done.returncode != 0) if expect_fail else (done.returncode == 0)
        print(name, "exit", done.returncode, "(expected failure)" if expect_fail else "",
              "log", log.relative_to(ROOT), flush=True)
        if not ok:
            raise RuntimeError(f"{name} failed, complete log {log}\n" + text[-3000:])
        return text

    # Package boundaries, including everything reachable transitively.
    deps = ROOT / ".agents/skills/odin-package-design/scripts/deps.py"

    def boundary(name, entry, require_=(), forbid=()):
        argv = [sys.executable, "-B", deps, entry]
        for path in require_:
            argv += ["--require", path]
        for path in forbid:
            argv += ["--forbid", path]
        run("deps-" + name, argv)

    effects = ["odin/cmd", "odin/eventstore", "odin/runstore", "odin/aicli", "odin/adapter", "odin/flowrun",
               "odin/runhost"]
    boundary("agenthook", "odin/agenthook",
             forbid=["odin/hookcli", "odin/cliargs", "odin/pdfcli", "vendor", *effects])
    boundary("hookcli", "odin/hookcli", require_=["odin/agenthook", "odin/cliargs", "odin/pdfcli"],
             forbid=["vendor/miko", "vendor/hako", *effects])
    boundary("noko", "odin/cmd/noko", require_=["odin/hookcli", "odin/agenthook"])
    boundary("consumer", TESTS / "consumer", require_=["odin/hookcli"],
             forbid=["vendor/miko", "vendor/hako", *effects])
    boundary("replay", PKG / "replay", require_=["odin/agenthook", "vendor/raven/quint-odin"],
             forbid=["odin/hookcli", *effects])

    # Public import boundary.
    probe = run("probe-private", ["odin", "check", TESTS / "probe_private", "-vet", "-max-error-count:40"], expect_fail=True)
    for package, names in PRIVATE_NAMES.items():
        for name in names:
            require(f"'{name}' is not exported by '{package}'" in probe, f"probe did not refuse {name}")

    # Static audit. The hook sources hold no way to start a process or connect.
    banned = re.compile(r"\b(posix_spawn\w*|fork|vfork|execv\w*|execl\w*|popen|socket|connect|bind|process_exec|"
                        r"process_start)\b|\bsystem\(|core:net|core:os/os2")
    for planted in ("posix.fork()", "posix.posix_spawnp(&pid)", 'import "core:net"'):
        require(banned.search(planted), "the source audit missed " + planted)
    for source in sorted([*PKG.glob("*.odin"), *HOST.glob("*.odin")]):
        if source.name.endswith("_test.odin"):
            continue
        code = re.sub(r"//[^\n]*", "", source.read_text())
        found = banned.search(code)
        require(found is None, f"{source.name} mentions {found.group(0) if found else ''}")
    dispatch = (ROOT / "odin/cmd/noko/main.odin").read_text()
    require(dispatch.count('args[1] == "hook"') == 1, "main must hold exactly one hook dispatch")
    require(dispatch.count("hookcli.process_main(args[2:])") == 1, "hook dispatch must call the host")

    # Lean: no holes and no new axioms.
    lean = PKG / "proofs/AgentHook.lean"
    code = re.sub(r"/-.*?-/", "", lean.read_text(), flags=re.S)
    code = re.sub(r"--[^\n]*", "", code)
    for word in ("sorry", "admit", "axiom", "native_decide"):
        require(re.search(r"\b" + word + r"\b", code) is None, "proof uses " + word)
    run("lean", [ROOT / ".raven/raven", "lean", "prove", lean])

    # Unit tests in checked and speed modes, bad memory fatal, exact counts.
    for mode in check_modes.select(("none", "speed")):
        fixtures = work / f"fixtures-{mode}"
        fixtures.mkdir(mode=0o700)
        for package, count in UNIT_COUNTS.items():
            argv = ["odin", "test", ROOT / "odin" / package, "-vet", f"-o:{mode}",
                    "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", "-define:ODIN_TEST_THREADS=1",
                    f"-out:{work}/unit-{package}-{mode}"]
            if package == "hookcli":
                argv.append(f"-define:HOOK_TEST_ROOT={fixtures}")
            text = run(f"unit-{package}-{mode}", argv)
            require(re.search(rf"Finished {count} tests\b", text), f"{package} test count changed")

    # The independent consumer of the public APIs.
    run("consumer-build", ["odin", "build", TESTS / "consumer", *check_modes.plain(), "-vet", f"-out:{work}/consumer"])
    run("consumer", [work / "consumer"])

    # Quint: typecheck, deterministic witnesses, invariant and seeded traces.
    model = PKG / "agenthook.qnt"
    run("quint-check", [ROOT / ".raven/raven", "quint", "check", model])
    run("quint-witnesses", ["quint", "test", model, "--backend", "rust", "--match", "_run$",
                            "--out-itf", str(evidence / "{test}.itf.json")])
    witnesses = {}
    for name in WITNESSES:
        found = sorted(evidence.glob(name + "*.itf.json"))
        require(found, f"witness {name} produced no trace")
        witnesses[name] = found[0]
    run("quint-invariant", ["quint", "run", model, "--backend", "rust", "--invariant", "safe",
                            "--max-steps", STEPS, "--max-samples", 5000, "--seed", 12345, "--verbosity", 1])
    traces = list(witnesses.values())
    for seed in range(1, SEEDS + 1):
        target = evidence / f"seed-{seed}.itf.json"
        run(f"quint-seed-{seed}", ["quint", "run", model, "--backend", "rust", "--invariant", "safe",
                                   "--max-steps", STEPS, "--max-samples", 1, "--seed", seed, "--out-itf", target])
        traces.append(target)

    # Replay the production decisions. Clean first, then each mutant.
    replay_env = {"RAVEN_RUN_DIR": str(work)}

    def build_replay(label, mutant=None):
        binary = work / ("replay-" + label)
        argv = ["odin", "build", PKG / "replay", "-vet", check_modes.tool(), f"-out:{binary}"]
        if mutant:
            argv.append(f"-define:AGENTHOOK_MUTANT={mutant}")
        run("replay-build-" + label, argv)
        return binary

    clean = build_replay("clean")
    run("replay-clean", [clean, *traces], env=replay_env)
    altered = json.loads(witnesses["append_run"].read_text())
    altered["states"][-1]["status"] = "Skipped"
    tampered = evidence / "tampered.itf.json"
    tampered.write_text(json.dumps(altered))
    text = run("control-tampered", [clean, tampered], env=replay_env, expect_fail=True)
    require("STATE_MISMATCH" in text, "a tampered trace was not rejected")
    for mutant, witness in CONTROLS.items() if faults else ():
        binary = build_replay(mutant, mutant)
        text = run("control-" + mutant, [binary, witnesses[witness]], env=replay_env, expect_fail=True)
        require("STATE_MISMATCH" in text, f"mutant {mutant} did not diverge")
        run("restored-" + mutant, [clean, witnesses[witness]], env=replay_env)

    # Real executables, debug and optimized, over private synthetic roots.
    binaries = []
    for mode, extra in check_modes.select((("none", ["-debug"]), ("speed", []))):
        noko = work / f"noko-{mode}"
        run("build-noko-" + mode, ["python", "-IB", str(ROOT / "scripts/noko_artifact.py"), "build", "--", "odin", "build", "odin/cmd/noko", "-vet", "-vet-packages:main,hookcli,agenthook",
                                   f"-o:{mode}", *extra, f"-out:{noko}"])
        binaries.append(noko)
    run("cli", [sys.executable, "-B", TESTS / "check.py", *binaries], env=replay_env)

    summary = {"witnesses": WITNESSES, "seeds": SEEDS, "steps_per_seed": STEPS}
    if faults:
        summary["controls"] = CONTROLS
    (evidence / "summary.json").write_text(json.dumps(summary, indent=2))
    print("agent hook events check passed", (evidence / "summary.json").relative_to(ROOT))


if __name__ == "__main__":
    try:
        main()
    except (RuntimeError, ValueError) as error:
        print(error, file=sys.stderr)
        sys.exit(1)
