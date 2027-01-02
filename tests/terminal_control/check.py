"""Gate for `noko tui --control` (verify:terminal-control).

Package boundaries, private probe, Lean bound with a false control, public
consumer and adapter tests, Quint witnesses and seeded traces replayed through
the production transition, targeted mutants and the real CLI on headless PTYs.
Run through `.raven/raven builds run` so RAVEN_RUN_DIR is private scratch.
Complete logs and traces stay under .raven.
"""
from functools import partial
import json
import os
import re
import shutil
import stat
import subprocess
import sys
import tempfile
from pathlib import Path
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402
from test_completion import problem  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
HERE = ROOT / "tests/terminal_control"
PKG = ROOT / "odin/tuicontrol"
MUTATION_TARGET = Path("odin/tuicontrol/tuicontrol.odin")
DEPS = ROOT / ".agents/skills/odin-package-design/scripts/deps.py"
MODEL = PKG / "model.qnt"
PROOF = PKG / "proofs/Bound.lean"
CONSUMER_TESTS = 8
ADAPTER_TESTS = 18
PTY_CASES = 16
WITNESSES = 19
SEEDS = range(1, 17)
PRIVATE = ["fail", "latch", "issue", "disarm"]
PRIVATE_TUI = ["worker_main", "run_control"]

# name, production text in tuicontrol, replacement, witness, differing field,
# first differing trace step (init is zero) and its action
MUTANTS = [
    ("changed-effect", "effect.revision = s.proposal.head.revision\n",
     "effect.revision = s.proposal.head.revision + 1\n", "success_run", "fxRev", 5, "confirm"),
    ("rebinding-fence", "if target != s.view_target || head.revision < s.view_head.revision {return false}",
     "if head.revision < s.view_head.revision {return false}", "replacement_run", "link", 4, "reply"),
    ("short-budget", "CYCLE_BOUND_MS :: u64(3700)", "CYCLE_BOUND_MS :: u64(3600)",
     "exhaustion_run", "link", 4, "tick"),
    ("ignored-latch",
     "return !(s.latched && s.latch.target == s.view_target && s.latch.head.revision == s.view_head.revision)",
     "return true", "lossBefore_run", "phase", 9, "arm"),
    ("undrawn-ready", "s.phase = .Armed\n\ts.notice = .None", "s.phase = .Ready\n\ts.notice = .None",
     "earlyKey_run", "phase", 3, "arm"),
]


def require(ok, detail):
    if not ok:
        sys.exit(f"terminal control: {detail}")


def replay_manifest(report):
    try:
        data = json.loads(report.read_text())
    except (OSError, ValueError) as error:
        require(False, f"cannot read replay dependencies from {report}: {error}")
    require(isinstance(data, dict), f"expected a replay dependency object in {report}")

    paths = set()
    for key in ("source_files", "load_files"):
        entries = data.get(key)
        require(isinstance(entries, list), f"expected a list of {key} in {report}")
        for entry in entries:
            require(isinstance(entry, str) and "\0" not in entry, f"invalid {key} entry in {report}")
            path = Path(entry)
            require(path.is_absolute() and ".." not in path.parts, f"invalid dependency path {entry!r}")
            # Keep the compiler's path spelling, including generated .raven inputs.
            if path.is_relative_to(ROOT):
                require(path.is_file(), f"missing replay input {path}")
                paths.add(path.relative_to(ROOT))
    required = {MUTATION_TARGET, HERE.relative_to(ROOT) / "replay/main.odin"}
    require(required <= paths, f"missing replay dependencies: {sorted(required - paths)}")
    return paths


def stage_replay(tree, paths):
    tree.mkdir()
    for relative in sorted(paths):
        destination = tree / relative
        destination.parent.mkdir(parents=True, exist_ok=True)
        # Follow a generated input's link only for reading. Create a private inode.
        with (ROOT / relative).open("rb") as original, destination.open("xb") as staged:
            shutil.copyfileobj(original, staged)


def mutation_source(tree, paths, relative):
    require(relative in paths, f"unstaged mutation target {relative}")
    source = tree.resolve(strict=True) / relative
    require(source.resolve(strict=True) == source, f"mutation target leaves its staged path: {source}")
    info = source.lstat()
    require(stat.S_ISREG(info.st_mode) and info.st_nlink == 1 and not source.samefile(ROOT / relative),
            f"mutation target is not a private regular file: {source}")
    return source


def constants():
    """The proof and production must state the same numbers."""
    odin = (PKG / "tuicontrol.odin").read_text()
    lean = PROOF.read_text()
    for production, proved in (("ATTEMPTS", "attemptLimit"), ("ATTEMPT_BUDGET_MS", "requestBudget"),
                               ("CYCLE_BOUND_MS", "cycleBound")):
        a = re.search(rf"^{production} :: u64\((\d+)\)", odin, re.M)
        b = re.search(rf"^def {proved} : Nat := (\d+)", lean, re.M)
        require(a and b and a.group(1) == b.group(1), f"{production} differs from {proved}")
    waits = re.search(r"delay_ms :: proc.*?return (\d+).*?return (\d+).*?return (\d+)", odin, re.S)
    proved = re.search(r"if index = 0 then (\d+) else if index = 1 then (\d+) else (\d+)", lean)
    require(waits and proved and waits.groups() == proved.groups(), "the delays differ")


def run_logged(evidence, name, argv, expect_fail=False, timeout=900, cwd=ROOT, env=None, *, unit_count=None):
    log = evidence / (name + ".log")
    with log.open("x") as output:
        code = subprocess.run([str(a) for a in argv], stdout=output, stderr=subprocess.STDOUT,
                              timeout=timeout, cwd=cwd, env=env).returncode
    text = log.read_bytes().decode("utf-8", "replace")
    print(name, "exit", code, "(expected failure)" if expect_fail else "", log.relative_to(ROOT), flush=True)
    require((code != 0) == expect_fail, f"{name} exit {code}, log {log}\n{text[-4000:]}")
    if unit_count is not None:
        found = problem(text, unit_count, code)
        require(found is None, f"{name}: {found}, log {log}")
    return text


def run_units(run, work):
    for mode in check_modes.select(("-debug", "-o:speed")):
        label = mode.replace(":", "-")
        for name, package, count in (("consumer", HERE / "consumer", CONSUMER_TESTS),
                                     ("adapter", ROOT / "odin/tui", ADAPTER_TESTS)):
            run(name + label, [
                "odin", "test", package, "-vet", mode, "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
                "-define:ODIN_TEST_THREADS=1", f"-out:{work}/{name}{label}"], unit_count=count)


def main():
    faults = fault_controls.wanted("verify:terminal-control", [
        ("false theorem", PROOF, "end Bound"),
        *((name, MUTATION_TARGET, old) for name, old, *_ in MUTANTS),
    ])
    os.chdir(ROOT)
    scratch = os.environ.get("RAVEN_RUN_DIR")
    require(scratch, "run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
    require(sys.platform == "darwin", "the PTY checks need Darwin")
    for tool in ("odin", "quint"):
        require(shutil.which(tool), f"missing pinned tool {tool}")
    require(Path("/usr/bin/pgrep").exists(), "missing /usr/bin/pgrep")
    evidence = Path(tempfile.mkdtemp(prefix="terminal-control.", dir=ROOT / ".raven"))
    work = Path(tempfile.mkdtemp(prefix="terminal-control-bin.", dir=scratch))
    print("evidence", evidence.relative_to(ROOT), flush=True)

    run = partial(run_logged, evidence)

    def deps(name, entry, require_dirs=(), forbid=()):
        argv = [sys.executable, "-B", DEPS, entry]
        for directory in require_dirs:
            argv += ["--require", directory]
        for directory in forbid:
            argv += ["--forbid", directory]
        run("deps-" + name, argv)

    deps("reducer", PKG, forbid=["odin/tui", "odin/terminalinput", "odin/runhost", "odin/localconfig",
                                 "odin/runstore", "odin/runstate", "odin/flowrun", "odin/cmd", "vendor", "tests"])
    deps("tui", "odin/tui", require_dirs=["odin/tuicontrol", "odin/terminalinput", "odin/runhost",
                                          "odin/localconfig", "vendor/neko"], forbid=["tests"])
    deps("main", "odin/cmd/noko", require_dirs=["odin/tui", "odin/tuicontrol", "odin/terminalinput"])
    for source in PKG.glob("*.odin"):
        imports = re.findall(r'^\s*import\s', source.read_text(), re.M)
        require(not imports, f"{source.name} must import nothing")
    run("probe-ok", ["odin", "check", HERE / "probe_ok", "-vet"])
    text = run("probe-private", ["odin", "check", HERE / "probe_private", "-max-error-count:30"], expect_fail=True)
    for alias, names in (("tc", PRIVATE), ("tui", PRIVATE_TUI)):
        for name in names:
            require(f"'{name}' is not exported by '{alias}'" in text, f"probe did not refuse {name}")

    constants()
    proof = PROOF.read_text()
    code = re.sub(r"/-.*?-/|--[^\n]*", "", proof, flags=re.S)
    for word in ("sorry", "admit", "axiom", "native_decide", "partial", "unsafe"):
        require(re.search(r"\b" + word + r"\b", code) is None, f"proof uses {word}")
    text = run("lean", [ROOT / ".raven/raven", "lean", "prove", PROOF])
    require("warning" not in text.lower() and "sorryAx" not in text, "the proof is not clean")
    if faults:
        broken = work / "BoundFalse.lean"
        broken.write_text(proof.replace("end Bound", "example : (run 3).spent ≤ 3699 := by decide\n\nend Bound"))
        text = run("lean-false", [ROOT / ".raven/raven", "lean", "prove", broken], expect_fail=True)
        require("decide" in text, f"the false bound failed for another reason\n{text}")

    run_units(run, work)

    run("quint-check", [ROOT / ".raven/raven", "quint", "check", MODEL])
    keep = evidence / "traces"
    keep.mkdir()
    run("quint-witnesses", ["quint", "test", MODEL, "--backend", "rust", "--match=_run$", "--seed=12345",
                            "--out-itf", keep / "{test}.itf.json"])
    witnesses = sorted(keep.glob("*_run*.itf.json"))
    require(len(witnesses) == WITNESSES, f"expected {WITNESSES} witness traces, found {len(witnesses)}")
    run("quint-safe", ["quint", "run", MODEL, "--backend", "rust", "--invariant=safe", "--max-samples=4000",
                       "--max-steps=30", "--seed=12345", "--verbosity=1"])
    for seed in SEEDS:
        run(f"quint-seed-{seed}", ["quint", "run", MODEL, "--backend", "rust", "--invariant=safe", "--max-samples=1",
                                   "--max-steps=30", f"--seed={seed}", "--out-itf", keep / f"seed-{seed}.itf.json"])
    seeded = sorted(keep.glob("seed-*.itf.json"))
    require(len(seeded) == len(SEEDS), "a seeded trace is missing")

    vet = "-vet-packages:main,tui,tuicontrol,terminalinput"
    clean = work / "replay-clean"
    report = work / "replay-dependencies.json"
    run("replay-build", ["odin", "build", HERE / "replay", "-vet", "-vet-packages:main,tuicontrol", check_modes.tool(),
                         f"-out:{clean}", "-export-dependencies:json", f"-export-dependencies-file:{report}"])
    paths = replay_manifest(report)
    text = run("replay-clean", [clean, *witnesses, *seeded])
    require(f"Replayed {len(witnesses) + len(seeded)} traces" in text, "replay count changed")

    for name, old, new, witness, field, step, action in MUTANTS if faults else ():
        tree = work / ("mutant-" + name)
        stage_replay(tree, paths)
        source = mutation_source(tree, paths, MUTATION_TARGET)
        production = source.read_text()
        require(production.count(old) == 1, f"mutant {name} must match one place")
        source.write_text(production.replace(old, new))
        binary = work / ("replay-" + name)
        run("mutant-build-" + name, ["odin", "build", tree / "tests/terminal_control/replay", check_modes.tool(),
                                     f"-out:{binary}"], cwd=tree)
        trace = [p for p in witnesses if p.name.startswith(witness)]
        require(len(trace) == 1, f"witness {witness} is missing")
        text = run("mutant-" + name, [binary, *trace], expect_fail=True)
        require(f"step {step} action {action} kind STATE_MISMATCH" in text and f"field {field}:" in text,
                f"mutant {name} must first differ at step {step} in {field}\n{text}")

    for mode in check_modes.select(("-debug", "-o:speed")):
        label = mode.replace(":", "-")
        binary, faulty = work / ("noko" + label), work / ("noko-faults" + label)
        run("cli-build" + label, ["python", "-IB", str(ROOT / "scripts/noko_artifact.py"), "build", "--", "odin", "build", "odin/cmd/noko", "-vet", vet, mode, f"-out:{binary}"])
        run("cli-fault-build" + label, ["odin", "build", "odin/cmd/noko", "-vet", vet, mode,
                                        "-define:TUI_CONTROL_FAULTS=true", f"-out:{faulty}"])
        private = work / ("pty" + label)
        private.mkdir(mode=0o700)
        text = run("cli-control" + label, [sys.executable, "-B", HERE / "pty_check.py", binary, faulty, private])
        require(f"terminal control PTY cases passed: {PTY_CASES}\n" in text, "PTY case count changed")
    if faults:
        print(f"terminal control: {CONSUMER_TESTS} consumer and {ADAPTER_TESTS} adapter tests per mode, "
              f"{len(witnesses)} witnesses, {len(seeded)} seeded traces, {len(MUTANTS)} mutants rejected, "
              f"{PTY_CASES} PTY cases per mode")
    else:
        print(f"terminal control: {CONSUMER_TESTS} consumer and {ADAPTER_TESTS} adapter tests per mode, "
              f"{len(witnesses)} witnesses, {len(seeded)} seeded traces, "
              f"{PTY_CASES} PTY cases per mode")


if __name__ == "__main__":
    main()
