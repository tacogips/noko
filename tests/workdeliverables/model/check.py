"""Gate for the work deliverables model: the Quint model
odin/workdeliverables/deliverables.qnt replayed against the real public store
on fresh private boards, with named witnesses, fixed seeds, seeded model
mutants and compiling production mutants. Run inside an existing
`raven builds run` so RAVEN_RUN_DIR is a private scratch directory. Complete
logs and a summary stay under .raven. Nothing here uses the network, a provider,
a user key or user state. Requests are signed by the replay with ephemeral
synthetic keys through the pinned standard Ed25519 package."""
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
PKG = ROOT / "odin/workdeliverables"
BOARD = ROOT / "odin/workboard"
MODEL = PKG / "deliverables.qnt"
REPLAY = ROOT / "tests/workdeliverables/model"
HAKO = ROOT / "vendor/hako/lib/libhako_sqlite.a"
SEEDS = 30
STEPS = 40
MUTANT_SEEDS = 12
MUTANT_SAMPLES = 200

WITNESSES = ["pending_run", "record_run", "refusal_run", "retire_run", "verify_run", "uncertain_lost_run",
             "uncertain_rollback_run", "cut_run", "phase_run"]
# Every status the model can reach and the operations that must reach them.
REACHED = [("record", "Ok"), ("record", "Foreign"), ("record", "Denied"), ("record", "Invalid"),
           ("record", "Stale"), ("record", "IO"), ("record", "Indeterminate"), ("list", "Ok"),
           ("list", "Denied"), ("list", "Stale"), ("list", "Foreign"), ("verify", "Ok"),
           ("verify", "Absent"), ("verify", "Denied"), ("verify", "Stale"), ("reopen", "Ok"),
           ("restart", "Ok")]


def status(reason):
    return rf"field status: expected {reason} actual \S+"


A = "association.odin"
P = "store/store_darwin.odin"
# (name, file under odin/workdeliverables, old, nth, new, occurrences, divergence)
MUTANTS = [
    ("pending-allowed", A, "if m.phase != .Accepted || t.status != .Done {return {}, .Denied}", 1,
     "if false {return {}, .Denied}", 1, status("Denied")),
    ("attempt-ignored", A, "m.generation != f.generation || m.attempt != f.attempt || m.delivery", 1,
     "m.generation != f.generation || m.delivery", 1, status("Stale")),
    ("head-ignored", A, " || m.head != f.accept || t.revision != f.revision", 1,
     " || t.revision != f.revision", 1, status("Stale")),
    ("length-only", A, "if sha256_of(bytes) != sha256_of(a.payload) {return false}\n\treturn mem.compare(bytes, a.payload) == 0", 1,
     "return len(bytes) == len(a.payload)", 1, status("Invalid")),
    ("version-ignored", P, "\tif req.expected_version != d.state.version {\n\t\tr.reason = .Stale\n\t\treturn\n\t}\n", 1, "", 1, status("Stale")),
    ("reversed-order", P, "ORDER BY seq ASC LIMIT ?9", 1, "ORDER BY seq DESC LIMIT ?9", 1,
     r"(?m)field list observation: expected Ok actual Corrupt$\n +field visible: expected [0-9,]+ actual *$"),
    ("uncertain-as-success", P, "\t\tr.reason = .Indeterminate\n\t\treturn\n\t}\n\n\t// Confirm by a fresh reopen", 1,
     "\t\tr.reason = .None\n\t\treturn\n\t}\n\n\t// Confirm by a fresh reopen", 1, status("Indeterminate")),
    ("retired-served", P, "if !rfound || row.fence != req.fence {", 1, "if !rfound {", 1, status("Absent")),
]

# Model mutants. Each must still typecheck and each must break the safe
# invariant for some seed, so the invariants are not vacuous.
MODEL_MUTANTS = [
    ("pending-allowed", 'else if (s.b.phase != 3) "Denied"', 1, 'else if (false) "Denied"', 1),
    ("attempt-ignored", 'else if (a.sstale != 0) "Stale"', 1, 'else if (false) "Stale"', 1),
    ("length-only", 'else if (a.spay == 1) "Invalid"', 1, 'else if (false) "Invalid"', 1),
    ("advance-on-refusal", 'if (why != "Ok") { s:s, st:why }', 1, 'if (why != "Ok") { s:{ ...s, seq:s.seq + 1 }, st:why }', 1),
    ("reversed-order", "s.rows.append({ seq:s.seq + 1, att:s.b.att, head:s.b.head, meta:a.meta })", 1,
     "List({ seq:s.seq + 1, att:s.b.att, head:s.b.head, meta:a.meta }).concat(s.rows)", 1),
    ("retired-served", "s.rows.select(r => r.att == s.b.att and r.head == s.b.head)", 1,
     "s.rows.select(r => r.att <= s.b.att)", 1),
]


def replace_nth(text, old, nth, new, total, what):
    if text.count(old) != total:
        raise ValueError(f"{what} expects {total} matches and found {text.count(old)}")
    at = -1
    for _ in range(nth):
        at = text.find(old, at + 1)
    return text[:at] + new + text[at + len(old):]


def plain(value):
    if isinstance(value, dict) and "#bigint" in value:
        return int(value["#bigint"])
    return value


def pairs_of(trace):
    states = json.loads(trace.read_text())["states"]
    return {(plain(s["inp"]["op"]), plain(s["status"])) for s in states}


def main():
    faults = fault_controls.wanted("verify:work-deliverables", [
        *((f"model {name}", MODEL, old, total) for name, old, _, _, total in MODEL_MUTANTS),
        *((f"production {name}", PKG / file, old, total) for name, file, old, _, _, total, _ in MUTANTS),
    ])
    os.chdir(ROOT)
    scratch_root = os.environ.get("RAVEN_RUN_DIR")
    if not scratch_root:
        sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
    if not HAKO.is_file():
        sys.exit("missing the pinned Hako SQLite archive, run mise run build:hako-sqlite")
    (ROOT / ".raven").mkdir(exist_ok=True)
    evidence = Path(tempfile.mkdtemp(prefix="work-deliverables-model.", dir=ROOT / ".raven"))
    work = Path(tempfile.mkdtemp(prefix="work-deliverables-model-bin.", dir=scratch_root))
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

    deps = ROOT / ".agents/skills/odin-package-design/scripts/deps.py"
    run("deps-model", [sys.executable, "-B", deps, REPLAY, "--require", PKG / "store", "--require", PKG,
                       "--require", BOARD / "store", "--require", "vendor/raven/quint-odin"])

    run("quint-check", [ROOT / ".raven/raven", "quint", "check", MODEL])
    out = run("quint-witnesses", ["quint", "test", MODEL, "--backend", "rust", "--match", "_run$",
                                   "--out-itf", str(evidence / "{test}.itf.json")])
    require("passing" in out and "failing" not in out, "witness runs did not all pass")
    traces, seen = [], set()
    for name in WITNESSES:
        found = sorted(evidence.glob(name + "*.itf.json"))
        require(found, "no trace for witness " + name)
        traces.extend(found)
        seen |= pairs_of(found[0])
    for pair in REACHED:
        require(pair in seen, f"witnesses never drive {pair[0]} to {pair[1]}")
    summary["witness_pairs"] = sorted(f"{op}:{why}" for op, why in seen)

    seed_traces = []
    for seed in range(1, SEEDS + 1):
        target = evidence / f"seed-{seed}.itf.json"
        run(f"quint-seed-{seed}", ["quint", "run", MODEL, "--backend", "rust", "--invariant", "safe",
                                    "--max-steps", str(STEPS), "--max-samples", "1", "--seed", str(seed),
                                    "--out-itf", str(target)])
        seed_traces.append(target)
    traces.extend(seed_traces)

    model_text = MODEL.read_text()
    for name, old, nth, new, total in MODEL_MUTANTS if faults else ():
        mutant = work / f"deliverables-{name}.qnt"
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

    binaries = {}
    for mode, extra in check_modes.select((("none", ["-debug"]), ("speed", []))):
        binary = work / ("replay-" + mode)
        run("replay-build-" + mode, ["odin", "build", REPLAY, "-vet", "-vet-packages:main", f"-o:{mode}", *extra,
                                      f"-out:{binary}"])
        run("replay-clean-" + mode, [binary, *traces], env=replay_env)
        binaries[mode] = binary
    clean = binaries["none"]

    prefix_env = {**replay_env, "NOKO_TEST_REPLAY_PREFIX": "1"}
    prefix_data = json.loads(traces[0].read_text())
    initial = prefix_data["states"][0]
    prefix_data["states"] = [initial]
    prefix = evidence / "initial-prefix.itf.json"
    prefix.write_text(json.dumps(prefix_data))
    run("prefix-requires-opt-in", [clean, prefix], env=replay_env, expect_fail=True)
    run("prefix-clean", [clean, prefix], env=prefix_env)
    initial["cur"]["b"]["phase"] = {"#bigint": "5"}
    corrupt = evidence / "corrupt-prefix.itf.json"
    corrupt.write_text(json.dumps(prefix_data))
    for mode, replay_options in (("ordinary", replay_env), ("prefix", prefix_env)):
        mismatch = run("corrupt-initial-" + mode, [clean, corrupt], env=replay_options, expect_fail=True)
        require("field phase:" in mismatch, "corrupted initial state did not fail its comparison")

    for name, filename, old, nth, new, total, expect in MUTANTS if faults else ():
        tree = work / ("mutant-" + name)
        shutil.copytree(PKG, tree / "odin/workdeliverables", ignore=shutil.ignore_patterns("proofs", "*.qnt"))
        for dependency in (BOARD, ROOT / "odin/taskattempt", ROOT / "odin/topics"):
            # Keep relative imports inside the mutant tree, including topics' workboard types.
            shutil.copytree(dependency, tree / "odin" / dependency.name,
                            ignore=shutil.ignore_patterns("proofs", "replay"))
        shutil.copytree(REPLAY, tree / "tests/workdeliverables/model", ignore=shutil.ignore_patterns("*.py"))
        shutil.copytree(ROOT / "vendor/raven/quint-odin", tree / "vendor/raven/quint-odin")
        (tree / "vendor/hako/lib").mkdir(parents=True)
        shutil.copy2(HAKO, tree / "vendor/hako/lib/libhako_sqlite.a")
        target = tree / "odin/workdeliverables" / filename
        target.write_text(replace_nth(target.read_text(), old, nth, new, total, "mutant " + name))
        binary = tree / "replay"
        run("mutant-build-" + name, ["odin", "build", tree / "tests/workdeliverables/model", "-o:none", "-debug",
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
            env={"RAVEN_RUNNER_BIN": str(binary), **prefix_env})
        run("minimized-" + name + "-fails", [binary, minimized], env=replay_env, expect_fail=True)
        run("minimized-" + name + "-clean", [clean, minimized], env=replay_env)
        summary.setdefault("mutants", {})[name] = {"trace": failing.name, "expect": expect,
                                                     "minimized": str(minimized.relative_to(ROOT))}
        shutil.rmtree(tree)

    if faults:
        run("replay-clean-final", [clean, *traces], env=replay_env)
    (evidence / "summary.json").write_text(json.dumps(summary, indent=2))
    print("work deliverables model check passed", (evidence / "summary.json").relative_to(ROOT))


if __name__ == "__main__":
    try:
        main()
    except (RuntimeError, ValueError) as error:
        print(error, file=sys.stderr)
        sys.exit(1)
