#!/usr/bin/env python3
"""Quint gate for odin/operator discovery.

Run through `.raven/raven builds run -- python -B odin/operator/tests/quint_check.py`
so RAVEN_RUN_DIR names private scratch. Every stage is a foreground command run
to exit and its command line, status and complete log path are printed. The
stages are Quint typecheck, named witness runs and the invariant, trace
conversion with witness requirements, replay of every recorded step through the
public operator.lookup and operator.at, malformed trace rejection and five
targeted production observation mutants that must each diverge on the same
traces the original passes. A mutant build failure is a failure, never a
rejection. Standard library only. No network, account, desktop or provider.
"""
import json
import os
from pathlib import Path
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "scripts"))
from noko_simulation import run_dir  # noqa: E402

if not os.environ.get("RAVEN_RUN_DIR"):
    sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
os.chdir(ROOT)
RUN = run_dir(ROOT) / "operator-discovery-quint"
RUN.mkdir()
SPEC = "odin/operator/discovery.qnt"
FAILURES = []
COUNTER = [0]


def run(label, cmd, expect=(0,), timeout=1800):
    COUNTER[0] += 1
    log = RUN / f"{COUNTER[0]:02d}-{label}.log"
    cmd = [str(c) for c in cmd]
    started = time.monotonic()
    try:
        p = subprocess.run(cmd, cwd=ROOT, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                           stdin=subprocess.DEVNULL, timeout=timeout)
        code, out = p.returncode, p.stdout
    except subprocess.TimeoutExpired as e:
        code, out = -9, (e.stdout or b"") + b"\nTIMEOUT\n"
    log.write_bytes(b"$ " + " ".join(cmd).encode() + b"\n" + out + f"\n[exit {code}]\n".encode())
    good = code in expect
    print(f"{'ok  ' if good else 'FAIL'} {label}: exit {code} in {time.monotonic() - started:.1f}s log {log}", flush=True)
    if not good:
        FAILURES.append(f"{label} exited {code}, log {log}")
    return good, out.decode(errors="replace")


def require(cond, what):
    if not cond:
        FAILURES.append(what)
        print(f"FAIL {what}", flush=True)
    return cond


# 1. Model: typecheck, named witness runs and the invariant.
traces = RUN / "traces"
traces.mkdir()
run("quint-version", ["quint", "--version"])
run("raven-quint-check", [".raven/raven", "quint", "check", SPEC])
run("quint-named-runs", ["quint", "test", SPEC, "--match", "_run$", "--backend", "rust", "--seed=12345",
                         "--out-itf", f"{traces}/{{test}}.itf.json"])
run("quint-invariant", ["quint", "run", SPEC, "--invariant=safe", "--max-samples=1000", "--max-steps=30",
                        "--seed=12345", "--backend", "rust", "--verbosity=1"])

NAMED = ["topic", "generation", "occurrence", "diff", "events", "models", "cancel", "resume", "continue_host", "local_continue", "status", "lineage",
         "worker", "near_miss", "invalid_index"]
FIELDS = ["op", "key", "idx", "hit", "id", "ordinal", "group", "grant", "effects", "result", "bound"]


def scalar(v):
    if isinstance(v, dict) and "#bigint" in v:
        return int(v["#bigint"])
    return v


def convert(path):
    """ITF states to one tab separated line each. Anything unexpected is a failure."""
    data = json.loads(path.read_text())
    states = data["states"]
    lines = []
    for st in states:
        row = []
        for f in FIELDS:
            v = scalar(st[f])
            if isinstance(v, bool):
                v = "true" if v else "false"
            if "\t" in str(v) or "\n" in str(v):
                raise ValueError(f"{path.name}: control character in {f}")
            row.append(str(v))
        lines.append("\t".join(row))
    return states, lines


tsv = RUN / "tsv"
tsv.mkdir()
seen = []
for name in NAMED:
    src = traces / f"{name}_run.itf.json"
    if not require(src.is_file(), f"missing witness trace {name}"):
        continue
    try:
        states, lines = convert(src)
    except (ValueError, KeyError, json.JSONDecodeError) as exc:
        require(False, f"malformed trace {name}: {exc}")
        continue
    require(scalar(states[0]["op"]) == "init", f"{name}: first state is not init")
    for st in states:
        seen.append({f: scalar(st[f]) for f in FIELDS})
    (tsv / f"{name}.tsv").write_text("\n".join(lines) + "\n")

# 2. Witness requirements: reject a trace set that no longer covers each case.
CONTROL_FX = "Reads_Store,Writes_Store,Launches,Listens"
# id, ordinal, group, grant, effects, result, bound
ROWS = [
    ("noko.topic", 98, "Topic", "Store_Write", "Reads_Store,Writes_Store", "Json", "32 topics"),
    ("noko.workflow.serve.generation", 99, "Generation", "Loopback", "Reads_Store,Listens", "Stream", "16 requests"),
    ("noko.events.occurrence", 100, "Events", "Store_Write", "Reads_Store,Writes_Store", "Json", "3600 seconds"),
    ("noko.workflow.serve.session-diff", 101, "Serve_Compare", "Loopback", "Reads_Store,Listens", "Stream", "512 KiB"),
    ("noko.workflow.serve.runtime.events", 102, "Serve_Read", "Loopback", "Reads_Store,Listens", "Stream",
     "after 0 to 4096"),
    ("noko.workflow.serve.runtime.models", 103, "Serve_Read", "Loopback", "Reads_Store,Listens", "Stream",
     "64 KiB response"),
    ("noko.workflow.serve.control.cancel", 104, "Serve_Control", "Loopback_Write", "Reads_Store,Writes_Store,Listens",
     "Stream", "R 1 to 4096"),
    ("noko.workflow.serve.control.resume", 105, "Serve_Control", "Loopback_Store_Launch", CONTROL_FX, "Stream",
     "R 1 to 4096"),
    ("noko.workflow.serve.control.continue", 106, "Serve_Control", "Loopback_Store_Launch", CONTROL_FX, "Stream",
     "R 1 to 4096"),
    ("noko.workflow.continue", 107, "Continue", "Store_Launch", "Reads_Store,Writes_Store,Launches", "Report",
     "72 tokens"),
    ("noko.worker.classify", 115, "Worker", "Store_Launch", "Reads_Local,Writes_Store,Launches", "Json",
     "5 seconds per attempt"),
    ("noko.worker.resume", 116, "Worker", "Store_Launch", "Reads_Store,Writes_Store,Launches", "Json",
     "two attempts per item"),
    ("noko.worker.cancel", 117, "Worker", "Store_Write", "Reads_Store,Writes_Store", "Json", "repeats keep the first"),
    ("noko.worker.inspect", 118, "Worker", "None", "Reads_Store", "Json", "at most 16 items"),
]
for row in ROWS:
    full = dict(zip(FIELDS[4:], row))
    for op, idx in (("lookup", -1), ("select", row[1])):
        require(any(s["op"] == op and s["hit"] and s["idx"] == idx and all(s[k] == v for k, v in full.items())
                    for s in seen), f"no full-row {op} witness for {row[0]} at {row[1]}")
for group in ("Topic", "Generation", "Events","Serve_Compare", "Serve_Read", "Serve_Control", "Continue", "Runtime", "Work_Service", "Derive", "Lineage", "Worker"):
    require(any(s["hit"] and s["group"] == group for s in seen), f"no scope witness for {group}")
for grant in ("Loopback", "Loopback_Write", "Loopback_Store_Launch", "Store_Launch", "Store_Write", "None"):
    require(any(s["hit"] and s["grant"] == grant for s in seen), f"no grant witness for {grant}")
require(any(s["hit"] and s["ordinal"] == 96 for s in seen) and any(s["hit"] and s["ordinal"] == 97 for s in seen),
        "no status or lineage witness at 96 and 97")
require(sum(1 for s in seen if s["op"] == "lookup" and not s["hit"]) >= 7, "fewer than seven near-miss witnesses")
for bad in (-1, 119, 120):
    require(any(s["op"] == "select" and not s["hit"] and s["idx"] == bad for s in seen), f"no invalid index witness {bad}")
require(len(seen) >= 40, "too few recorded states")

# 3. Replay through the public production procedures, checked memory, both modes.
files = sorted(tsv.glob("*.tsv"))
require(len(files) == len(NAMED), "a converted trace is missing")
exes = {}
for mode in ("none", "speed"):
    exe = RUN / f"replay-{mode}"
    built, _ = run(f"replay-build-{mode}", ["odin", "build", "odin/operator/replay", "-vet", "-vet-packages:main,operator",
                                           f"-o:{mode}", f"-out:{exe}"])
    if built:
        exes[mode] = exe
        run(f"replay-original-{mode}", [exe, *files])

# 4. Malformed traces are rejected with a fixed diagnostic and never replayed.
exe = exes.get("none")
if exe:
    base = (tsv / "diff.tsv").read_text().splitlines()

    def reject(name, text, needle):
        path = RUN / name
        path.write_text(text)
        COUNTER[0] += 1
        p = subprocess.run([str(exe), str(path)], capture_output=True, text=True, timeout=60)
        out = p.stdout + p.stderr
        (RUN / f"{COUNTER[0]:02d}-reject-{name}.log").write_text(out)
        good = p.returncode == 1 and needle in out
        print(f"{'ok  ' if good else 'FAIL'} negative control {name}: exit {p.returncode}", flush=True)
        if not good:
            FAILURES.append(f"negative control {name} was not rejected as expected")

    cols = base[1].split("\t")
    reject("m-short.tsv", "\n".join([base[0], "\t".join(cols[:-1])]) + "\n", "DECODE")
    reject("m-op.tsv", "\n".join([base[0], "\t".join(["bogus", *cols[1:]])]) + "\n", "DECODE")
    reject("m-bool.tsv", "\n".join([base[0], "\t".join(cols[:3] + ["yes"] + cols[4:])]) + "\n", "DECODE")
    reject("m-noinit.tsv", base[1] + "\n", "DECODE")
    reject("m-empty.tsv", "", "DECODE")
    reject("m-id.tsv", "\n".join([base[0], "\t".join(cols[:4] + ["noko.workflow.continue"] + cols[5:])]) + "\n", "MISMATCH")
    reject("m-ordinal.tsv", "\n".join([base[0], "\t".join(cols[:5] + ["102"] + cols[6:])]) + "\n", "MISMATCH")
    reject("m-grant.tsv", "\n".join([base[0], "\t".join(cols[:7] + ["None"] + cols[8:])]) + "\n", "MISMATCH")
    reject("m-hit.tsv", "\n".join([base[0], "\t".join(cols[:3] + ["false"] + cols[4:])]) + "\n", "MISMATCH")

# 5. Targeted production mutants: each must build, then diverge on traces the original passes.
MUTANTS = {
    "swapped_mounts": "events_models",
    "shifted_lineage": "lineage",
    "dropped_launch": "resume",
    "writable_read": "diff",
    "diff_64k": "diff",
    "writable_inspect": "worker",
}
for mutant, trace in MUTANTS.items():
    mexe = RUN / f"replay-mutant-{mutant}"
    built, _ = run(f"mutant-build-{mutant}", ["odin", "build", "odin/operator/replay", "-vet", "-vet-packages:main,operator",
                                              f"-define:OP_MUTANT={mutant}", f"-out:{mexe}"])
    if not built:
        continue
    names = {"events_models": ["events", "models"]}.get(trace, [trace])
    ok, out = run(f"mutant-diverges-{mutant}", [mexe, *[tsv / f"{n}.tsv" for n in names]], expect=(1,))
    require("MISMATCH" in out, f"mutant {mutant} did not report an observable mismatch")
# The unperturbed replay accepts the worker trace again after its mutant diverged.
if "none" in exes:
    run("replay-restored-worker", [exes["none"], tsv / "worker.tsv"])

if FAILURES:
    print("\nFAILED:", *FAILURES, sep="\n  ")
    sys.exit(1)
print("operator discovery quint gate ok")
