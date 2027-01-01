#!/usr/bin/env python3
"""Gate for the console roots of `noko serve --graphql-public --graphql-console`.

Run by `verify:graphql-public-console` through `.raven/raven builds run` so
RAVEN_RUN_DIR names private scratch, with TMPDIR set to a private run
directory. Stages: package boundaries, Lean with compiled failure controls,
counted native tests in debug and speed, Quint witnesses and invariant,
production replay with three mutants and process acceptance against debug and
speed noko binaries. Every stage is a foreground command with a complete log.
"""
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
DEPS = ".agents/skills/odin-package-design/scripts/deps.py"
PACKAGE = "odin/publicconsole"
MODEL = f"{PACKAGE}/publicconsole.qnt"
PROOF = f"{PACKAGE}/proofs/PublicConsole.lean"
REPLAY = f"{PACKAGE}/replay"
SOURCE = f"{PACKAGE}/publicconsole.odin"
CLI = "tests/graphql_public_console/cli.py"
MODES = check_modes.select({"debug": "-debug", "speed": "-o:speed"})
VET_PACKAGES = "-vet-packages:main,webcli,webhost,localweb,webgraphql,webdispatch,consolegraphql,publicconsole"
RUNS = ["inventory", "refusal", "storeFailure", "noSources", "drift", "overflow"]
# name -> (production text, mutated text, witness that must diverge at row 1)
MUTANTS = {
    "launch_cap": ("\treturn total\n", "\treturn min(total, cv.MAX_KEYS)\n", "inventory"),
    "empty_on_failure": (" || !f.store_ok", "", "storeFailure"),
    "overview_without_sources": ("sources > 0\n", "sources >= 0\n", "noSources"),
}
# name -> (proof text, mutated text), each of which must stop the proof
PROOF_CONTROLS = {
    "dropped_grant": ("g.composite && g.console && g.store", "g.composite && g.store"),
    "dropped_store_guard": (" && r.storeOk", ""),
    "capped_rows": ("def shown (total : Nat) : Nat := total", "def shown (total : Nat) : Nat := min total 32"),
}


def declared(path, pattern="*_test.odin"):
    sources = "".join(p.read_text() for p in sorted((ROOT / path).glob(pattern)))
    return re.findall(r"^@\(test\)\n(\w+) ::", sources, re.M)


def main():
    faults = fault_controls.wanted("verify:graphql-public-console", [
        (name, SOURCE, old) for name, (old, *_) in MUTANTS.items()
    ])
    if not os.environ.get("RAVEN_RUN_DIR"):
        sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
    os.chdir(ROOT)
    run_dir = Path(os.environ["RAVEN_RUN_DIR"]).resolve(strict=True)
    work = Path(tempfile.mkdtemp(prefix="publicconsole.", dir=run_dir))
    logs = Path(tempfile.mkdtemp(prefix="graphql-public-console-logs.", dir=ROOT / ".raven"))
    print("logs", logs, flush=True)
    counter = [0]

    def run(label, command, fails=False, timeout=1800):
        counter[0] += 1
        log = logs / f"{counter[0]:02d}-{label}.log"
        with log.open("x") as output:
            result = subprocess.run([str(c) for c in command], stdout=output, stderr=subprocess.STDOUT,
                                    stdin=subprocess.DEVNULL, timeout=timeout, cwd=ROOT)
        text = log.read_text(errors="replace")
        good = (result.returncode != 0) if fails else (result.returncode == 0)
        print(f"{'ok  ' if good else 'FAIL'} {label}: exit {result.returncode} log {log}", flush=True)
        if not good:
            print(text[-6000:])
            sys.exit(1)
        return text

    def deps(label, entry, require=(), forbid=()):
        command = ["python", "-B", DEPS, entry]
        for path in require:
            command += ["--require", path]
        for path in forbid:
            command += ["--forbid", path]
        run("deps-" + label, command)

    deps("publicconsole", PACKAGE, require=["odin/consoleview"],
         forbid=["odin/webhost", "odin/webcli", "odin/cmd", "odin/instances", "odin/runhost", "odin/runstore",
                 "odin/flowplan", "vendor/hako", "vendor/odin-graphql"])
    deps("webhost", "odin/webhost", forbid=["odin/webcli", "odin/cmd", "odin/runhost", "odin/runstore"])
    deps("cmd", "odin/cmd/noko", require=[PACKAGE, "odin/consolegraphql", "odin/webdispatch"])

    run("lean", [".raven/raven", "lean", "prove", PROOF])
    proof = (ROOT / PROOF).read_text()
    stripped = re.sub(r"/-.*?-/|--[^\n]*", "", proof, flags=re.S)
    for hole in ("sorry", "admit", "axiom", "native_decide", "unsafe", "implemented_by", "extern"):
        if re.search(rf"\b{hole}\b", stripped):
            sys.exit(f"proof mentions {hole}")
    controls = work / "proof"
    # An unchanged copy must still prove, so that a control fails for its change.
    for name, change in {"unchanged": None, **PROOF_CONTROLS}.items():
        (controls / name).mkdir(parents=True)
        copy = controls / name / "PublicConsole.lean"
        text = proof
        if change is not None:
            if text.count(change[0]) != 1:
                sys.exit(f"proof control {name} no longer names one decision")
            text = text.replace(*change)
        copy.write_text(text)
        output = run(f"lean-{name}", [".raven/raven", "lean", "prove", copy], fails=change is not None)
        if change is not None and "PublicConsole.lean" not in output:
            sys.exit(f"proof control {name} did not fail in the proof")

    natives = {
        PACKAGE: ("publicconsole", declared(PACKAGE), False),
        "odin/consolegraphql": ("consolegraphql", declared("odin/consolegraphql"), False),
        "odin/webcli": ("webcli", declared("odin/webcli"), False),
        "odin/webhost": ("webhost", declared("odin/webhost"), False),
        "odin/cmd/noko": ("main", declared("odin/cmd/noko", "web_console_darwin_test.odin")
                          + declared("odin/cmd/noko", "web_dispatch_darwin_test.odin"), True),
    }
    for path, (package, names, selected) in natives.items():
        if not names:
            sys.exit(f"no tests found for {package}")
        for mode, option in MODES.items():
            command = ["odin", "test", path, "-vet", VET_PACKAGES, option, "-define:ODIN_TEST_THREADS=1",
                       "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", f"-out:{work}/{package}-{mode}"]
            if selected:
                command.append("-define:ODIN_TEST_NAMES=" + ",".join(f"{package}.{name}" for name in names))
            text = run(f"test-{package}-{mode}", command)
            if not re.search(rf"Finished {len(names)} tests?\b", text):
                sys.exit(f"{package} {mode} did not finish {len(names)} tests")

    traces = work / "traces"
    traces.mkdir()
    run("quint-check", [".raven/raven", "quint", "check", MODEL])
    run("quint-runs", ["quint", "test", MODEL, "--main=publicconsole", "--match=_run$", "--backend", "rust",
                       "--seed=12345", "--out-itf", f"{traces}/{{test}}.itf.json"])
    run("quint-invariant", ["quint", "run", MODEL, "--main=publicconsole", "--invariant=safe",
                            "--max-samples=2000", "--max-steps=20", "--seed=12345", "--backend", "rust",
                            "--verbosity=1"])
    witnesses = [traces / f"{name}_run.itf.json" for name in RUNS]
    if sorted(traces.glob("*.itf.json")) != sorted(witnesses):
        sys.exit("witness traces differ from the required set")

    replay = work / "replay"
    run("replay-build", ["odin", "build", REPLAY, *check_modes.plain(), "-vet", f"-out:{replay}"])
    run("replay", [replay, *witnesses])

    for name, (old, new, witness) in MUTANTS.items() if faults else ():
        tree = work / name
        shutil.copytree(ROOT / "odin/consoleview", tree / "odin/consoleview",
                        ignore=shutil.ignore_patterns("*_test.odin", "replay", "proofs", "__pycache__"))
        shutil.copytree(ROOT / PACKAGE, tree / PACKAGE, ignore=shutil.ignore_patterns("*_test.odin", "proofs"))
        source = tree / SOURCE
        text = source.read_text()
        if text.count(old) != 1:
            sys.exit(f"mutant {name} no longer names one production decision")
        source.write_text(text.replace(old, new))
        exe = work / f"replay-{name}"
        run(f"mutant-build-{name}", ["odin", "build", tree / REPLAY, *check_modes.plain(), f"-out:{exe}"])
        trace = traces / f"{witness}_run.itf.json"
        output = run(f"mutant-{name}", [exe, trace], fails=True)
        if f"MISMATCH {trace} row 1:" not in output:
            sys.exit(f"mutant {name} did not diverge at its row")

    binaries = []
    for mode, option in MODES.items():
        (work / mode).mkdir()
        run(f"noko-{mode}", ["python", "-IB", str(ROOT / "scripts/noko_artifact.py"), "build", "--", "odin", "build",
                             "odin/cmd/noko", "-vet", VET_PACKAGES, option, f"-out:{work}/{mode}/noko"])
        binaries.append(work / mode / "noko")
    fixtures = work / "cli"
    fixtures.mkdir(mode=0o700)
    print(run("cli", ["python", "-B", CLI, fixtures, *binaries]), end="")
    print("graphql-public-console gate ok; logs", logs)


if __name__ == "__main__":
    main()
