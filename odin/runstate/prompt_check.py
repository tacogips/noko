#!/usr/bin/env python3
"""Model, production replay and mutation controls for the parked retry transition.

Run from the repository root inside the pinned mise environment, foreground:

    python -B odin/runstate/prompt_check.py SCRATCH_DIRECTORY

Deterministic traces of prompt_park.qnt are replayed through the public
runstate prepare in debug and -o:speed. Each mutant edits a scratch copy of the
production sources, must still compile and must diverge with a state mismatch.
The unmodified copy must then replay clean.
"""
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
PKG = ROOT / "odin" / "runstate"
MODEL = PKG / "prompt_park.qnt"
SEED = 12345
RUNS = {
    "repair", "second_refusal", "parked_fence", "wrong_key", "parked_cancel",
    "retry_cancel", "retry_late", "abort", "spent_takeover", "unknown_successor",
    "early_takeover", "reserved_reject", "legacy",
}
MUTANTS = [
    ("retry-not-consumed", "prompt_retry.odin",
     "s.prompt.phase = .Retried", "s.prompt.phase = .Parked"),
    ("reject-a-reservation", "prompt_retry.odin",
     "want := Active_Phase.Dispatched if op == .Prompt_Reject", "want := Active_Phase.Reserved if op == .Prompt_Reject"),
    ("second-park", "prompt_retry.odin",
     "if s.prompt.phase != .None || s.active_n != 1", "if s.active_n != 1"),
    ("rotate-spent-or-parked", "transition.odin",
     "(command.op == .Recover && prompt_blocks_recover(current))",
     "(command.op == .Recover && false && prompt_blocks_recover(current))"),
    ("admit-without-opt-in", "transition.odin",
     "if !s.header.prompt_retry || c.outcome", "if c.outcome"),
    ("replace-under-opt-in", "transition.odin",
     "!s.header.monitored || s.header.prompt_retry ||", "!s.header.monitored ||"),
    ("parked-closes-unlaunched", "transition.odin",
     "close_entry(s, r, 0, .Failure, {}, .Failed)", "close_entry(s, r, 0, .Unlaunched)"),
]


def run(out, name, argv, code=0):
    result = subprocess.run([str(a) for a in argv], cwd=ROOT, timeout=240,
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


def replay(out, name, exe, traces):
    output = run(out, name, [exe, *traces])
    if f"Replayed {len(traces)} traces (runstate-prompt-park) leaks=0 bad_frees=0" not in output.splitlines():
        raise ValueError(f"incomplete replay {name}")


def main():
    faults = fault_controls.wanted("verify:prompt-park", [
        (label, ROOT / "odin/runstate" / name, old) for label, name, old, _ in MUTANTS
    ])
    if len(sys.argv) != 2:
        raise SystemExit("usage: prompt_check.py SCRATCH_DIRECTORY")
    out = Path(tempfile.mkdtemp(prefix="prompt-park.", dir=Path(sys.argv[1]).resolve(strict=True)))
    traces_dir = out / "traces"
    traces_dir.mkdir()
    run(out, "quint-test", ["quint", "test", MODEL, "--match", "_run$", "--backend", "rust",
                            f"--seed={SEED}", "--out-itf", f"{traces_dir}/{{test}}.itf.json"])
    traces = sorted(traces_dir.glob("*.itf.json"))
    names = {p.name[: -len("_run.itf.json")] for p in traces}
    if names != RUNS:
        raise ValueError(f"directed traces {sorted(names)}")
    for mode in check_modes.select(("none", "speed")):
        exe = build(out, "replay-" + mode, PKG / "prompt_replay", mode)
        replay(out, "replayed-" + mode, exe, traces)

    mirror = out / "mirror"
    shutil.copytree(ROOT / "odin", mirror / "odin", ignore=shutil.ignore_patterns("*_test.odin", ".raven", "*.log"))
    os.symlink(ROOT / "vendor", mirror / "vendor")
    staged = mirror / "odin" / "runstate"
    for label, name, old, new in MUTANTS if faults else ():
        source = staged / name
        original = source.read_text()
        if original.count(old) != 1:
            raise ValueError(f"mutation site is not unique for {label}")
        source.write_text(original.replace(old, new))
        exe = build(out, "mutant-" + label, staged / "prompt_replay", "none")
        output = run(out, "mutant-" + label + "-replay", [exe, *traces], code=1)
        if "STATE_MISMATCH" not in output:
            raise ValueError(f"mutant {label} was not rejected by a state mismatch")
        source.write_text(original)
    exe = build(out, "restored", staged / "prompt_replay", "none")
    replay(out, "restored-replay", exe, traces)
    print(f"prompt park replay and {len(MUTANTS) if faults else 0} mutants passed, scratch {out}")


if __name__ == "__main__":
    main()
