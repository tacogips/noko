#!/usr/bin/env python3
"""Gate of sealed packet claim and settlement: Lean with a negative control,
model replay through production decisions with compiling mutants, private import
probes and the dispatcher test in both modes. The process journey and its fault
cases run in tests/task_handover_packets/check.py.

Runs under `raven builds run` (RAVEN_RUN_DIR) from the repository root.
"""
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
MODEL = "tests/task_transfer/TaskTransfer.qnt"
PROOF = "odin/taskattempt/proofs/TaskTransfer.lean"
SEEDS = (12345, 5162887)
INPUT_FLAGS = ("staleVer", "staleRev", "sourceOk", "bound", "cred", "good")
OBSERVED = ("reason", "ver", "rev", "fence", "gen", "expiry", "now", "writes")
DECIDE = "odin/taskattempt/decide.odin"
MUTANTS = {
    "identity": ("case !f.bound: return .Foreign_Binding", ""),
    "version": ("case f.version != f.expected_version: return .Stale_Version", ""),
    "phase": ("case !f.waiting: c.reason = .Not_Waiting", ""),
    "generation": ("c.generation = f.generation + 1", "c.generation = f.generation"),
    "claim-fence": ("c.fence = f.fence + 1", "c.fence = f.fence"),
    "settle-fence": ("s.fence = fence + 1", "s.fence = fence"),
    "credential": ("case !f.credential: return .Bad_Credential", ""),
    "evidence": ("case !evidence: s.reason = .Bad_Evidence", ""),
    "payload": ("case !f.payload: return .Bad_Receipt", ""),
    "expiry-equality": ("f.now >= f.expiry", "f.now > f.expiry"),
}
PRIVATE = ("task_claim_once", "task_bound_open", "task_replay", "task_advance", "task_load_successor")


def need(cond, message):
    if not cond:
        raise SystemExit(f"task transfer check failed: {message}")


def main():
    guard = "grant.fence = head.fence ∧ spent = false then"
    faults = fault_controls.wanted("verify:task-transfer", [
        ("Lean guard", PROOF, guard),
        *((name, DECIDE, old, fault_controls.SOME) for name, (old, _) in MUTANTS.items()),
    ])
    os.chdir(ROOT)
    need(bool(os.environ.get("RAVEN_RUN_DIR")), "run through .raven/raven builds run")
    work = Path(os.environ["RAVEN_RUN_DIR"]) / "task-transfer"
    work.mkdir(mode=0o700)
    print(f"Logs: {work}", flush=True)

    def run(name, argv, expect_fail=False):
        done = subprocess.run([str(a) for a in argv], cwd=ROOT, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                              text=True, errors="backslashreplace", timeout=1800)
        log = work / f"{name}.log"
        log.write_text(done.stdout + f"\nexit status: {done.returncode}\n", encoding="utf-8")
        ok = done.returncode != 0 if expect_fail else done.returncode == 0
        need(ok, f"{name} exited {done.returncode}, log {log}\n{done.stdout[-3000:]}")
        return done.stdout

    deps = [sys.executable, "-B", ".agents/skills/odin-package-design/scripts/deps.py"]
    run("deps-replay", [*deps, "tests/task_transfer/replay", "--require", "odin/taskattempt",
                        "--forbid", "odin/runhost", "--forbid", "odin/workboard", "--forbid", "odin/cmd"])

    run("lean", [".raven/raven", "lean", "prove", PROOF])
    text = (ROOT / PROOF).read_text()
    need(text.count(guard) == 1, "the fence comparison of the proof moved")
    if faults:
        weak = work / "Weak.lean"
        weak.write_text(text.replace(guard, "spent = false then"))
        run("lean-weakened", [".raven/raven", "lean", "prove", weak], expect_fail=True)

    run("quint-check", [".raven/raven", "quint", "check", MODEL])

    def traces(label, args):
        out = work / label
        out.mkdir()
        name = "{test}-{seq}.itf.json" if args[0] == "test" else "{seq}.itf.json"
        run(f"quint-{label}", ["quint", *args, "--out-itf", out / name])
        found = sorted(out.glob("*.itf.json"))
        need(bool(found), f"{label} produced no traces")
        return found

    directed = traces("directed", ["test", MODEL, "--backend", "rust", "--match", "_run$", "--seed", str(SEEDS[0])])
    named = set(re.findall(r"(?m)^\s*run\s+(\w+_run)\s*=", (ROOT / MODEL).read_text()))
    need(named <= {p.name.rsplit("-", 1)[0] for p in directed}, "a witness has no trace")
    seeded = []
    for seed in SEEDS:
        seeded += traces(f"seed-{seed}", ["run", MODEL, "--backend", "rust", "--invariant", "safe", "--max-samples",
                                          "50", "--max-steps", "30", "--seed", str(seed), "--n-traces", "50"])

    def number(v):
        return int(v["#bigint"]) if isinstance(v, dict) else v

    def diverges(binary, path):
        states = json.loads(path.read_text())["states"][1:]
        lines = [" ".join([s["inp"]["op"], *("1" if s["inp"][f] else "0" for f in INPUT_FLAGS),
                           str(number(s["inp"]["dt"]))]) for s in states]
        done = subprocess.run([str(binary)], input="\n".join(lines) + "\n", capture_output=True, text=True,
                              timeout=300)
        got = done.stdout.splitlines()
        if done.returncode != 0 or len(got) != len(states):
            return f"{path.name}: exit {done.returncode}, {len(got)} of {len(states)} lines"
        for index, (state, line) in enumerate(zip(states, got)):
            want = " ".join(str(state["s"][k] if k == "reason" else number(state["s"][k])) for k in OBSERVED)
            if line != want:
                return f"{path.name} step {index}: {line} != {want}"
        return ""

    for mode in check_modes.select(("none", "speed")):
        replay = work / f"replay-{mode}"
        run(f"replay-build-{mode}", ["odin", "build", "tests/task_transfer/replay", "-vet", f"-o:{mode}",
                                     f"-out:{replay}"])
        for path in directed + seeded:
            bad = diverges(replay, path)
            need(not bad, bad)

    for name, (old, new) in MUTANTS.items() if faults else ():
        tree = work / f"mutant-{name}"
        shutil.copytree(ROOT / "odin/taskattempt", tree / "odin/taskattempt",
                        ignore=shutil.ignore_patterns("proofs", "*_test.odin"))
        shutil.copytree(ROOT / "tests/task_transfer/replay", tree / "tests/task_transfer/replay")
        source = tree / DECIDE
        body = source.read_text()
        need(old in body, f"mutant {name} no longer matches the source")
        source.write_text(body.replace(old, new))
        binary = tree / "replay-bin"
        run(f"mutant-build-{name}", ["odin", "build", tree / "tests/task_transfer/replay", *check_modes.plain(), f"-out:{binary}"])
        need(any(diverges(binary, p) for p in directed), f"mutant {name} survived the witnesses")

    run("probe-public", ["odin", "check", "tests/task_transfer/probe_ok", "-vet"])
    out = run("probe-private", ["odin", "check", "tests/task_transfer/probe_private", "-max-error-count:20"], expect_fail=True)
    for name in PRIVATE:
        need(f"'{name}' is not exported by 'runhost'" in out, f"private probe {name}")

    test = "main.task_transfer_forms_stay_disjoint"
    for mode in check_modes.select(("none", "speed")):
        out = run(f"dispatch-{mode}", ["odin", "test", "odin/cmd/noko", "-vet", "-vet-packages:main", f"-o:{mode}",
                                       "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", "-define:ODIN_TEST_THREADS=1",
                                       f"-define:ODIN_TEST_NAMES={test}", f"-out:{work / ('dispatch-' + mode)}"])
        need(re.search(r"Finished 1 test\b", out), f"dispatch {mode} did not run")

    print(f"task transfer passed: {len(directed)} directed and {len(seeded)} seeded traces, {len(MUTANTS) if faults else 0} mutants")


if __name__ == "__main__":
    main()
