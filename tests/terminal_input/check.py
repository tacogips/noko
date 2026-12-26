"""Gate for interactive input of `noko tui` (verify:terminal-input).

Package boundaries, private import probe, Lean proof with a false control,
public consumer tests, Quint witnesses and seeded traces replayed through the
production session loop, targeted mutants and the real CLI on headless PTYs in
debug and speed. Run through `.raven/raven builds run` so RAVEN_RUN_DIR is
private scratch. Complete logs and traces stay under .raven.
"""
import os
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
HERE = ROOT / "tests/terminal_input"
PKG = ROOT / "odin/terminalinput"
DEPS = ROOT / ".agents/skills/odin-package-design/scripts/deps.py"
MODEL = HERE / "Input.qnt"
PROOF = PKG / "proofs/TerminalInput.lean"
CONSUMER_TESTS = 12
WITNESSES = 19
SEEDS = range(1, 17)
PRIVATE = ["paste_byte", "marker_byte", "append_text", "clusters_ok"]

# name, file below odin/, production text, replacement, witness, differing field,
# first differing trace step (init is zero) and its action
MUTANTS = [
    ("leaked-q", "terminalinput/terminalinput.odin", "if b != 0x1b {stage_byte(s, b)}",
     "if b == 'q' {return .Quit}\n\t\tif b != 0x1b {stage_byte(s, b)}", "pasteInert_run", "status", 2, "bytes"),
    ("early-append", "terminalinput/terminalinput.odin", "s.stage[s.staged] = b\n",
     "s.stage[s.staged] = b\n\tif s.focus == .Edit && b < 0x80 {one := [1]u8{b}; append_text(s, one[:])}\n",
     "pasteInert_run", "draft", 2, "bytes"),
    ("lost-prefix-on-resize", "tui/session_darwin.odin", "if redraw || width != s.width || height != s.height {",
     "if width != s.width || height != s.height {state.marker_used = 0}\n\t\tif redraw || width != s.width || height != s.height {",
     "splitFrames_run", "marker", 4, "resize"),
    ("exact-fit-refused", "terminalinput/terminalinput.odin", "return add <= room", "return add < room",
     "exactFit_run", "draft", 3, "bytes"),
    ("wrong-selection", "tui/session_darwin.odin", "if found {list.selected = index}",
     "if found {list.selected = max(0, index - 1)}", "fullwidthFind_run", "selected", 5, "bytes"),
    ("leading-mark", "terminalinput/terminalinput.odin", "if is_mark(first) {return false}",
     "if is_mark(first) && len(text) < 0 {return false}", "orphanTyped_run", "draft", 3, "bytes"),
]


IMPORTS = {"desk.odin": [], "terminalinput.odin": ["core:unicode", "core:unicode/utf8"]}

def require(ok, detail):
    if not ok:
        sys.exit(f"terminal input: {detail}")


def main():
    os.chdir(ROOT)
    scratch = os.environ.get("RAVEN_RUN_DIR")
    require(scratch, "run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
    require(sys.platform == "darwin", "the PTY checks need Darwin")
    for tool in ("odin", "quint"):
        require(shutil.which(tool), f"missing pinned tool {tool}")
    evidence = Path(tempfile.mkdtemp(prefix="terminal-input.", dir=ROOT / ".raven"))
    work = Path(tempfile.mkdtemp(prefix="terminal-input-bin.", dir=scratch))
    print("evidence", evidence.relative_to(ROOT), flush=True)

    def run(name, argv, expect_fail=False, timeout=900, cwd=ROOT, env=None):
        log = evidence / (name + ".log")
        with log.open("x") as output:
            code = subprocess.run([str(a) for a in argv], stdout=output, stderr=subprocess.STDOUT,
                                  timeout=timeout, cwd=cwd, env=env).returncode
        text = log.read_text(errors="replace")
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

    # Boundaries. The pure package reaches nothing else of this repository.
    deps("pure", PKG, forbid=["odin/tui", "odin/runhost", "odin/runstore", "odin/runstate", "odin/flowrun",
                              "odin/cmd", "odin/adapter", "vendor", "tests"])
    deps("tui", "odin/tui", require_dirs=["odin/terminalinput", "odin/runhost", "vendor/neko"], forbid=["tests"])
    deps("main", "odin/cmd/noko", require_dirs=["odin/tui", "odin/terminalinput"])
    # Each source file and exactly what it imports. A new file has to be named here.
    found = {source.name: sorted(re.findall(r'^\s*import\s+(?:\w+\s+)?"([^"]+)"', source.read_text(), re.M))
             for source in PKG.glob("*.odin")}
    require(found == IMPORTS, f"imports are {found}")
    run("probe-ok", ["odin", "build", HERE / "probe_ok", "-vet", "-o:none", f"-out:{work}/probe-ok"])
    text = run("probe-private", ["odin", "build", HERE / "probe_private", "-vet", "-o:none", "-max-error-count:20",
                                 f"-out:{work}/probe-private"], expect_fail=True)
    for name in PRIVATE:
        # The compiler names the import alias of the probe.
        require(f"'{name}' is not exported by 'input'" in text, f"probe did not refuse {name}")

    # Lean with a false control. The restored proof is the checked file itself.
    proof = PROOF.read_text()
    code = re.sub(r"/-.*?-/|--[^\n]*", "", proof, flags=re.S)
    for word in ("sorry", "admit", "axiom", "native_decide", "partial", "unsafe"):
        require(re.search(r"\b" + word + r"\b", code) is None, f"proof uses {word}")
    text = run("lean", [ROOT / ".raven/raven", "lean", "prove", PROOF])
    require("warning" not in text.lower() and "sorryAx" not in text, "the proof is not clean")
    broken = work / "TerminalInputFalse.lean"
    broken.write_text(proof.replace("end TerminalInput", "example : fits 256 1 = true := by decide\n\nend TerminalInput"))
    text = run("lean-false", [ROOT / ".raven/raven", "lean", "prove", broken], expect_fail=True)
    require("decide" in text, f"the false statement failed for another reason\n{text}")

    # Public consumer with checked memory in both modes.
    for mode in check_modes.select(("-debug", "-o:speed")):
        text = run("consumer" + mode.replace(":", "-"), [
            "odin", "test", HERE / "consumer", "-vet", mode, "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
            "-define:ODIN_TEST_THREADS=1", f"-out:{work}/consumer{mode.replace(':', '-')}"])
        require(re.search(rf"Finished {CONSUMER_TESTS} tests", text), "consumer test count changed")

    # Quint witnesses and seeded traces.
    run("quint-check", [ROOT / ".raven/raven", "quint", "check", MODEL])
    traces = work / "traces"
    traces.mkdir()
    keep = evidence / "traces"
    keep.mkdir()
    run("quint-witnesses", ["quint", "test", MODEL, "--backend", "rust", "--match=_run$", "--seed=12345",
                            "--out-itf", keep / "{test}.itf.json"])
    witnesses = sorted(keep.glob("*_run*.itf.json"))
    require(len(witnesses) == WITNESSES, f"expected {WITNESSES} witness traces, found {len(witnesses)}")
    run("quint-safe", ["quint", "run", MODEL, "--backend", "rust", "--invariant=safe", "--max-samples=1000",
                       "--max-steps=16", "--seed=12345", "--verbosity=1"])
    for seed in SEEDS:
        run(f"quint-seed-{seed}", ["quint", "run", MODEL, "--backend", "rust", "--invariant=safe", "--max-samples=1",
                                   "--max-steps=16", f"--seed={seed}", "--out-itf", keep / f"seed-{seed}.itf.json"])
    seeded = sorted(keep.glob("seed-*.itf.json"))
    require(len(seeded) == len(SEEDS), "a seeded trace is missing")

    vet = "-vet-packages:main,tui,terminalinput"
    clean = work / "replay-clean"
    run("replay-build", ["odin", "build", HERE / "replay", "-vet", vet, check_modes.tool(), f"-out:{clean}"])
    text = run("replay-clean", [clean, *witnesses, *seeded])
    require(f"Replayed {len(witnesses) + len(seeded)} traces" in text, "replay count changed")

    # Each mutant changes one production decision in a private copy.
    for name, file, old, new, witness, field, step, action in MUTANTS:
        tree = work / ("mutant-" + name)
        tree.mkdir()
        shutil.copytree(ROOT / "odin", tree / "odin", ignore=shutil.ignore_patterns(".raven", "*.bin"), symlinks=True)
        (tree / "vendor").symlink_to(ROOT / "vendor")
        (tree / "examples").symlink_to(ROOT / "examples")
        shutil.copytree(HERE / "replay", tree / "tests/terminal_input/replay")
        source = tree / "odin" / file
        production = source.read_text()
        require(production.count(old) == 1, f"mutant {name} must match one place")
        source.write_text(production.replace(old, new))
        binary = work / ("replay-" + name)
        run("mutant-build-" + name, ["odin", "build", tree / "tests/terminal_input/replay", check_modes.tool(),
                                     f"-out:{binary}"], cwd=tree)
        trace = [p for p in witnesses if p.name.startswith(witness)]
        require(len(trace) == 1, f"witness {witness} is missing")
        text = run("mutant-" + name, [binary, *trace], expect_fail=True)
        require(f"step {step} action {action} kind STATE_MISMATCH" in text and f"field {field}:" in text,
                f"mutant {name} must first differ at step {step} in {field}\n{text}")

    # The shipped entry point on headless PTYs, with the unchanged status view checks.
    plain = []
    for mode in check_modes.select(("-debug", "-o:speed")):
        label = mode.replace(":", "-")
        binary = work / ("noko" + label)
        run("cli-build" + label, ["python", "-IB", str(ROOT / "scripts/noko_artifact.py"), "build", "--", "odin", "build", "odin/cmd/noko", "-vet", vet, mode, f"-out:{binary}"])
        isolated = work / ("home" + label)
        isolated.mkdir()
        env = {"PATH": os.environ["PATH"], "LANG": "C", "HOME": str(isolated), "XDG_CONFIG_HOME": str(isolated),
               "XDG_DATA_HOME": str(isolated), "XDG_STATE_HOME": str(isolated), "XDG_CACHE_HOME": str(isolated),
               "TMPDIR": str(isolated), "TMP": str(isolated), "TEMP": str(isolated)}
        run("cli-tui" + label, [sys.executable, "-B", "tests/tui.py", binary, work / ("store" + label)], env=env)
        private = work / ("pty" + label)
        private.mkdir()
        run("cli-input" + label, [sys.executable, "-B", HERE / "pty_check.py", binary, private])
        plain.append((private / "plain.txt").read_bytes())
    if len(plain) > 1:
        require(plain[0] == plain[1], "plain output differs between modes")
    print(f"terminal input: {CONSUMER_TESTS} consumer tests per mode, {len(witnesses)} witnesses, "
          f"{len(seeded)} seeded traces, {len(MUTANTS)} mutants rejected, 8 PTY cases per mode")


main()
