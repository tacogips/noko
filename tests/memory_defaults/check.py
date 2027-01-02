"""Gate for legacy memory defaults, payload files and version output.

Package boundaries, the Lean policy proof without holes, counted CLI unit tests
in checked and speed modes with fatal bad memory, Quint witnesses and
fixed-seed traces replayed through the production policy with one targeted
mutant each, and real `noko memory` processes over isolated fixture homes.

Run through `.raven/raven builds run` so RAVEN_RUN_DIR is private scratch.
Complete logs stay under .raven.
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
PKG = ROOT / "odin/memoryrecords"
STORE = PKG / "store"
CLI = ROOT / "odin/memoryrecordcli"
TESTS = ROOT / "tests/memory_defaults"
ARCHIVE = ROOT / "vendor/hako/lib/libhako_sqlite.a"
UNIT_COUNT = 7
WITNESSES = ["explicit_precedence_run", "retire_explicit_run", "save_creates_run", "unsafe_home_run",
             "both_payloads_run", "absent_metadata_run", "output_text_run"]
# mutant: (witness that must diverge, replay field that must differ)
CONTROLS = {
    "auto_create_metadata": ("absent_metadata_run", "dir_effect"),
    "retire_ambient": ("retire_explicit_run", "outcome"),
    "allow_both_payloads": ("both_payloads_run", "outcome"),
    "allow_output_text": ("output_text_run", "outcome"),
}
SEEDS = 10
STEPS = 25


def require(ok, detail):
    if not ok:
        raise ValueError(detail)


def main():
    faults = fault_controls.wanted("verify:legacy-memory", fault_controls.defines(
        "LEGACY_MEMORY_MUTANT", CONTROLS, "odin/memoryrecordcli"))
    os.chdir(ROOT)
    scratch = os.environ.get("RAVEN_RUN_DIR")
    if not scratch:
        sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
    (ROOT / ".raven").mkdir(exist_ok=True)
    evidence = Path(tempfile.mkdtemp(prefix="legacy-memory-check.", dir=ROOT / ".raven"))
    work = Path(tempfile.mkdtemp(prefix="legacy-memory-bin.", dir=os.path.realpath(scratch)))
    print("evidence", evidence.relative_to(ROOT), flush=True)

    def private(name):
        path = work / name
        path.mkdir(mode=0o700)
        os.chmod(path, 0o700)
        return path

    def run(name, argv, env=None, expect_fail=False):
        log = evidence / (name + ".log")
        with log.open("x") as output:
            result = subprocess.run([str(a) for a in argv], stdout=output, stderr=subprocess.STDOUT,
                                    timeout=1800, env=dict(os.environ, **(env or {})), cwd=ROOT)
        text = log.read_text(errors="replace")
        print(name, "exit", result.returncode, "(expected failure)" if expect_fail else "", flush=True)
        if (result.returncode == 0) == expect_fail:
            raise RuntimeError(f"{name} failed, complete log {log}\n{text[-3000:]}")
        return text

    require(ARCHIVE.is_file() and ARCHIVE.stat().st_size > 0, "the pinned Hako SQLite archive is missing")
    require((ROOT / ".raven/raven").exists(), ".raven/raven is missing, run noko:raven")

    deps = ROOT / ".agents/skills/odin-package-design/scripts/deps.py"
    run("deps-cli", [sys.executable, "-B", deps, CLI, "--require", PKG, "--require", STORE,
                     "--require", "odin/memorycli", "--forbid", "odin/cmd", "--forbid", "odin/adapter"])
    run("deps-store", [sys.executable, "-B", deps, STORE, "--require", PKG, "--forbid", CLI, "--forbid", "odin/cmd"])
    run("deps-noko", [sys.executable, "-B", deps, "odin/cmd/noko", "--require", CLI, "--require", "odin/memorycli"])
    run("deps-replay", [sys.executable, "-B", deps, TESTS / "replay", "--require", CLI,
                        "--require", "vendor/raven/quint-odin", "--forbid", "odin/cmd"])
    for source in sorted(STORE.glob("*.odin")) + sorted(CLI.glob("*.odin")):
        text = source.read_text()
        for word in ["system:sqlite", "libsqlite3", "turso", "libsql", "core:net", "execvp", "posix_spawn", "getenv"]:
            require(word not in text, f"{source.name} mentions {word}")
    require("libhako_sqlite.a" in (STORE / "sqlite_darwin.odin").read_text(), "the store must link the pinned archive")

    lean = TESTS / "proofs/Defaults.lean"
    code = "\n".join(line for line in lean.read_text().splitlines() if not line.lstrip().startswith("--"))
    for banned in ("sorry", "admit", "axiom", "native_decide", "unsafe", "implemented_by", "opaque"):
        require(re.search(r"\b" + banned + r"\b", code) is None, "proof uses " + banned)
    run("lean", [ROOT / ".raven/raven", "lean", "prove", lean])

    for mode in check_modes.select(("none", "speed")):
        out = run(f"unit-{mode}", ["odin", "test", CLI, "-vet", f"-o:{mode}",
                                   "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", "-define:ODIN_TEST_THREADS=1",
                                   f"-out:{work}/unit-{mode}"])
        require(re.search(rf"Finished {UNIT_COUNT} tests", out), f"unit did not run exactly {UNIT_COUNT} tests")

    model = TESTS / "defaults.qnt"
    run("quint-check", [ROOT / ".raven/raven", "quint", "check", model])
    out = run("quint-witnesses", ["quint", "test", model, "--backend", "rust", "--match", "_run$", "--seed=12345",
                                  "--out-itf", str(evidence / "{test}.itf.json")])
    require("passing" in out and "failing" not in out, "witness runs did not all pass")
    traces = {}
    for name in WITNESSES:
        found = sorted(evidence.glob(f"*{name}*.itf.json"))
        require(found, f"missing deterministic witness trace {name}")
        traces[name] = found[0]
    seeded = []
    for seed in range(1, SEEDS + 1):
        target = evidence / f"seed-{seed}.itf.json"
        run(f"quint-seed-{seed}", ["quint", "run", model, "--backend", "rust", "--invariant", "safe", "--max-steps",
                                   str(STEPS), "--max-samples", "1", "--seed", str(seed), "--out-itf", str(target)])
        seeded.append(target)
    # An init-only trace would replay vacuously.
    for trace in [*traces.values(), *seeded]:
        require(len(json.loads(trace.read_text())["states"]) > 1, f"trace {trace.name} has no step")

    replay_env = {"RAVEN_RUN_DIR": str(private("replay-scratch"))}
    replay = TESTS / "replay"
    clean = work / "replay-clean"
    run("replay-build-clean", ["odin", "build", replay, "-vet", check_modes.tool(), f"-out:{clean}"])
    run("replay-clean", [clean, *traces.values(), *seeded], env=replay_env)
    if faults:
        for mutant, (witness, field) in CONTROLS.items():
            binary = work / ("replay-" + mutant)
            run("replay-build-" + mutant, ["odin", "build", replay, check_modes.tool(),
                                           f"-define:LEGACY_MEMORY_MUTANT={mutant}", f"-out:{binary}"])
            out = run("control-" + mutant, [binary, traces[witness]], env=replay_env, expect_fail=True)
            require("field " + field in out, f"control {mutant} did not differ in {field}")
            minimized = evidence / f"minimized-{mutant}.itf.json"
            run("shrink-" + mutant, [ROOT / ".raven" / "raven", "quint", "shrink", traces[witness], minimized, "--runner", binary],
                env={"RAVEN_RUNNER_BIN": str(binary), **replay_env})
            run("minimized-" + mutant + "-fails", [binary, minimized], env=replay_env, expect_fail=True)
            run("minimized-" + mutant + "-clean", [clean, minimized], env=replay_env)

    for mode, extra in check_modes.select((("none", ["-debug"]), ("speed", []))):
        binary = work / f"noko-{mode}"
        run("noko-build-" + mode, ["python", "-IB", str(ROOT / "scripts/noko_artifact.py"), "build", "--", "odin", "build", "odin/cmd/noko", "-vet",
                                   "-vet-packages:main,memorycli,memoryrecords,memoryrecordstore,memoryrecordcli",
                                   f"-o:{mode}", *extra, f"-out:{binary}"])
        require("sqlite" not in run("linkage-" + mode, ["otool", "-L", binary]).lower(),
                "the executable loads a SQLite library")
        require("sqlite3_open_v2" in run("symbols-" + mode, ["nm", binary]), "the pinned SQLite is not linked in")
        out = run("cli-" + mode, [sys.executable, "-B", TESTS / "cli_check.py", binary, private("cli-" + mode)])
        require("legacy memory CLI checks ok" in out, "CLI checks did not finish")

    print("legacy memory check passed", evidence.relative_to(ROOT))


if __name__ == "__main__":
    try:
        main()
    except (RuntimeError, ValueError) as error:
        print(error, file=sys.stderr)
        sys.exit(1)
