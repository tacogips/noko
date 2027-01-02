"""Gate for the run list of `noko tui` (verify:tui-list).

Package boundaries, public consumer tests, Quint check, witnesses and seeded
traces replayed through the production decisions, targeted mutants and the real
CLI on headless PTYs. Run through `.raven/raven builds run` so RAVEN_RUN_DIR is
private scratch. Independent parts run at most three at once. Complete logs and
traces stay under .raven. No network, provider or user data.
"""
from concurrent.futures import ThreadPoolExecutor
import importlib.util
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import threading

ROOT = Path(__file__).resolve().parents[2]
sys.path.append(str(ROOT / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

HERE = ROOT / "tests/tui_list"
PKG = ROOT / "odin/tuicontrol"
DEPS = ROOT / ".agents/skills/odin-package-design/scripts/deps.py"
MODEL = PKG / "runs.qnt"
CONSUMER_TESTS = 12
WITNESSES = 6
SEEDS = range(1, 9)
PTY_CASES = 8
LIMIT = 3600
PRINT = threading.Lock()

# name, file below odin/, production text, replacement, witness, differing
# field, first differing trace step (init is zero) and its action
MODEL_MUTANTS = [
    ("position-selection", "tuicontrol/runs.odin", "runs_pick(s, fresh, runs_index(s^, fresh))",
     "runs_pick(s, fresh, runs_index(s^, old))", "newRunKeepsSelection_run", "selected", 3, "scan"),
    ("settled-poll", "tuicontrol/runs.odin", "if rows[i].class == .Moving {", "if rows[i].class != .Unread {",
     "settledIsNotPolled_run", "rows", 6, "poll"),
]
# name, file below odin/, production text, replacement, the test that rejects it
TEST_MUTANT = ("swapped-arrows", "terminalinput/terminalinput.odin", "return .Up if b == 'A' else .Down",
               "return .Down if b == 'A' else .Up", "arrows_and_sequences")


def require(ok, detail):
    if not ok:
        raise ValueError(f"tui list: {detail}")


def load(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def main():
    faults = fault_controls.wanted("verify:tui-list", [
        (name, ROOT / "odin" / file, old) for name, file, old, *_ in [*MODEL_MUTANTS, *(TEST_MUTANT,)]
    ])
    os.chdir(ROOT)
    scratch = os.environ.get("RAVEN_RUN_DIR")
    require(scratch, "run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
    require(sys.platform == "darwin", "the PTY checks need Darwin")
    for tool in ("odin", "quint"):
        require(shutil.which(tool), f"missing pinned tool {tool}")
    evidence = Path(tempfile.mkdtemp(prefix="tui-list.", dir=ROOT / ".raven"))
    work = Path(tempfile.mkdtemp(prefix="tui-list-bin.", dir=scratch))
    print("evidence", evidence.relative_to(ROOT), flush=True)

    def run(name, argv, expect_fail=False, cwd=ROOT):
        log = evidence / (name + ".log")
        with log.open("x") as output:
            code = subprocess.run([str(a) for a in argv], stdout=output, stderr=subprocess.STDOUT,
                                  timeout=LIMIT, cwd=cwd).returncode
        text = log.read_text(errors="replace")
        with PRINT:
            print(name, "exit", code, "(expected failure)" if expect_fail else "", log.relative_to(ROOT), flush=True)
        require((code != 0) == expect_fail, f"{name} exit {code}\n{text[-4000:]}")
        return text

    def deps(name, entry, require_dirs=(), forbid=()):
        argv = [sys.executable, "-B", DEPS, entry]
        for directory in require_dirs:
            argv += ["--require", directory]
        for directory in forbid:
            argv += ["--forbid", directory]
        run("deps-" + name, argv)

    deps("decisions", PKG, forbid=["odin/tui", "odin/runhome", "odin/runhost", "odin/cmd", "vendor"])
    deps("tui", "odin/tui", require_dirs=["odin/runhome", "odin/tuicontrol", "odin/terminalinput"],
         forbid=["odin/cmd", "tests"])
    deps("main", "odin/cmd/noko", require_dirs=["odin/tui", "odin/runhome"])

    def copy_tree(name, test_dir, file, old, new):
        tree = work / ("mutant-" + name)
        tree.mkdir()
        shutil.copytree(ROOT / "odin", tree / "odin", ignore=shutil.ignore_patterns(".raven", "*.bin"), symlinks=True)
        (tree / "vendor").symlink_to(ROOT / "vendor")
        # Test builds load the fixtures of imported packages.
        (tree / "examples").symlink_to(ROOT / "examples")
        shutil.copytree(HERE / test_dir, tree / "tests/tui_list" / test_dir)
        source = tree / "odin" / file
        production = source.read_text()
        require(production.count(old) == 1, f"mutant {name} must match one place")
        source.write_text(production.replace(old, new))
        return tree

    def consumer():
        for mode in check_modes.select(("-debug", "-o:speed")):
            label = mode.replace(":", "-")
            text = run("consumer" + label, [
                "odin", "test", HERE / "consumer", "-vet", mode, "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
                "-define:ODIN_TEST_THREADS=1", f"-out:{work}/consumer{label}"])
            require(re.search(rf"Finished {CONSUMER_TESTS} tests", text), "consumer test count changed")
        if faults:
            name, file, old, new, test = TEST_MUTANT
            tree = copy_tree(name, "consumer", file, old, new)
            binary = work / ("test-" + name)
            run("mutant-build-" + name, [
                "odin", "build", tree / "tests/tui_list/consumer", "-build-mode:test", check_modes.tool(),
                "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", f"-define:ODIN_TEST_NAMES=consumer.{test}",
                f"-out:{binary}"], cwd=tree)
            text = run("mutant-" + name, [binary], expect_fail=True)
            require(test in text, f"mutant {name} failed outside {test}\n{text}")

    def model():
        run("quint-check", [ROOT / ".raven/raven", "quint", "check", MODEL])
        keep = evidence / "traces"
        keep.mkdir()
        run("quint-witnesses", ["quint", "test", MODEL, "--backend", "rust", "--match=_run$", "--seed=12345",
                                "--out-itf", keep / "{test}.itf.json"])
        witnesses = sorted(keep.glob("*_run*.itf.json"))
        require(len(witnesses) == WITNESSES, f"expected {WITNESSES} witness traces, found {len(witnesses)}")
        run("quint-safe", ["quint", "run", MODEL, "--backend", "rust", "--invariant=safe", "--max-samples=1000",
                           "--max-steps=20", "--seed=12345", "--verbosity=1"])
        for seed in SEEDS:
            run(f"quint-seed-{seed}", ["quint", "run", MODEL, "--backend", "rust", "--invariant=safe",
                                       "--max-samples=1", "--max-steps=20", f"--seed={seed}", "--out-itf",
                                       keep / f"seed-{seed}.itf.json"])
        seeded = sorted(keep.glob("seed-*.itf.json"))
        require(len(seeded) == len(SEEDS), "a seeded trace is missing")
        clean = work / "replay-clean"
        run("replay-build", ["odin", "build", HERE / "replay", "-vet", "-vet-packages:main,tuicontrol",
                             check_modes.tool(), f"-out:{clean}"])
        text = run("replay-clean", [clean, *witnesses, *seeded])
        require(f"Replayed {len(witnesses) + len(seeded)} traces" in text, "replay count changed")
        for name, file, old, new, witness, field, step, action in MODEL_MUTANTS if faults else ():
            tree = copy_tree(name, "replay", file, old, new)
            binary = work / ("replay-" + name)
            run("mutant-build-" + name, ["odin", "build", tree / "tests/tui_list/replay", check_modes.tool(),
                                         f"-out:{binary}"], cwd=tree)
            trace = [p for p in witnesses if p.name.startswith(witness)]
            require(len(trace) == 1, f"witness {witness} is missing")
            text = run("mutant-" + name, [binary, *trace], expect_fail=True)
            require(f"step {step} action {action} kind STATE_MISMATCH" in text and f"field {field}:" in text,
                    f"mutant {name} must first differ at step {step} in {field}\n{text}")

    def cli():
        # The CLI refuses stores below folders that others can write.
        private = load("run_defaults_check", ROOT / "tests/run_defaults/check.py").private_scratch(work)
        vet = "-vet-packages:main,tui,tuicontrol,terminalinput"
        for mode in check_modes.select(("-debug", "-o:speed")):
            label = mode.replace(":", "-")
            binary = work / ("noko" + label)
            run("cli-build" + label, ["python", "-IB", str(ROOT / "scripts/noko_artifact.py"), "build", "--",
                                      "odin", "build", "odin/cmd/noko", "-vet", vet, mode, f"-out:{binary}"])
            directory = private / ("pty" + label)
            directory.mkdir(mode=0o700)
            text = run("cli-pty" + label, [sys.executable, "-B", HERE / "pty_check.py", binary, directory])
            require(f"tui list PTY cases passed: {PTY_CASES}\n" in text, "PTY case count changed")

    with ThreadPoolExecutor(max_workers=3) as pool:
        parts = [pool.submit(part) for part in (consumer, model, cli)]
        for part in parts:
            part.result()
    if faults:
        print(f"tui list: {CONSUMER_TESTS} consumer tests per mode, {WITNESSES} witnesses, {len(SEEDS)} seeded traces, "
              f"{len(MODEL_MUTANTS) + 1} mutants rejected, {PTY_CASES} PTY cases per mode")
    else:
        print(f"tui list: {CONSUMER_TESTS} consumer tests per mode, {WITNESSES} witnesses, {len(SEEDS)} seeded traces, "
              f"{PTY_CASES} PTY cases per mode")


if __name__ == "__main__":
    try:
        main()
    except (ValueError, subprocess.TimeoutExpired) as error:
        print(error, file=sys.stderr)
        sys.exit(1)
