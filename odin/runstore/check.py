"""Supplement the Riela proof, package tests and 1,000 public API replays."""
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
PACKAGE = ROOT / "odin/runstore"
TESTS = PACKAGE / "tests"
sys.path.insert(0, str(ROOT / "odin/runhost"))
from scratch import active_run, fixture_cwd
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
DIRECTED = {
    "finish": "acquire contend create beforeSelect reserve stale dispatch late complete inspect",
    "interrupted": "acquire create loseAck resolve takeover dispatch complete",
    "replace": "acquire create reserve close takeover dispatch close takeover inspect",
    "terminal": "acquire create reserve dispatch complete close takeover damage inspect",
    "missed": "acquire create loseAckMiss resolve takeover reserve dispatch completeOk inspect",
    "succeeded": "acquire create reserve dispatch completeOk inspect"
}


def statfs_binding(source):
    """True when arm64 binds the plain fstatfs, every other target the 64-bit
    inode symbol, and nothing else in `source` binds either."""
    choice = re.search(r"^when ODIN_ARCH == \.arm64 \{\n(.*?)^\} else \{\n(.*?)^\}", source, re.M | re.S)
    symbol = re.compile(r'link_name="(fstatfs[^"]*)"')
    return (choice is not None and symbol.findall(choice[1]) == ["fstatfs"] and
            symbol.findall(choice[2]) == ["fstatfs$INODE64"] and len(symbol.findall(source)) == 2)


def statfs_controls():
    """The binding, and that the guard refuses the unconditional symbol and the
    swapped choice."""
    source = (PACKAGE / "io_darwin.odin").read_text()
    if not statfs_binding(source):
        raise ValueError("the fstatfs symbol is not chosen by target")
    unconditional = re.sub(r"^when ODIN_ARCH == \.arm64 \{\n.*?^\} else \{\n.*?^\}",
                           'foreign libc {\n @(link_name="fstatfs") io_fstatfs :: proc "c" () ---\n}',
                           source, flags=re.M | re.S)
    swapped = source.replace("ODIN_ARCH == .arm64", "ODIN_ARCH != .arm64")
    for what, control in (("unconditional", unconditional), ("swapped", swapped)):
        if control == source or statfs_binding(control):
            raise ValueError("the %s fstatfs binding passes" % what)


def main():
    os.chdir(ROOT)
    statfs_controls()
    evidence = Path(tempfile.mkdtemp(prefix="runstore-check.", dir=ROOT / ".raven"))
    print(evidence, flush=True)
    scratch = active_run()
    binaries = Path(tempfile.mkdtemp(prefix="runstore-bin-", dir=scratch)) if scratch else evidence

    def run(name, *args, cwd=None, **extra):
        log = evidence / (name + ".log")
        with log.open("x") as output:
            result = subprocess.run(args, stdout=output, stderr=subprocess.STDOUT,
                                    timeout=900, env=dict(os.environ, **extra), cwd=cwd or ROOT)
        print(name, "exit", result.returncode, flush=True)
        if result.returncode:
            raise RuntimeError(log.read_text()[-1200:])
        return log.read_text()

    def require(ok, detail):
        if not ok:
            raise ValueError(detail)

    deps = ROOT / ".agents/skills/odin-package-design/scripts/deps.py"
    for name in ("production", "replay", "consumer"):
        package = PACKAGE if name == "production" else PACKAGE / name
        required = "odin/runstate" if name == "production" else "odin/runstore"
        rule = ["--require", "vendor/raven/quint-odin"] if name == "replay" else ["--forbid", "vendor/raven"]
        run(name + "-deps", sys.executable, "-B", deps, package, "--require", required,
            "--forbid", "odin/flowapi", "--forbid", "odin/cmd", *rule)

    pub = PACKAGE / "publication.qnt"
    run("publication-types", "quint", "typecheck", pub)
    witnesses = run("publication", "quint", "test", pub, "--backend", "rust", "--match", "_run$")
    require("6 passing" in witnesses, "missing publication witness")
    bounds = run("publication-samples", "quint", "run", pub, "--backend", "rust",
                 "--invariant", "safe", "--max-steps", "60", "--max-samples", "1000", "--seed", "12345")
    require("No violation found" in bounds, "missing publication invariant result")

    named = evidence / "named"
    named.mkdir()
    run("directed", "quint", "test", PACKAGE / "model.qnt", "--backend", "rust",
        "--match", "_run$", "--out-itf", named / "{test}-{seq}.itf.json")
    traces = {}
    for key, sequence in DIRECTED.items():
        path, = named.glob(key + "_run-*.itf.json")
        states = json.loads(path.read_text())["states"]
        require([s["inp"]["op"] for s in states] == ["init", *sequence.split()], key)
        traces[key] = path

    lean = run("lean-path", "mise", "which", "lean").strip()
    proofs = PACKAGE / "proofs"
    run("compile", lean, "-R", proofs, "-o", evidence / "Runstore.olean", proofs / "Runstore.lean")
    sizes = run("sizes", lean, "--run", TESTS / "Sizes.lean", LEAN_PATH=str(evidence)).splitlines()
    require(len(sizes) == 4102 and len(set(sizes)) == len(sizes), "size oracle incomplete")
    for mode in check_modes.select(("none", "speed")):
        def build(name, suffix="", *defines):
            output = binaries / (name + suffix + "-" + mode)
            run("build-" + output.name, "odin", "build", PACKAGE / name,
                "-vet", "-o:" + mode, "-out:" + str(output), *defines)
            return output

        consumer = build("consumer")
        pausing = build("consumer", "-cut", "-define:RUNSTORE_CUT_PAUSE=true")
        native = run("sizes-" + mode, consumer, "vectors").splitlines()
        require(native == sizes, mode + " size differential")
        raced = run("contention-" + mode, sys.executable, "-B", TESTS / "contention.py", consumer, evidence)
        require(raced.splitlines() == [kind + " busy=1 committed=1 stale=1 reopens=2"
                                      for kind in ("release", "kill")], "missing contention evidence")
        cut = run("cuts-" + mode, sys.executable, "-B", TESTS / "cuts.py", consumer, evidence)
        require("cuts passed" in cut.splitlines() and "terminal rev=31" in cut, "missing cut evidence")
        linked = run("publication-link-" + mode, sys.executable, "-B", TESTS / "publication_link.py", consumer, evidence,
                     pausing)
        require("publication linked" in linked.splitlines(), "missing publication linkage")
        runner = build("replay")
        replayed = run("directed-" + mode, runner, *traces.values(), cwd=fixture_cwd())
        require("Replayed 6 traces (runstore) leaks=0 bad_frees=0" in replayed.splitlines(), "missing replay")
        controls = run("controls-" + mode, sys.executable, "-B", PACKAGE / "replay_control.py",
                       runner, traces["finish"], evidence / ("controls-" + mode))
        require(controls.count("exit 1") == 4 and controls.count("exit 0") == 2, "missing control")

    mutations = run("mutation", sys.executable, "-B", TESTS / "mutations.py",
                    evidence / "mutations", traces["replace"])
    require(mutations.count("-mutant 1") == 3 and mutations.count("-restored 0") == 3,
            "missing mutation evidence")
    print("Runstore format sizes, directed replays, contention and mutation controls passed")


if __name__ == "__main__":
    main()
