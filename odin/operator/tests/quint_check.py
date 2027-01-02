#!/usr/bin/env python3
"""Quint gate for odin/operator discovery.

Run through `.raven/raven builds run -- python -B odin/operator/tests/quint_check.py`
so RAVEN_RUN_DIR names private scratch. Every stage is a foreground command run
to exit and its command line, status and complete log path are printed. The
stages are Quint typecheck, named witness runs and the invariant, trace
conversion with witness requirements, replay of every recorded step through the
public operator.lookup and operator.at, malformed trace rejection and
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
sys.path.append(str(Path(__file__).resolve().parents[3] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

if not os.environ.get("RAVEN_RUN_DIR"):
    sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
os.chdir(ROOT)
RUN = run_dir(ROOT) / "operator-discovery-quint"
RUN.mkdir()
SPEC = "odin/operator/discovery.qnt"
FAILURES = []
MUTANTS = {
    "swapped_mounts": "events_models",
    "shifted_lineage": "lineage",
    "dropped_launch": "resume",
    "writable_read": "diff",
    "diff_64k": "diff",
    "writable_inspect": "worker",
    "launching_reconcile": "workflow_reconcile",
    "shifted_storage": "storage",
    "writable_get": "storage",
    "storage_grant": "storage",
    "storage_limit": "storage",
    "dropped_reconcile_write": "reconcile",
    "dropped_hook_listen": "hook",
    "swapped_additions": "reconcile_hook",
    "weak_reconcile_bound": "reconcile",
    "weak_hook_bound": "hook",
    "writable_query": "search_index",
    "routine_grant": "routine",
    "swapped_service": "service",
    "writable_service_discover": "service",
    "dropped_service_listen": "service",
    "service_serve_grant": "service",
    "weak_service_bound": "service",
    "dropped_key_list_write": "key_list",
    "dropped_client_network": "client",
}
faults = fault_controls.wanted("verify:discovery", fault_controls.defines(
    "OP_MUTANT", MUTANTS, 'odin/operator/replay'))
COUNTER = [0]


def run(label, cmd, expect=(0,), timeout=1800):
    COUNTER[0] += 1
    log = RUN / f"{COUNTER[0]:02d}-{label}.log"
    cmd = [str(c) for c in cmd]
    if label in {"raven-quint-check", "quint-named-runs", "quint-invariant"}:
        cmd = [sys.executable, "-B", "scripts/migration/formal.py", *cmd]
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
         "worker", "storage", "reconcile", "hook", "search_index", "routine", "deliverable", "hierarchy",
         "workflow_reconcile", "service", "key_list", "key_list_miss", "client", "near_miss", "near_miss_added", "invalid_index",
         "connector_1", "connector_2", "connector_3", "connector_4"]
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
# Named table boundaries, authored apart from the model and production.
COUNT = 181
READS = "Reads_Store"
EDITS = "Reads_Store,Writes_Store"
SERVES = "Reads_Store,Writes_Store,Listens"
INDEX_LIMIT = "derived and rebuildable; no network"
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
    ("noko.storage.put", 119, "Storage", "Store_Write", "Reads_Local,Reads_Store,Writes_Store", "Line",
     "body up to 1 MiB and the grant ceiling; key up to 1024 bytes and 64 components"),
    ("noko.storage.get", 120, "Storage", "Store_Read", "Reads_Store", "Stream",
     "object up to 1 MiB and the grant ceiling; key up to 1024 bytes and 64 components"),
    ("noko.storage.head", 121, "Storage", "Store_Read", "Reads_Store", "Line",
     "key up to 1024 bytes and 64 components"),
    ("noko.storage.list", 122, "Storage", "Store_Read", "Reads_Store", "Report",
     "limit 1 to 100, default 100; tree up to 4096 entries and 64 MiB"),
    ("noko.storage.delete", 123, "Storage", "Store_Write", "Reads_Store,Writes_Store", "Line",
     "key up to 1024 bytes and 64 components; an unknown outcome is never retried"),
    ("noko.events.reconcile", 124, "Events", "Store_Write", EDITS, "Json", "one event per request"),
    ("noko.hook.intake", 125, "Hook", "Loopback", SERVES, "Json", "body at most 32768"),
    ("noko.search-index.rebuild", 126, "Search_Index", "Store_Write", EDITS, "Report", INDEX_LIMIT),
    ("noko.search-index.sync", 127, "Search_Index", "Store_Write", EDITS, "Report", INDEX_LIMIT),
    ("noko.search-index.status", 128, "Search_Index", "None", READS, "Report", INDEX_LIMIT),
    ("noko.search-index.query", 129, "Search_Index", "None", READS, "Report",
     "query 1..4096 bytes, limit 1..50, local lexical coverage only"),
    ("noko.routine.create", 130, "Routine", "Store_Write", EDITS, "Json", "N divides 60"),
    ("noko.routine.inspect", 131, "Routine", "None", READS, "Json", "one record"),
    ("noko.routine.list", 132, "Routine", "None", READS, "Json", "N is 1 to 1000"),
    ("noko.routine.disable", 133, "Routine", "Store_Write", EDITS, "Json", "active only"),
    ("noko.routine.set-status", 134, "Routine", "Store_Write", EDITS, "Json", "completed is terminal"),
    ("noko.routine.set-overlap-policy", 135, "Routine", "Store_Write", EDITS, "Json",
     "caps only with queue or concurrent"),
    ("noko.routine.complete", 136, "Routine", "Store_Write", EDITS, "Json", "terminal until delete"),
    ("noko.routine.delete", 137, "Routine", "Store_Write", EDITS, "Json", "permanent"),
    ("noko.routine.serve", 138, "Routine", "Loopback", SERVES, "Stream", "one request, 60 seconds, 64 KiB response"),
    ("noko.work.deliverable-record", 139, "Handover", "Store_Write", EDITS, "Report", "4096 rows"),
    ("noko.work.deliverable-list", 140, "Handover", "None", READS, "Report", "32 rows per page"),
    ("noko.work.deliverable-verify", 141, "Handover", "None", READS, "Report", "at most 4096 bytes"),
    ("noko.work.tree", 142, "Work", "None", READS, "Report", "DEPTH 0 to 4095"),
    ("noko.work.dependencies", 143, "Work", "None", READS, "Report", "one task of the selected topic"),
    ("noko.work.unlink", 144, "Work", "Store_Write", EDITS, "Report", "exact directed link"),
    ("noko.work.depend", 145, "Work", "Store_Write", EDITS, "Report", "4096 prerequisites"),
    ("noko.work.undepend", 146, "Work", "Store_Write", EDITS, "Report", "exact prerequisite must exist"),
    ("noko.work.unblock", 147, "Work", "Store_Write", EDITS, "Report", "every transitive prerequisite done"),
    ("noko.workflow.reconcile", 148, "Durable", "Store_Write", EDITS, "Json",
     "positive decimals; HEAD, OP and HASH are 64 lowercase hex digits"),
    ("noko.service.discover", 149, "Service", "None", "Reads_Local", "Json",
     "root path up to 1024 bytes, up to 16 --scope operands, 128 operations, 32 sources, 4 MiB total"),
    ("noko.service.serve", 150, "Service", "Loopback", "Reads_Local,Listens", "Stream",
     "one request, 5 seconds (hard alarm 6), 16 KiB body, 8 KiB document, depth 7, 64 selections, 256 KiB response"),
    ("noko.service.key.list", 151, "Managed", "Store_Write", EDITS, "Json", "4096 grants"),
    ("noko.serve.client.enroll", 152, "Managed", "Profile_Write", "Reads_Profile,Writes_Profile,Network", "Json",
     "32 bindings, 88-byte frame, 5 seconds per exchange, 64 KiB response"),
    ("noko.serve.client.save", 153, "Managed", "Profile_Write", "Reads_Profile,Writes_Profile", "Json", "32 bindings, 63-byte name"),
    ("noko.serve.client.list", 154, "Managed", "None", "Reads_Profile", "Json", "32 bindings"),
    ("noko.serve.client.show", 155, "Managed", "None", "Reads_Profile", "Json", "one binding"),
    ("noko.serve.client.use", 156, "Managed", "Profile_Write", "Reads_Profile,Writes_Profile", "Json", "one selected name"),
    ("noko.serve.client.remove", 157, "Managed", "Profile_Write", "Reads_Profile,Writes_Profile", "Json", "one binding"),
    ("noko.serve.client.status", 158, "Managed", "Loopback", "Reads_Profile,Network", "Json",
     "four exchanges, 5 seconds per exchange, 64 KiB response"),
    ("noko.connector.google-service.projects.list", 159, "Connector", "projects.list", "Reads_Store,Writes_Store,Network", "Json",
     "10 pages, 100 items; 30 seconds; 1 MiB per body; 64 KiB JSON output"),
    ("noko.connector.google-service.projects.get", 160, "Connector", "projects.get", "Reads_Store,Writes_Store,Network", "Json",
     "30 seconds; 1 MiB response body; 64 KiB JSON output"),
    ("noko.connector.google-service.services.list", 161, "Connector", "services.list", "Reads_Store,Writes_Store,Network", "Json",
     "10 pages, 100 items; 30 seconds; 1 MiB per body; 64 KiB JSON output"),
    ("noko.connector.google-service.services.get", 162, "Connector", "services.get", "Reads_Store,Writes_Store,Network", "Json",
     "30 seconds; 1 MiB response body; 64 KiB JSON output"),
    ("noko.connector.google-service.keys.list", 163, "Connector", "keys.list", "Reads_Store,Writes_Store,Network", "Json",
     "10 pages, 100 items; 30 seconds; 1 MiB per body; 64 KiB JSON output"),
    ("noko.connector.google-service.keys.get", 164, "Connector", "keys.get", "Reads_Store,Writes_Store,Network", "Json",
     "30 seconds; 1 MiB response body; 64 KiB JSON output"),
    ("noko.connector.google-service.iam.test", 165, "Connector", "iam.test", "Reads_Store,Writes_Store,Network", "Json",
     "32 distinct permissions; 30 seconds; 1 MiB response body; 64 KiB JSON output"),
    ("noko.connector.google-service.quotas.list", 166, "Connector", "quotas.list", "Reads_Store,Writes_Store,Network", "Json",
     "10 pages, 100 items; 30 seconds; 1 MiB per body; 64 KiB JSON output"),
    ("noko.connector.google-service.overrides.list", 167, "Connector", "overrides.list", "Reads_Store,Writes_Store,Network", "Json",
     "10 pages, 100 items; 30 seconds; 1 MiB per body; 64 KiB JSON output"),
    ("noko.connector.google-service.services.enable", 168, "Connector", "services.enable", "Reads_Store,Writes_Store,Network", "Json",
     "300-second plan; at most 150 polls in five minutes; 1 MiB per body; 64 KiB JSON output"),
    ("noko.connector.google-service.overrides.create", 169, "Connector", "overrides.create", "Reads_Store,Writes_Store,Network", "Json",
     "300-second plan; at most 150 polls in five minutes; 1 MiB per body; 64 KiB JSON output"),
    ("noko.connector.google-service.overrides.update", 170, "Connector", "overrides.update", "Reads_Store,Writes_Store,Network", "Json",
     "300-second plan; at most 150 polls in five minutes; 1 MiB per body; 64 KiB JSON output"),
    ("noko.connector.google-service.overrides.delete", 171, "Connector", "overrides.delete", "Reads_Store,Writes_Store,Network", "Json",
     "300-second plan; at most 150 polls in five minutes; 1 MiB per body; 64 KiB JSON output"),
    ("noko.connector.google-service.keys.create", 172, "Connector", "keys.create", "Reads_Store,Writes_Store,Network", "Json",
     "300-second plan; at most 150 polls in five minutes; 1 MiB per body; 64 KiB JSON output"),
    ("noko.connector.google-service.keys.restrict", 173, "Connector", "keys.restrict", "Reads_Store,Writes_Store,Network", "Json",
     "300-second plan; at most 150 polls in five minutes; 1 MiB per body; 64 KiB JSON output"),
    ("noko.connector.google-service.projects.delete", 174, "Connector", "projects.delete", "Reads_Store,Writes_Store,Network", "Json",
     "300-second plan; at most 150 polls in five minutes; 1 MiB per body; 64 KiB JSON output"),
    ("noko.connector.google-service.projects.restore", 175, "Connector", "projects.restore", "Reads_Store,Writes_Store,Network", "Json",
     "300-second plan; at most 150 polls in five minutes; 1 MiB per body; 64 KiB JSON output"),
    ("noko.connector.google-service.keys.delete", 176, "Connector", "keys.delete", "Reads_Store,Writes_Store,Network", "Json",
     "300-second plan; at most 150 polls in five minutes; 1 MiB per body; 64 KiB JSON output"),
    ("noko.connector.google-service.keys.restore", 177, "Connector", "keys.restore", "Reads_Store,Writes_Store,Network", "Json",
     "300-second plan; at most 150 polls in five minutes; 1 MiB per body; 64 KiB JSON output"),
    ("noko.connector.google-service.billing.get", 178, "Connector", "billing.get", "Reads_Store,Writes_Store,Network", "Json",
     "30 seconds; 1 MiB response body; 64 KiB JSON output"),
    ("noko.connector.google-service.billing.link", 179, "Connector", "billing.link", "Reads_Store,Writes_Store,Network", "Json",
     "300-second plan; at most 150 polls in five minutes; 1 MiB per body; 64 KiB JSON output"),
    ("noko.connector.google-service.billing.unlink", 180, "Connector", "billing.unlink", "Reads_Store,Writes_Store,Network", "Json",
     "300-second plan; at most 150 polls in five minutes; 1 MiB per body; 64 KiB JSON output"),
]
for row in ROWS:
    full = dict(zip(FIELDS[4:], row))
    for op, idx in (("lookup", -1), ("select", row[1])):
        require(any(s["op"] == op and s["hit"] and s["idx"] == idx and all(s[k] == v for k, v in full.items())
                    for s in seen), f"no full-row {op} witness for {row[0]} at {row[1]}")
for group in ("Topic", "Generation", "Events","Serve_Compare", "Serve_Read", "Serve_Control", "Continue", "Runtime", "Work_Service", "Derive", "Lineage", "Worker", "Storage", "Hook", "Search_Index", "Routine", "Handover", "Work", "Durable", "Service", "Managed"):
    require(any(s["hit"] and s["group"] == group for s in seen), f"no scope witness for {group}")
for grant in ("Loopback", "Loopback_Write", "Loopback_Store_Launch", "Store_Launch", "Store_Write", "Store_Read", "None"):
    require(any(s["hit"] and s["grant"] == grant for s in seen), f"no grant witness for {grant}")
require(any(s["hit"] and s["ordinal"] == 96 for s in seen) and any(s["hit"] and s["ordinal"] == 97 for s in seen),
        "no status or lineage witness at 96 and 97")
require(sum(1 for s in seen if s["op"] == "lookup" and not s["hit"]) >= 7, "fewer than seven near-miss witnesses")
for key in ("noko.workflow.reconcil", "noko.workflow.reconcile ", "NOKO.WORKFLOW.RECONCILE"):
    require(any(s["op"] == "lookup" and not s["hit"] and s["key"] == key for s in seen), f"no near-miss witness {key!r}")
for key in ("noko.storage","noko.storage.PUT", "noko.storage.put ", "noko.storage.s3"):
    require(any(s["op"] == "lookup" and not s["hit"] and s["key"] == key for s in seen), f"no near-miss witness {key!r}")
for key in ("noko.events.reconcil", "noko.events.reconcile.retry", "noko.hook", "noko.hook.intake ", "NOKO.HOOK.INTAKE",
            "noko.search-index", "noko.search-index.", "noko.search-index.query ", "noko.routine", "noko.routine.",
            "noko.routine.serve ", "NOKO.ROUTINE.SERVE"):
    require(any(s["op"] == "lookup" and not s["hit"] and s["key"] == key for s in seen), f"no near-miss witness {key!r}")
for key in ("noko.service", "noko.service.", "noko.service.discover ", "noko.service.serve ", "NOKO.SERVICE.DISCOVER",
            "NOKO.SERVICE.SERVE", "noko.service.key.list ", "NOKO.SERVICE.KEY.LIST",
            "noko.serve.client", "noko.serve.client.status ", "NOKO.SERVE.CLIENT.STATUS"):
    require(any(s["op"] == "lookup" and not s["hit"] and s["key"] == key for s in seen), f"no near-miss witness {key!r}")
for bad in (-1, COUNT, COUNT + 1):
    require(any(s["op"] == "select" and not s["hit"] and s["idx"] == bad for s in seen), f"no invalid index witness {bad}")
require(len(seen) >= 40, "too few recorded states")

# 3. Replay through the public production procedures, checked memory, both modes.
files = sorted(tsv.glob("*.tsv"))
require(len(files) == len(NAMED), "a converted trace is missing")
exes = {}
for mode in check_modes.select(("none", "speed")):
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
    # A storage row records its whole limit: a shortened one is a mismatch.
    stored = (tsv / "storage.tsv").read_text().splitlines()
    put = stored[1].split("\t")
    reject("m-storage-limit.tsv", "\n".join([stored[0], "\t".join(put[:10] + [put[10][:-1]])]) + "\n", "MISMATCH")

# 5. Targeted production mutants: each must build, then diverge on traces the original passes.
for mutant, trace in MUTANTS.items() if faults else ():
    mexe = RUN / f"replay-mutant-{mutant}"
    built, _ = run(f"mutant-build-{mutant}", ["odin", "build", "odin/operator/replay", *check_modes.plain(), "-vet", "-vet-packages:main,operator",
                                              f"-define:OP_MUTANT={mutant}", f"-out:{mexe}"])
    if not built:
        continue
    names = {"events_models": ["events", "models"], "reconcile_hook": ["reconcile", "hook"]}.get(trace, [trace])
    ok, out = run(f"mutant-diverges-{mutant}", [mexe, *[tsv / f"{n}.tsv" for n in names]], expect=(1,))
    require("MISMATCH" in out, f"mutant {mutant} did not report an observable mismatch")
# The unperturbed replay accepts the worker trace again after its mutant diverged.
if faults and "none" in exes:
    run("replay-restored-worker", [exes["none"], tsv / "worker.tsv"])
    run("replay-restored-storage", [exes["none"], tsv / "storage.tsv"])
    run("replay-restored-additions", [exes["none"], *[tsv / f"{n}.tsv" for n in ("reconcile", "hook", "search_index", "routine", "deliverable", "hierarchy", "workflow_reconcile", "service", "key_list", "client")]])

if FAILURES:
    print("\nFAILED:", *FAILURES, sep="\n  ")
    sys.exit(1)
print("operator discovery quint gate ok")
