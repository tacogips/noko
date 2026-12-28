"""Run the bounded cross-store model and replay against production decisions."""
from pathlib import Path
import re
import sys

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
import check_modes  # noqa: E402

PKG = ROOT / "odin/turnproposal"
FIXTURES = ROOT / "tests/turn_proposals"
WITNESSES = ("cli_win_run", "service_win_run", "expiry_run", "cut_run", "stale_run")


def check(run, evidence, work):
    proof = PKG / "proofs/TurnProposal.lean"
    source = re.sub(r"/-.*?-/", "", proof.read_text(), flags=re.S)
    code = "\n".join(line.split("--", 1)[0] for line in source.splitlines()).replace("#print axioms", "")
    assert not re.search(r"\b(sorry|admit|axiom|native_decide)\b", code), "turn proposal proof contains an unchecked claim"
    run("turn-lean", [ROOT / ".raven/raven", "lean", "prove", proof])
    run("turn-unit", ["odin", "test", PKG, "-vet", check_modes.tool(), "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
                      f"-out:{work}/turn-unit"])
    model = PKG / "turn_proposal.qnt"
    run("turn-quint-check", [ROOT / ".raven/raven", "quint", "check", model])
    run("turn-quint-witnesses", ["quint", "test", model, "--backend", "rust", "--match", "_run$",
                                "--out-itf", evidence / "turn-{test}.itf.json"])
    traces = []
    for name in WITNESSES:
        found = sorted(evidence.glob(f"turn-{name}*.itf.json"))
        assert found, f"missing turn proposal witness {name}"
        traces.append(found[0])
    for seed in range(1, 9):
        trace = evidence / f"turn-seed-{seed}.itf.json"
        run(f"turn-quint-seed-{seed}", ["quint", "run", model, "--backend", "rust", "--invariant", "safe",
                                       "--max-steps", 25, "--max-samples", 1, "--seed", seed, "--out-itf", trace])
        traces.append(trace)
    runner = work / "turn-replay"
    run("turn-replay-build", ["odin", "build", FIXTURES / "replay", "-vet", check_modes.tool(), f"-out:{runner}"])
    run("turn-replay", [runner, *traces], env={"RAVEN_RUN_DIR": str(work)})


if __name__ == "__main__":
    import os
    import subprocess

    def logged(label, args, env=None):
        path = evidence / (label + ".log")
        with path.open("w") as log:
            print([str(a) for a in args], file=log, flush=True)
            done = subprocess.run(args, env=dict(os.environ, **(env or {})), stdout=log, stderr=subprocess.STDOUT)
            print("exit", done.returncode, file=log)
        print(path, "exit", done.returncode, flush=True)
        done.check_returncode()

    evidence, work = map(Path, sys.argv[1:])
    check(logged,evidence,work)
