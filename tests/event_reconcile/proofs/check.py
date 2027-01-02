#!/usr/bin/env python3
"""Proof, model and production replay gate for local event reconciliation.

Run it through `.raven/raven builds run -- python -B tests/event_reconcile/proofs/check.py`
so RAVEN_RUN_DIR names private scratch. It runs foreground commands to exit and
prints the log path of each. Nothing is written outside the run directory and
no network, account or user folder is touched. Standard library only.

Stages, each failing closed:

1. The proof odin/eventstore/policy/proofs/Reconcile.lean: required theorems
   present, no hole or new axiom word in the code, `raven lean prove`, then an
   axiom audit of every theorem with the pinned lean binary.
2. The model odin/eventstore/policy/reconcile.qnt: `raven quint check`, every
   named witness run (with the traces it writes inspected for the reachable
   states the design requires), the `safe` invariant under two seeds and one
   seeded simulation of 100 random traces.
3. The independent production replay odin/eventstore/policy/reconcile_replay:
   built and run over the named and the simulated traces, a deliberately
   corrupted trace that must be rejected, targeted mutants that must each build,
   run and fail with the expected step field, and a rebuilt pristine replay
   that must succeed again over everything.

A compiler failure, a missing binary or any exit other than the exact expected
one never counts as a rejection.
"""
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parents[3]
POLICY = ROOT / "odin" / "eventstore" / "policy"
LEAN = POLICY / "proofs" / "Reconcile.lean"
SPEC = POLICY / "reconcile.qnt"
REPLAY = POLICY / "reconcile_replay"
sys.path.insert(0, str(ROOT / "scripts"))
from noko_simulation import run_dir, simulation_dir  # noqa: E402
sys.path.append(str(Path(__file__).resolve().parents[3] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

if not os.environ.get("RAVEN_RUN_DIR"):
    sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
os.chdir(ROOT)

RUN = run_dir(ROOT) / "event-reconcile-proofs"
RUN.mkdir()
TMP = RUN / "tmp"
TMP.mkdir(mode=0o700)
os.chmod(TMP, 0o700)
CHILD_ENV = dict(os.environ, TMPDIR=str(TMP), TMP=str(TMP), TEMP=str(TMP))
ATTR = "-custom-attribute:raven_checked,raven_wrap"
VET = ["-vet", "-vet-packages:main,eventstore_policy", ATTR]
SEED = 12345
OTHER_SEED = 67890
FAILURES = []
COUNTER = [0]

NAMED = [
    "safe_retry_ack", "armed_loss", "deleted_final", "mismatch_quarantine", "wrong_sink",
    "stale_revision", "competing_retries", "overlap_policies", "unknown_custody", "exact_evidence",
]
REQUIRED_THEOREMS = [
    "init_inv", "step_inv", "reach_inv", "receipts_match_cursor", "cursor_bounded", "at_most_one_link",
    "link_needs_armed_live_owner", "second_link_refused", "retry_grant_zero_effects",
    "retry_grant_leaves_no_right", "armed_never_retried", "linked_never_retried",
    "present_final_never_retried", "quarantined_refuses_retry", "quarantined_refuses_issue",
    "quarantined_refuses_ack", "quarantined_cursor_fixed", "retry_keeps_cursor_and_receipts",
    "quarantine_keeps_cursor_and_receipts", "cursor_moves_only_by_ack", "projects_onto_confirmed_prefix",
    "ack_at_max_is_identity", "retry_repeat", "quarantine_repeat", "ack_repeat", "retry_then_ack_reachable",
    "retry_then_ack_result", "retry_grant_reachable", "second_attempt_links_once", "armed_loss_stays_uncertain",
    "deleted_final_stays_unresolved", "altered_final_is_sealed_not_acked", "unknown_leaves_uncertain",
    "nearMax_inv", "last_position_acks_to_max", "nothing_after_max", "zero_boundary", "max_is_i64_max",
]
FORBIDDEN = re.compile(r"\b(sorry|admit|axiom|native_decide|unsafe|implemented_by|extern|opaque|partial)\b")
ALLOWED_AXIOMS = {"propext", "Classical.choice", "Quot.sound"}

# Verdicts, effects and operations every witness set must reach.
REQUIRED_RES = {
    "accept", "accept_waiting", "duplicate", "conflict", "overlap", "gap", "quarantined", "busy", "unknown",
    "issue", "mark_uncertain", "not_head", "stale", "wrong_sink", "refuse", "published", "uncertain",
    "grant_retry", "seal_quarantine", "remain_uncertain", "not_uncertain", "cancel", "mismatch", "missing",
    "confirm", "already", "crash", "stage", "arm", "link", "tamper",
}
REQUIRED_EFF = {"insert", "issue", "stage", "arm", "link", "marker", "uncertain", "mark_uncertain", "confirm", "grant", "seal"}
ALL_OPS = {"receive", "deliver", "stage", "arm", "link", "publish", "crash", "tamper", "ack", "reconcile"}

# Each mutant, the witness that must reject it and the first diverging field.
MUTANTS = {
    "trust_absence": ("armed_loss", "res", "remain_uncertain", "grant_retry"),
    "ignore_owner": ("armed_loss", "res", "not_uncertain", "remain_uncertain"),
    "ignore_revision": ("stale_revision", "res", "stale", "issue"),
    "accept_wrong_sink": ("wrong_sink", "res", "wrong_sink", "issue"),
    "accept_mismatch": ("mismatch_quarantine", "res", "mismatch", "confirm"),
    "issue_twice": ("armed_loss", "res", "mark_uncertain", "issue"),
    "advance_past_quarantine": ("armed_loss", "res", "quarantined", "blocked"),
}

faults = fault_controls.wanted("verify:event-reconcile", fault_controls.defines(
    "RECONCILE_MUTANT", MUTANTS, "odin/eventstore/policy/reconcile_replay"))



def run(label, cmd, expect=(0,), timeout=1800):
    COUNTER[0] += 1
    log = RUN / f"{COUNTER[0]:02d}-{label}.log"
    cmd = [str(c) for c in cmd]
    started = time.monotonic()
    try:
        p = subprocess.run(cmd, cwd=ROOT, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL,
                           timeout=timeout, env=CHILD_ENV)
        code, out = p.returncode, p.stdout
    except subprocess.TimeoutExpired as e:
        code, out = -9, (e.stdout or b"") + b"\nTIMEOUT\n"
    log.write_bytes(b"$ " + " ".join(cmd).encode() + b"\n" + out + f"\n[exit {code}]\n".encode())
    ok = code in expect
    print(f"{'ok  ' if ok else 'FAIL'} {label}: exit {code} in {time.monotonic() - started:.1f}s log: {log}", flush=True)
    if not ok:
        FAILURES.append(f"{label}: exit {code}, log {log}")
    return ok, out.decode("utf-8", "replace"), code


def require(cond, what):
    if not cond:
        FAILURES.append(what)
        print(f"FAIL {what}", flush=True)
    return bool(cond)


def strip_comments(text):
    text = re.sub(r"/-.*?-/", "", text, flags=re.S)
    return re.sub(r"--[^\n]*", "", text)


def pinned_lean():
    root = subprocess.run(["mise", "where", "github:leanprover/lean4"], cwd=ROOT, stdout=subprocess.PIPE,
                          stderr=subprocess.DEVNULL, stdin=subprocess.DEVNULL, timeout=120, env=CHILD_ENV)
    base = Path(root.stdout.decode().strip())
    for candidate in (base / ".mise-bins" / "lean", base / "bin" / "lean"):
        if root.returncode == 0 and candidate.is_file() and os.access(candidate, os.X_OK):
            return candidate
    return None


def plain(value):
    """An ITF value with its integers, {"#bigint": "1"}, as Python integers."""
    if isinstance(value, dict):
        if set(value) == {"#bigint"}:
            return int(value["#bigint"])
        return {key: plain(held) for key, held in value.items()}
    if isinstance(value, list):
        return [plain(held) for held in value]
    return value


def load_states(path):
    return plain(json.loads(Path(path).read_text())["states"])


def reach(path, pred):
    return any(pred(s["inp"], s["st"]) for s in load_states(path))


# 0. Inputs exist.
for needed in (LEAN, SPEC, REPLAY / "main.odin", REPLAY / "mutant.odin"):
    require(needed.is_file(), f"missing input {needed}")
if FAILURES:
    print("\nFAILED:", *FAILURES, sep="\n  ")
    sys.exit(1)

# 1. Lean proof and axiom audit.
source = LEAN.read_text()
code = strip_comments(source)
hits = sorted(set(FORBIDDEN.findall(code)))
require(not hits, f"Reconcile.lean uses forbidden words {hits}")
names = re.findall(r"^theorem\s+([A-Za-z0-9_']+)", code, flags=re.M)
for want in REQUIRED_THEOREMS:
    require(want in names, f"Reconcile.lean lost theorem {want}")
run("lean-prove", [".raven/raven", "lean", "prove", LEAN])
lean = pinned_lean()
if require(lean is not None, "pinned lean from github:leanprover/lean4 is not installed"):
    axioms_dir = RUN / "axioms"
    axioms_dir.mkdir()
    probe = axioms_dir / "ReconcileAxioms.lean"
    probe.write_text("\n".join([source.rstrip("\n"), ""] + [f"#print axioms EventReconcile.{n}" for n in names]) + "\n")
    ok, text, _ = run("lean-axioms", [lean, probe])
    if ok:
        require("error" not in text and "sorry" not in text, "axiom probe reported an error or a hole")
        for n in names:
            m = re.search(rf"'EventReconcile\.{re.escape(n)}' (does not depend on any axioms|depends on axioms: \[([^\]]*)\])", text)
            if not require(m is not None, f"no axiom report for {n}"):
                continue
            used = {a.strip() for a in (m.group(2) or "").split(",") if a.strip()}
            require(not (used - ALLOWED_AXIOMS), f"{n} depends on {sorted(used - ALLOWED_AXIOMS)}")

# 2. Quint model, witnesses, invariant and seeded simulation.
traces = RUN / "traces"
traces.mkdir()
run("quint-check", [".raven/raven", "quint", "check", SPEC])
run("quint-named-runs", ["quint", "test", SPEC, "--match", "_run$", "--backend", "rust", f"--seed={SEED}",
                         "--out-itf", f"{traces}/{{test}}.itf.json"])
for seed in (SEED, OTHER_SEED):
    run(f"quint-invariant-{seed}", ["quint", "run", SPEC, "--invariant=safe", "--max-samples=1000", "--max-steps=40",
                                    f"--seed={seed}", "--backend", "rust", "--verbosity=1"])
ok, text, _ = run("raven-simulate", [".raven/raven", "quint", "simulate", SPEC, "safe", "100", "40", str(SEED)])
simulated = None
if ok:
    try:
        simulated = simulation_dir(ROOT, text)
    except (ValueError, OSError) as exc:
        require(False, f"simulation validation: {exc}")
named = {n: traces / f"{n}_run.itf.json" for n in NAMED}
if require(all(p.is_file() for p in named.values()), "a named witness trace is missing"):
    seen_res, seen_eff = set(), set()
    for n, path in named.items():
        for s in load_states(path):
            seen_res.add(s["st"]["res"])
            seen_eff.add(s["st"]["eff"])
        require(load_states(path)[0]["inp"]["op"] == "init", f"{n} does not start at init")
    require(REQUIRED_RES <= seen_res, f"witnesses never reach verdicts {sorted(REQUIRED_RES - seen_res)}")
    require(REQUIRED_EFF <= seen_eff, f"witnesses never reach effects {sorted(REQUIRED_EFF - seen_eff)}")
    # Meaningful reachable states, one deterministic witness each.
    require(reach(named["safe_retry_ack"], lambda i, s: s["a1"]["att"] == 2 and s["a1"]["links"] == 1
                  and s["a1"]["grants"] == 1 and s["c0"] == 1 and s["a1"]["rec"]),
            "safe retry then ack is not reached")
    require(reach(named["safe_retry_ack"], lambda i, s: s["res"] == "duplicate" and s["rres"] == "grant_retry"),
            "the repeated retry grant is not returned as a duplicate")
    require(reach(named["armed_loss"], lambda i, s: s["a1"]["armd"] == 1 and s["a1"]["links"] == 0 and s["a1"]["fin"] == 0
                  and s["a1"]["quar"] and s["c0"] == 0),
            "armed loss with a missing final is not reached")
    require(not reach(named["armed_loss"], lambda i, s: s["a1"]["grants"] > 0), "armed loss was granted a retry")
    require(reach(named["armed_loss"], lambda i, s: s["c1"] == 1 and s["c0"] == 0 and s["a1"]["quar"]),
            "a quarantined source blocks its sibling")
    require(reach(named["deleted_final"], lambda i, s: s["a1"]["links"] == 1 and s["a1"]["fin"] == 0 and s["a1"]["quar"]),
            "a deleted final after a link is not sealed")
    require(reach(named["mismatch_quarantine"], lambda i, s: s["a1"]["fin"] == 2 and s["a1"]["quar"]
                  and not s["a1"]["rec"] and s["c0"] == 0),
            "a mismatch is not sealed without a receipt")
    require(reach(named["wrong_sink"], lambda i, s: s["res"] == "wrong_sink" and i["op"] == "reconcile"),
            "a wrong sink reconcile is not reached")
    require(reach(named["stale_revision"], lambda i, s: s["res"] == "stale" and i["op"] == "ack"),
            "a stale ack is not reached")
    require(reach(named["competing_retries"], lambda i, s: s["a1"]["grants"] == 2 and s["a1"]["att"] == 2
                  and s["a1"]["links"] == 0),
            "competing retries do not end with two grants and no link")
    require(reach(named["competing_retries"], lambda i, s: s["res"] == "conflict" and i["op"] == "reconcile"),
            "a changed competing request does not conflict")
    require(reach(named["overlap_policies"], lambda i, s: s["b2"]["wait"] and s["a2"]["eid"] == 0),
            "queue admits no waiter or skip admitted one")
    require(reach(named["overlap_policies"], lambda i, s: s["c1"] == 1 and not s["b2"]["wait"] and s["b2"]["rev"] == 2),
            "the waiter is not promoted with the head confirmation")
    require(reach(named["exact_evidence"], lambda i, s: s["res"] == "confirm" and s["a1"]["links"] == 1),
            "exact evidence is not confirmed by the explicit ack")

# 3. Production replay.
exe = RUN / "replay"
built, _, _ = run("replay-build", ["odin", "build", REPLAY, *check_modes.plain(), *VET, f"-out:{exe}"])
for source_file in sorted(REPLAY.glob("*.odin")):
    for imp in re.findall(r'^\s*import\s+(?:\w+\s+)?"([^"]+)"', source_file.read_text(), flags=re.M):
        require(imp in ("core:fmt", "core:mem", "core:os", "..", "../../../../vendor/raven/quint-odin"),
                f"reconcile_replay/{source_file.name} imports {imp}")
if built and all(p.is_file() for p in named.values()):
    paths = [named[n] for n in NAMED]
    ok, text, _ = run("replay-named", [exe, *paths])
    require(ok and f"Replayed {len(paths)} traces (reconcile) leaks=0 bad_frees=0" in text, "replay-named did not replay every trace")
    require("vector failed" not in text, "boundary vectors failed")
    if simulated:
        files = sorted(simulated.glob("*.itf.json"))
        require(len(files) == 100, f"expected 100 simulated traces, found {len(files)}")
        ops_seen, res_seen = set(), set()
        for f in files:
            for s in load_states(f):
                ops_seen.add(s["inp"]["op"])
                res_seen.add(s["st"]["res"])
        require(ALL_OPS <= ops_seen, f"simulation never exercised {sorted(ALL_OPS - ops_seen)}")
        print(f"info simulation seed {SEED}: {len(files)} traces, verdicts {sorted(res_seen)}", flush=True)
        ok, text, _ = run("replay-simulated", [exe, *files])
        require(ok and f"Replayed {len(files)} traces (reconcile) leaks=0 bad_frees=0" in text,
                "replay-simulated did not replay every trace")

    # Negative control for the runner itself: a corrupted expectation is rejected.
    src_trace = json.loads(named["safe_retry_ack"].read_text())
    index = next((i for i, s in enumerate(src_trace["states"]) if s["st"]["res"] == "grant_retry"), None)
    if require(index is not None, "no grant step to corrupt"):
        src_trace["states"][index]["st"]["res"] = "tampered"
        corrupt = RUN / "corrupt.itf.json"
        corrupt.write_text(json.dumps(src_trace))
        ok, text, _ = run("replay-corrupted-rejected", [exe, corrupt], expect=(1,))
        require(ok and re.search(r"step %d action reconcile kind STATE_MISMATCH" % index, text)
                and "field res: expected tampered actual grant_retry" in text,
                "the corrupted trace was not rejected at the corrupted step")

    # Targeted mutants. Each must build, run to a clean exit 1 on its witness and
    # name the expected diverging field. Every other trace may only pass or diverge.
    if faults:
        for mutant, (witness, field, want, got) in MUTANTS.items():
            mexe = RUN / f"replay-{mutant}"
            mb, _, _ = run(f"mutant-build-{mutant}", ["odin", "build", REPLAY, *check_modes.plain(), *VET, f"-define:RECONCILE_MUTANT={mutant}",
                                                       f"-out:{mexe}"])
            if not (mb and require(mexe.is_file(), f"mutant {mutant} produced no executable")):
                continue
            for n in NAMED:
                if n == witness:
                    ok, text, _ = run(f"mutant-{mutant}-rejected-by-{n}", [mexe, named[n]], expect=(1,))
                    require(ok and re.search(r"step \d+ action \w+ kind STATE_MISMATCH", text)
                            and f"field {field}: expected {want} actual {got}" in text,
                            f"mutant {mutant} did not diverge on {witness} at field {field} ({want} vs {got})")
                else:
                    run(f"mutant-{mutant}-on-{n}", [mexe, named[n]], expect=(0, 1))

    # Restored success: a rebuilt pristine replay passes everything again.
    rexe = RUN / "replay-restored"
    rb, _, _ = run("replay-restored-build", ["odin", "build", REPLAY, *check_modes.plain(), *VET, f"-out:{rexe}"])
    if rb:
        ok, text, _ = run("replay-restored-named", [rexe, *[named[n] for n in NAMED]])
        require(ok and f"Replayed {len(NAMED)} traces (reconcile) leaks=0 bad_frees=0" in text, "restored replay did not pass the named traces")
        if simulated:
            run("replay-restored-simulated", [rexe, *sorted(simulated.glob("*.itf.json"))])
else:
    require(False, "the replay did not build, so no trace was checked")

print(f"info seeds {SEED} and {OTHER_SEED}; logs {RUN}", flush=True)
if FAILURES:
    print("\nFAILED:", *FAILURES, sep="\n  ")
    sys.exit(1)
print("event reconcile proofs ok")
