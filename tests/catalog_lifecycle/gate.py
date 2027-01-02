"""Production replay and mutant controls for the joint storage lifecycle model.

usage: gate.py  (inside `raven builds run`, RAVEN_RUN_DIR set)

Every step is a foreground process with a complete log under the private run
directory. Nothing is written under the checkout. A failing replay keeps its
trace and seed in the run directory. Minimize it and check it in under
tests/catalog_lifecycle before closing the failure.
"""
import json
import os
import pathlib
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

ROOT = pathlib.Path(__file__).resolve().parents[2]
MODEL = ROOT / "odin" / "catalog" / "lifecycle.qnt"
REPLAY = "tests/catalog_lifecycle/replay"
RAVEN = ROOT / ".raven" / "raven"
SEED = "12345"
WANT = {"toggle_then_consolidate_run", "consolidate_then_edit_run", "edit_then_toggle_run"}
# Mutant name -> the directed trace it must break.
MUTANTS = {
    "ordinary_upgrades": "consolidate_then_edit_run",
    "toggle_stays_single": "edit_then_toggle_run",
    "consolidation_drops_prior": "toggle_then_consolidate_run",
    "edit_ignored": "consolidate_then_edit_run",
    "refusal_advances": "toggle_then_consolidate_run",
}


def run(args, work, label, env=None):
    """Run one foreground command, keep its complete log and return (code, text)."""
    log = work / f"{label}.log"
    merged = dict(os.environ)
    merged.update(env or {})
    proc = subprocess.run([str(a) for a in args], cwd=ROOT, env=merged, capture_output=True, text=True, timeout=1800)
    text = proc.stdout + proc.stderr
    log.write_text(text)
    print(f"[{label}] exit={proc.returncode} log={log}", flush=True)
    return proc.returncode, text


def need(ok, label, text=""):
    print(f"{'ok' if ok else 'FAIL'}: {label}", flush=True)
    if not ok:
        print(text[-6000:], flush=True)
        sys.exit(1)


def main():
    faults = fault_controls.wanted("verify:catalog-lifecycle", fault_controls.defines(
        "LIFECYCLE_MUTANT", MUTANTS, "tests/catalog_lifecycle/replay"))
    base = os.environ.get("RAVEN_RUN_DIR")
    if not base or not pathlib.Path(base).is_dir():
        sys.exit("RAVEN_RUN_DIR is required: run inside `raven builds run`")
    for required in (RAVEN, MODEL, ROOT / REPLAY / "main.odin"):
        if not required.exists():
            sys.exit(f"missing prerequisite {required}")
    if shutil.which("quint") is None or shutil.which("odin") is None:
        sys.exit("pinned quint and odin are required on PATH")
    work = pathlib.Path(tempfile.mkdtemp(prefix="lifecycle-replay.", dir=base))
    (work / "itf").mkdir()
    print(f"seed={SEED} work={work}", flush=True)

    status, out = run(["quint", "test", MODEL, "--match", "_run$", "--backend", "rust", f"--seed={SEED}",
                       "--out-itf", f"{work}/itf/{{test}}.itf.json"], work, "quint-test")
    need(status == 0, "quint directed witnesses", out)
    traces = {p.name[: -len(".itf.json")]: p for p in sorted((work / "itf").glob("*_run.itf.json"))}
    need(set(traces) == WANT, f"directed traces are exactly {sorted(WANT)}, found {sorted(traces)}")

    binaries = {}
    for mode in check_modes.select(("none", "speed")):
        binary = work / f"replay-{mode}"
        status, out = run(["odin", "build", REPLAY, "-vet", "-vet-packages:main", f"-o:{mode}", f"-out:{binary}"],
                          work, f"build-replay-{mode}")
        need(status == 0 and binary.exists(), f"replay builds in {mode} mode", out)
        binaries[mode] = binary
        for name in sorted(WANT):
            status, out = run([binary, traces[name]], work, f"replay-{mode}-{name}")
            need(status == 0 and "leaks=0 bad_frees=0" in out, f"replay {mode} {name}", out)

    status, out = run([RAVEN, "quint", "test", MODEL, "safe", "1000", "60", SEED], work, "random-replay",
                      env={"RAVEN_RUNNER": REPLAY})
    need(status == 0, f"seeded random replay, seed {SEED}", out)

    # A corrupted expectation must be noticed.
    document = json.loads(traces["edit_then_toggle_run"].read_text())
    document["states"][-1]["refused"] = True
    tampered = work / "tampered.itf.json"
    tampered.write_text(json.dumps(document))
    status, out = run([binaries["none"], tampered], work, "tampered")
    need(status == 1 and "field refused" in out, "tampered trace rejected", out)

    if faults:
        for mutant, target in MUTANTS.items():
            binary = work / f"replay-mutant-{mutant}"
            status, out = run(["odin", "build", REPLAY, "-vet", "-vet-packages:main", "-o:none",
                               f"-define:LIFECYCLE_MUTANT={mutant}", f"-out:{binary}"], work, f"build-{mutant}")
            need(status == 0 and binary.exists(), f"mutant {mutant} builds", out)
            status, out = run([binary, traces[target]], work, f"mutant-{mutant}")
            need(status == 1 and "STATE_MISMATCH" in out, f"mutant {mutant} diverges on {target}", out)
    shutil.rmtree(work)


main()
