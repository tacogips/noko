#!/usr/bin/env python3
"""Quint model and production replay stages for odin/rerunevidence.

Called by odin/rerunevidence/check.py with its own run and require helpers, or
run alone through `.raven/raven builds run -- python -B odin/rerunevidence/model_check.py`
so RAVEN_RUN_DIR names private scratch. Stages are foreground commands run to
exit with their log path printed: Quint check, named runs, invariant, seeded
simulation, production replay of every trace, five targeted mutants that must
each diverge at a named field, a tampered trace that must be rejected and a
restored baseline replay. Standard library only. No network, no account.
"""
import json
import os
from pathlib import Path
import subprocess
import sys
import time
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
PKG = ROOT / "odin" / "rerunevidence"
SPEC = "odin/rerunevidence/rerunevidence.qnt"
ATTR = "-custom-attribute:raven_checked,raven_wrap"
VET = ["-vet", "-vet-packages:main,rerunevidence", ATTR]
SEED = "12345"
NAMED = ["join", "worker", "stale", "shadow", "missing", "bad_id", "denied", "grant_revoked", "competing",
         "stale_parent", "uncertain_dispatch", "cancel", "duplicate_issue", "crash_between", "reopen_stable",
         "prefix_stale_and_cut", "prefix_preserved_reopened", "prefix_fresh_limited"]
# Mutant name, the named trace that must expose it and the field it must diverge at.
TAMPER_FIELD = "org1"


def make_gate(root, name):
    """Standalone run and require helpers with the same contract as check.py."""
    sys.path.insert(0, str(root / "scripts"))
    from noko_simulation import run_dir
    if not os.environ.get("RAVEN_RUN_DIR"):
        sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
    os.chdir(root)
    scratch = run_dir(root) / name
    scratch.mkdir()
    failures, counter = [], [0]

    def run(label, cmd, expect=(0,), timeout=1800):
        counter[0] += 1
        log = scratch / f"{counter[0]:02d}-{label}.log"
        cmd = [str(c) for c in cmd]
        started = time.monotonic()
        try:
            p = subprocess.run(cmd, cwd=root, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                               stdin=subprocess.DEVNULL, timeout=timeout)
            code, out = p.returncode, p.stdout
        except subprocess.TimeoutExpired as e:
            code, out = -9, (e.stdout or b"") + b"\nTIMEOUT\n"
        log.write_bytes(b"$ " + " ".join(cmd).encode() + b"\n" + out + f"\n[exit {code}]\n".encode())
        ok = code in expect
        print(f"{'ok  ' if ok else 'FAIL'} {label}: exit {code} in {time.monotonic() - started:.1f}s log: {log}",
              flush=True)
        if not ok:
            failures.append(f"{label}: exit {code}, log {log}")
        return ok, out.decode("utf-8", "replace")

    def require(cond, what):
        if not cond:
            failures.append(what)
            print(f"FAIL {what}", flush=True)
        return cond

    return scratch, run, require, failures


MUTANTS = [
    ("stale_fallback", "stale", "admit"),
    ("reversed_slots", "join", "org0"),
    ("reused_delivery", "join", "key1"),
    ("charged_import", "join", "executed"),
    ("duplicate_issue", "duplicate_issue", "accepted"),
]

def stages(root, scratch, run, require):
    faults = fault_controls.wanted("verify:rerun-evidence", fault_controls.defines(
        "RE_MUTANT", (name for name, *_ in MUTANTS), 'odin/rerunevidence/replay'))
    """Run every model stage. Failures are recorded through run and require."""
    sys.path.insert(0, str(root / "scripts"))
    from noko_simulation import simulation_dir
    traces = scratch / "model-traces"
    traces.mkdir()

    # 1. Model. Named runs, the invariant and a seeded simulation of 100 traces.
    run("raven-quint-check", [".raven/raven", "quint", "check", SPEC])
    run("quint-named-runs", ["quint", "test", SPEC, "--match", "_run$", "--backend", "rust", f"--seed={SEED}",
                             "--out-itf", f"{traces}/{{test}}.itf.json"])
    run("quint-invariant", ["quint", "run", SPEC, "--invariant=safe", "--max-samples=1000", "--max-steps=40",
                            f"--seed={SEED}", "--backend", "rust", "--verbosity=1"])
    ok, text = run("raven-simulate", [".raven/raven", "quint", "simulate", SPEC, "safe", "100", "40", SEED])
    simulated = None
    if ok:
        try:
            simulated = simulation_dir(root, text)
        except (ValueError, OSError) as exc:
            require(False, f"simulation validation: {exc}")

    # 2. Production replay of the named, retained and simulated traces.
    exe = scratch / "replay"
    built, _ = run("replay-build", ["odin", "build", "odin/rerunevidence/replay", *check_modes.plain(), *VET, f"-out:{exe}"])
    if not built:
        return
    named = {n: traces / f"{n}_run.itf.json" for n in NAMED}
    if not require(all(p.is_file() for p in named.values()), "a named trace is missing"):
        return
    run("replay-named", [exe, *named.values()])
    regressions = sorted((PKG / "tests").glob("*.itf.json"))
    if regressions:
        run("replay-regressions", [exe, *regressions])
    else:
        print("note no minimized regression trace is retained under odin/rerunevidence/tests", flush=True)
    if simulated:
        files = sorted(simulated.glob("*.itf.json"))
        require(len(files) == 100, f"expected 100 simulated traces, found {len(files)}")
        run("replay-simulated", [exe, *files])

    # 3. Targeted mutants. Each must be rejected at its intended field only for its own trace.
    for name, trace, field in MUTANTS if faults else ():
        mexe = scratch / f"replay-{name}"
        built_m, _ = run(f"mutant-build-{name}", ["odin", "build", "odin/rerunevidence/replay", *check_modes.plain(), *VET,
                                                 f"-define:RE_MUTANT={name}", f"-out:{mexe}"])
        if not built_m:
            continue
        rejected, out = run(f"mutant-rejected-{name}", [mexe, named[trace]], expect=(1,))
        if rejected:
            require("STATE_MISMATCH" in out and f"field {field}: expected" in out,
                    f"mutant {name} was rejected but not at field {field}")

    # 4. A trace with one altered observable must be rejected by the unmutated replay.
    doc = json.loads(named["join"].read_text())
    row = doc["states"][-1]
    if require(TAMPER_FIELD in row["st"] and row["st"][TAMPER_FIELD] != {"#bigint": "-1"}, "join trace lacks org1"):
        row["st"][TAMPER_FIELD] = {"#bigint": "-1"}
        tampered = scratch / "tampered-join.itf.json"
        tampered.write_text(json.dumps(doc))
        rejected, out = run("tamper-rejected", [exe, tampered], expect=(1,))
        if rejected:
            require("STATE_MISMATCH" in out and f"field {TAMPER_FIELD}: expected" in out,
                    f"tampered trace was rejected but not at field {TAMPER_FIELD}")

    # 5. Restored baseline. The unmutated runner still passes after every control.
    if faults:
        run("replay-restored", [exe, *named.values()])


def main():
    scratch, run, require, failures = make_gate(ROOT, "rerunevidence-model")
    stages(ROOT, scratch, run, require)
    if failures:
        print("\nFAILED:", *failures, sep="\n  ")
        sys.exit(1)
    print(f"rerunevidence model gate ok, logs in {scratch}")


if __name__ == "__main__":
    main()
