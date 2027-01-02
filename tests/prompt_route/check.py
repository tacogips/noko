#!/usr/bin/env python3
"""Whole-route prompt replay: model, production replay, proofs, controls.

Run from the repository root inside the pinned mise environment, foreground:

    python -B tests/prompt_route/check.py SCRATCH_DIRECTORY

Every stage fails on a missing or extra item. Mutants edit a temporary source
copy only. Offline: the only provider is the turns fixture.
"""
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
sys.path.insert(0, str(HERE))
import corpus  # noqa: E402
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

MODEL = HERE / "route.qnt"
SEED, SAMPLES, MAX_STEPS = 12345, 100, 24
# The optimised single-thread build of noko outlasts the limit for test processes on a busy machine.
BUILD_TIMEOUT = 1800
TRACE_LIMIT = 4 * 1024 * 1024
RUNS = set("""
provider local reissue crash cuts_reject cuts_reject_dropped cuts_reject_unknown cuts_retry
cuts_retry_dropped cuts_retry_unknown cuts_dispatch cuts_dispatch_unknown denials handover_bound
boundary_above fits_above below plan1 renewal allowance repeat truncation uncertain unclean stall
cancel cancel_repair clock_dispatch deadline gate gate_cap keys damaged probes_overflow
probes_refusal measure control mut_handover mut_length mut_equal mut_grant mut_effects
mut_depleted mut_reissue
""".split())
# Observed outcomes the directed runs must contain.
WITNESSES = {
    "reason": "IO Unknown_Commit Ownership_Lost Invalid Stale Corrupt Incomplete Policy",
    "status": "Prepared Stale Frozen Issued Denied Joined Probed Measured Dropped Crashed Opened Refused NoHost Idle",
    "deny": "Authority Engine Facts Unsupported Repair",
    "class": "Fresh Duplicate Conflict Consumed Invalid",
    "repair": "Revoked No_Consent Grant Same_Body Same_Assembly Same_Revision Not_Smaller Too_Large Empty "
              "Unused_Renewal Step_Limit Bad_Renewal Allowance Unsafe_Effects Bad_Parent Consumed Bad_Limit "
              "Expired Owner Revisions Attempts Bad_Ceiling Scheduler_Stopped Not_Rejected Cancelled",
    "terminal": "Succeeded Failed Timeout Cancelled Ambiguous",
    "event": "Reserve Dispatch Progress Prompt_Reject Prompt_Retry Complete Stop Poll",
}
THEOREMS = """accept_iff denial_seals_no_limit accept_parent accept_authority accept_input accept_bounds
accept_below_limit accept_depleted reservation_consumes consumed_excludes spent_precludes_reissue
failure_mints_nothing""".split()
AXIOMS = {"propext", "Classical.choice", "Quot.sound"}
VECTOR_ROWS = 2 * 31 + 6 * 2 * 6 * 2 * 5 + 4 * 6
PROBES = {
    "runprogress": ("admit_repair", "parent_deny"),
    "runhost": ("prompt_measure", "prompt_pair"),
    "runhost_drive": ("prompt_gate", "prompt_begin"),
}


def require(condition, what):
    if not condition:
        raise ValueError(what)


def run(out, name, argv, codes=(0,), cwd=ROOT, env=None, timeout=600):
    result = subprocess.run([str(a) for a in argv], cwd=cwd, timeout=timeout, env=env,
                            stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    log = out / (name + ".log")
    require(not log.exists(), f"log {log} written twice")
    log.write_bytes(result.stdout)
    print(f"{name}: exit={result.returncode} log={log}", flush=True)
    require(result.returncode in codes,
            f"{name} exit {result.returncode}, log {log}: {result.stdout[-3000:].decode(errors='replace')}")
    return result.stdout.decode(errors="replace")


def build(out, name, source, mode, extra=()):
    exe = out / name
    # The unoptimised mode is the checked debug build.
    if mode == "none":
        extra = [*extra, "-debug"]
    run(out, name + "-build", ["odin", "build", source, "-vet", "-thread-count:1", "-o:" + mode,
                               *extra, "-out:" + str(exe)], timeout=BUILD_TIMEOUT)
    return exe


def private_work(out, name):
    work = out / "work" / name
    (work / ".raven").mkdir(parents=True)
    return work


def replay(out, name, exe, traces):
    output = run(out, name, [exe, *traces], cwd=private_work(out, name))
    require(f"Replayed {len(traces)} traces (prompt-route) leaks=0 bad_frees=0" in output.splitlines(),
            f"incomplete replay {name}")
    return output


def check_corpus(out, exe):
    declared = {k: int(v) for k, v in re.findall(r"pure val ((?:F|RAW)_\w+) = (\d+)", MODEL.read_text())}
    require(declared == corpus.constants(), f"model sizes {declared} differ from the oracle {corpus.constants()}")
    printed = run(out, "corpus", [exe, "corpus"]).splitlines()
    native = {int(line.split()[1]): bytes.fromhex(line.split()[2]).decode() for line in printed if line.startswith("C ")}
    require(native == corpus.texts(), "replay corpus differs from corpus.py")


def plain(value):
    """ITF values without per state metadata and with ordinary integers."""
    if isinstance(value, dict):
        if set(value) == {"#bigint"}:
            return int(value["#bigint"])
        return {k: plain(v) for k, v in value.items() if k != "#meta"}
    if isinstance(value, list):
        return [plain(v) for v in value]
    return value


def write_trace(path, states):
    path.write_text(json.dumps({"#meta": {"source": "tests/prompt_route/route.qnt"}, "vars": ["cur", "inp"],
                                "states": [{"#meta": {"index": i}, **s} for i, s in enumerate(states)]}))
    require(path.stat().st_size <= TRACE_LIMIT, f"trace {path} exceeds its size bound")


def model_traces(out, raw, traces):
    """Drop the model bookkeeping variable. Every other field stays for strict decoding."""
    result = {}
    for path in sorted(raw.glob("*.itf.json")):
        require(path.stat().st_size <= TRACE_LIMIT, f"trace {path} exceeds its size bound")
        states = plain(json.loads(path.read_text())["states"])
        require(states and all(set(s) == {"cur", "inp", "aux"} for s in states), f"unexpected variables in {path}")
        result[path.name[: -len(".itf.json")]] = [{"cur": s["cur"], "inp": s["inp"]} for s in states]
    for name, states in result.items():
        write_trace(traces / (name + ".itf.json"), states)
    return result


def generate(out):
    for name in ("raw-directed", "raw-sampled", "directed", "sampled"):
        (out / name).mkdir()
    run(out, "quint-test", ["quint", "test", MODEL, "--match", "_run$", "--backend", "rust",
                            f"--seed={SEED}", "--out-itf", f"{out}/raw-directed/{{test}}.itf.json"])
    directed = model_traces(out, out / "raw-directed", out / "directed")
    require(set(directed) == {n + "_run" for n in RUNS}, f"directed traces {sorted(directed)}")
    run(out, "quint-run", ["quint", "run", MODEL, "--backend", "rust", "--invariant=safe",
                           f"--seed={SEED}", f"--max-samples={SAMPLES}", f"--max-steps={MAX_STEPS}",
                           f"--n-traces={SAMPLES}", "--out-itf", f"{out}/raw-sampled/sample{{seq}}.itf.json"])
    sampled = model_traces(out, out / "raw-sampled", out / "sampled")
    require(len(sampled) == SAMPLES, f"{len(sampled)} sampled traces, want {SAMPLES}")
    require(all(1 < len(s) <= MAX_STEPS + 1 for s in sampled.values()), "sampled trace outside its step bound")
    seen = 0
    for field, names in WITNESSES.items():
        have = {s["cur"][field] for states in directed.values() for s in states}
        missing = set(names.split()) - have
        require(not missing, f"no directed witness for {field} {sorted(missing)}")
        seen += len(names.split())
    print(f"model: seed={SEED} samples={len(sampled)} max_steps={MAX_STEPS} "
          f"sampled_steps={sum(len(s) for s in sampled.values())} directed={len(directed)} "
          f"directed_steps={sum(len(s) for s in directed.values())} witnesses={seen}", flush=True)
    return directed


def regressions(out, directed):
    spec = json.loads((HERE / "regressions" / "traces.json").read_text())
    manifest = json.loads((HERE / "regressions" / "manifest.json").read_text())
    require(len(manifest) == 7 and len({m["mutant"] for m in manifest}) == 7, "seven distinct mutants required")
    require(set(spec["traces"]) == {m["trace"] for m in manifest} | {"control_run"}, "regression inventory")
    target = out / "regressions"
    target.mkdir()
    paths = {}
    for name, trace in spec["traces"].items():
        cur = {**spec["state"], **spec["init"]["cur"]}
        states = [{"inp": {**spec["input"], **spec["init"]["inp"], "b": trace["b"]}, "cur": cur}]
        for step in trace["steps"]:
            cur = {**cur, **step["cur"]}
            states.append({"inp": {**spec["input"], **step["inp"]}, "cur": cur})
        require(states == directed[name], f"minimized {name} differs from the model: "
                f"{[(i, a, b) for i, (a, b) in enumerate(zip(states, directed[name])) if a != b][:1]}")
        paths[name] = target / (name + ".itf.json")
        write_trace(paths[name], states)
    return manifest, paths


def rejected(out, name, exe, trace, kind, lines=()):
    output = run(out, name, [exe, trace], codes=(1,), cwd=private_work(out, name))
    require(f"kind {kind}" in output, f"{name}: expected {kind}")
    for line in lines:
        require(line in output, f"{name}: missing {line!r}")


def harness_controls(out, exe, paths):
    """A wrong expectation and malformed input fail differently."""
    base = json.loads(paths["control_run"].read_text())
    folder = out / "harness"
    folder.mkdir()

    def variant(name, edit):
        data = json.loads(json.dumps(base))
        edit(data)
        path = folder / (name + ".itf.json")
        path.write_text(json.dumps(data))
        return path

    rejected(out, "wrong-field", exe, variant("wrong", lambda d: d["states"][1]["cur"].update(rev=99)),
             "STATE_MISMATCH", ["field rev: expected 99 actual 5"])
    rejected(out, "extra-field", exe, variant("extra", lambda d: d["states"][1]["inp"].update(extra=1)), "DECODE")
    rejected(out, "unknown-op", exe, variant("unknown", lambda d: d["states"][1]["inp"].update(op="other")), "DECODE")
    rejected(out, "out-of-range", exe, variant("range", lambda d: d["states"][1]["inp"].update(cut=9)), "DECODE")
    truncated = folder / "truncated.itf.json"
    truncated.write_text(paths["control_run"].read_text()[:-40])
    rejected(out, "truncated", exe, truncated, "PARSE")


def mutants(out, manifest, paths):
    if not fault_controls.wanted("verify:prompt-route", [
            (row["mutant"], ROOT / "odin" / row["source"], row["old"]) for row in manifest]):
        return
    mirror = out / "mirror"
    shutil.copytree(ROOT / "odin", mirror / "odin", ignore=shutil.ignore_patterns("*_test.odin", ".raven", "*.log"))
    shutil.copytree(HERE / "replay", mirror / "tests" / "prompt_route" / "replay")
    os.symlink(ROOT / "vendor", mirror / "vendor")
    source_dir = mirror / "tests" / "prompt_route" / "replay"
    for m in manifest:
        source = mirror / "odin" / m["source"]
        original = source.read_text()
        require(original.count(m["old"]) == 1, f"mutation site is not unique for {m['mutant']}")
        source.write_text(original.replace(m["old"], m["new"]))
        label = "mutant-" + m["mutant"]
        exe = build(out, label, source_dir, "none")
        replay(out, label + "-control", exe, [paths["control_run"]])
        rejected(out, label + "-replay", exe, paths[m["trace"]], "STATE_MISMATCH",
                 [f"step {m['step']} action {m['op']} kind STATE_MISMATCH",
                  f"field {m['field']}: expected {m['expected']} actual {m['actual']}"])
        source.write_text(original)
    restored = build(out, "restored", source_dir, "none")
    replay(out, "restored-replay", restored, sorted(paths.values()))


def lean_binary(out):
    root = Path(run(out, "lean-where", ["mise", "where", "github:leanprover/lean4"]).strip().splitlines()[-1])
    for candidate in (root / ".mise-bins" / "lean", root / "bin" / "lean"):
        if os.access(candidate, os.X_OK):
            return candidate
    raise ValueError(f"pinned lean is not installed under {root}")


def proofs(out, exes):
    lean = lean_binary(out)
    admission = ROOT / "odin" / "runprogress" / "proofs" / "PromptAdmission.lean"
    route = HERE / "proofs" / "PromptRoute.lean"
    for source in (admission, route):
        text = source.read_text()
        require(not re.search(r"\b(sorry|admit)\b|^\s*axiom\s", text, re.M), f"unproven declaration in {source}")

    def compile_in(name, imported):
        folder = out / name
        folder.mkdir()
        (folder / "PromptAdmission.lean").write_text(imported)
        env = dict(os.environ, LEAN_PATH=str(folder))
        return folder, env

    folder, env = compile_in("lean", admission.read_text())
    quiet = run(out, "lean-admission", [lean, "-DwarningAsError=true", "-o", "PromptAdmission.olean",
                                         "PromptAdmission.lean"], cwd=folder, env=env)
    require(quiet == "", "unexpected Lean diagnostics")
    audit = route.read_text() + "".join(f"#print axioms PromptRoute.{t}\n" for t in THEOREMS)
    (folder / "PromptRoute.lean").write_text(audit)
    output = run(out, "lean-route", [lean, "-DwarningAsError=true", "PromptRoute.lean"], cwd=folder, env=env)
    lines = output.splitlines()
    require(len(lines) == len(THEOREMS), f"axiom audit printed {len(lines)} lines: {output}")
    for theorem, line in zip(THEOREMS, lines):
        require(line.startswith(f"'PromptRoute.{theorem}' "), f"missing audit of {theorem}: {line}")
        if "does not depend on any axioms" not in line:
            used = set(line.split("[", 1)[1].rstrip("]").split(", "))
            require(used <= AXIOMS, f"{theorem} uses {used - AXIOMS}")

    # A weakened strictness rule must fail at its own theorem.
    strict = "decide (f.newFrame < f.oldFrame)"
    original = admission.read_text()
    require(original.count(strict) == 1, "strictness site is not unique")
    weak, env = compile_in("lean-weak", original.replace(strict, "decide (f.newFrame ≤ f.oldFrame)"))
    output = run(out, "lean-weak", [lean, "PromptAdmission.lean"], codes=(1,), cwd=weak, env=env)
    rows = original.splitlines()
    first = next(i for i, l in enumerate(rows) if l.startswith("theorem accepted_frame_is_strictly_smaller_and_fits"))
    after = next(i for i in range(first + 1, len(rows)) if rows[i].startswith("theorem "))
    at = [int(n) for n in re.findall(r"PromptAdmission\.lean:(\d+):\d+: error", output)]
    require(at and first < at[0] <= after, f"weakened control failed elsewhere: {at}")

    grid = route.read_text() + (HERE / "proofs" / "PromptRouteVectors.lean.in").read_text()
    (folder / "Vectors.lean").write_text(grid)
    env = dict(os.environ, LEAN_PATH=str(folder))
    lean_rows = run(out, "lean-vectors", [lean, "Vectors.lean"], cwd=folder, env=env).splitlines()
    for mode, exe in exes.items():
        odin_rows = run(out, "odin-vectors-" + mode, [exe, "vectors"]).splitlines()
        require(lean_rows == odin_rows, f"Lean and production vectors differ in {mode}")
    keys = {tuple(r.split()[:7]) for r in odin_rows}
    require(len(odin_rows) == VECTOR_ROWS and len(keys) == VECTOR_ROWS, f"vector inventory {len(odin_rows)}")
    require({r.split()[7] for r in odin_rows} == {"0", "1"}, "vectors lack one outcome")
    print(f"proofs: theorems={len(THEOREMS)} vectors={len(odin_rows)}", flush=True)


def private_probes(out):
    mirror = out / "private"
    shutil.copytree(ROOT / "odin", mirror / "odin", ignore=shutil.ignore_patterns("*_test.odin", ".raven", "*.log"))
    os.symlink(ROOT / "vendor", mirror / "vendor")
    for label, (public, private) in PROBES.items():
        package = label.split("_")[0]
        for kind, symbol in (("control", public), ("denied", private)):
            probe = mirror / "odin" / f"probe_{label}_{kind}"
            probe.mkdir()
            (probe / "main.odin").write_text(
                f'package main\n\nimport {package} "../{package}"\n\nmain :: proc() {{\n\t_ = {package}.{symbol}\n}}\n')
            output = run(out, f"probe-{label}-{kind}", ["odin", "check", probe, "-thread-count:1"],
                         codes=(0,) if kind == "control" else (1,), cwd=mirror)
            if kind == "denied":
                require(f"'{symbol}' is not exported by '{package}'" in output, f"{symbol}: wrong diagnostic")
    print(f"private access: denied={len(PROBES)} controls={len(PROBES)}", flush=True)


def cli_routes(out, mode, exe):
    """Drive the inputs of the two positive routes through real noko processes."""
    turns = corpus.oracle
    noko = build(out, "noko-" + mode, ROOT / "odin" / "cmd" / "noko", mode,
                 extra=["-vet-packages:main,flowrun,runhost"])
    work = out / ("cli-" + mode)
    work.mkdir()
    for label, script, starts in (("local", ["ok"], (0, 1)), ("provider", ["refuse", "ok"], (1, 2))):
        trace = out / "directed" / f"{label}_run.itf.json"
        states = json.loads(trace.read_text())["states"]
        first = states[0]["inp"]
        repair = next(s["inp"] for s in states if s["inp"]["op"] == "repair")
        limit = [215, 214, 216, 161, 160, 162, 4000][first["b"]]
        output = replay(out, f"cli-{label}-{mode}", exe, [trace])
        issued = [bytes.fromhex(l.split()[2]).decode() for l in output.splitlines() if l.startswith("TURN ")]
        require(len(issued) == starts[1], f"{label}: replay issued {len(issued)} turns")
        case = turns.Case(work, str(noko), "route-" + label, script, text=corpus.texts()[first["plan"] + 1])
        head = case.parked(case.cli(case.run_argv(limit, steps=first["steps"], ceiling=first["ceil"])), starts[0])
        argv = case.repair_argv(corpus.texts()[repair["text"]], head, rid=repair["id"])
        case.ended(case.cli(argv), 0, "succeeded", starts[1])
        for n, text in enumerate(issued, 1):
            turns.check(case.stdin(n) == turns.record_bytes(text), f"{label}: stdin {n} differs from the replay")
        before = case.status()
        case.ended(case.cli(argv), 0, "succeeded", starts[1])
        turns.check(case.status().get("digest") == before.get("digest"), f"{label}: a duplicate wrote history")
    require(turns.checked > 0 and not turns.failures, f"CLI routes failed: {turns.failures}")
    print(f"cli-{mode}: routes=2 checked={turns.checked}", flush=True)


def canary_scan(out):
    canaries = (corpus.PARENT_CANARY, corpus.REPLACEMENT_CANARY)
    stores = [out / "work"]
    modes = check_modes.select(("none", "speed"))
    for mode in modes:
        per_mode = sorted((out / f"cli-{mode}").glob("*/store"))
        require(len(per_mode) == 2 and all(any(p.is_file() for p in store.rglob("*")) for store in per_mode),
                f"{mode}: expected two stores with files")
        stores += per_mode
    files = [p for s in stores for p in s.rglob("*") if p.is_file() and p.name != "source"]
    blobs = [p.read_bytes() for p in files] + list(corpus.oracle.outputs)
    # corpus.log is the wire oracle input. Every other log is scanned.
    blobs += [p.read_bytes() for p in out.rglob("*.log") if p.name != "corpus.log"]
    require(len(stores) == 1 + 2 * len(modes) and files, f"nothing to scan: stores={len(stores)} files={len(files)}")
    for canary in canaries:
        seeded = corpus.oracle.escaped(canary).encode()
        require(corpus.oracle.leaks(blobs + [b"x" + seeded], canary), "the seeded leak was missed")
        require(not corpus.oracle.leaks(blobs, canary), f"{canary} in durable bytes or logs")
    print(f"canary scan: files={len(files)} leaks=0", flush=True)


def main():
    if len(sys.argv) != 2:
        raise SystemExit("usage: check.py SCRATCH_DIRECTORY")
    out = Path(tempfile.mkdtemp(prefix="route.", dir=Path(sys.argv[1]).resolve(strict=True)))
    try:
        stages(out)
    finally:
        # A failed cut must not leave immutable files behind.
        for path in [out, *out.rglob("*")]:
            if not path.is_symlink() and path.exists() and os.lstat(path).st_flags:
                os.chflags(path, 0)
    print(f"prompt route checks passed, scratch {out}")


def stages(out):
    exes = {m: build(out, "replay-" + m, HERE / "replay", m) for m in check_modes.select(("none", "speed"))}
    check_corpus(out, exes["none"])
    directed = generate(out)
    manifest, paths = regressions(out, directed)
    every = sorted((out / "directed").glob("*.itf.json")) + sorted((out / "sampled").glob("*.itf.json"))
    require(len(every) == len(RUNS) + SAMPLES, f"replay inventory {len(every)}")
    for mode, exe in exes.items():
        replay(out, "replayed-" + mode, exe, every)
        replay(out, "regressions-" + mode, exe, sorted(paths.values()))
    harness_controls(out, exes["none"], paths)
    proofs(out, exes)
    mutants(out, manifest, paths)
    private_probes(out)
    for mode, exe in exes.items():
        cli_routes(out, mode, exe)
    canary_scan(out)


if __name__ == "__main__":
    main()
