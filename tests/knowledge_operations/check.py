"""Gate for the durable `noko knowledge` add, update and search commands.

Usage: check.py NOKO_SPEED_BINARY

Package and source boundaries of the profile adapter and the search engine,
the Lean rejection proof, native tests in checked and speed modes with fatal
bad memory, the Quint model with named witnesses and fixed seeds replayed
through the production decision and publication, a seeded defect that must
fail at the rejection witness (with a minimized trace and a clean replay), and
real processes over private homes in debug and speed builds.

Run through `.raven/raven builds run` so RAVEN_RUN_DIR is private scratch.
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
TESTS = ROOT / "tests/knowledge_operations"
CLI = ROOT / "odin/knowledgecli"
PROFILE = CLI / "profile"
ENGINE = ROOT / "odin/searchindex/engine"
CLI_TEST = CLI / "knowledgecli_test.odin"
SCRATCH_LOOP = (
    'scratch_root :: proc() -> string {\n'
    '\tfor name in ([]cstring{"TMPDIR", "RAVEN_RUN_DIR"}) {\n'
    '\t\tv := posix.getenv(name)\n'
)
SEEDS = 20
STEPS = 30
WITNESSES = 4
MUTANT = "drop_on_reject"
MUTANT_WITNESS = "reject_keeps_document_run"
MUTANT_FIELD = "doc1.live"
FAULT = "fail_before_rename"
VET_PACKAGES = "main,knowledgecli,profile,searchindex_engine"


def environment_boundary(source, text):
    if source == CLI_TEST:
        if not text.startswith("#+test\n") or text.count("\n" + SCRATCH_LOOP) != 1:
            return False
        text = text.replace("\n" + SCRATCH_LOOP, "", 1)
    return "getenv" not in text


def main():
    faults = fault_controls.wanted("verify:knowledge-operations", [
        *fault_controls.defines("KNOWLEDGE_MUTANT", (MUTANT,), "odin/knowledge"),
        *fault_controls.defines("KNOWLEDGECLI_MUTANT", (FAULT,), "odin/knowledgecli"),
    ])
    os.chdir(ROOT)
    scratch_root = os.environ.get("RAVEN_RUN_DIR")
    if len(sys.argv) != 2 or not scratch_root:
        sys.exit("usage: run through .raven/raven builds run -- check.py NOKO")
    noko = Path(sys.argv[1]).resolve()
    (ROOT / ".raven").mkdir(exist_ok=True)
    evidence = Path(tempfile.mkdtemp(prefix="knowledge-operations.", dir=ROOT / ".raven"))
    work = Path(tempfile.mkdtemp(prefix="knowledge-operations-bin.", dir=os.path.realpath(scratch_root)))
    print("evidence", evidence.relative_to(ROOT), flush=True)

    def private(name):
        path = work / name
        path.mkdir(mode=0o700)
        os.chmod(path, 0o700)
        return path

    def run(name, argv, env=None, expect_fail=False):
        log = evidence / (name + ".log")
        with log.open("x") as output:
            done = subprocess.run([str(a) for a in argv], stdout=output, stderr=subprocess.STDOUT,
                                  timeout=3600, env=dict(os.environ, **(env or {})), cwd=ROOT)
        text = log.read_text(errors="replace")
        print(name, "exit", done.returncode, "(expected failure)" if expect_fail else "", flush=True)
        if (done.returncode != 0) != expect_fail:
            raise RuntimeError(f"{name} exit {done.returncode}:\n{text[-2000:]}")
        return text

    def require(ok, detail):
        if not ok:
            raise ValueError(detail)

    # Package boundaries, transitive.
    deps = [sys.executable, "-B", ROOT / ".agents/skills/odin-package-design/scripts/deps.py"]

    def bounded(name, package, require_dirs=(), forbid_dirs=()):
        argv = [*deps, package]
        for item in require_dirs:
            argv += ["--require", item]
        for item in forbid_dirs:
            argv += ["--forbid", item]
        run("deps-" + name, argv)

    outside = ["odin/workboard", "odin/cmd", "odin/adapter", "vendor/miko"]
    bounded("profile", PROFILE, forbid_dirs=["odin/knowledge", "odin/searchindex", "vendor", *outside[:3]])
    bounded("engine", ENGINE, ["odin/searchindex/policy", "vendor/hako/search"],
            ["odin/retrieval", "odin/knowledge", *outside])
    bounded("cli", CLI, [ENGINE, PROFILE], ["odin/retrieval", *outside])
    bounded("replay", TESTS / "replay", ["odin/knowledge", CLI, ENGINE, "vendor/raven/quint-odin"], ["odin/workboard"])
    bounded("inspect", TESTS / "inspect", ["odin/knowledge", "odin/knowledge/store", ENGINE], ["odin/workboard"])

    # The profile adapter is the only environment reader of these commands.
    for source in sorted(CLI.glob("*.odin")) + sorted(ENGINE.glob("*.odin")):
        require(environment_boundary(source, source.read_text()), f"{source.name} reads the environment outside its boundary")
    test_source = CLI_TEST.read_text()
    for label, path, changed in (
            ("second lookup", CLI_TEST, test_source.replace(SCRATCH_LOOP, SCRATCH_LOOP + '\t\t_ = posix.getenv(name)\n')),
            ("missing test directive", CLI_TEST, test_source.removeprefix("#+test\n")),
            ("different variables", CLI_TEST, test_source.replace('"RAVEN_RUN_DIR"', '"HOME"')),
            ("production source", CLI / "knowledgecli.odin", test_source)):
        require(not environment_boundary(path, changed), f"environment boundary accepted {label}")
    profile_text = "".join(p.read_text() for p in sorted(PROFILE.glob("*.odin")))
    require(profile_text.count("getenv(") == 1 and 'getenv("HOME")' in profile_text, "profile reads only HOME")
    for word in ("core:os", "core:net", "execvp", "fork(", "posix_spawn", "system(", "/Users", "/Volumes", "/tmp"):
        require(word not in profile_text, f"profile mentions {word}")

    lean = ROOT / "odin/knowledge/proofs/Operations.lean"
    code = "\n".join(line for line in lean.read_text().splitlines() if not line.lstrip().startswith("--"))
    for banned in ("sorry", "admit", "axiom", "native_decide", "unsafe", "implemented_by"):
        require(re.search(r"\b" + banned + r"\b", code) is None, "proof uses " + banned)
    run("lean", [sys.executable, "-B", ROOT / "scripts/migration/formal.py",
                 "group", "verify:knowledge-operations"])

    unit_tmp = private("unit-tmp")
    for package in ("odin/knowledge", "odin/knowledgecli", "odin/searchindex"):
        for mode in check_modes.select(("none", "speed")):
            name = f"unit-{Path(package).name}-{mode}"
            run(name, ["odin", "test", package, "-vet", f"-o:{mode}", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
                       "-define:ODIN_TEST_THREADS=1", f"-out:{work}/{name}"], env={"TMPDIR": str(unit_tmp)})

    # Quint model, named witnesses and fixed seeds.
    model = TESTS / "model.qnt"
    formal = (sys.executable, "-B", ROOT / "scripts/migration/formal.py", "--input", Path(__file__))
    run("quint-check", [*formal, ".raven/raven", "quint", "check", model])
    run("quint-witnesses", [*formal, "quint", "test", model, "--backend", "rust", "--match", "_run$",
                            "--out-itf", str(evidence / "{test}.itf.json")])
    traces = sorted(evidence.glob("*_run*.itf.json"))
    require(len(traces) >= WITNESSES, "expected a trace per named witness")
    for seed in range(1, SEEDS + 1):
        target = evidence / f"seed-{seed}.itf.json"
        run(f"quint-seed-{seed}", [*formal, "quint", "run", model, "--backend", "rust", "--invariant", "safe",
                                    "--max-steps", str(STEPS), "--max-samples", "1", "--seed", str(seed),
                                    "--out-itf", str(target)])
        traces.append(target)
    retained = TESTS / "regressions/drop_on_reject.itf.json"

    # Production replay: clean, then the seeded defect, its minimum, clean again.
    env = {"RAVEN_RUN_DIR": str(private("replay-scratch"))}
    clean, mutant = work / "replay-clean", work / "replay-mutant"
    run("replay-build-clean", ["odin", "build", TESTS / "replay", "-vet", check_modes.tool(), f"-out:{clean}"])
    run("replay-clean", [clean, *traces, retained], env=env)
    if faults:
        run("replay-build-mutant", ["odin", "build", TESTS / "replay", "-vet", check_modes.tool(),
                                    f"-define:KNOWLEDGE_MUTANT={MUTANT}", f"-out:{mutant}"])
        witness = [t for t in traces if t.name.startswith(MUTANT_WITNESS)]
        require(len(witness) == 1, "one rejection witness")
        for name, trace in (("witness", witness[0]), ("retained", retained)):
            text = run("mutant-" + name, [mutant, trace], env=env, expect_fail=True)
            require(MUTANT_FIELD in text, f"mutant did not differ in {MUTANT_FIELD} on the {name} trace")
        minimized = evidence / "minimized.itf.json"
        run("shrink", [ROOT / ".raven" / "raven", "quint", "shrink", witness[0], minimized, "--runner", mutant],
            env={"RAVEN_RUNNER_BIN": str(mutant), **env})
        require(MUTANT_FIELD in run("minimized-fails", [mutant, minimized], env=env, expect_fail=True),
                "minimized trace lost the difference")
        run("minimized-clean", [clean, minimized], env=env)

    # Real processes against debug and speed builds, plus the publication fault.
    def build_noko(*mode_flags):
        return ["odin", "build", "odin/cmd/noko", *mode_flags, "-vet", f"-vet-packages:{VET_PACKAGES}"]
    debug, fault = work / "noko-debug", work / "noko-fault"
    run("noko-build-debug", [*build_noko("-o:none", "-debug"), f"-out:{debug}"])
    if faults:
        run("noko-build-fault", [*build_noko(check_modes.tool()), f"-define:KNOWLEDGECLI_MUTANT={FAULT}", f"-out:{fault}"])
    for mode, binary, extra in check_modes.select((("debug", debug, ["-debug", "-o:none"]), ("speed", noko, ["-o:speed"]))):
        inspector = work / f"inspect-{mode}"
        run("inspect-build-" + mode, ["odin", "build", TESTS / "inspect", "-vet", *extra, f"-out:{inspector}"])
        out = run("cli-" + mode, [sys.executable, "-B", TESTS / "cli_check.py", binary, fault if faults else "-", inspector,
                                  private("cli-" + mode)])
        require("knowledge operation CLI checks ok" in out, "CLI checks did not finish")

    summary = {"witnesses": len(traces) - SEEDS, "seeds": SEEDS, "steps": STEPS}
    if faults:
        summary["mutant"] = MUTANT
    (evidence / "summary.json").write_text(json.dumps(summary, indent=2))
    print("knowledge operations check passed", evidence.relative_to(ROOT))


if __name__ == "__main__":
    try:
        main()
    except (RuntimeError, ValueError) as error:
        print(error, file=sys.stderr)
        sys.exit(1)
