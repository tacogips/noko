"""Gate for the R5 task handover: package boundaries, the Lean proof, the public
API consumer on real private directories in checked and speed builds, and the
public decode and encode boundaries. It then requires and runs the publication,
model and processes suites, each with its own private RAVEN_RUN_DIR. Run through
`raven builds run` so RAVEN_RUN_DIR is a private scratch directory. Complete logs
and a summary stay under .raven. Nothing here uses the network, a provider or
user state."""
import json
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
PKG = ROOT / "odin/workboard"
TESTS = ROOT / "tests/workhandover"


def main():
    os.chdir(ROOT)
    scratch_root = os.environ.get("RAVEN_RUN_DIR")
    if not scratch_root:
        sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
    (ROOT / ".raven").mkdir(exist_ok=True)
    evidence = Path(tempfile.mkdtemp(prefix="work-handover-check.", dir=ROOT / ".raven"))
    work = Path(tempfile.mkdtemp(prefix="work-handover-bin.", dir=scratch_root))
    print("evidence", evidence.relative_to(ROOT), flush=True)
    summary = {"steps": []}

    def run(name, argv, expect_fail=False):
        log = evidence / (name + ".log")
        with log.open("x") as output:
            result = subprocess.run([str(a) for a in argv], stdout=output, stderr=subprocess.STDOUT,
                                    timeout=1800, env=dict(os.environ), cwd=ROOT)
        text = log.read_text(errors="replace")
        ok = (result.returncode != 0) if expect_fail else (result.returncode == 0)
        summary["steps"].append({"name": name, "exit": result.returncode,
                                 "expected_failure": expect_fail, "log": str(log.relative_to(ROOT))})
        print(name, "exit", result.returncode, "(expected failure)" if expect_fail else "", flush=True)
        if not ok:
            raise RuntimeError(name + " failed:\n" + text[-2000:])
        return text

    def require(ok, detail):
        if not ok:
            raise ValueError(detail)

    deps = ROOT / ".agents/skills/odin-package-design/scripts/deps.py"
    shared = ["--forbid", "odin/adapter", "--forbid", "vendor/miko", "--forbid", "odin/cmd",
              "--forbid", "odin/aicli", "--forbid", "odin/flowapi", "--forbid", "odin/runhost",
              "--forbid", "odin/runstore", "--forbid", "odin/runstate", "--forbid", "odin/tui",
              "--forbid", "odin/planhost", "--forbid", "vendor/raven"]
    run("deps-pure", [sys.executable, "-B", deps, PKG, "--forbid", PKG / "store", *shared])
    run("deps-store", [sys.executable, "-B", deps, PKG / "store", "--require", PKG, *shared])
    run("deps-consumer", [sys.executable, "-B", deps, TESTS / "consumer", "--require", PKG / "store",
                          "--require", PKG, *shared])
    for source in sorted(PKG.glob("*.odin")):
        text = source.read_text()
        require(re.search(r"^\s*foreign\s+(import|\w+\s*\{)", text, re.M) is None,
                f"{source.name} imports foreign code")
        require(re.search(r'^\s*import\s+(\w+\s+)?"(core:(os|sys|time)|vendor:|base:intrinsics)', text, re.M) is None,
                f"{source.name} imports host facilities")

    # The Lean proof has no holes and no new axioms.
    lean = PKG / "proofs/WorkHandover.lean"
    code = "\n".join(line for line in lean.read_text().splitlines() if not line.lstrip().startswith("--"))
    for banned in ("sorry", "admit", "axiom", "native_decide"):
        require(re.search(r"\b" + banned + r"\b", code) is None, "proof uses " + banned)
    run("lean", [ROOT / ".raven/raven", "lean", "prove", lean])

    # Consumer on real private directories, with allocator balance checked.
    for mode, extra in check_modes.select((("none", ["-debug"]), ("speed", []))):
        binary = work / ("consumer-" + mode)
        run("consumer-build-" + mode, ["odin", "build", TESTS / "consumer", "-vet",
                                       "-vet-packages:main,workboard,store", f"-o:{mode}", *extra,
                                       f"-out:{binary}"])
        private = work / ("consumer-scratch-" + mode)
        private.mkdir(mode=0o700)
        os.chmod(private, 0o700)
        out = run("consumer-run-" + mode, [binary, private])
        require("workhandover consumer ok" in out, "consumer did not finish")

    # Mutation controls. Each mutant removes one guard from a scratch copy. It
    # must still build and the consumer must then fail, so the cases above bite.
    mutants = [
        ("signature", "handover.odin", "return ed25519.verify(&pub, canon, s[:])", "return true"),
        ("generation", "handover.odin", "if req.generation != m.generation {return .Stale_Generation}", ""),
        ("attempt", "handover.odin", "if req.attempt != m.attempt {return .Stale_Attempt}", ""),
        ("history", "handover.odin", "if req.prev != m.head {return .Stale_History}", ""),
        ("worker-actor", "handover.odin", "if req.actor != m.worker {return .Not_Authorized}", ""),
        ("reviewer-actor", "handover.odin", "if req.actor != m.reviewer {return .Not_Authorized}", ""),
        ("owner-actor", "handover.odin", "if req.actor != m.owner {return .Not_Authorized}", ""),
        ("nonce", "handover.odin", "if req.nonce != h.nonce {r.reason = .Foreign_Store;return}", ""),
        ("version", "handover.odin", "if req.version != expected_version {r.reason = .Stale_Version;return}", ""),
        ("revision", "handover.odin", "if req.revision != t.revision || req.content != task_content(t) {r.reason = .Stale_Revision;return}", ""),
    ]
    faults = fault_controls.wanted("verify:work-handover", [
        (name, ROOT / "odin/workboard" / filename, old, fault_controls.SOME)
        for name, filename, old, _ in mutants
    ])
    for name, filename, old, new in mutants if faults else ():
        tree = work / ("mutant-" + name)
        shutil.copytree(ROOT / "odin/workboard", tree / "odin/workboard", ignore=shutil.ignore_patterns("proofs"))
        shutil.copytree(ROOT / "odin/taskattempt", tree / "odin/taskattempt", ignore=shutil.ignore_patterns("proofs", "replay"))
        shutil.copytree(TESTS / "consumer", tree / "tests/workhandover/consumer")
        shutil.copytree(ROOT / "odin/topics", tree / "odin/topics", ignore=shutil.ignore_patterns("proofs", "replay"))
        target = tree / "odin/workboard" / filename
        text = target.read_text()
        require(text.count(old) >= 1, "mutant " + name + " no longer matches the source")
        target.write_text(text.replace(old, new))
        binary = tree / "consumer"
        run("mutant-build-" + name, ["odin", "build", tree / "tests/workhandover/consumer", "-o:none",
                                     "-debug", f"-out:{binary}"])
        private = tree / "scratch"
        private.mkdir(mode=0o700)
        os.chmod(private, 0o700)
        run("mutant-run-" + name, [binary, private], expect_fail=True)

    # Independent suites. Each gets its own private RAVEN_RUN_DIR below the
    # shared one and writes its own evidence directory. A missing suite or a
    # failing exit fails this gate and the complete log stays under .raven.
    suites = [("publication", 3600), ("model", 7200), ("processes", 3600)]
    for name, limit in suites:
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
                                 "expected_failure": False, "log": str(log.relative_to(ROOT))})
        print("suite-" + name, "exit", result.returncode, str(log.relative_to(ROOT)), flush=True)
        if result.returncode != 0:
            (evidence / "summary.json").write_text(json.dumps(summary, indent=2))
            raise RuntimeError("suite-" + name + " failed:\n" + text[-2000:])

    (evidence / "summary.json").write_text(json.dumps(summary, indent=2))
    print("work handover check passed", (evidence / "summary.json").relative_to(ROOT))


if __name__ == "__main__":
    try:
        main()
    except (RuntimeError, ValueError) as error:
        print(error, file=sys.stderr)
        sys.exit(1)
