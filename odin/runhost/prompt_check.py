#!/usr/bin/env python3
"""Model, production replay and mutation controls for the paired prompt history.

Run from the repository root inside the pinned mise environment, foreground:

    python -B odin/runhost/prompt_check.py SCRATCH_DIRECTORY

Directed traces of prompt_receipt.qnt are replayed through the public typed host
operations in debug and -o:speed. Each mutant edits a scratch copy of the
production sources, must still compile and must diverge with a state mismatch.
The unmodified copy must then replay clean.
"""
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
PKG = ROOT / "odin" / "runhost"
MODEL = PKG / "prompt_receipt.qnt"
SEED = 12345
REGRESSION = ROOT / "tests" / "prompt_receipt" / "regressions" / "link.itf.json"
RUNS = {
    "refusal", "overflow", "repeat", "denied", "tight", "blocked", "partial",
    "overflow_fence", "parked_cancel", "link",
}
MUTANTS = [
    ("dropped-links", "runstore/prompt_store_darwin.odin",
     "linked.receipt_previous = walked.chain.receipt", "linked.receipt_previous = {}"),
    ("swapped-parent", "runhost/prompt_pair.odin",
     "r.parent, r.successor = chain.parent, successor", "r.parent, r.successor = successor, chain.parent"),
    ("swapped-request", "runhost/prompt_pair.odin",
     "op = .Retry, key = key, parent = chain.parent,", "op = .Retry, key = key, parent = key,"),
    ("stale-image", "runhost/prompt_host_darwin.odin",
     "if advanced {e.cur = e.next}", "if advanced {}"),
    ("missing-park-receipt", "runhost/prompt_pair.odin",
     "r.kind = .Park", "r.kind = .Carry"),
    ("bypassed-ceiling", "runprogress/admission.odin",
     " || b.renewed_limit > b.step_ceiling", ""),
    ("duplicate-spend", "runhost/prompt_host_darwin.odin",
     "if h.chain.retried {", "if false {"),
    ("unfenced-reopen", "runstore/prompt_store_darwin.odin",
     "if owner.recovery_required && !prompt_safety_record(record)",
     "if false && !prompt_safety_record(record)"),
    ("link-reader", "runstore/prompt_receipt.odin",
     "if r.journal_previous != c.journal || r.receipt_previous != c.receipt {return .Link}",
     "if r.journal_previous != c.journal {return .Link}"),
]


def run(out, name, argv, code=0, cwd=ROOT):
    result = subprocess.run([str(a) for a in argv], cwd=cwd, timeout=300,
                            stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    log = out / (name + ".log")
    log.write_bytes(result.stdout)
    print(f"{name}: exit={result.returncode} log={log}", flush=True)
    if result.returncode != code:
        raise ValueError(f"{name} exit {result.returncode}: {result.stdout[-2000:].decode(errors='replace')}")
    return result.stdout.decode(errors="replace")


def build(out, name, source, mode):
    exe = out / name
    run(out, name + "-build", ["odin", "build", source, "-vet", "-o:" + mode, "-out:" + str(exe)])
    return exe


def private_work(out, name):
    work = out / name
    (work / ".raven").mkdir(parents=True)
    return work


def replay(out, name, exe, traces):
    output = run(out, name, [exe, *traces], cwd=private_work(out, name + "-work"))
    if f"Replayed {len(traces)} traces (runhost-prompt-receipt) leaks=0 bad_frees=0" not in output.splitlines():
        raise ValueError(f"incomplete replay {name}")


def plain(value):
    """ITF values without per state metadata and with ordinary integers."""
    if isinstance(value, dict):
        if set(value) == {"#bigint"}:
            return int(value["#bigint"])
        return {k: plain(v) for k, v in value.items() if k != "#meta"}
    if isinstance(value, list):
        return [plain(v) for v in value]
    return value


def states(path):
    return plain(json.loads(path.read_text())["states"])


def main():
    faults = fault_controls.wanted("verify:prompt-receipt", [
        (label, ROOT / "odin" / name, old) for label, name, old, _ in MUTANTS
    ])
    if len(sys.argv) != 2:
        raise SystemExit("usage: prompt_check.py SCRATCH_DIRECTORY")
    out = Path(tempfile.mkdtemp(prefix="pr.", dir=Path(sys.argv[1]).resolve(strict=True)))
    traces_dir = out / "traces"
    traces_dir.mkdir()
    run(out, "quint-test", ["quint", "test", MODEL, "--match", "_run$", "--backend", "rust",
                            f"--seed={SEED}", "--out-itf", f"{traces_dir}/{{test}}.itf.json"])
    traces = sorted(traces_dir.glob("*.itf.json"))
    names = {p.name[: -len("_run.itf.json")] for p in traces}
    if names != RUNS:
        raise ValueError(f"directed traces {sorted(names)}")
    # The checked in minimized trace must still be what the model produces.
    if states(traces_dir / "link_run.itf.json") != states(REGRESSION):
        raise ValueError("the link regression trace differs from the model")
    traces.append(REGRESSION)
    for mode in check_modes.select(("none", "speed")):
        exe = build(out, "replay-" + mode, PKG / "prompt_replay", mode)
        replay(out, "replayed-" + mode, exe, traces)

    mirror = out / "mirror"
    shutil.copytree(ROOT / "odin", mirror / "odin", ignore=shutil.ignore_patterns("*_test.odin", ".raven", "*.log"))
    os.symlink(ROOT / "vendor", mirror / "vendor")
    staged = mirror / "odin"
    for label, name, old, new in MUTANTS if faults else ():
        source = staged / name
        original = source.read_text()
        if original.count(old) != 1:
            raise ValueError(f"mutation site is not unique for {label}")
        source.write_text(original.replace(old, new))
        exe = build(out, "mutant-" + label, staged / "runhost" / "prompt_replay", "none")
        # The reader mutant must die on the small regression trace alone.
        chosen = [REGRESSION] if label == "link-reader" else traces
        output = run(out, "mutant-" + label + "-replay", [exe, *chosen], code=1,
                     cwd=private_work(out, label + "-work"))
        if "STATE_MISMATCH" not in output:
            raise ValueError(f"mutant {label} was not rejected by a state mismatch")
        source.write_text(original)
    exe = build(out, "restored", staged / "runhost" / "prompt_replay", "none")
    replay(out, "restored-replay", exe, traces)
    print(f"prompt receipt replay and {len(MUTANTS) if faults else 0} mutants passed, scratch {out}")


if __name__ == "__main__":
    main()
