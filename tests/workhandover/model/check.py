"""Gate for the R5 handover model: the Quint model odin/workboard/handover.qnt
replayed against the real public handover API on fresh private stores, with
named witnesses, random seeds, seeded model mutants and compiling production
mutants. Run inside an existing `raven builds run` so RAVEN_RUN_DIR is a
private scratch directory. Complete logs and a summary stay under .raven.
Nothing here uses the network, a provider, a user key or user state. Requests
are signed by the replay with ephemeral synthetic keys through the pinned
standard Ed25519 package.

This script is not wired into mise.toml or tests/workhandover/check.py. A
follow-up adds it to `verify:work-handover`."""
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
sys.path.append(str(Path(__file__).resolve().parents[3] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

ROOT = Path(__file__).resolve().parents[3]
PKG = ROOT / "odin/workboard"
MODEL = PKG / "handover.qnt"
TESTS = ROOT / "tests/workhandover"
REPLAY = TESTS / "model"
SEEDS = 30
STEPS = 40
MUTANT_SEEDS = 12
MUTANT_SAMPLES = 200

WITNESSES = ["full_run", "accept_run", "reject_run", "supersede_run", "supersede_old_review_run",
             "owner_fixed_run", "assign_refusal_run", "fence_refusal_run", "role_refusal_run",
             "single_review_run", "generic_run", "restart_run"]
OPS = ["assign", "deliver", "reject", "retry", "supersede", "accept", "reopen"]
# Every refusal reason the decision can give for a single task, and the
# operation pairs that the witnesses must drive on top of them.
REASONS = ["Stale_Version", "Bad_Signature", "Scope_Mismatch", "Foreign_Store", "Stale_Revision",
           "Stale_Generation", "Stale_Attempt", "Stale_History", "Not_Authorized",
           "Illegal_Transition", "Bad_Evidence", "Invalid_Text", "Managed_Task"]
PAIRS = [("assign", "Not_Authorized"), ("assign", "Illegal_Transition"), ("assign", "Stale_Generation"),
         ("deliver", "Bad_Evidence"), ("deliver", "Not_Authorized"), ("deliver", "Illegal_Transition"),
         ("reject", "Invalid_Text"), ("reject", "Bad_Evidence"), ("reject", "Not_Authorized"),
         ("retry", "Stale_History"), ("retry", "Not_Authorized"), ("accept", "Bad_Evidence"),
         ("accept", "Not_Authorized"), ("accept", "Illegal_Transition"), ("supersede", "Not_Authorized"),
         ("supersede", "Illegal_Transition"), ("reopen", "Not_Authorized"), ("reopen", "Illegal_Transition"),
         ("retitle", "Managed_Task")]


def status(reason):
    """Divergence line of the replay driver for the reason field."""
    return rf"field status: expected {reason} actual \S+"


def field(name):
    return rf"field {re.escape(name)}: expected \S+ actual \S+"


# Compiling production mutants. Each removes or bends one guard in a scratch
# copy. (name, file, old text, occurrence, new text, occurrences in the file,
# divergence the replay must print).
H = "handover.odin"
NOT_AUTH = " {return .Not_Authorized}"
MUTANTS = [
    ("signature", H, "return ed25519.verify(&pub, canon, s[:])", 1, "return true", 1, status("Bad_Signature")),
    ("version", H, "if req.version != expected_version {r.reason = .Stale_Version;return}", 1, "", 1, status("Stale_Version")),
    ("scope", H, "if t.kind != .Task || t.topic != req.topic {r.reason = .Scope_Mismatch;return}", 1,
     "if t.kind != .Task {r.reason = .Scope_Mismatch;return}", 1, status("Scope_Mismatch")),
    ("identity", H, "if h.device == 0 || h.inode == 0 || req.device != h.device || req.inode != h.inode {r.reason = .Foreign_Store;return}", 1,
     "", 1, status("Foreign_Store")),
    ("nonce", H, "if req.nonce != h.nonce {r.reason = .Foreign_Store;return}", 1, "", 1, status("Foreign_Store")),
    ("zero-nonce", H, "if req.nonce == (Nonce_Zero) {r.reason = .Foreign_Store;return}", 1, "", 1, status("Foreign_Store")),
    ("revision", H, "if req.revision != t.revision || req.content != task_content(t) {r.reason = .Stale_Revision;return}", 1,
     "", 1, status("Stale_Revision")),
    ("generation", H, "if req.generation != m.generation {return .Stale_Generation}", 1, "", 1, status("Stale_Generation")),
    ("attempt", H, "if req.attempt != m.attempt {return .Stale_Attempt}", 1, "", 1, status("Stale_Attempt")),
    ("history", H, "if req.prev != m.head {return .Stale_History}", 1, "", 1, status("Stale_History")),
    ("assign-fences", H, "if req.generation != 0 || req.attempt != 0 || req.prev != (Digest{}) {return .Stale_Generation}", 1,
     "", 1, status("Stale_Generation")),
    ("assign-keys", H, "if !distinct_keys(req.actor, req.worker, req.reviewer) || zero_key(req.worker) || zero_key(req.reviewer) {return .Not_Authorized}", 1,
     "", 1, status("Not_Authorized")),
    ("owner-takeover", H, "if have {return .Illegal_Transition}", 1, "", 1, status("Illegal_Transition")),
    ("owner-supersede", H, "if req.actor != m.owner" + NOT_AUTH, 1, "", 2, status("Not_Authorized")),
    ("owner-reopen", H, "if req.actor != m.owner" + NOT_AUTH, 2, "", 2, status("Not_Authorized")),
    ("worker-deliver", H, "if req.actor != m.worker" + NOT_AUTH, 1, "", 2, status("Not_Authorized")),
    ("worker-retry", H, "if req.actor != m.worker" + NOT_AUTH, 2, "", 2, status("Not_Authorized")),
    ("reviewer-reject", H, "if req.actor != m.reviewer" + NOT_AUTH, 1, "", 2, status("Not_Authorized")),
    ("reviewer-accept", H, "if req.actor != m.reviewer" + NOT_AUTH, 2, "", 2, status("Not_Authorized")),
    ("deliver-evidence", H, "if len(req.payload) == 0 || len(req.payload) > MAX_TEXT {return .Bad_Evidence}", 1, "", 1, status("Bad_Evidence")),
    ("reject-evidence", H, "if req.ref != m.delivery || !delivery_ok {return .Bad_Evidence}", 1, "", 2, status("Bad_Evidence")),
    ("accept-evidence", H, "if req.ref != m.delivery || !delivery_ok {return .Bad_Evidence}", 2, "", 2, status("Bad_Evidence")),
    ("finding", H, "if !text_valid(req.finding) {return .Invalid_Text}", 1, "", 1, status("Invalid_Text")),
    ("retry-finding", H, "if req.ref_seq != m.finding || m.finding == 0 {return .Stale_History}", 1, "", 1, status("Stale_History")),
    ("deliver-phase", H, "if m.phase != .Active {return .Illegal_Transition}", 1, "", 1, status("Illegal_Transition")),
    ("retry-phase", H, "if m.phase != .Returned {return .Illegal_Transition}", 1, "", 1, status("Illegal_Transition")),
    ("single-review", H, "if m.phase != .Pending {return .Illegal_Transition}", 2, "", 2, status("Illegal_Transition")),
    ("reopen-phase", H, "if m.phase != .Accepted {return .Illegal_Transition}", 1, "", 1, status("Illegal_Transition")),
    ("supersede-accepted", H, "if m.phase == .Accepted {return .Illegal_Transition}", 1, "", 1, status("Illegal_Transition")),
    ("worker-return", H, "m.phase = .Returned", 1, "m.phase = .Returned;m.worker = req.reviewer", 1, field("cur.worker")),
    ("attempt-reuse", H, "next_attempt^ += 1", 2, "", 4, field("cur.nextAtt")),
    ("supersede-generation", H, "m.generation += 1", 2, "", 3, field("cur.gen")),
    ("supersede-evidence", H, "m.delivery = {}", 3, "", 4, field("cur.deliv")),
    ("generic-bypass", "apply.odin", "case Retitle: return is_managed(s, c.id)", 1, "case Retitle: return false", 1, status("Managed_Task")),
]

# Model mutants. Each must still typecheck and each must break the safe
# invariant for some seed, so the invariants are not vacuous.
MODEL_MUTANTS = [
    ("single-review", 'else if (m.phase != 2) "Illegal_Transition"', 2, "", 2),
    ("reviewer-accept", 'if (a.actor != m.reviewer) "Not_Authorized"', 2, 'if (false) "Not_Authorized"', 2),
    ("worker-return", "{ ...m, phase:3, finding:n, log:n, head:n }", 1, "{ ...m, worker:a.actor, phase:3, finding:n, log:n, head:n }", 1),
    ("attempt-reuse", "gen:m.gen + 1, att:m.nextAtt,", 1, "gen:m.gen + 1, att:m.att,", 1),
    ("owner-takeover", 'if (m.bound) "Illegal_Transition"', 1, 'if (false) "Illegal_Transition"', 1),
    ("generic-bypass", '(if (s.m.bound) { s:s, st:"Managed_Task" }', 1, '(if (false) { s:s, st:"Managed_Task" }', 1),
    ("version", "{ ...s, ver:s.ver + 1, rev:s.rev + 1, edit:s.ver + 1, ts:tsOf(nm.phase), m:nm }", 1,
     "{ ...s, ver:s.ver, rev:s.rev + 1, edit:s.ver + 1, ts:tsOf(nm.phase), m:nm }", 1),
    ("done-after-reject", 'else if (phase == 4) "Done" else "Todo"', 1, 'else if (phase == 4 or phase == 3) "Done" else "Todo"', 1),
    ("delivery-kept", "phase:1, deliv:0,", 1, "phase:1,", 1),
]


def replace_nth(text, old, nth, new, total, what):
    if text.count(old) != total:
        raise ValueError(f"{what} expects {total} matches and found {text.count(old)}")
    at = -1
    for _ in range(nth):
        at = text.find(old, at + 1)
    return text[:at] + new + text[at + len(old):]


def plain(value):
    """ITF integers may be wrapped as {"#bigint": "n"}."""
    if isinstance(value, dict) and "#bigint" in value:
        return int(value["#bigint"])
    return value


def pairs_of(trace):
    states = json.loads(trace.read_text())["states"]
    return {(plain(s["inp"]["op"]), plain(s["status"])) for s in states}


def main():
    faults = fault_controls.wanted("verify:work-handover", [
        *((f"model {name}", MODEL, old, total) for name, old, _, _, total in MODEL_MUTANTS),
        *((f"production {name}", PKG / file, old, total) for name, file, old, _, _, total, _ in MUTANTS),
    ])
    os.chdir(ROOT)
    scratch_root = os.environ.get("RAVEN_RUN_DIR")
    if not scratch_root:
        sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
    (ROOT / ".raven").mkdir(exist_ok=True)
    evidence = Path(tempfile.mkdtemp(prefix="work-handover-model.", dir=ROOT / ".raven"))
    work = Path(tempfile.mkdtemp(prefix="work-handover-model-bin.", dir=scratch_root))
    os.chmod(work, 0o700)
    print("evidence", evidence.relative_to(ROOT), flush=True)
    summary = {"steps": [], "witnesses": WITNESSES, "seeds": SEEDS, "steps_per_seed": STEPS}
    replay_env = {"RAVEN_RUN_DIR": str(work)}

    def run(name, argv, env=None, expect_fail=False):
        log = evidence / (name + ".log")
        with log.open("x") as output:
            result = subprocess.run([str(a) for a in argv], stdout=output, stderr=subprocess.STDOUT,
                                    timeout=1800, env=dict(os.environ, **(env or {})), cwd=ROOT)
        text = log.read_text(errors="replace")
        ok = (result.returncode != 0) if expect_fail else (result.returncode == 0)
        summary["steps"].append({"name": name, "exit": result.returncode,
                                 "expected_failure": expect_fail, "log": str(log.relative_to(ROOT))})
        print(name, "exit", result.returncode, "(expected failure)" if expect_fail else "", flush=True)
        if not ok:
            raise RuntimeError(name + " failed:\n" + text[-2000:])
        return text

    def require(ok, detail):
        if not ok:
            raise ValueError(detail)

    # Package boundaries of the replay.
    deps = ROOT / ".agents/skills/odin-package-design/scripts/deps.py"
    run("deps-model", [sys.executable, "-B", deps, REPLAY, "--require", PKG / "store", "--require", PKG,
                       "--require", "vendor/raven/quint-odin"])

    # Quint: typecheck, then the named witnesses with a trace each.
    run("quint-check", [ROOT / ".raven/raven", "quint", "check", MODEL])
    out = run("quint-witnesses", ["quint", "test", MODEL, "--backend", "rust", "--match", "_run$",
                                   "--out-itf", str(evidence / "{test}.itf.json")])
    require("passing" in out and "failing" not in out, "witness runs did not all pass")
    traces = []
    seen = set()
    for name in WITNESSES:
        found = sorted(evidence.glob(name + "*.itf.json"))
        require(found, "no trace for witness " + name)
        traces.extend(found)
        seen |= pairs_of(found[0])
    for op in OPS:
        require((op, "Ok") in seen, f"witnesses never commit {op}")
    for reason in REASONS:
        require(any(r == reason for _, r in seen), f"witnesses never reach {reason}")
    for pair in PAIRS:
        require(pair in seen, f"witnesses never drive {pair[0]} to {pair[1]}")
    summary["witness_pairs"] = sorted(f"{op}:{why}" for op, why in seen)

    # Seeded random walks under the safe invariant.
    seed_traces = []
    for seed in range(1, SEEDS + 1):
        target = evidence / f"seed-{seed}.itf.json"
        run(f"quint-seed-{seed}", ["quint", "run", MODEL, "--backend", "rust", "--invariant", "safe",
                                    "--max-steps", str(STEPS), "--max-samples", "1", "--seed", str(seed),
                                    "--out-itf", str(target)])
        seed_traces.append(target)
    seed_pairs = set()
    for trace in seed_traces:
        seed_pairs |= pairs_of(trace)
    summary["seed_pairs"] = sorted(f"{op}:{why}" for op, why in seed_pairs)
    traces.extend(seed_traces)

    # Model mutants. A mutant must typecheck and then violate `safe` for a seed.
    model_text = MODEL.read_text()
    for name, old, nth, new, total in MODEL_MUTANTS if faults else ():
        mutant = work / f"handover-{name}.qnt"
        mutant.write_text(replace_nth(model_text, old, nth, new, total, "model mutant " + name))
        run("quint-mutant-typecheck-" + name, ["quint", "typecheck", mutant])
        hit = None
        for seed in range(1, MUTANT_SEEDS + 1):
            log = evidence / f"quint-mutant-{name}-seed-{seed}.log"
            with log.open("x") as output:
                result = subprocess.run(["quint", "run", str(mutant), "--backend", "rust", "--invariant", "safe",
                                         "--max-steps", str(STEPS), "--max-samples", str(MUTANT_SAMPLES),
                                         "--seed", str(seed)], stdout=output, stderr=subprocess.STDOUT,
                                        timeout=1800, cwd=ROOT)
            if result.returncode != 0 and re.search(r"violat", log.read_text(errors="replace"), re.I):
                hit = seed
                break
        require(hit is not None, f"model mutant {name} never violated the safe invariant")
        summary.setdefault("model_mutants", {})[name] = {"seed": hit}

    # Replay against the real public API. Checked and speed builds, clean.
    binaries = {}
    for mode, extra in check_modes.select((("none", ["-debug"]), ("speed", []))):
        binary = work / ("replay-" + mode)
        run("replay-build-" + mode, ["odin", "build", REPLAY, "-vet", "-vet-packages:main,workboard,store",
                                      f"-o:{mode}", *extra, f"-out:{binary}"])
        run("replay-clean-" + mode, [binary, *traces], env=replay_env)
        binaries[mode] = binary
    clean = binaries["none"]

    # Production mutants. Each must build, diverge in the named way on some
    # trace, shrink to a minimal failing prefix, and that prefix must pass clean.
    for name, filename, old, nth, new, total, expect in MUTANTS if faults else ():
        tree = work / ("mutant-" + name)
        shutil.copytree(PKG, tree / "odin/workboard", ignore=shutil.ignore_patterns("proofs", "replay"))
        shutil.copytree(REPLAY, tree / "tests/workhandover/model", ignore=shutil.ignore_patterns("*.py"))
        shutil.copytree(ROOT / "odin/topics", tree / "odin/topics", ignore=shutil.ignore_patterns("proofs", "replay"))
        shutil.copytree(ROOT / "odin/taskattempt", tree / "odin/taskattempt", ignore=shutil.ignore_patterns("proofs", "replay"))
        shutil.copytree(ROOT / "vendor/raven/quint-odin", tree / "vendor/raven/quint-odin")
        target = tree / "odin/workboard" / filename
        target.write_text(replace_nth(target.read_text(), old, nth, new, total, "mutant " + name))
        binary = tree / "replay"
        run("mutant-build-" + name, ["odin", "build", tree / "tests/workhandover/model", "-o:none", "-debug",
                                      f"-out:{binary}"])
        failing = None
        for trace in traces:
            log = evidence / f"mutant-{name}-{trace.stem}.log"
            with log.open("x") as output:
                result = subprocess.run([str(binary), str(trace)], stdout=output, stderr=subprocess.STDOUT,
                                        env=dict(os.environ, **replay_env), timeout=900, cwd=ROOT)
            if result.returncode != 0 and re.search(expect, log.read_text(errors="replace")):
                failing = trace
                break
        require(failing is not None, f"mutant {name} never printed a divergence matching {expect}")
        minimized = evidence / f"minimized-{name}.itf.json"
        run("shrink-" + name, [ROOT / ".raven" / "raven", "quint", "shrink", failing, minimized, "--runner", binary],
            env={"RAVEN_RUNNER_BIN": str(binary), **replay_env})
        run("minimized-" + name + "-fails", [binary, minimized], env=replay_env, expect_fail=True)
        run("minimized-" + name + "-clean", [clean, minimized], env=replay_env)
        summary.setdefault("mutants", {})[name] = {"trace": failing.name, "expect": expect,
                                                     "minimized": str(minimized.relative_to(ROOT))}
        shutil.rmtree(tree)

    # The working tree was never touched. Replay the clean build once more.
    if faults:
        run("replay-clean-final", [clean, *traces], env=replay_env)
    (evidence / "summary.json").write_text(json.dumps(summary, indent=2))
    print("work handover model check passed", (evidence / "summary.json").relative_to(ROOT))


if __name__ == "__main__":
    try:
        main()
    except (RuntimeError, ValueError) as error:
        print(error, file=sys.stderr)
        sys.exit(1)
