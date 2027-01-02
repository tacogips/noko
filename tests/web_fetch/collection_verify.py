"""Proof, bounded model, typed production replay, and sanitizer checks for collection."""
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[2]
HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(ROOT / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402
from local_quint import verify as verify_quint  # noqa: E402

PROOF = ROOT / "odin/connectors/webcollect/proofs/Collect.lean"
MODEL = ROOT / "odin/connectors/webcollect/collect.qnt"
RAVEN = ROOT / ".raven/raven"
RUNS = {"cycle", "before_cut", "after_cut", "stale", "stopped", "exhaust", "overflow", "redirect"}
THEOREMS = ("initial_valid", "reserve_valid", "commit_preserves", "settle_valid", "stop_valid",
            "reachable_valid", "frontier_disjoint", "discovery_prefix", "discovery_unique", "reserve_decreases",
            "commit_decreases", "stale_ticket", "stopped_absorbing")


def run(work, name, args, *, cwd=ROOT, env=None, expected=0, timeout=300):
    log = work / (name + ".log")
    print(f"collection {name} {log}", flush=True)
    with log.open("wb") as out:
        process = subprocess.run([str(arg) for arg in args], cwd=cwd, env=env, stdout=out,
                                 stderr=subprocess.STDOUT, timeout=timeout)
    text = log.read_text(errors="replace")
    if process.returncode != expected:
        raise AssertionError(f"{name} exit {process.returncode}, expected {expected}\n{text[-8000:]}")
    return text


def build_replay(work, name, define=()):
    exe = work / name
    run(work, name + "-build", ["odin", "build", HERE / "replay", "-vet",
                                  "-vet-packages:main,collection_transition,webcollect",
                                  check_modes.tool(), *define, f"-out:{exe}"])
    return exe


def check_collection(vectors, work):
    faults = fault_controls.wanted("verify:web-fetch", fault_controls.defines(
        "WEB_MUTANT", ("collect_late_publication",), "odin/connectors/webcollect"))
    work = Path(work).resolve()
    work.mkdir(mode=0o700, parents=True)
    run_dir = Path(os.environ["RAVEN_RUN_DIR"]).resolve()
    evidence = ROOT / ".raven" / "web-collection-evidence" / run_dir.name
    evidence.mkdir(mode=0o700, parents=True)
    try:
        verify_collection(vectors, work, evidence)
    finally:
        for recorded in work.glob("*.log"):
            with recorded.open("rb") as source, (evidence / recorded.name).open("xb") as target:
                shutil.copyfileobj(source, target)
        trace_dir = work / "traces"
        if trace_dir.is_dir():
            shutil.copytree(trace_dir, evidence / "traces")
        print(f"collection evidence retained at {evidence}", flush=True)


def verify_collection(vectors, work, evidence):
    deps = run(work, "dependencies", ["python", "-B", ROOT / ".agents/skills/odin-package-design/scripts/deps.py",
                                       "odin/connectors/webcollect"])
    if deps.splitlines() != ["odin/connectors/webcollect"]:
        raise AssertionError(f"collection state must depend on core only: {deps}")
    source = PROOF.read_text()
    if re.search(r"\b(sorry|admit|native_decide|unsafe|partial|axiom)\b", source):
        raise AssertionError("collection proof contains a hole or new axiom")
    for theorem in THEOREMS:
        if not re.search(rf"^theorem {theorem}\b", source, re.M):
            raise AssertionError(f"missing collection theorem {theorem}")
    run(work, "lean-prove", [RAVEN, "lean", "prove", PROOF])
    lean = run(work, "lean-vectors", ["lean", "--run", PROOF])
    odin = run(work, "odin-vectors", [vectors, "collect"])
    if lean != odin or lean.count("\ncase ") != 4 or len(lean.splitlines()) != 65:
        raise AssertionError(f"collection vectors differ or are incomplete, see {work}")

    run(work, "quint-check", [RAVEN, "quint", "check", MODEL])
    print(f"collection quint-bounded {evidence / 'quint-bounded.attempts.json'}", flush=True)
    verify_quint(MODEL, "safe", 8, "safe", work, evidence, "quint-bounded", suite="web-fetch", module="collect")
    trace_dir = work / "traces"
    trace_dir.mkdir(mode=0o700)
    run(work, "quint-witnesses", ["quint", "test", MODEL, "--backend", "rust", "--match", "_run$", "--seed=12345",
                                  "--out-itf", trace_dir / "{test}.itf.json"], cwd=work)
    named = {f"{name}_run.itf.json" for name in RUNS}
    if {p.name for p in trace_dir.iterdir()} != named:
        raise AssertionError(f"missing or unexpected collection witnesses in {trace_dir}")
    traces = sorted(trace_dir.iterdir())
    for trace in traces:
        if len(json.loads(trace.read_text())["states"]) < 2:
            raise AssertionError(f"no collection action in {trace}")
    for seed in (12345, 379535, 197731):
        target = trace_dir / f"seed-{seed}.itf.json"
        run(work, f"quint-seed-{seed}", ["quint", "run", MODEL, "--invariant", "safe", "--backend", "rust",
                                         "--seed", seed, "--max-steps", "30", "--max-samples", "1",
                                         "--out-itf", target], cwd=work)
        traces.append(target)

    exe = build_replay(work, "replay")
    run(work, "replay-witnesses", [exe, *traces])
    regression = HERE / "replay" / "stopped-publication.itf.json"
    stopped = trace_dir / "stopped_run.itf.json"
    if faults:
        late = build_replay(work, "replay-late", ["-define:WEB_MUTANT=collect_late_publication"])
        error = run(work, "late-mutant", [late, stopped], expected=1)
        if "publish: decision got Ok want Stopped" not in error:
            raise AssertionError(f"late publication mutant diverged before the stop fence: {error}")
        error = run(work, "late-reduced-mutant", [late, regression], expected=1)
        if "publish: decision got Ok want Stopped" not in error:
            raise AssertionError(f"reduced trace did not isolate the stop fence: {error}")
    run(work, "late-reduced-clean", [exe, regression, stopped])

    for package in ("web", "webcollect"):
        for flag in ("address", "thread"):
            env = dict(os.environ, ASAN_OPTIONS="detect_stack_use_after_return=1")
            output = run(work, f"{package}-{flag}", [
                "odin", "test", ROOT / "odin/connectors" / package, "-debug", check_modes.tool(), f"-sanitize:{flag}",
                "-vet", "-vet-packages:connector_web,webcollect", "-vet-nil-deref", "-vet-uninitialized",
                "-vet-atomic-access", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", "-define:ODIN_TEST_THREADS=1",
                f"-out:{work / (package + '-' + flag)}"], cwd=work, env=env)
            expected = 16 if package == "web" else 2
            if f"Finished {expected} tests" not in output or "All tests were successful" not in output:
                raise AssertionError(f"{package} {flag} did not run every native test")
