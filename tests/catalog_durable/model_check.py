"""Check the durable catalog Quint model and replay it through production decisions.

Usage: python -I -B tests/catalog_durable/model_check.py QUINT WORK_DIR

QUINT is the pinned quint binary. WORK_DIR must be a new or empty private
directory. The script

1. typechecks odin/runhost/catalog_durable.qnt and checks the invariant
   `safe` on seeded random traces,
2. exports the seeded witnesses twice and requires identical traces, the
   exact witness set, the ITF shape and the explicit witness obligations
   (each commit outcome, stale, missing, busy and denied starts, release
   failure, v2 and tombstone resume and each private file mismatch),
3. builds the replay consumer in tests/catalog_durable/replay plain and once
   per mutant, and replays every witness with the plain consumer, requiring
   exit 0 and no leaks,
4. replays one witness per mutant and requires exit 1, a STATE_MISMATCH at
   the intended step and action and exactly the intended differing fields
   with the intended values,
5. rebuilds the plain consumer and replays every witness again.

Nothing is written outside WORK_DIR. A missing tool, a missing witness or a
mutant that is not caught is a failure.
"""

import json
import re
import subprocess
import sys
from pathlib import Path

sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import fault_controls  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
SPEC = ROOT / "odin" / "runhost" / "catalog_durable.qnt"
REPLAY = ROOT / "tests" / "catalog_durable" / "replay"
SEED = "12345"

VARS = ("inp", "st", "prev", "acc", "reason", "hist")
INP_FIELDS = (
    "op", "a", "seq", "rev", "inst", "target", "adm", "rights", "fresh", "ownerOk", "outcome",
)
OPS = (
    "init", "select", "race", "stage", "publish", "lose_reply", "release", "crash",
    "update", "delete", "tamper", "reopen", "issue",
)


def obligation(reasons=(), phases=(), count=None, final=None, forbid_reasons=()):
    return {"reasons": set(reasons), "phases": set(phases), "count": count,
            "final": final or {}, "forbid": set(forbid_reasons)}


# name: obligations over the decoded states of the trace
WITNESSES = {
    "happy_run": obligation(final={"starts": 2, "iSeq": 1, "hSeq": 2, "reads": 1}),
    "v2_resume_run": obligation(phases={"crashed"},
                                final={"starts": 2, "iSeq": 1, "iRev": 10, "hSeq": 2, "hRev": 11, "reads": 1}),
    "tombstone_resume_run": obligation(reasons={"missing"}, phases={"crashed"},
                                       final={"starts": 2, "iSeq": 1, "hSeq": 2, "live": False, "reads": 1}),
    "delete_v1_run": obligation(phases={"crashed"},
                                final={"starts": 2, "iSeq": 1, "hSeq": 1, "live": False, "reads": 1}),
    "stale_select_run": obligation(reasons={"conflict", "missing", "unauthorized", "busy"},
                                   final={"reads": 0, "writes": 0, "starts": 0}),
    "authority_run": obligation(reasons={"missing"}, final={"iAuth": 2, "starts": 1}),
    "race_run": obligation(reasons={"busy"}, final={"starts": 1, "hSeq": 2, "live": False, "iSeq": 1}),
    "denied_stage_run": obligation(reasons={"denied", "no_run"}, final={"writes": 0, "jHas": False}),
    "publish_pre_run": obligation(reasons={"io", "no_run"}, final={"jHas": False, "writes": 4, "starts": 0}),
    "publish_stale_run": obligation(reasons={"stale_owner"}, final={"jHas": False, "starts": 0}),
    "lose_reply_run": obligation(reasons={"catalog_held", "not_opened"}, phases={"unknown"},
                                 final={"jHas": True, "starts": 1, "writes": 6}),
    "crash_after_commit_run": obligation(reasons={"not_opened"}, phases={"crashed"},
                                         final={"jHas": True, "starts": 1, "relCalls": 0}),
    "crash_before_publish_run": obligation(reasons={"no_run"}, phases={"crashed"},
                                           final={"jHas": False, "starts": 0, "writes": 4}),
    "release_failure_run": obligation(reasons={"release_failed", "no_catalog"},
                                      final={"jHas": True, "starts": 1, "relCalls": 1}),
    "issue_before_release_run": obligation(reasons={"catalog_held"}, final={"starts": 1, "writes": 6}),
    "release_before_stage_run": obligation(reasons={"release_failed", "no_catalog", "order", "no_run"},
                                           phases={"selected"},
                                           final={"jHas": False, "fOk": False, "starts": 0, "writes": 0,
                                                  "relBad": True, "writer": False, "pin": False}),
    "release_after_stage_run": obligation(reasons={"no_catalog", "no_run"}, phases={"staged"},
                                          count=("no_catalog", 2),
                                          final={"jHas": False, "starts": 0, "writes": 4, "relCalls": 1,
                                                 "writer": False, "pin": False}),
    "tamper_run": obligation(count=("pin_mismatch", 6), final={"starts": 1, "iInst": 20, "reads": 1}),
    "denied_issue_run": obligation(reasons={"denied", "not_opened", "stale_authority", "stale_owner", "budget"},
                                   final={"starts": 1}),
}

# name: (trace, failing step, action, {field: (expected, actual)})
MUTANTS = {
    "stale_head": ("stale_select_run", 2, "select",
                   {"acc": ("false", "true"), "reason": ("conflict", ""),
                    "writer": ("false", "true"), "pin": ("false", "true"), "open": ("false", "true"),
                    "phase": ("none", "selected"),
                    "sAuth": ("0", "1"), "sSeq": ("0", "2"), "sRev": ("0", "11"), "sInst": ("0", "21"),
                    "reads": ("0", "1"), "opens": ("0", "1")}),
    "ignore_authority": ("tamper_run", 7, "reopen",
                         {"acc": ("false", "true"), "reason": ("pin_mismatch", ""),
                          "opened": ("false", "true")}),
    "ignore_sequence": ("tamper_run", 10, "reopen",
                        {"acc": ("false", "true"), "reason": ("pin_mismatch", ""),
                         "opened": ("false", "true")}),
    "ignore_instance": ("tamper_run", 16, "reopen",
                        {"acc": ("false", "true"), "reason": ("pin_mismatch", ""),
                         "opened": ("false", "true")}),
    "issue_before_release": ("issue_before_release_run", 4, "issue",
                             {"acc": ("false", "true"), "reason": ("catalog_held", ""),
                              "writes": ("5", "6"), "starts": ("0", "1"), "iHas": ("false", "true"),
                              "iAuth": ("0", "1"), "iSeq": ("0", "1"), "iRev": ("0", "10"),
                              "iInst": ("0", "20"), "lHeld": ("false", "true")}),
    "stage_after_release": ("release_before_stage_run", 3, "stage",
                            {"acc": ("false", "true"), "reason": ("no_catalog", ""),
                             "phase": ("selected", "staged"), "writes": ("0", "4"),
                             "fOk": ("false", "true"), "fAuth": ("0", "1"), "fSeq": ("0", "1"),
                             "fRev": ("0", "10"), "fInst": ("0", "20"), "fMagic": ("0", "1")}),
    "follow_latest": ("v2_resume_run", 9, "issue",
                      {"iSeq": ("1", "2"), "iRev": ("10", "11"), "iInst": ("20", "21")}),
    "read_on_resume": ("v2_resume_run", 8, "reopen",
                       {"reads": ("1", "2"), "opens": ("1", "2")}),
}


def run(cmd, log=None):
    r = subprocess.run([str(c) for c in cmd], capture_output=True, text=True, cwd=ROOT, check=False)
    if log is not None:
        Path(log).write_text(r.stdout + r.stderr)
    return r


# Quint writes "Created by Quint on <JS Date.toString()>" and an epoch
# milliseconds timestamp into the top level metadata. Only those two
# generated fields are wall clock provenance.
QUINT_STAMP = re.compile(
    r"Created by Quint on [A-Z][a-z]{2} [A-Z][a-z]{2} \d{2} \d{4} "
    r"\d{2}:\d{2}:\d{2} GMT[+-]\d{4} \([^()\n]+\)"
)


def normalize(doc):
    if isinstance(doc, dict):
        meta = doc.get("#meta")
        if isinstance(meta, dict):
            changed = dict(meta)
            text = meta.get("description")
            if isinstance(text, str) and QUINT_STAMP.fullmatch(text):
                changed["description"] = "Created by Quint on <wall clock>"
            stamp = meta.get("timestamp")
            if isinstance(stamp, (int, float)) and not isinstance(stamp, bool) and stamp > 0:
                changed["timestamp"] = "<wall clock>"
            if changed != meta:
                doc = {**doc, "#meta": changed}
    return doc


def self_test():
    base = {"#meta": {"description": "Created by Quint on Tue Dec 22 2026 00:52:17 GMT+0900 (Japan Standard Time)",
                      "timestamp": 1797867758989}, "states": [{"starts": {"#bigint": "1"}}]}
    clock = json.loads(json.dumps(base))
    clock["#meta"]["timestamp"] = 1797867764334
    clock["#meta"]["description"] = clock["#meta"]["description"].replace("00:52:17", "00:52:22")
    state = json.loads(json.dumps(base))
    state["states"][0]["starts"] = {"#bigint": "2"}
    text = json.loads(json.dumps(base))
    text["#meta"]["description"] = "hand written"
    checks = [
        ("clock fields hidden", normalize(base) == normalize(clock)),
        ("state change kept", normalize(base) != normalize(state)),
        ("arbitrary description kept", normalize(base) != normalize(text)),
    ]
    for name, ok in checks:
        print(f"{'ok' if ok else 'FAIL'}: stable {name}")
    return all(ok for _, ok in checks)


def value(x):
    """Decode one ITF value for the witness obligations."""
    if isinstance(x, dict) and "#bigint" in x:
        return int(x["#bigint"])
    return x


def decode_states(path):
    doc = json.loads(path.read_text())
    out = []
    for state in doc["states"]:
        row = {k: value(v) for k, v in state["st"].items()}
        row["reason"] = state["reason"]
        row["acc"] = state["acc"]
        row["op"] = state["inp"]["op"]
        out.append(row)
    return out


def check_trace(path):
    doc = json.loads(path.read_text())
    states = doc.get("states", [])
    if len(states) < 2:
        return f"{path.name}: fewer than two states"
    if sorted(doc.get("vars", [])) != sorted(VARS):
        return f"{path.name}: unexpected vars {doc.get('vars')}"
    if states[0]["inp"]["op"] != "init":
        return f"{path.name}: first state is not init"
    for index, state in enumerate(states):
        missing = [v for v in VARS if v not in state]
        if missing:
            return f"{path.name}: state {index} lacks {missing}"
        lost = [f for f in INP_FIELDS if f not in state["inp"]]
        if lost:
            return f"{path.name}: state {index} inp lacks {lost}"
        if state["inp"]["op"] not in OPS:
            return f"{path.name}: state {index} has op {state['inp']['op']!r}"
    return None


def check_obligation(name, ob, rows):
    seen = {r["reason"] for r in rows if r["reason"]}
    phases = {r["phase"] for r in rows}
    last = rows[-1]
    problems = []
    if not ob["reasons"] <= seen:
        problems.append(f"missing reasons {sorted(ob['reasons'] - seen)}")
    if not ob["phases"] <= phases:
        problems.append(f"missing phases {sorted(ob['phases'] - phases)}")
    if ob["count"] is not None:
        reason, want = ob["count"]
        got = sum(1 for r in rows if r["reason"] == reason)
        if got != want:
            problems.append(f"reason {reason} seen {got} times, want {want}")
    for field, want in ob["final"].items():
        if last.get(field) != want:
            problems.append(f"final {field} is {last.get(field)!r}, want {want!r}")
    return [f"{name}: {p}" for p in problems]


def export(quint, out):
    out.mkdir(parents=True, exist_ok=True)
    if any(out.iterdir()):
        print(f"{out} is not empty")
        return False
    r = run([quint, "test", SPEC, "--match", "_run$", "--backend", "rust",
             f"--seed={SEED}", "--out-itf", f"{out}/{{test}}.itf.json"], out.parent / f"{out.name}.log")
    print(f"export {out.name} -> {r.returncode}")
    if r.returncode != 0:
        print(r.stdout + r.stderr)
        return False
    return True


def build(name, mutant, work):
    binary = work / f"replay-{name}"
    cmd = ["odin", "build", REPLAY, "-vet", "-o:none", f"-out:{binary}"]
    if mutant:
        cmd.insert(-1, f"-define:CATALOG_MUTANT={mutant}")
    r = run(cmd, work / f"build-{name}.log")
    print(f"build {name} -> {r.returncode}")
    if r.returncode != 0:
        print(r.stdout + r.stderr)
        return None
    return binary


def replay_plain(binary, itf, label):
    failures = 0
    for name in WITNESSES:
        r = run([binary, itf / f"{name}.itf.json"])
        ok = r.returncode == 0 and "leaks=0 bad_frees=0" in r.stdout
        print(f"{'ok' if ok else 'FAIL'}: {label} replay {name}")
        if not ok:
            print(r.stdout + r.stderr)
            failures += 1
    return failures


def check_mutant(name, binary, itf, spec):
    trace, step, action, fields = spec
    r = run([binary, itf / f"{trace}.itf.json"])
    text = r.stdout + r.stderr
    head = re.search(rf"step {step} action {action} kind STATE_MISMATCH\b", text)
    seen = {m[0]: (m[1], m[2]) for m in re.findall(r"(?m)^  field (\w+): expected (.*) actual (.*)$", text)}
    good = r.returncode == 1 and head is not None and seen == fields
    print(f"{'ok' if good else 'FAIL'}: mutant {name} fails {trace} at step {step} {action}")
    if not good:
        print(f"want {fields}\ngot  {seen}\n{text}")
    return 0 if good else 1


def main():
    faults = fault_controls.wanted("verify:catalog-durable", fault_controls.defines(
        "CATALOG_MUTANT", MUTANTS, "tests/catalog_durable/replay"))
    if len(sys.argv) != 3:
        print(__doc__)
        return 2
    if not self_test():
        return 1
    quint = Path(sys.argv[1])
    work = Path(sys.argv[2]).resolve()
    if not quint.is_file():
        print(f"missing quint binary {quint}")
        return 1
    work.mkdir(parents=True, exist_ok=True)
    if any(work.iterdir()):
        print(f"{work} is not empty")
        return 1
    if run([quint, "typecheck", SPEC], work / "typecheck.log").returncode != 0:
        print((work / "typecheck.log").read_text())
        return 1
    random = run([quint, "run", SPEC, "--invariant=safe", "--max-samples=500",
                  "--max-steps=14", f"--seed={SEED}"], work / "random.log")
    print(f"random safe -> {random.returncode}")
    if random.returncode != 0:
        print(random.stdout + random.stderr)
        return 1
    first, second = work / "itf-a", work / "itf-b"
    if not (export(quint, first) and export(quint, second)):
        return 1
    names = sorted(p.name[: -len(".itf.json")] for p in first.glob("*_run.itf.json"))
    if names != sorted(WITNESSES):
        print(f"witness set differs: {names}")
        return 1
    problems = [m for m in (check_trace(first / f"{n}.itf.json") for n in WITNESSES) if m]
    for name, ob in WITNESSES.items():
        problems += check_obligation(name, ob, decode_states(first / f"{name}.itf.json"))
    if problems:
        print("\n".join(problems))
        return 1
    print(f"ok: {len(WITNESSES)} witnesses satisfy their obligations")
    for name in WITNESSES:
        a = normalize(json.loads((first / f"{name}.itf.json").read_text()))
        b = normalize(json.loads((second / f"{name}.itf.json").read_text()))
        if a != b:
            print(f"FAIL: trace {name} differs between seeded exports")
            return 1
    print(f"ok: {len(WITNESSES)} seeded traces have identical states across exports")
    plain = build("plain", "", work)
    if plain is None:
        return 1
    failures = replay_plain(plain, first, "production")
    for name, spec in MUTANTS.items() if faults else ():
        binary = build(name, name, work)
        if binary is None:
            return 1
        failures += check_mutant(name, binary, first, spec)
    if faults:
        restored = build("restored", "", work)
        if restored is None:
            return 1
        failures += replay_plain(restored, first, "restored")
    if faults:
        print(f"checked={2 * len(WITNESSES) + len(MUTANTS)} failures={failures}")
    else:
        print(f"checked={len(WITNESSES)} failures={failures}")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
