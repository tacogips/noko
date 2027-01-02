"""Private boundary, Lean, Quint, production replay and mutant controls for workflow consolidation.

usage: gate.py  (inside `raven builds run`, RAVEN_RUN_DIR set)

Every step is a foreground process with a complete log under the private run
directory. Nothing is written under the checkout. A failing replay keeps its
trace and seed in the run directory. Minimize it and check it in under
tests/workflow_consolidation before closing the failure.
"""
import json
import os
import pathlib
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

ROOT = pathlib.Path(__file__).resolve().parents[2]
MODEL = ROOT / "odin" / "catalog" / "consolidate.qnt"
LEAN = ROOT / "odin" / "catalog" / "proofs" / "Consolidation.lean"
REPLAY = "tests/workflow_consolidation/replay"
RAVEN = ROOT / ".raven" / "raven"
SEED = "12345"
WANT = {"active_run", "inactive_run", "stale_run", "refusal_run", "rollback_run"}
# Mutant name -> the directed trace it must break.
MUTANTS = {
    "ignore_authority": "refusal_run",
    "skip_last_cas": "stale_run",
    "allow_overlap": "refusal_run",
    "force_activation": "inactive_run",
    "tombstone_sources": "active_run",
    "partial_publication": "rollback_run",
    "double_commit": "active_run",
}
THEOREMS = ("firstFailed_none", "firstRefusal_none", "accepted_iff", "source_bound", "successor_bounded",
            "refusal_preserves", "witness_accepts", "witness_capacity_boundary", "witness_sequence_boundary",
            "witness_refusals")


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


def lean(work):
    source = LEAN.read_text()
    code = re.sub(r"--[^\n]*|/-.*?-/", "", source, flags=re.S)
    need(re.search(r"\b(sorry|axiom|native_decide|unsafe|opaque|implemented_by|extern)\b|\bby\s+admit\b", code) is None,
         "lean has no placeholder, axiom or native evaluation")
    missing = [t for t in THEOREMS if re.search(rf"\btheorem {t}\b", code) is None]
    need(not missing, f"lean theorem inventory {missing}")
    status, out = run([RAVEN, "lean", "prove", LEAN], work, "lean-prove", env={"RAVEN_LEAN_SRC": str(ROOT)})
    need(status == 0, "lean proof checks", out)
    need("axiom audit ok" in out.lower(), "lean axiom audit", out)
    need("warning:" not in out, "lean is warning free", out)


PRIVATE = {
    "catalog": ("upgrade_activation", "insert_activation", "carry_activation", "load_facts",
                "consolidation_fingerprint", "admit_replacement"),
    "flowapi": ("consolidate_authorize", "consolidate_resolve"),
}
PRODUCTION = ("odin/catalog/activation_darwin.odin", "odin/catalog/consolidate_darwin.odin",
              "odin/catalog/consolidate_decision.odin", "odin/flowapi/consolidate.odin",
              "odin/flowapi/consolidate_schema.odin", "odin/cmd/noko/consolidate_args.odin",
              "odin/cmd/noko/consolidate_darwin.odin", "odin/cmd/noko/consolidate_serve_darwin.odin")
FIXTURE_IDS = re.compile(r'"(alpha|bravo|charlie|delta|mike|oscar|merged)["/]')


def boundaries(work):
    """Internal names stay internal and production adapters hold no fixture identifiers."""
    canned = [name for name in PRODUCTION if FIXTURE_IDS.search((ROOT / name).read_text())]
    need(not canned, f"no fixture identifier in production adapters {canned}")
    status, out = run(["odin", "check", "tests/workflow_consolidation/probe_private", "-vet",
                       "-max-error-count:20"], work, "probe-private")
    need(status != 0, "private probe is rejected", out)
    for package, names in PRIVATE.items():
        for name in names:
            need(f"'{name}' is not exported by '{package}'" in out, f"{package}.{name} stays private", out)


def main():
    faults = fault_controls.wanted("verify:workflow-consolidation", fault_controls.defines(
        "CONSOLIDATE_MUTANT", MUTANTS, "tests/workflow_consolidation/replay"))
    base = os.environ.get("RAVEN_RUN_DIR")
    if not base or not pathlib.Path(base).is_dir():
        sys.exit("RAVEN_RUN_DIR is required: run inside `raven builds run`")
    for required in (RAVEN, MODEL, LEAN, ROOT / REPLAY / "main.odin"):
        if not required.exists():
            sys.exit(f"missing prerequisite {required}")
    if shutil.which("quint") is None or shutil.which("odin") is None:
        sys.exit("pinned quint and odin are required on PATH")
    work = pathlib.Path(tempfile.mkdtemp(prefix="consolidate-proof.", dir=base))
    (work / "itf").mkdir()
    print(f"seed={SEED} work={work}", flush=True)

    boundaries(work)
    lean(work)

    status, out = run([RAVEN, "quint", "check", MODEL], work, "quint-check")
    need(status == 0, "quint model checks", out)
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
    document = json.loads(traces["active_run"].read_text())
    document["states"][-1]["s"]["status"] = "ok"
    tampered = work / "tampered.itf.json"
    tampered.write_text(json.dumps(document))
    status, out = run([binaries["none"], tampered], work, "tampered")
    need(status == 1 and "field status" in out, "tampered trace rejected", out)

    if faults:
        for mutant, target in MUTANTS.items():
            binary = work / f"replay-mutant-{mutant}"
            status, out = run(["odin", "build", REPLAY, "-vet", "-vet-packages:main", "-o:none",
                               f"-define:CONSOLIDATE_MUTANT={mutant}", f"-out:{binary}"], work, f"build-{mutant}")
            need(status == 0 and binary.exists(), f"mutant {mutant} builds", out)
            status, out = run([binary, traces[target]], work, f"mutant-{mutant}")
            need(status == 1 and "STATE_MISMATCH" in out, f"mutant {mutant} diverges on {target}", out)
    shutil.rmtree(work)


main()
