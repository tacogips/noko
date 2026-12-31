"""Independent quota checks following the design, Odin and Quint gates."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402

PACKAGE = Path(__file__).resolve().parent
ROOT = PACKAGE.parents[1]
TESTS = PACKAGE / "tests"
DEPS = ROOT / ".agents/skills/odin-package-design/scripts/deps.py"


def main():
    evidence = Path(tempfile.mkdtemp(prefix="quota-check.", dir=ROOT / ".raven"))
    print(evidence, flush=True)

    def run(name, *args, **env):
        result = subprocess.run(args, cwd=ROOT, env={**os.environ, **env},
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                timeout=600, text=True)
        (evidence / (name + ".log")).write_text(result.stdout)
        print(name, "exit", result.returncode, flush=True)
        if result.returncode:
            raise RuntimeError(result.stdout[-1200:])
        return result.stdout

    lean = Path(run("lean-path", "mise", "where", "github:leanprover/lean4").strip()) / "bin/lean"
    proof = PACKAGE / "proofs/Agentquota.lean"
    run("proof", lean, f"--root={proof.parent}", "-o", evidence / "Agentquota.olean", proof)
    expected = run("oracle", lean, "--run", proof.parent / "Vectors/Admission.lean", LEAN_PATH=str(evidence)).splitlines()
    if len(expected) != 6 * 6 * 2 * 14 or set(expected) != {
        "Ok", "Invalid", "Denied", "Unsupported", "Clock_Error", "Expired_Grant", "Exhausted"
    }:
        raise ValueError("incomplete Lean admission matrix")

    run("teardown-controls", sys.executable, "-B", TESTS / "teardown_controls.py")

    for mode in check_modes.select(("none", "speed")):
        def build(name, src):
            binary = evidence / f"{name}-{mode}"
            run(f"build-{name}-{mode}", "odin", "build", src, "-vet", f"-o:{mode}", f"-out:{binary}")
            return binary

        admission = build("admission", TESTS / "admission")
        actual = run(f"admission-{mode}", admission).splitlines()
        if len(actual) != len(expected):
            raise ValueError(f"{mode} returned {len(actual)} decisions")
        for i, (want, got) in enumerate(zip(expected, actual)):
            if want != got:
                raise ValueError(f"{mode} admission row {i}: expected {want}, got {got}")

        consumer = build("consumer", PACKAGE / "consumer")
        with tempfile.TemporaryDirectory(dir=evidence) as private:
            result = run(f"consumer-{mode}", consumer, PACKAGE / "consumer/bridge.sh", private)
            if result.strip() != "seven route/source pairs passed both public transports; five process failures rejected output":
                raise ValueError("consumer did not finish")

        race = build("race", PACKAGE / "consumer/race")
        races = run(f"race-{mode}", sys.executable, "-B", TESTS / "races.py", race, evidence)
        records = races.splitlines()
        if len(set(records)) != 18 or len(records) != 18 or any(not r.endswith(" ok") for r in records):
            raise ValueError("missing real process or supersession evidence")

        test = run(f"allocation-{mode}", "odin", "test", PACKAGE, "-vet", f"-o:{mode}",
                   "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", "-define:ODIN_TEST_THREADS=1",
                   "-define:ODIN_TEST_NAMES=agentquota.test_process_allocation_failure_and_pre_setup_expiry",
                   f"-out:{evidence}/allocation-{mode}")
        if "Finished 1 test in " not in test or "The test was successful" not in test:
            raise ValueError("allocation failure test did not execute")

    for entry in (PACKAGE, PACKAGE / "consumer", PACKAGE / "consumer/race"):
        run("dependencies-" + entry.name, sys.executable, "-B", DEPS, entry,
            "--require", PACKAGE, "--require", "vendor/miko/process",
            "--forbid", "vendor/miko/agent", "--forbid", "vendor/raven",
            "--forbid", "odin/adapter", "--forbid", "odin/flowapi", "--forbid", "odin/cmd")

    run("controls", sys.executable, "-B", TESTS / "replay_controls.py")
    print("Matched 1008 admission decisions per build and passed consumer, allocation, dependency and replay controls")


if __name__ == "__main__":
    main()
