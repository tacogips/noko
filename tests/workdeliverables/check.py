"""Gate for work deliverables: package boundaries, the Lean proof, unit tests,
the in-process consumer on real private directories in checked and speed builds,
then the model and processes suites, each with its own private RAVEN_RUN_DIR.
Run through `raven builds run`. Complete logs stay under .raven. Nothing here
uses the network, a provider or user state."""
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
PKG = ROOT / "odin/workdeliverables"
TESTS = ROOT / "tests/workdeliverables"
HAKO = ROOT / "vendor/hako/.raven/libhako_sqlite.a"


def main():
    os.chdir(ROOT)
    scratch_root = os.environ.get("RAVEN_RUN_DIR")
    if not scratch_root:
        sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
    (ROOT / ".raven").mkdir(exist_ok=True)
    evidence = Path(tempfile.mkdtemp(prefix="work-deliverables-check.", dir=ROOT / ".raven"))
    work = Path(tempfile.mkdtemp(prefix="work-deliverables-bin.", dir=scratch_root))
    print("evidence", evidence.relative_to(ROOT), flush=True)
    summary = {"steps": []}

    def run(name, argv, timeout=1800, expected_exit=0):
        log = evidence / (name + ".log")
        with log.open("x") as output:
            result = subprocess.run([str(a) for a in argv], stdout=output, stderr=subprocess.STDOUT,
                                    timeout=timeout, env=dict(os.environ), cwd=ROOT)
        text = log.read_text(errors="replace")
        summary["steps"].append({"name": name, "exit": result.returncode, "log": str(log.relative_to(ROOT))})
        print(name, "exit", result.returncode, flush=True)
        if result.returncode != expected_exit:
            (evidence / "summary.json").write_text(json.dumps(summary, indent=2))
            raise RuntimeError(name + " failed:\n" + text[-2000:])
        return text

    def require(ok, detail):
        if not ok:
            raise ValueError(detail)

    require(HAKO.is_file(), "missing Hako archive, run build:hako-sqlite")

    deps = ROOT / ".agents/skills/odin-package-design/scripts/deps.py"
    shared = ["odin/adapter", "vendor/miko", "odin/cmd", "odin/aicli", "odin/flowapi", "odin/runhost",
              "odin/runstore", "odin/runstate", "odin/tui", "odin/planhost", "vendor/raven", "vendor/hako"]

    def forbid(paths):
        return [arg for path in paths for arg in ("--forbid", path)]

    run("deps-pure", [sys.executable, "-B", deps, PKG, *forbid([PKG / "store", ROOT / "odin/workboard/store", *shared])])
    run("deps-store", [sys.executable, "-B", deps, PKG / "store", "--require", PKG,
                       "--require", ROOT / "odin/workboard/store",
                       *forbid([p for p in shared if p != "vendor/hako"])])
    forbidden = run("deps-store-negative", [sys.executable, "-B", deps, PKG / "store",
                                            "--forbid", ROOT / "odin/workboard/store"], expected_exit=1)
    require("forbidden odin/workboard/store" in forbidden.splitlines(), "store dependency probe missed its control")
    for source in sorted(PKG.glob("*.odin")):
        text = source.read_text()
        require(re.search(r"^\s*foreign\s+(import|\w+\s*\{)", text, re.M) is None,
                f"{source.name} imports foreign code")
        require(re.search(r'^\s*import\s+(\w+\s+)?"(core:(os|sys|time)|vendor:|base:intrinsics)', text, re.M) is None,
                f"{source.name} imports host facilities")

    lean = PKG / "proofs/WorkDeliverables.lean"
    code = "\n".join(line for line in lean.read_text().splitlines() if not line.lstrip().startswith("--"))
    for banned in ("sorry", "admit", "axiom", "native_decide"):
        require(re.search(r"\b" + banned + r"\b", code) is None, "proof uses " + banned)
    run("lean", [ROOT / ".raven/raven", "lean", "prove", lean])

    for mode in check_modes.select(("none", "speed")):
        for package in ("odin/workdeliverables", "odin/workcli", "odin/workplan", "odin/operator"):
            run("test-" + package.split("/")[1] + "-" + mode,
                ["odin", "test", package, "-vet", f"-o:{mode}",
                 "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", f"-out:{work}/t-{package.split('/')[1]}-{mode}"])

    for mode, extra in check_modes.select((("none", ["-debug"]), ("speed", []))):
        binary = work / ("consumer-" + mode)
        run("consumer-build-" + mode, ["odin", "build", TESTS / "consumer", "-vet",
                                       "-vet-packages:main,workboard,store,workdeliverables,workdeliverables_store",
                                       f"-o:{mode}", *extra, f"-out:{binary}"])
        private = work / ("consumer-scratch-" + mode)
        private.mkdir(mode=0o700)
        os.chmod(private, 0o700)
        out = run("consumer-run-" + mode, [binary, private])
        require("workdeliverables consumer ok" in out, "consumer did not finish")

    for name, limit in (("model", 7200), ("processes", 3600)):
        script = TESTS / name / "check.py"
        require(script.is_file(), "missing suite " + str(script.relative_to(ROOT)))
        suite_dir = work / ("suite-" + name)
        suite_dir.mkdir(mode=0o700)
        os.chmod(suite_dir, 0o700)
        log = evidence / ("suite-" + name + ".log")
        with log.open("x") as output:
            result = subprocess.run([sys.executable, "-B", str(script)], stdout=output,
                                    stderr=subprocess.STDOUT, timeout=limit, cwd=ROOT,
                                    env=dict(os.environ, RAVEN_RUN_DIR=str(suite_dir),
                                             PYTHONDONTWRITEBYTECODE="1"))
        text = log.read_text(errors="replace")
        summary["steps"].append({"name": "suite-" + name, "exit": result.returncode,
                                 "log": str(log.relative_to(ROOT))})
        print("suite-" + name, "exit", result.returncode, str(log.relative_to(ROOT)), flush=True)
        if result.returncode != 0:
            (evidence / "summary.json").write_text(json.dumps(summary, indent=2))
            raise RuntimeError("suite-" + name + " failed:\n" + text[-2000:])

    (evidence / "summary.json").write_text(json.dumps(summary, indent=2))
    print("work deliverables check passed", (evidence / "summary.json").relative_to(ROOT))


if __name__ == "__main__":
    try:
        main()
    except (RuntimeError, ValueError) as error:
        print(error, file=sys.stderr)
        sys.exit(1)
