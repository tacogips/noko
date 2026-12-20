"""Generate the pinned review-gate fixtures and replay them through Raven."""
import json
import os
import re
from pathlib import Path
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[3]
SPEC = "odin/flowrun/review_gate.qnt"
TESTS = ("immediateTest", "rejectLimit5Test", "rejectLimit6Test", "rejectLimit7Test",
         "unfundedTest", "fundedTest", "spareCreditTest", "staleRevisionTest",
         "staleAttemptTest", "cancelAtJoinTest", "cancelBeforeIssueTest", "skipTest")
INVALID_VERDICT_TEST = "invalidVerdictTest"


def replay(paths, env):
    return subprocess.run(
        [".raven/raven", "quint", "replay", *map(str, paths)],
        cwd=ROOT, env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
    )


def require_replay(paths, env):
    result = replay(paths, env)
    print(result.stdout, end="", flush=True)
    result.check_returncode()
    summary = f"Replayed {len(paths)} traces (review_gate) leaks=0 bad_frees=0"
    if result.stdout.splitlines().count(summary) != 1:
        raise RuntimeError(f"missing exact replay summary: {summary}")


def main():
    base = ROOT / ".raven" / "review-replay-work"
    base.mkdir(parents=True, exist_ok=True)
    work = Path(tempfile.mkdtemp(prefix="run-", dir=base))
    env = dict(os.environ, RAVEN_RUNNER="odin/flowrun/review_replay")
    try:
        fixtures = work
        directed = (fixtures / "directed").relative_to(ROOT)
        random = (fixtures / "random").relative_to(ROOT)
        (ROOT / directed).mkdir(parents=True)
        (ROOT / random).mkdir()
        # Include the additional wrong-role verdict regression in the approved model.
        names = (*TESTS, INVALID_VERDICT_TEST)
        subprocess.run(["quint", "test", SPEC, "--backend=rust", "--seed=42",
                        "--out-itf=" + str(directed / "{test}.itf.json")],
                       cwd=ROOT, env=env, check=True)
        files = sorted(path.relative_to(ROOT) for path in (ROOT / directed).glob("*.itf.json"))
        if len(files) != 13 or {p.name for p in files} != {name + ".itf.json" for name in names}:
            raise RuntimeError("directed fixture count or names differ")
        subprocess.run(["quint", "run", SPEC, "--backend=rust", "--seed=42", "--invariant=safe", "--verbosity=1",
                        "--max-samples=1000", "--n-traces=1000", "--max-steps=45",
                        "--out-itf=" + str(random / "{seq}.itf.json")], cwd=ROOT, env=env, check=True)
        traces = sorted(path.relative_to(ROOT) for path in (ROOT / random).glob("*.itf.json"))
        if len(traces) != 1000:
            raise RuntimeError(f"expected 1000 random traces, got {len(traces)}")
        require_replay(files + traces, env)
        pristine = directed / "immediateTest.itf.json"
        fixture = json.loads((ROOT / pristine).read_text())
        if len(fixture["states"]) != 4 or fixture["states"][3]["st"]["accepted"] is not True:
            raise RuntimeError("mutation target is not the accepted state")
        fixture["states"][3]["st"]["accepted"] = False
        mutant = (fixtures / "accepted-mutant.itf.json").relative_to(ROOT)
        (ROOT / mutant).write_text(json.dumps(fixture))
        result = replay([mutant], env)
        print(result.stdout, end="", flush=True)
        failure = re.escape(str(mutant)) + r" step 3 action advance kind STATE_MISMATCH"
        if (result.returncode != 1 or not re.search(failure + "$", result.stdout, re.MULTILINE)
                or "field accepted: expected false actual true" not in result.stdout):
            raise RuntimeError("accepted mutation did not produce the expected mismatch")
        require_replay([pristine], env)
    except BaseException:
        print(f"Failed evidence retained under {work.relative_to(ROOT)}", flush=True)
        raise
    else:
        shutil.rmtree(work)


if __name__ == "__main__":
    main()
