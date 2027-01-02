"""Gate for the shared default application root (odin/approot).

Package boundaries and source rules, a portable type check, the Lean decision
proof without holes, counted unit tests in checked and speed modes with fatal
bad memory, real debug and -o:speed noko processes, and three targeted mutants
that the process tests must reject in a named case.

Run through `.raven/raven builds run` so RAVEN_RUN_DIR is private scratch.
Complete logs stay under .raven. No network, provider or user data.
"""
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
PKG = ROOT / "odin/approot"
TESTS = ROOT / "tests/default_root"
PROOF = PKG / "proofs/AppRoot.lean"
UNIT_COUNT = 8
THEOREMS = ["explicit_wins", "read_never_makes", "unsafe_never_enters", "walk_ready_all_private",
            "walk_read_makes_zero"]
# mutant: the process case that must reject it
MUTANTS = {"read_creates": "A", "accept_mode": "J", "env_ignored": "G"}
# Callers that must take the suffix and the walk from odin/approot.
CALLERS = ["odin/meshcli", "odin/memoryrecords/store"]
CALLER_FILES = ["odin/cmd/noko/" + name for name in
                ("providers_cli_darwin.odin", "model_cli_darwin.odin", "local_args.odin", "local_main.odin",
                 "default_profile_darwin.odin")]


def require(ok, detail):
    if not ok:
        raise ValueError(detail)


def without_help(text):
    """Source without comments and without multi-line help text."""
    text = re.sub(r"`[^`]*`", "``", text)
    return "\n".join(line.split("//")[0] for line in text.splitlines())


def source_rules():
    for source in sorted(PKG.glob("*.odin")):
        if source.name.endswith("_test.odin"):
            continue
        text = source.read_text()
        for word in ("getenv", "core:os", "core:net"):
            require(word not in text, f"{source.name} mentions {word}")
    pure = (PKG / "approot.odin").read_text()
    for word in ("core:sys", "foreign import"):
        require(word not in pure, f"approot.odin mentions {word}")
    files = [ROOT / name for name in CALLER_FILES]
    for package in CALLERS:
        files += [p for p in sorted((ROOT / package).glob("*.odin")) if not p.name.endswith("_test.odin")]
    for source in files:
        code = without_help(source.read_text())
        for word in ('"nokoapp"', ".noko/nokoapp"):
            require(word not in code, f"{source.relative_to(ROOT)} repeats {word}")


def main():
    faults = fault_controls.wanted("verify:default-root", fault_controls.defines(
        "APPROOT_MUTANT", MUTANTS, "odin/approot"))
    os.chdir(ROOT)
    scratch = os.environ.get("RAVEN_RUN_DIR")
    if not scratch:
        sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
    raven = ROOT / ".raven/raven"
    require(raven.exists(), ".raven/raven is missing, run noko:raven")
    evidence = Path(tempfile.mkdtemp(prefix="default-root-check.", dir=ROOT / ".raven"))
    work = Path(tempfile.mkdtemp(prefix="default-root.", dir=os.path.realpath(scratch)))
    (work / "tmp").mkdir(mode=0o700)
    env = dict(os.environ, TMPDIR=str(work / "tmp"), TMP=str(work / "tmp"), TEMP=str(work / "tmp"))
    print("evidence", evidence.relative_to(ROOT), flush=True)

    def run(name, argv, expect_fail=False):
        log = evidence / (name + ".log")
        with log.open("x") as output:
            result = subprocess.run([str(a) for a in argv], stdout=output, stderr=subprocess.STDOUT, env=env,
                                    cwd=ROOT, stdin=subprocess.DEVNULL, timeout=3600)
        print(name, "exit", result.returncode, "log", log.relative_to(ROOT),
              "(expected failure)" if expect_fail else "", flush=True)
        text = log.read_text(errors="replace")
        require((result.returncode != 0) == expect_fail, f"{name}: exit {result.returncode}\n{text[-3000:]}")
        return text

    deps = [sys.executable, "-B", ROOT / ".agents/skills/odin-package-design/scripts/deps.py"]
    forbidden = ["vendor", "odin/cmd", "odin/localconfig", "odin/providers", "odin/meshstore", "odin/meshcli",
                 "odin/memoryrecords"]
    run("deps-approot", [*deps, "odin/approot", *[a for p in forbidden for a in ("--forbid", p)]])
    for package in ["odin/cmd/noko", *CALLERS]:
        run("deps-" + package.replace("/", "-"), [*deps, package, "--require", "odin/approot"])
    source_rules()
    run("check-linux", ["odin", "check", PKG, "-no-entry-point", "-vet", "-target:linux_amd64"])

    code = "\n".join(line.split("--")[0] for line in re.sub(r"/-.*?-/", "", PROOF.read_text(), flags=re.S).splitlines())
    for banned in ("sorry", "admit", "axiom", "native_decide", "unsafe", "implemented_by", "opaque"):
        require(re.search(r"\b" + banned + r"\b", code) is None, "proof uses " + banned)
    for theorem in THEOREMS:
        require(re.search(r"\btheorem " + theorem + r"\b", code), "missing theorem " + theorem)
    run("lean", [raven, "lean", "prove", PROOF])

    for mode in check_modes.select(("none", "speed")):
        out = run(f"unit-{mode}", ["odin", "test", PKG, "-vet", f"-o:{mode}",
                                   "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", "-define:ODIN_TEST_THREADS=1",
                                   f"-out:{work}/unit-{mode}"])
        require(re.search(rf"Finished {UNIT_COUNT} tests", out), f"unit did not run exactly {UNIT_COUNT} tests")

    def private(name):
        path = work / name
        path.mkdir(mode=0o700)
        return path

    def cli(name, binary, expect_fail=False):
        return run("cli-" + name, [sys.executable, "-B", TESTS / "cli_check.py", binary, private("cli-" + name)],
                   expect_fail=expect_fail)

    vet = ["-vet", "-vet-packages:main,approot,meshcli,memoryrecordstore"]
    debug = work / "noko-debug"
    run("build-debug", ["odin", "build", "odin/cmd/noko", *vet, "-debug", f"-out:{debug}"])
    speed = None
    if check_modes.release():
        speed = work / "noko-speed"
        run("build-speed", [sys.executable, "-IB", ROOT / "scripts/noko_artifact.py", "build", "--", "odin", "build",
                            "odin/cmd/noko", *vet, "-o:speed", f"-out:{speed}"])
    for name, binary in check_modes.select((("debug", debug), ("speed", speed))):
        require("default root CLI checks ok (17 cases)" in cli(name, binary), "CLI checks did not finish")

    if faults:
        for mutant, case in MUTANTS.items():
            binary = work / ("noko-" + mutant)
            # A build failure raises here and never counts as a rejection.
            run("build-" + mutant, ["odin", "build", "odin/cmd/noko", "-debug", f"-define:APPROOT_MUTANT={mutant}",
                                    f"-out:{binary}"])
            out = cli(mutant, binary, expect_fail=True)
            require(f"FAIL case {case}:" in out, f"mutant {mutant} was not rejected by case {case}\n{out[-2000:]}")

    print("default root check passed", evidence.relative_to(ROOT))


if __name__ == "__main__":
    try:
        main()
    except (RuntimeError, ValueError) as error:
        print(error, file=sys.stderr)
        sys.exit(1)
