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
RETIREMENT_TESTS = ("failureRetryTest", "revokedTest", "deniedTest",
                    "retryDenialsTest", "timeoutTest", "missingJoinTest")


def replay(paths, env, module="review_gate"):
    return subprocess.run(
        [".raven/raven", "quint", "replay", *(["--retirement"] if module == "review_retirement" else []), *map(str, paths)],
        cwd=ROOT, env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
    )


def require_replay(paths, env, module="review_gate"):
    if not paths:
        raise RuntimeError(f"no {module} traces to replay")
    result = replay(paths, env, module)
    print(result.stdout, end="", flush=True)
    result.check_returncode()
    summary = f"Replayed {len(paths)} traces ({module}) leaks=0 bad_frees=0"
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
        subprocess.run(["quint", "test", SPEC, "--main=review_gate", "--backend=rust", "--seed=42",
                        "--out-itf=" + str(directed / "{test}.itf.json")],
                       cwd=ROOT, env=env, check=True)
        files = sorted(path.relative_to(ROOT) for path in (ROOT / directed).glob("*.itf.json"))
        if len(files) != 13 or {p.name for p in files} != {name + ".itf.json" for name in names}:
            raise RuntimeError("directed fixture count or names differ")
        subprocess.run(["quint", "run", SPEC, "--main=review_gate", "--backend=rust", "--seed=42", "--invariant=safe", "--verbosity=1",
                        "--max-samples=1000", "--n-traces=1000", "--max-steps=45",
                        "--out-itf=" + str(random / "{seq}.itf.json")], cwd=ROOT, env=env, check=True)
        traces = sorted(path.relative_to(ROOT) for path in (ROOT / random).glob("*.itf.json"))
        if {p.name for p in traces} != {f"{i}.itf.json" for i in range(1000)}:
            raise RuntimeError("random fixture count or names differ")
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

        split_directed = (fixtures / "retirement-directed").relative_to(ROOT)
        split_random = (fixtures / "retirement-random").relative_to(ROOT)
        (ROOT / split_directed).mkdir()
        (ROOT / split_random).mkdir()
        subprocess.run(["quint", "test", SPEC, "--main=review_retirement", "--backend=rust", "--seed=42",
                        "--out-itf=" + str(split_directed / "{test}.itf.json")], cwd=ROOT, env=env, check=True)
        split_files = sorted(p.relative_to(ROOT) for p in (ROOT / split_directed).glob("*.itf.json"))
        if {p.name for p in split_files} != {name + ".itf.json" for name in RETIREMENT_TESTS}:
            raise RuntimeError("retirement directed fixture count or names differ")
        subprocess.run(["quint", "run", SPEC, "--main=review_retirement", "--backend=rust", "--seed=42",
                        "--invariant=safe", "--verbosity=1", "--max-samples=1000", "--n-traces=1000",
                        "--max-steps=45", "--out-itf=" + str(split_random / "{seq}.itf.json")],
                       cwd=ROOT, env=env, check=True)
        split_traces = sorted(p.relative_to(ROOT) for p in (ROOT / split_random).glob("*.itf.json"))
        if {p.name for p in split_traces} != {f"{i}.itf.json" for i in range(1000)}:
            raise RuntimeError("retirement random fixture count or names differ")
        require_replay(split_files + split_traces, env, "review_retirement")
        pristine = split_directed / "failureRetryTest.itf.json"
        fixture = json.loads((ROOT / pristine).read_text())
        if fixture["states"][1]["st"]["gateLive"] is not True:
            raise RuntimeError("retirement mutation target is not live")
        fixture["states"][1]["st"]["gateLive"] = False
        mutant = (fixtures / "retirement-mutant.itf.json").relative_to(ROOT)
        (ROOT / mutant).write_text(json.dumps(fixture))
        result = replay([mutant], env, "review_retirement")
        print(result.stdout, end="", flush=True)
        failure = re.escape(str(mutant)) + r" step 1 action issue kind STATE_MISMATCH"
        if (result.returncode != 1 or not re.search(failure + "$", result.stdout, re.MULTILINE)
                or "field gateLive: expected false actual true" not in result.stdout):
            raise RuntimeError("retirement mutation did not produce the expected mismatch")
        require_replay([pristine], env, "review_retirement")
    except BaseException:
        print(f"Failed evidence retained under {work.relative_to(ROOT)}", flush=True)
        raise
    else:
        shutil.rmtree(work)


if __name__ == "__main__":
    main()
