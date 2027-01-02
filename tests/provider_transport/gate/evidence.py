"""Evidence validators of the provider transport gate.

Each validator returns a list of problems and is exercised by the gate against
a damaged copy as a negative control.
"""

import copy
import re
import subprocess

from common import PT
import sys
from pathlib import Path
sys.path.append(str(Path(__file__).resolve().parents[3] / "scripts"))
import check_modes  # noqa: E402

SEEDS = (12345, 5162887)
TRACES = 120
STEPS = 40
WITNESSES = 44
# Every trace starts with its initial state, and a witness takes a transition.
CORPUS = WITNESSES + len(SEEDS) * TRACES
MIN_STEPS = CORPUS + WITNESSES
PARTS = ("baseline", "adapter_control", "restored")
REQUIRED_WITNESSES = ("early_seal_family_failedTest", "stalled_dial_write_reentryTest", "successTest")
REPLAY_CONTROL_NAMES = (
    "mixed-set-accepted", "peer-ignored", "trust-result-ignored", "expiry-after-equality",
    "metadata-refreshes-deadline", "write-guard-skips-fault", "second-close-closes-again",
    "release-keeps-owner-handle", "repeated-dial-admitted", "revocation-before-expiry",
)
MODES = check_modes.select(("none", "speed"))

# Install names the macOS linker may reference. Anything else is a new dependency.
SYSTEM_PREFIXES = ("/usr/lib/", "/System/Library/")
REQUIRED_FRAMEWORKS = ("Security.framework", "CoreFoundation.framework")
# Symbol and text fragments that only a trace build carries.
TRACE_MARKERS = (b"providertransport.trace_", b"PROVIDER_TRANSPORT_TRACE", b"trace_adapter")


def replay_defaults(source):
    """The replay must keep its full defaults, both seeds, 120 traces, 40 steps, every selected mode."""
    bad = []
    if re.search(r"^DEFAULT_SEEDS\s*=\s*\(%d,\s*%d\)" % SEEDS, source, re.M) is None:
        bad.append("replay.py default seeds changed")
    if re.search(r"^DEFAULT_TRACES\s*=\s*%d\b" % TRACES, source, re.M) is None:
        bad.append("replay.py default trace count changed")
    if re.search(r"^DEFAULT_STEPS\s*=\s*%d\b" % STEPS, source, re.M) is None:
        bad.append("replay.py default step count changed")
    if re.search(r'default="both"', source) is None:
        bad.append("replay.py default mode is not both")
    for name in REPLAY_CONTROL_NAMES:
        if f'"{name}"' not in source:
            bad.append(f"replay.py lost mutant {name}")
    return bad


def replay_report(report, *, faults=True):
    bad = []
    if report.get("survivors"):
        bad.append(f"survivors {report['survivors']}")
    names = report.get("witnesses") or []
    if len(names) != WITNESSES:
        bad.append(f"{len(names)} witnesses, expected {WITNESSES}")
    for name in REQUIRED_WITNESSES:
        if name not in names:
            bad.append(f"witness {name} missing")
    if len(set(names)) != len(names):
        bad.append("duplicate witness")
    modes = report.get("modes") or {}
    if tuple(sorted(modes)) != tuple(sorted(MODES)):
        bad.append(f"modes {sorted(modes)}")
    parts = PARTS if faults else ("baseline",)
    totals = set()  # every part replays the one corpus
    for mode in MODES:
        entry = modes.get(mode) or {}
        if not faults:
            unexpected = set(entry) - {"baseline"}
            if unexpected:
                bad.append(f"{mode} unexpected replay parts {sorted(unexpected)}")
        for part in parts:
            s = entry.get(part)
            if not s:
                bad.append(f"{mode} {part} missing")
                continue
            if s.get("unexplained") != 0 or s.get("traces") != CORPUS:
                bad.append(f"{mode} {part} traces {s.get('traces')} unexplained {s.get('unexplained')}")
            steps, rows = s.get("steps"), s.get("rows")
            totals.add(steps)
            if not isinstance(steps, int) or steps < MIN_STEPS:
                bad.append(f"{mode} {part} steps below {MIN_STEPS}: {steps}")
            if rows != steps:
                bad.append(f"{mode} {part} rows {rows} of {steps} steps")
            if s.get("failing") != []:
                bad.append(f"{mode} {part} failing {s.get('failing')}")
        mutants = entry.get("mutants") or {}
        for name in REPLAY_CONTROL_NAMES if faults else ():
            status = (mutants.get(name) or {}).get("status")
            if status != "DETECTED":
                bad.append(f"{mode} mutant {name} is {status}")
    if len(totals) > 1:
        bad.append(f"step totals differ {sorted(map(str, totals))}")
    return bad


def damaged_reports(report, *, faults=True):
    """Copies that replay_report must reject, with the text it must name.

    Only a complete passing report can be damaged. Anything else raises
    ValueError, and no missing entry is ever filled in.
    """
    if not isinstance(report, dict):
        raise ValueError("replay report is not a mapping")
    problems = replay_report(report, faults=faults)
    if problems:
        raise ValueError("incomplete or failing replay report: " + "; ".join(problems))
    out = []
    if faults:
        survived = copy.deepcopy(report)
        survived["modes"]["none"]["mutants"][REPLAY_CONTROL_NAMES[0]]["status"] = "SURVIVED"
        out.append((survived, f"mutant {REPLAY_CONTROL_NAMES[0]}"))
    short = copy.deepcopy(report)
    del short["modes"][check_modes.last()]
    out.append((short, "modes"))
    cut = copy.deepcopy(report)
    cut["modes"][check_modes.last()]["baseline"]["traces"] -= 1
    out.append((cut, "baseline traces"))
    if faults:
        uncontrolled = copy.deepcopy(report)
        del uncontrolled["modes"][check_modes.last()]["adapter_control"]
        out.append((uncontrolled, "adapter_control missing"))
    unanswered = copy.deepcopy(report)
    unanswered["modes"][check_modes.last()]["baseline"]["rows"] -= 1
    out.append((unanswered, "baseline rows"))
    stub = copy.deepcopy(report)
    for entry in stub["modes"].values():
        for part in PARTS if faults else ("baseline",):
            entry[part].update(steps=1, rows=1)
    out.append((stub, "steps below"))
    twice = copy.deepcopy(report)
    spare = [i for i, n in enumerate(twice["witnesses"]) if n not in REQUIRED_WITNESSES]
    twice["witnesses"][spare[0]] = twice["witnesses"][spare[1]]
    out.append((twice, "duplicate witness"))
    agreed = copy.deepcopy(report)
    for entry in agreed["modes"].values():
        for part in PARTS if faults else ("baseline",):
            entry[part]["failing"] = ["successTest"]
    out.append((agreed, "failing"))
    return out


STANDARD_AXIOMS = {"propext", "Classical.choice", "Quot.sound"}
# The #print axioms lines at the end of Session.lean, in namespace ProviderTransport.
THEOREMS = (
    "session_safety",
    "write_transition_guards",
    "write_equality_expires",
    "attempts_spend_once",
    "frozen_run",
    "pin_stable",
    "run_released",
    "effective_end_strict",
    "write_fault_clause_redundant_on_reachable",
)
# A report is complete only when nothing but blanks follows it on its line.
AXIOM_REPORT = re.compile(r"'([^'\n]+)' (?:depends on axioms: \[([^\]]*)\]|does not depend on any axioms)"
                          r"(?=[^\S\n]*(?:\n|\Z))")


def lean_problems(text):
    """Problems of a prove log: it holds exactly one axiom report per pinned
    theorem, with no placeholder and no axiom beyond the standard ones."""
    bad = []
    if re.search(r"\b(sorry|admit)\b", text):
        bad.append("proof log mentions a placeholder")
    reports = list(AXIOM_REPORT.finditer(text))
    if len(reports) != text.count("depends on axioms") + text.count("does not depend on any axioms"):
        bad.append("malformed axiom report")
    wanted = {f"ProviderTransport.{name}" for name in THEOREMS}
    seen = set()
    for report in reports:
        name, group = report.group(1), report.group(2)
        if name not in wanted:
            bad.append(f"unexpected axiom report for {name}")
        elif name in seen:
            bad.append(f"duplicate axiom report for {name}")
        seen.add(name)
        if group is None:  # the explicit axiom free form
            continue
        axioms = [a.strip() for a in group.split(",")]
        if "" in axioms:
            bad.append(f"empty axiom entry for {name}")
        extra = {a for a in axioms if a} - STANDARD_AXIOMS
        if extra:
            bad.append("added axioms " + ",".join(sorted(extra)))
    bad += [f"no axiom report for {name}" for name in sorted(wanted - seen)]
    return bad


def linkage(otool_text):
    """Dependencies listed by `otool -L` for one binary."""
    deps = []
    for line in otool_text.splitlines()[1:]:
        m = re.match(r"\s+(\S+)", line)
        if m:
            deps.append(m.group(1))
    return deps


def linkage_problems(deps, native):
    bad = [d for d in deps if not d.startswith(SYSTEM_PREFIXES)]
    bad = [f"non system dependency {d}" for d in bad]
    if native:
        for fw in REQUIRED_FRAMEWORKS:
            if not any(d.endswith("/" + fw + "/Versions/A/" + fw[: -len(".framework")]) or fw in d for d in deps):
                bad.append(f"native binary does not link {fw}")
    return bad


def otool(path):
    out = subprocess.run(["otool", "-L", str(path)], capture_output=True, text=True, check=False)
    if out.returncode != 0:
        return None
    return linkage(out.stdout)


def has_trace(path):
    data = path.read_bytes()
    return [m.decode() for m in TRACE_MARKERS if m in data]


def source_hooks(root):
    """Every test hook must default off and sit behind a compile time guard."""
    pkg = root / "odin" / "providertransport"
    bad = []
    reserve = (pkg / "reserve.odin").read_text()
    if re.search(r"LAUNCH_ACCEPTANCE\s*::\s*#config\(NOKO_LAUNCH_ACCEPTANCE,\s*false\)", reserve) is None:
        bad.append("launch acceptance does not default to false")
    adapter = (pkg / "trace_adapter.odin").read_text()
    if re.search(r"TRACE_ENABLED\s*::\s*#config\(PROVIDER_TRANSPORT_TRACE,\s*false\)", adapter) is None:
        bad.append("trace adapter does not default to false")
    status = (pkg / "status.odin").read_text()
    if re.search(r"^ADAPTER_READY\s*::\s*NATIVE_SUPPORTED\b", status, re.M) is None:
        bad.append("ADAPTER_READY is not tied to native support")
    policy = (root / "odin" / "httpturns" / "policy.odin").read_text()
    if re.search(r"^PUBLIC_TRANSPORT_READY\s*::\s*false\b", policy, re.M) is None:
        bad.append("PUBLIC_TRANSPORT_READY is not false")
    for f in sorted(pkg.glob("*.odin")):
        if f.name.endswith("_test.odin"):
            continue
        text = f.read_text()
        for m in re.finditer(r"\bODIN_TEST\b", text):
            line = text[: m.start()].count("\n") + 1
            if f.name != "launch_darwin.odin":
                bad.append(f"{f.name}:{line} uses ODIN_TEST outside the launcher")
    return bad


def loopback_files():
    return [PT / "loopback_tls" / n for n in ("selfcheck.py", "check.py")]
