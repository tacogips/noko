"""Quint model and production replay gate of docs/migration/noko-service-manifest.md.

usage: python -B tests/service_manifest/model_check.py    (inside `raven builds run`, RAVEN_RUN_DIR set)

Runs, in order, each as a foreground process with a real exit status and a log under a
unique scratch directory of RAVEN_RUN_DIR:
  1. package boundary of the external replay,
  2. the Quint model odin/servicemanifest/service_manifest.qnt and its invariants,
  3. the five deterministic witnesses (positive selection, shared child edit, duplicate
     alias, revoked scope, external denial) as ITF traces, checked apart from Quint,
  4. the importing replay in tests/service_manifest/replay, built checked and optimized,
     over every witness and over the seeded random run,
  5. tampered traces, which the replay must reject at the changed field,
  6. five replay mutants, each of which must diverge at one named step and field. A build
     failure, a crash or any other exit counts as a failure of the control.
Nothing is written under the checkout. A failing real replay keeps its trace and seed in
the scratch directory. Minimize it with `.raven/raven quint shrink TRACE NEW_FILE --runner BIN`,
using the failing replay executable as BIN. Check the minimized trace in under
tests/service_manifest before closing the failure.
"""
import copy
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
MODEL = ROOT / "odin" / "servicemanifest" / "service_manifest.qnt"
REPLAY = ROOT / "tests" / "service_manifest" / "replay"
REPLAY_REL = "tests/service_manifest/replay"
RAVEN = ROOT / ".raven" / "raven"
DEPS = ROOT / ".agents" / "skills" / "odin-package-design" / "scripts" / "deps.py"
SEED = "12345"
WANT = {"positive_run", "edit_run", "collision_run", "revoke_run", "external_run"}

# Row numbers of the model in stable ID order.
PULL, CONVERT, DETECT, FETCH = 1, 2, 3, 4
EXTERNAL_ROWS = {PULL, FETCH}
EXTERNAL_REASON = "external_handler_missing"

# Exact status sequence of each deterministic witness, from init through every action.
STATUSES = {
    "positive_run": ["init", "ok", "ok", "ok", "ok", "eligible", "ok"],
    "edit_run": ["init", "ok", "ok", "ok", "stale", "ok", "eligible"],
    "collision_run": ["init", "ok", "exists", "reserved", "duplicate", "ok", "duplicate", "ok"],
    "revoke_run": ["init", "ok", "ok", "ok", "denied", "ok", "denied", "ungranted", "denied"],
    "external_run": ["init", "ok", "ok", "external", "unknown", "ok", "ok"],
}

failures = 0
checked = 0
log_index = 0


def note(ok, label):
    global failures, checked
    checked += 1
    if not ok:
        failures += 1
    print(f"{'ok' if ok else 'FAIL'}: {label}", flush=True)
    return ok


def run(args, work, label, env=None, expect=0):
    """Run one foreground command, keep its complete log and return (code, text)."""
    global log_index
    log_index += 1
    log = work / "logs" / f"{log_index:02d}-{label}.log"
    merged = dict(os.environ)
    merged.update(env or {})
    proc = subprocess.run([str(a) for a in args], cwd=ROOT, env=merged, capture_output=True, text=True, timeout=1800)
    text = proc.stdout + proc.stderr
    log.write_text(text)
    print(f"[{label}] exit={proc.returncode} log={log}", flush=True)
    if expect is not None and proc.returncode != expect:
        print(text[-4000:], flush=True)
    return proc.returncode, text


def num(v):
    if isinstance(v, dict) and "#bigint" in v:
        return int(v["#bigint"])
    return v


def bigint(n):
    return {"#bigint": str(n)}


def load(path):
    return json.loads(path.read_text())


def ints(values):
    return [num(v) for v in values]


def check_trace_independently(name, doc):
    """Checks of a trace that use neither the Quint invariants nor the replay."""
    states = doc["states"]
    first = states[0]
    good = first["inp"]["op"] == "init" and first["s"]["status"] == "init"
    good = good and first["s"]["gd"] and first["s"]["gr"] and num(first["s"]["rev"]) == 0
    for before, after in zip(states, states[1:]):
        a, b, op = before["s"], after["s"], after["inp"]["op"]
        good = good and op != "init"
        published = op in ("register", "share", "edit") and b["status"] == "ok"
        if published:
            moves = 0 if (op == "edit" and not a["shared"]) else 1
            good = good and num(b["rev"]) == num(a["rev"]) + moves
        else:
            same = all(num(a[k]) == num(b[k]) for k in ("rev", "pulls", "edits"))
            good = good and same and a["shared"] == b["shared"] and a["alias_fetch"] == b["alias_fetch"]
        # Grants only shrink and a failed pin or any other step keeps the selection.
        good = good and (not b["gd"] or a["gd"]) and (not b["gr"] or a["gr"])
        if not (op == "select" and b["status"] == "ok"):
            good = good and all(num(a[k]) == num(b[k]) for k in ("sel", "sel_rev"))
        if op == "recheck" and b["status"] == "eligible":
            good = good and num(b["sel"]) in (CONVERT, DETECT) and num(b["sel_rev"]) == num(b["rev"]) and b["gr"]
        # Rows need the read scope and only shipped rows are executable.
        good = good and (b["gr"] or b["vis"] == [])
        good = good and set(ints(b["exe"])) <= {CONVERT, DETECT} and set(ints(b["exe"])) <= set(ints(b["vis"]))
        good = good and num(b["pulls"]) <= 1 and len(b["reasons"]) == len(b["vis"]) == len(b["contracts"])
        good = good and (b["status"] == "ok" or op != "discover" or b["vis"] == [])
    return note(good, f"independent trace check {name}")


def operations(doc):
    return [x["inp"]["op"] for x in doc["states"]]


def statuses(doc):
    return [x["s"]["status"] for x in doc["states"]]


def check_witnesses(traces):
    docs = {n: load(p) for n, p in traces.items()}
    for name, doc in docs.items():
        check_trace_independently(name, doc)
        note(statuses(doc) == STATUSES[name], f"witness status sequence {name}")

    positive = docs["positive_run"]["states"]
    listed = positive[3]["s"]
    note(ints(listed["vis"]) == [PULL, CONVERT, DETECT, FETCH], "witness positive lists every row in ID order")
    note(listed["reasons"] == [EXTERNAL_REASON, "", "", EXTERNAL_REASON], "witness positive marks declarations external_handler_missing")
    note(listed["contracts"][1:3] == ["convert_request>markdown#7", "detect_request>classification#6"], "witness positive contracts")
    note(ints(positive[-1]["s"]["vis"]) == [CONVERT, DETECT] and ints(positive[-1]["s"]["exe"]) == [CONVERT, DETECT],
         "witness positive executable-only lists the shipped rows")
    note(positive[5]["s"]["status"] == "eligible" and num(positive[5]["s"]["sel"]) == DETECT, "witness positive selection is eligible")

    edit = docs["edit_run"]["states"]
    note(edit[3]["inp"]["op"] == "edit" and edit[3]["s"]["shared"] and num(edit[3]["s"]["rev"]) == num(edit[2]["s"]["rev"]) + 1,
         "witness shared child edit moves the revision")
    note(edit[4]["s"]["status"] == "stale" and edit[6]["s"]["status"] == "eligible" and num(edit[6]["s"]["sel_rev"]) == num(edit[6]["s"]["rev"]),
         "witness stale pin then fresh eligible pin")

    collide = docs["collision_run"]["states"]
    refused = [i for i, x in enumerate(collide) if x["s"]["status"] in ("exists", "reserved", "duplicate")]
    note(len(refused) == 4 and all(
        all(num(collide[i]["s"][k]) == num(collide[i - 1]["s"][k]) for k in ("rev", "pulls", "edits")) for i in refused),
        "witness refused registrations publish nothing")
    note(any(x["inp"]["op"] == "register" and num(x["inp"]["alias"]) == 1 and x["s"]["status"] == "duplicate" for x in collide),
         "witness duplicate alias")
    note(num(collide[-1]["s"]["pulls"]) == 1 and ints(collide[-1]["s"]["vis"]) == [PULL, CONVERT, DETECT, FETCH],
         "witness one registration published")

    revoke = docs["revoke_run"]["states"]
    note(not revoke[3]["s"]["gr"] and revoke[3]["s"]["gd"] and num(revoke[4]["s"]["sel"]) == DETECT and revoke[4]["s"]["status"] == "denied",
         "witness revoked read denies the pinned row")
    note(revoke[5]["s"]["status"] == "ok" and revoke[5]["s"]["vis"] == [], "witness revoked read lists nothing")

    external = docs["external_run"]["states"]
    note(external[3]["s"]["status"] == "external" and num(external[3]["s"]["sel"]) == FETCH, "witness external pin is never eligible")
    note(external[4]["s"]["status"] == "unknown" and ints(external[5]["s"]["vis"]) == [FETCH]
         and external[5]["s"]["exe"] == [] and external[5]["s"]["reasons"] == [EXTERNAL_REASON], "witness external row is declaration only")
    return docs


def first_step(doc, predicate):
    for i, state in enumerate(doc["states"]):
        if i > 0 and predicate(state["inp"], state["s"]):
            return i
    return None


# Mutant -> (directed trace, step predicate, first differing field). The step is found in
# the model trace, apart from the replay, and the replay must stop exactly there.
MUTANTS = {
    "ignore_child_digest": (
        "edit_run",
        lambda inp, s: inp["op"] == "edit" and s["status"] == "ok" and s["shared"],
        "rev",
    ),
    "accept_alias": (
        "collision_run",
        lambda inp, s: inp["op"] == "register" and num(inp["alias"]) == 1 and s["status"] == "duplicate",
        "status",
    ),
    "drop_scope": (
        "positive_run",
        lambda inp, s: inp["op"] == "discover" and len(s["vis"]) > 0,
        "vis",
    ),
    "swap_output": (
        "external_run",
        lambda inp, s: inp["op"] == "discover" and bool(set(ints(s["vis"])) & EXTERNAL_ROWS),
        "contracts",
    ),
    "promote_external": (
        "external_run",
        lambda inp, s: inp["op"] == "recheck" and s["status"] == "external",
        "status",
    ),
}
FAILURE_LINE = re.compile(r" step (\d+) action (\S+) kind (\S+)")
FIELD_LINE = re.compile(r"^\s+field (\S+):", re.MULTILINE)


def tamper(docs, out, binary):
    """Each control corrupts exactly one expected observable or the shape."""

    def changed(name, fn):
        doc = copy.deepcopy(docs[name])
        fn(doc["states"])
        return doc

    def last_status(states):
        states[-1]["s"]["status"] = "unknown" if states[-1]["s"]["status"] != "unknown" else "ok"

    def revision_up(states):
        states[-1]["s"]["rev"] = bigint(num(states[-1]["s"]["rev"]) + 1)

    def reverse_rows(states):
        states[-1]["s"]["vis"] = list(reversed(states[-1]["s"]["vis"]))

    def other_contract(states):
        states[5]["s"]["contracts"] = ["fout>fin#1"]

    def drop_selection(states):
        states[-1]["s"]["sel"] = bigint(0)

    def widen_grant(states):
        states[-1]["s"]["gr"] = True

    def surplus_input(states):
        states[2]["inp"]["extra"] = True

    def unknown_op(states):
        states[2]["inp"]["op"] = "frobnicate"

    controls = [
        ("status", "positive_run", last_status, "status"),
        ("revision", "edit_run", revision_up, "rev"),
        ("row-order", "positive_run", reverse_rows, "vis"),
        ("contract", "external_run", other_contract, "contracts"),
        ("selection", "positive_run", drop_selection, "sel"),
        ("grant", "revoke_run", widen_grant, "gr"),
        ("surplus-input", "positive_run", surplus_input, None),
        ("unknown-op", "positive_run", unknown_op, None),
    ]
    for label, name, fn, field in controls:
        path = out / f"tamper-{label}.itf.json"
        path.write_text(json.dumps(changed(name, fn)))
        proc = subprocess.run([str(binary), str(path)], capture_output=True, text=True, timeout=300)
        text = proc.stdout + proc.stderr
        if field is None:
            good = proc.returncode == 1 and " kind DECODE" in text
        else:
            good = proc.returncode == 1 and " kind STATE_MISMATCH" in text and f"field {field}:" in text
        note(good, f"tampered trace {label} rejected")
        if not good:
            print(text[-3000:])


def main():
    faults = fault_controls.wanted("verify:service-manifest", fault_controls.defines(
        "SERVICE_MUTANT", MUTANTS, "tests/service_manifest/replay"))
    work_root = os.environ.get("RAVEN_RUN_DIR")
    if not work_root or not pathlib.Path(work_root).is_dir():
        sys.exit("RAVEN_RUN_DIR is required: run inside `raven builds run`")
    for needed in (RAVEN, MODEL, REPLAY / "main.odin", DEPS):
        if not needed.exists():
            sys.exit(f"missing prerequisite {needed}")
    if shutil.which("quint") is None or shutil.which("odin") is None:
        sys.exit("pinned quint and odin are required on PATH")
    work = pathlib.Path(tempfile.mkdtemp(prefix="service-manifest-model.", dir=work_root))
    (work / "logs").mkdir()
    traces_dir = work / "itf"
    traces_dir.mkdir()
    print(f"seed={SEED} work={work}", flush=True)

    code, _ = run([sys.executable, "-B", DEPS, REPLAY_REL, "--require", "odin/servicemanifest",
                   "--forbid", "odin/cmd", "--forbid", "odin/flowapi", "--forbid", "odin/runhost"], work, "deps")
    note(code == 0, "replay imports the public production package and no host")

    code, _ = run([RAVEN, "quint", "check", MODEL], work, "quint-check")
    note(code == 0, "quint model checks")
    code, _ = run(["quint", "test", MODEL, "--match", "_run$", "--backend", "rust", f"--seed={SEED}",
                   "--out-itf", f"{traces_dir}/{{test}}.itf.json"], work, "quint-test")
    note(code == 0, "quint directed witnesses pass")
    traces = {p.name[: -len(".itf.json")]: p for p in sorted(traces_dir.glob("*_run.itf.json"))}
    note(set(traces) == WANT and all(p.stat().st_size > 0 for p in traces.values()), f"directed traces are exactly {sorted(WANT)}")
    if set(traces) != WANT:
        print(f"checked={checked} failures={failures}")
        sys.exit(1)
    docs = check_witnesses(traces)

    binaries = {}
    for mode in check_modes.select(("none", "speed")):
        binary = work / f"replay-{mode}"
        code, _ = run(["odin", "build", REPLAY, "-vet", "-vet-packages:main", f"-o:{mode}", f"-out:{binary}"],
                      work, f"build-replay-{mode}")
        note(code == 0 and binary.exists(), f"external replay builds in {mode} mode")
        binaries[mode] = binary
    if failures:
        print(f"checked={checked} failures={failures}")
        sys.exit(1)

    for mode, binary in binaries.items():
        for name in sorted(WANT):
            proc = subprocess.run([str(binary), str(traces[name])], capture_output=True, text=True, timeout=600)
            ok = proc.returncode == 0 and "leaks=0 bad_frees=0" in proc.stdout
            note(ok, f"replay {mode} {name}")
            if not ok:
                kept = work / "failures"
                kept.mkdir(exist_ok=True)
                shutil.copy(traces[name], kept / f"{mode}-{name}.seed{SEED}.itf.json")
                print(proc.stdout + proc.stderr)

    # Seeded random traces through the same runner, decoded and compared per step.
    code, _ = run([RAVEN, "quint", "test", MODEL, "safe", "1000", "60", SEED], work, "random-replay",
                  env={"RAVEN_RUNNER": REPLAY_REL})
    note(code == 0, f"seeded random replay of safe over 1000 traces of 60 steps, seed {SEED}")

    tamper(docs, work, binaries["none"])

    if faults:
        for mutant, (target, predicate, field) in MUTANTS.items():
            step = first_step(docs[target], predicate)
            if not note(step is not None, f"mutant {mutant} has a divergence point in {target}"):
                continue
            binary = work / f"replay-mutant-{mutant}"
            code, _ = run(["odin", "build", REPLAY, "-vet", "-vet-packages:main", "-o:none",
                           f"-define:SERVICE_MUTANT={mutant}", f"-out:{binary}"], work, f"build-mutant-{mutant}")
            if not note(code == 0 and binary.exists(), f"mutant {mutant} builds"):
                continue
            proc = subprocess.run([str(binary), str(traces[target])], capture_output=True, text=True, timeout=600)
            text = proc.stdout + proc.stderr
            line = FAILURE_LINE.search(text)
            fields = FIELD_LINE.findall(text)
            op = docs[target]["states"][step]["inp"]["op"]
            good = (proc.returncode == 1 and line is not None and int(line.group(1)) == step
                    and line.group(2) == op and line.group(3) == "STATE_MISMATCH" and bool(fields) and fields[0] == field)
            note(good, f"mutant {mutant} diverges on {target} at step {step} ({op}) field {field}")
            if not good:
                print(text[-3000:])
            # The same mutant must not be a blanket failure: the baseline still passes.
            base = subprocess.run([str(binaries["none"]), str(traces[target])], capture_output=True, text=True, timeout=600)
            note(base.returncode == 0, f"baseline passes {target} beside mutant {mutant}")

    print(f"checked={checked} failures={failures} seed={SEED}")
    if failures:
        print(f"kept {work}")
        sys.exit(1)
    shutil.rmtree(work)


main()
