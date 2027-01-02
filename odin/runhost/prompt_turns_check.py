#!/usr/bin/env python3
"""Model replay and compiling mutants of the prompt turn decisions.

Run from the repository root inside the pinned mise environment, foreground:

    python -B odin/runhost/prompt_turns_check.py SCRATCH_DIRECTORY

Directed traces of prompt_turns.qnt are replayed through the public gate, issue
and classification procedures in debug and -o:speed. Each mutant edits a
scratch copy of the production sources, must still compile and must diverge with
a state mismatch on its named witness. The unmodified copy must replay clean.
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
PKG = ROOT / "odin" / "runhost"
MODEL = PKG / "prompt_turns.qnt"
SEED = 12345
RUNS = {
    "issued", "unacknowledged", "unowned", "reuse", "truncation", "unclean", "reopen", "revoke",
    "guards", "deadline",
}
# (label, source, original, replacement, witness run)
MUTANTS = [
    ("accept-truncation", "flowrun/run.odin",
     "return o.reason == .Refused && o.stop == .Refused &&",
     "return (o.reason == .Refused && o.stop == .Refused || o.reason == .Truncated && o.stop == .Truncated) &&",
     "truncation"),
    ("skip-acknowledgement", "runhost/prompt_issue.odin",
     "!g.acknowledged || ", "", "unacknowledged"),
    ("ignore-ownership", "runhost/prompt_issue.odin",
     "!g.owner_ok || ", "", "unowned"),
    ("allow-reuse", "runhost/prompt_issue.odin",
     "if ap.grant_issue(&issue.grant, route, serial) != .Ok {",
     "issue^ = {}\n\tif ap.grant_issue(&issue.grant, route, serial) != .Ok {",
     "reuse"),
]


def run(out, name, argv, code=0):
    result = subprocess.run([str(a) for a in argv], cwd=ROOT, timeout=300,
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
    if f"Replayed {len(traces)} traces (runhost-prompt-turns) leaks=0 bad_frees=0" not in output.splitlines():
        raise ValueError(f"incomplete replay {name}")


def main():
    faults = fault_controls.wanted("verify:prompt-turns", [
        (label, ROOT / "odin" / name, old) for label, name, old, *_ in MUTANTS
    ])
    if len(sys.argv) != 2:
        raise SystemExit("usage: prompt_turns_check.py SCRATCH_DIRECTORY")
    out = Path(tempfile.mkdtemp(prefix="pt.", dir=Path(sys.argv[1]).resolve(strict=True)))
    traces_dir = out / "traces"
    traces_dir.mkdir()
    run(out, "quint-test", ["quint", "test", MODEL, "--match", "_run$", "--backend", "rust",
                            f"--seed={SEED}", "--out-itf", f"{traces_dir}/{{test}}.itf.json"])
    traces = sorted(traces_dir.glob("*.itf.json"))
    names = {p.name[: -len("_run.itf.json")] for p in traces}
    if names != RUNS:
        raise ValueError(f"directed traces {sorted(names)}")
    for mode in check_modes.select(("none", "speed")):
        exe = build(out, "replay-" + mode, PKG / "prompt_turns_replay", mode)
        replay(out, "replayed-" + mode, exe, traces)

    mirror = out / "mirror"
    shutil.copytree(ROOT / "odin", mirror / "odin", ignore=shutil.ignore_patterns("*_test.odin", ".raven", "*.log"))
    os.symlink(ROOT / "vendor", mirror / "vendor")
    staged = mirror / "odin"
    for label, name, old, new, witness in MUTANTS if faults else ():
        source = staged / name
        original = source.read_text()
        if original.count(old) != 1:
            raise ValueError(f"mutation site is not unique for {label}")
        source.write_text(original.replace(old, new))
        exe = build(out, "mutant-" + label, staged / "runhost" / "prompt_turns_replay", "none")
        output = run(out, "mutant-" + label + "-replay", [exe, traces_dir / f"{witness}_run.itf.json"], code=1)
        if "STATE_MISMATCH" not in output:
            raise ValueError(f"mutant {label} was not rejected by a state mismatch")
        source.write_text(original)
    exe = build(out, "restored", staged / "runhost" / "prompt_turns_replay", "none")
    replay(out, "restored-replay", exe, traces)
    print(f"prompt turns replay and {len(MUTANTS) if faults else 0} mutants passed, scratch {out}")


if __name__ == "__main__":
    main()
