#!/usr/bin/env python3
"""Gate of local task attempts: boundaries, Lean with a negative control, unit
tests, model replay with compiling mutants and the real binary in both modes.

Runs under `raven builds run` (RAVEN_RUN_DIR) from the repository root. Full
logs stay in the run directory.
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
sys.path.append(str(Path(__file__).resolve().parents[1]))
import native_tests  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
MODEL = "tests/task_attempts/Attempt.qnt"
PROOF = "odin/taskattempt/proofs/TaskAttempt.lean"
SEEDS = (12345, 5162887)
INPUT_FLAGS = ("staleVer", "staleRev", "sourceOk", "bound", "cred", "good")
OBSERVED = ("reason", "ver", "rev", "phase", "fence", "generation", "expiry", "now", "writes")
UNIT = {
    "odin/taskattempt": ["taskattempt.expiry_is_strict_and_renewal_never_shortens",
                         "taskattempt.claim_refusals_follow_the_fixed_order",
                         "taskattempt.settlement_needs_evidence_and_a_retry_needs_the_same_payload",
                         "taskattempt.identifiers_and_stamps",
                         "taskattempt.evidence_and_source_reject_each_defect"],
    "odin/workboard/store": ["store.attempt_lifecycle_survives_reload_and_refuses_stale_calls",
                             "store.attempt_image_refuses_truncation_and_the_public_encoder"],
}
DECIDE = "odin/taskattempt/decide.odin"
# name: (old, new). Every occurrence of old is replaced.
MUTANTS = {
    "identity": ("case !f.bound: return .Foreign_Binding", ""),
    "version": ("case f.version != f.expected_version: return .Stale_Version", ""),
    "revision": ("case f.revision != f.expected_revision: return .Stale_Revision", ""),
    "phase": ("case !f.waiting: c.reason = .Not_Waiting", ""),
    "claim-fence": ("c.fence = f.fence + 1", "c.fence = f.fence"),
    "settle-fence": ("s.fence = fence + 1", "s.fence = fence"),
    "credential": ("case !f.credential: return .Bad_Credential", ""),
    "evidence": ("case !evidence: s.reason = .Bad_Evidence", ""),
    "receipt": ("case !f.complete: return .Bad_Receipt", ""),
    "payload": ("case !f.payload: return .Bad_Receipt", ""),
    "expiry-equality": ("f.now >= f.expiry", "f.now > f.expiry"),
    "short-ttl": ("b.expiry = max(f.expiry, f.now + TTL_MS)", "b.expiry = f.now + 1000"),
}


def need(cond, message):
    if not cond:
        raise SystemExit(f"task attempt check failed: {message}")


def main():
    guard = "if f.now < f.expiry then .ok else .expired\n            else .notRunning"
    faults = fault_controls.wanted("verify:task-attempts", [
        ("Lean guard", PROOF, guard),
        *((name, DECIDE, old, fault_controls.SOME) for name, (old, _) in MUTANTS.items()),
    ])
    os.chdir(ROOT)
    need(bool(os.environ.get("RAVEN_RUN_DIR")), "run through .raven/raven builds run")
    work = Path(os.environ["RAVEN_RUN_DIR"]) / "task-attempts"
    work.mkdir(mode=0o700)
    print(f"Logs: {work}", flush=True)

    def run(name, argv, stdin=None, expect_fail=False):
        done = subprocess.run([str(a) for a in argv], cwd=ROOT, input=stdin, stdout=subprocess.PIPE,
                              stderr=subprocess.STDOUT, text=True, errors="backslashreplace", timeout=1800)
        log = work / f"{name}.log"
        log.write_text(done.stdout + f"\nexit status: {done.returncode}\n", encoding="utf-8")
        ok = done.returncode != 0 if expect_fail else done.returncode == 0
        need(ok, f"{name} exited {done.returncode}, log {log}\n{done.stdout[-3000:]}")
        return done.stdout

    deps = [sys.executable, "-B", ".agents/skills/odin-package-design/scripts/deps.py"]
    run("deps-pure", [*deps, "odin/taskattempt", "--forbid", "odin/workboard", "--forbid", "odin/cmd",
                      "--forbid", "odin/flowapi", "--forbid", "odin/runtimesession", "--forbid", "vendor"])
    run("deps-board", [*deps, "odin/workboard", "--require", "odin/taskattempt", "--forbid", "odin/workboard/store",
                       "--forbid", "odin/cmd"])
    run("deps-host", [*deps, "odin/cmd/noko", "--require", "odin/taskattempt", "--require", "odin/workboard/store",
                      "--require", "odin/runtimesession"])
    run("deps-replay", [*deps, "tests/task_attempts/replay", "--require", "odin/workboard",
                        "--require", "odin/taskattempt", "--forbid", "odin/workboard/store", "--forbid", "odin/cmd"])

    # Proof, then one weakened guard that must break it.
    text = (ROOT / PROOF).read_text()
    for banned in ("sorry", "admit", "axiom", "native_decide"):
        need(re.search(r"\b" + banned + r"\b", text) is None, "proof uses " + banned)
    run("lean", [".raven/raven", "lean", "prove", PROOF])
    need(text.count(guard) == 1, "the expiry guard of the proof moved")
    if faults:
        weak = work / "Weak.lean"
        weak.write_text(text.replace(guard, guard.replace("f.now < f.expiry", "f.now ≤ f.expiry")))
        run("lean-weakened", [".raven/raven", "lean", "prove", weak], expect_fail=True)

    binaries = native_tests.Binaries(work, run)
    for mode in check_modes.select(("none", "speed")):
        for package, names in UNIT.items():
            binaries.select(f"unit-{package.replace('/', '-')}-{mode}", package,
                            ["-vet", f"-o:{mode}", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
                             "-define:ODIN_TEST_THREADS=1"], names)

    # An outside consumer compiles against the public procedure. The same
    # program fails when it names a private one or passes another ID type.
    probe = work / "boundary"
    for package in ("odin/taskattempt", "odin/workboard"):
        shutil.copytree(ROOT / package, probe / package, ignore=shutil.ignore_patterns("proofs", "store", "*_test.odin"))
    consumer = probe / "tests/consumer"
    consumer.mkdir(parents=True)
    program = ('package main\n\nimport wb "../../odin/workboard"\n\nmain :: proc() {\n'
               '\ts := wb.state_init()\n\tdefer wb.state_release(&s)\n\t%s\n}\n')
    for label, line, symbol in (("public", "_ = wb.attempt_running(&s, wb.Task_ID(1))", None),
                                ("private", "wb.attempt_take(&s, 0, nil, nil)", "attempt_take"),
                                ("wrong-id", "_ = wb.attempt_running(&s, wb.Comment_ID(1))", "Comment_ID")):
        (consumer / "main.odin").write_text(program % line, encoding="utf-8")
        out = run(f"boundary-{label}", ["odin", "check", consumer], expect_fail=symbol is not None)
        need(symbol is None or symbol in out, f"boundary {label} failed for another reason")

    # Model, witnesses, seeded walks and replay.
    run("quint-check", [".raven/raven", "quint", "check", MODEL])

    def traces(label, args):
        out = work / label
        out.mkdir()
        run(f"quint-{label}", ["quint", *args, "--out-itf", str(out / ("{test}-{seq}.itf.json" if args[0] == "test"
                                                                        else "{seq}.itf.json"))])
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

    def diverges(binary, path, label):
        states = json.loads(path.read_text())["states"][1:]
        lines = []
        for st in states:
            i = st["inp"]
            lines.append(" ".join([i["op"], *("1" if i[f] else "0" for f in INPUT_FLAGS), str(number(i["dt"]))]))
        done = subprocess.run([str(binary)], input="\n".join(lines) + "\n", capture_output=True, text=True, timeout=300)
        got = done.stdout.splitlines()
        if done.returncode != 0 or len(got) != len(states):
            return f"{label}: exit {done.returncode}, {len(got)} of {len(states)} lines"
        for index, (st, line) in enumerate(zip(states, got)):
            want = " ".join(str(st["s"][k] if k == "reason" else number(st["s"][k])) for k in OBSERVED)
            if line != want:
                return f"{label} step {index}: {line} != {want}"
        return ""

    replay = work / "replay-bin"
    run("replay-build", ["odin", "build", "tests/task_attempts/replay", *check_modes.plain(), "-vet", f"-out:{replay}"])
    for path in directed + seeded:
        bad = diverges(replay, path, path.name)
        need(not bad, bad)

    for name, (old, new) in MUTANTS.items() if faults else ():
        tree = work / f"mutant-{name}"
        for package in ("odin/taskattempt", "odin/workboard", "tests/task_attempts/replay"):
            shutil.copytree(ROOT / package, tree / package, ignore=shutil.ignore_patterns("proofs", "store", "*_test.odin")
                            if package.startswith("odin/") else None)
        source = tree / DECIDE
        body = source.read_text()
        need(old in body, f"mutant {name} no longer matches the source")
        source.write_text(body.replace(old, new))
        binary = tree / "replay-bin"
        run(f"mutant-build-{name}", ["odin", "build", tree / "tests/task_attempts/replay", *check_modes.plain(), f"-out:{binary}"])
        need(any(diverges(binary, p, p.name) for p in directed), f"mutant {name} survived the witnesses")

    binaries = []
    for mode in check_modes.select(("none", "speed")):
        binary = work / f"noko-{mode}"
        run(f"build-{mode}", ["python", "-IB", str(ROOT / "scripts/noko_artifact.py"), "build", "--", "odin", "build", "odin/cmd/noko", "-vet",
                              "-vet-packages:main,taskattempt,workboard,store,workcli", f"-o:{mode}", f"-out:{binary}"])
        binaries.append(binary)
    print(run("process", [sys.executable, "-B", "tests/task_attempts/process.py", work / "process", *binaries]))
    print(f"task attempts passed: {len(directed)} directed and {len(seeded)} seeded traces, {len(MUTANTS) if faults else 0} mutants")


if __name__ == "__main__":
    main()
