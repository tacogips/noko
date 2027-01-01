"""Replay the Quint traces through clean and mutated copies of the pure core.

Usage: mutants.py WORK EVIDENCE TRACE... . WORK is private scratch. Copies are
made there, the checkout is never edited. Each targeted mutant must fail its
named directed trace with a state mismatch at a named action whose first
differing field is the named one. Its minimized trace must fail the same way,
and the clean build must pass the same traces before and after.

A full clean replay must report every transition its trace records, and at
least one. The shrinker also probes init-only prefixes, so the runner accepts
those, while an empty trace and a trace not starting at init must still fail.

A scope selection leak already differs in "sides" at the start action, before
any row exists, and replay stops there. The visible "ids" list is therefore
enforced by a separate query filter leak that leaves scope selection alone."""
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]

# name: (production text, replacement, directed run, action, first differing field)
MUTANTS = {
    "scope_leak": ("case .User:    return side == .User", "case .User:    return true",
                   "user_scope_run", "start", "sides"),
    "filter_leak": ("if !matches(id, c.request.query) {", 'if !matches(id, "") {',
                    "query_run", "builtin", "ids"),
    "skipped_error": ("return .Invalid_Store", "return .None",
                      "store_refusal_run", "store", "phase"),
    "refresh_fallback": ("return .Refresh_Unsupported", "return .None",
                         "refresh_run", "start", "phase"),
    "substring_package": ("package_name == query && matches(id, query)",
                          "matches(package_name, query) && matches(id, query)",
                          "package_substring_run", "pkg", "ids"),
    "reversed_order": ("return a < b", "return b < a", "ordered_merge_run", "declare", "ids"),
    "duplicate_emission": ("lo < len(c.rows) && c.rows[lo].id == id {",
                           "lo < 0 && c.rows[lo].id == id {", "ordered_merge_run", "declare", "ids"),
    "metadata_promotion": ("return .Builtin in sources ? .Executable : .Metadata",
                           "return sources != {} ? .Executable : .Metadata",
                           "metadata_run", "declare", "support"),
}


def tree(work, name, mutation):
    base = work / name
    for directory in ("odin/nodecatalog", "odin/nodecatalog/replay", "odin/flowplan", "odin/agentaccess", "odin/datastep",
                      "odin/statestep", "odin/cachepolicy", "odin/stdoutprojection", "odin/launchvalues",
                      "vendor/raven/quint-odin"):
        target = base / directory
        target.mkdir(parents=True)
        for source in sorted((ROOT / directory).glob("*.odin")):
            if not source.name.endswith("_test.odin"):
                shutil.copy(source, target / source.name)
    if mutation:
        original, replacement = mutation
        path = base / "odin/nodecatalog/catalog.odin"
        text = path.read_text()
        if text.count(original) != 1:
            raise SystemExit(f"mutant {name} no longer matches exactly once")
        path.write_text(text.replace(original, replacement))
    binary = base / "replay-bin"
    subprocess.run(["odin", "build", str(base / "odin/nodecatalog/replay"), check_modes.tool(), f"-out:{binary}"],
                   check=True, timeout=900)
    return binary


def replay(binary, trace, log, work):
    with log.open("w") as output:
        return subprocess.run([str(binary), str(trace)], stdout=output, stderr=subprocess.STDOUT,
                              timeout=900, env=dict(os.environ, RAVEN_RUN_DIR=str(work))).returncode


def transitions(binary, trace, log, work):
    """Replay a trace that must pass and return the transition count it reports."""
    code = replay(binary, trace, log, work)
    found = re.search(r"^nodecatalog transitions=([0-9]+)$", log.read_text(errors="replace"), re.M)
    if code != 0 or not found:
        raise SystemExit(f"clean replay diverged, exit {code}, see {log}")
    return int(found.group(1))


def full_replay(binary, trace, log, work):
    recorded = len(json.loads(trace.read_text())["states"]) - 1
    replayed = transitions(binary, trace, log, work)
    if recorded < 1 or replayed != recorded:
        raise SystemExit(f"replayed {replayed} of {recorded} transitions, see {log}")
    return replayed


def boundaries(binary, trace, evidence, work):
    """Init-only passes with no transitions; no state or no init fails by name."""
    source = json.loads(trace.read_text())
    states = source["states"]
    cases = {
        "init-only": (states[:1], None),
        "no-states": ([], (" step 0 action - kind BAD_TRACE", "  detail: missing states")),
        "no-init": (states[1:], (" step 0 action start kind ACTION_REJECTED",
                                 "  detail: implementation rejected an action the model allows")),
    }
    for name, (kept, failure) in cases.items():
        case = work / f"{name}.itf.json"
        case.write_text(json.dumps(dict(source, states=kept)))
        log = evidence / f"boundary-{name}.log"
        if failure is None:
            if transitions(binary, case, log, work) != 0:
                raise SystemExit(f"{name} replayed a transition, see {log}")
            continue
        code = replay(binary, case, log, work)
        lines = log.read_text(errors="replace").splitlines()
        head, detail = failure
        if code != 1 or not lines or not lines[0].endswith(head) or detail not in lines:
            raise SystemExit(f"{name} was not refused as expected, exit {code}, see {log}")
    log = evidence / "boundary-no-trace.log"
    with log.open("w") as output:
        code = subprocess.run([str(binary)], stdout=output, stderr=subprocess.STDOUT, timeout=900).returncode
    if code != 2 or not log.read_text(errors="replace").startswith("usage: "):
        raise SystemExit(f"a run without a trace was not refused, exit {code}, see {log}")


def mismatch(binary, trace, log, work, action, field):
    """Replay a trace that must diverge at `action` with `field` differing first.

    Returns the failing step and the first difference line."""
    code = replay(binary, trace, log, work)
    lines = log.read_text(errors="replace").splitlines()
    head = re.search(r" step ([0-9]+) action (\S+) kind (\S+)$", lines[0] if lines else "")
    fields = [line for line in lines if line.startswith("  field ")]
    if (code != 1 or not head or head.group(2, 3) != (action, "STATE_MISMATCH")
            or not fields or not fields[0].startswith(f"  field {field}: ")):
        raise SystemExit(f"expected {field} to differ first at {action}, exit {code}, see {log}")
    return head.group(1), fields[0]


def main():
    faults = fault_controls.wanted("verify:node-catalog", [
        (name, "odin/nodecatalog/catalog.odin", old) for name, (old, *_) in MUTANTS.items()
    ])
    work, evidence = Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve()
    traces = [Path(p).resolve() for p in sys.argv[3:]]
    work.mkdir()
    evidence.mkdir(exist_ok=True)
    production = (ROOT / "odin/nodecatalog/catalog.odin").read_bytes()
    clean = tree(work, "clean", None)
    total = sum(full_replay(clean, trace, evidence / f"clean-{trace.stem}.log", work)
                for trace in traces)
    directed = [trace for trace in traces if trace.name == "user_scope_run.itf.json"]
    if len(directed) != 1:
        raise SystemExit("the boundary controls need exactly one user_scope_run trace")
    boundaries(clean, directed[0], evidence, work)
    for name, (original, replacement, run, action, field) in MUTANTS.items() if faults else ():
        witnesses = [trace for trace in traces if trace.name == f"{run}.itf.json"]
        if len(witnesses) != 1:
            raise SystemExit(f"mutant {name} needs exactly one {run} trace")
        failing = witnesses[0]
        binary = tree(work, name, (original, replacement))
        found = mismatch(binary, failing, evidence / f"{name}-{failing.stem}.log", work, action, field)
        minimized = evidence / f"minimized-{name}.itf.json"
        subprocess.run([str(ROOT / ".raven" / "raven"), "quint", "shrink",
                        str(failing), str(minimized), "--runner", str(binary)], check=True, timeout=900,
                       env=dict(os.environ, RAVEN_RUNNER_BIN=str(binary), RAVEN_RUN_DIR=str(work)))
        if mismatch(binary, minimized, evidence / f"{name}-minimized.log", work, action, field) != found:
            raise SystemExit(f"minimized trace of {name} fails differently")
        if replay(clean, minimized, evidence / f"{name}-minimized-clean.log", work) != 0:
            raise SystemExit(f"minimized trace of {name} fails the clean build")
        print(f"mutant {name} rejected by {failing.name} at step {found[0]} {action}: {found[1].strip()}",
              flush=True)
    if faults:
        for trace in traces:
            full_replay(clean, trace, evidence / f"final-{trace.stem}.log", work)
    if (ROOT / "odin/nodecatalog/catalog.odin").read_bytes() != production:
        raise SystemExit("the production source changed during the mutants")
    print(f"replayed {len(traces)} traces with {total} transitions, rejected {len(MUTANTS) if faults else 0} mutants")


if __name__ == "__main__":
    main()
