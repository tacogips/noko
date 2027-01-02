#!/usr/bin/env python3
"""Gate for odin/workdetail, the pure profile, page and guard decisions of
`noko work serve --profile show|lanes`.

Run through `.raven/raven builds run -- python -B odin/workdetail/check.py` so
RAVEN_RUN_DIR names private scratch. Every stage is a foreground command run to
exit. Its command line, exit status and complete log path are printed. Stages:
package boundary and import scan, the Lean proof with two negative controls,
checked and speed unit tests with an exact count, and the independent external
consumer built and run, the Quint typecheck, named witnesses of the pure decision and of the one-read
session, the invariant, simulation, ITF replay through the production decisions
and the runtimesession wrapper comparing every observable at each step, and trace
negative controls, then the isolated production mutants (profile, scope, guard,
reread and end) each built with -define:WD_MUTANT and required to exit 1 with a
divergence on its named witness, and a final pristine replay of every witness.
Standard library only, no network, no desktop.
"""
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parents[2]
PKG = ROOT / "odin" / "workdetail"
sys.path.insert(0, str(ROOT / "scripts"))
from noko_simulation import run_dir, simulation_dir  # noqa: E402
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

if not os.environ.get("RAVEN_RUN_DIR"):
    sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
os.chdir(ROOT)
RUN = run_dir(ROOT) / "workdetail-check"
RUN.mkdir()
ATTR = "-custom-attribute:raven_checked,raven_wrap"
DEPS = ".agents/skills/odin-package-design/scripts/deps.py"
UNIT_TESTS = 4
FAILURES = []
COUNTER = [0]
# Each isolated mutant with the witness that must expose it and the field it must diverge on.
MUTANTS = {"profile": ("other_profile_root", "granted"), "scope": ("invalid_scope", "granted"),
           "guard": ("stale_guard", "served"), "reread": ("repeated_dispatch", "reads"),
           "end": ("exact_end", "truncated")}


faults = fault_controls.wanted("verify:graphql-work-detail", [
    *((f"Lean {name}", PKG / "proofs/Detail.lean", "end WorkDetail\n")
      for name in ('Guard', 'End')),
    *fault_controls.defines("WD_MUTANT", MUTANTS, PKG / "replay"),
])

def run(label, cmd, expect=(0,), timeout=1800):
    COUNTER[0] += 1
    log = RUN / f"{COUNTER[0]:02d}-{label}.log"
    cmd = [str(c) for c in cmd]
    started = time.monotonic()
    try:
        p = subprocess.run(cmd, cwd=ROOT, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL,
                           timeout=timeout)
        code, out = p.returncode, p.stdout
    except subprocess.TimeoutExpired as e:
        code, out = -9, (e.stdout or b"") + b"\nTIMEOUT\n"
    log.write_bytes(b"$ " + " ".join(cmd).encode() + b"\n" + out + f"\n[exit {code}]\n".encode())
    ok = code in expect
    print(f"{'ok  ' if ok else 'FAIL'} {label}: exit {code} in {time.monotonic() - started:.1f}s log: {log}", flush=True)
    if not ok:
        FAILURES.append(f"{label}: exit {code}, log {log}")
    return ok, out.decode("utf-8", "replace")


def require(cond, what):
    if not cond:
        FAILURES.append(what)
        print(f"FAIL {what}", flush=True)
    return cond


# 1. Boundary. Only this package may import workgraph and only for its grant.
run("deps", ["python", "-B", DEPS, "odin/workdetail", "--require", "odin/workgraph", "--forbid", "odin/cmd",
             "--forbid", "odin/workcli", "--forbid", "odin/workboard", "--forbid", "odin/workview",
             "--forbid", "odin/workplan", "--forbid", "odin/operator", "--forbid", "odin/runhost",
             "--forbid", "odin/flowapi", "--forbid", "odin/runtimesession", "--forbid", "vendor"])
IMPORT = re.compile(r'^\s*import\s+(?:\w+\s+)?"([^"]+)"', re.M)
for source in sorted(PKG.glob("*.odin")):
    for imp in IMPORT.findall(source.read_text()):
        allowed = {"../workgraph"} | ({"core:testing"} if source.name.endswith("_test.odin") else set())
        require(imp in allowed, f"{source.name} imports {imp}")
for source in sorted((ROOT / "odin" / "workgraph").rglob("*.odin")):
    for imp in IMPORT.findall(source.read_text()):
        require("workdetail" not in imp, f"workgraph imports workdetail in {source.name}")
proof = (PKG / "proofs/Detail.lean").read_text()
require(re.search(r"\b(sorry|axiom|admit)\b", proof) is None, "the proof uses sorry, axiom or admit")

# 2. Lean, with two negative controls that must fail for the intended theorem.
run("lean", [".raven/raven", "lean", "prove", "odin/workdetail/proofs/Detail.lean"])
if faults:
    controls = RUN / "lean-controls"
    controls.mkdir()
    base = proof.replace("end WorkDetail\n", "")
    (controls / "Guard.lean").write_text(
        base + "theorem control_guard (v cur o k : Nat) (r : List Nat) (h : v ≠ cur) :\n"
        "    serveNoGuard true cur o k r = none := by\n  simp [serveNoGuard]\nend WorkDetail\n")
    (controls / "End.lean").write_text(
        base + "theorem control_end : truncBad 0 6 6 = false := by decide\nend WorkDetail\n")
    for name, theorem in (("Guard", "control_guard"), ("End", "control_end")):
        ok, out = run(f"lean-control-{name.lower()}", [".raven/raven", "lean", "prove", controls / f"{name}.lean"],
                      expect=(1, 2))
        text = (controls / f"{name}.lean").read_text()
        line = text[:text.index(f"theorem {theorem}")].count("\n") + 1
        hit = theorem in out or any(int(n) >= line for n in re.findall(rf"{name}\.lean:(\d+)", out))
        require(ok and hit, f"the {name} control did not fail on {theorem}")

# 3. Native tests in both optimization modes with an exact count.
for mode in check_modes.select(("none", "speed")):
    ok, out = run(f"unit-{mode}", ["odin", "test", "odin/workdetail", "-vet", f"-o:{mode}", ATTR,
                                   "-define:ODIN_TEST_THREADS=1", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
                                   f"-out:{RUN}/unit-{mode}"])
    require(ok and re.search(rf"Finished {UNIT_TESTS} tests", out) is not None,
            f"unit-{mode} did not run exactly {UNIT_TESTS} tests")

# 4. The independent external consumer of the public decisions.
for mode in check_modes.select(("none", "speed")):
    exe = RUN / f"consumer-{mode}"
    built, _ = run(f"consumer-build-{mode}", ["odin", "build", "odin/workdetail/consumer", "-vet", f"-o:{mode}",
                                                f"-out:{exe}"])
    if built:
        ok, out = run(f"consumer-run-{mode}", [exe])
        require(ok and "workdetail consumer ok" in out, f"the consumer did not report success in {mode}")

# 5. Model: typecheck, witnesses, invariant and simulation, then production replay.
NAMED = ["first_page", "exact_end", "empty", "continuation", "past_end", "continuation_without_guard",
         "stale_guard", "first_page_stale_guard", "other_profile_root", "invalid_scope", "oversized_limit",
         "zero_limit", "negative_offset",
         "show_read", "lanes_read", "empty_read", "final_page_read", "missing_guard_read", "stale_guard_read",
         "first_page_stale_guard_read", "foreign_row", "foreign_topic", "other_profile_root_read",
         "invalid_scope_read", "bad_page_read", "unadmitted_read", "repeated_dispatch", "disconnect", "timeout",
         "close_while_borrowed"]
spec = "odin/workdetail/workdetail.qnt"
traces = RUN / "traces"
traces.mkdir()
run("quint-version", ["quint", "--version"])
run("raven-quint-check", [".raven/raven", "quint", "check", spec])
run("quint-named-runs", ["quint", "test", spec, "--match", "_run$", "--backend", "rust", "--seed=12345",
                         "--out-itf", f"{traces}/{{test}}.itf.json"])
run("quint-invariant", ["quint", "run", spec, "--invariant=safe", "--max-samples=1000", "--max-steps=30",
                        "--seed=12345", "--backend", "rust", "--verbosity=1"])
ok, text = run("raven-simulate", [".raven/raven", "quint", "simulate", spec, "safe", "100", "30", "12345"])
simulated = None
if ok:
    try:
        simulated = simulation_dir(ROOT, text)
    except (ValueError, OSError) as exc:
        require(False, f"simulation validation: {exc}")
# The replay drives the production session wrapper, so runtimesession and its flowapi closure are required.
run("replay-deps", ["python", "-B", DEPS, "odin/workdetail/replay", "--require", "odin/workdetail",
                    "--require", "odin/runtimesession", "--require", "vendor/raven/quint-odin",
                    "--forbid", "odin/cmd", "--forbid", "odin/workcli", "--forbid", "odin/operator",
                    "--forbid", "odin/runhost"])
exe = RUN / "replay"
built, _ = run("build-replay", ["odin", "build", "odin/workdetail/replay", *check_modes.plain(), "-vet", "-vet-packages:main,workdetail,runtimesession",
                                ATTR, f"-out:{exe}"])
if built:
    named = [traces / f"{n}_run.itf.json" for n in NAMED]
    require(all(p.is_file() for p in named), "a named witness trace is missing")
    require(len(list(traces.glob("*_run.itf.json"))) == len(NAMED), f"the witness count is not exactly {len(NAMED)}")
    run("replay-named", [exe, *named])
    if simulated:
        files = sorted(simulated.glob("*.itf.json"))
        require(len(files) == 100, f"expected 100 simulated traces, found {len(files)}")
        run("replay-simulated", [exe, *files])

    def mutate(src, name, edit):
        if not (traces / src).is_file():
            require(False, f"mutation source {src} is missing")
            return RUN / name
        data = json.loads((traces / src).read_text())
        edit(data["states"])
        path = RUN / name
        path.write_text(json.dumps(data))
        return path

    def reject(path, *needles):
        COUNTER[0] += 1
        p = subprocess.run([str(exe), str(path)], capture_output=True, text=True, timeout=60)
        out = p.stdout + p.stderr
        (RUN / f"{COUNTER[0]:02d}-reject-{Path(path).name}.log").write_text(out)
        good = p.returncode == 1 and all(n in out for n in needles) and "SYNTHETIC-DETAIL-MARKER" not in out
        print(f"{'ok  ' if good else 'FAIL'} negative control {Path(path).name}: exit {p.returncode}", flush=True)
        if not good:
            FAILURES.append(f"negative control {Path(path).name} was not rejected as expected")

    big = lambda n: {"#bigint": str(n)}
    decide = lambda s: [st for st in s if st["op"] == "decide"]
    # Each altered expectation is a production behaviour the replay must refuse.
    reject(mutate("first_page_run.itf.json", "m-shown.json",
                  lambda s: [st.__setitem__("shown", big(7)) for st in decide(s)]), "STATE_MISMATCH", "shown")
    reject(mutate("first_page_run.itf.json", "m-truncated.json",
                  lambda s: [st.__setitem__("truncated", False) for st in decide(s)]), "STATE_MISMATCH", "truncated")
    reject(mutate("stale_guard_run.itf.json", "m-served.json",
                  lambda s: [st.__setitem__("served", True) for st in decide(s)]), "STATE_MISMATCH", "served")
    reject(mutate("other_profile_root_run.itf.json", "m-granted.json",
                  lambda s: [st.__setitem__("granted", True) for st in decide(s)]), "STATE_MISMATCH", "granted")
    reject(mutate("oversized_limit_run.itf.json", "m-limit-granted.json",
                  lambda s: [st.__setitem__("granted", True) for st in decide(s)]), "STATE_MISMATCH", "granted")
    reject(mutate("continuation_without_guard_run.itf.json", "m-guardless.json",
                  lambda s: [st.__setitem__("granted", True) for st in decide(s)]), "STATE_MISMATCH", "granted")
    reject(mutate("exact_end_run.itf.json", "m-end.json",
                  lambda s: [st.__setitem__("truncated", True) for st in decide(s)]), "STATE_MISMATCH", "truncated")
    reject(mutate("first_page_run.itf.json", "m-op.json", lambda s: s[1].__setitem__("op", "SYNTHETIC-DETAIL-MARKER")),
           "DECODE")
    reject(mutate("first_page_run.itf.json", "m-total.json",
                  lambda s: [st.__setitem__("inTotal", big(10 ** 9)) for st in decide(s)]), "DECODE")
    # The session observables are refused too: reads, version, settlement, re-read, releases and phase.
    at = lambda name: (lambda s: [st for st in s if st["op"] == name])
    reject(mutate("show_read_run.itf.json", "m-reads.json",
                  lambda s: [st.__setitem__("reads", big(2)) for st in at("read")(s)]), "STATE_MISMATCH", "reads")
    reject(mutate("show_read_run.itf.json", "m-version.json",
                  lambda s: [st.__setitem__("version", big(0)) for st in at("settle")(s)]), "STATE_MISMATCH", "version")
    reject(mutate("show_read_run.itf.json", "m-read-state.json",
                  lambda s: [st.__setitem__("readState", "Unavailable") for st in at("settle")(s)]),
           "STATE_MISMATCH", "readState")
    reject(mutate("stale_guard_read_run.itf.json", "m-stale-served.json",
                  lambda s: [st.__setitem__("served", True) for st in at("settle")(s)]), "STATE_MISMATCH", "served")
    reject(mutate("repeated_dispatch_run.itf.json", "m-reread.json",
                  lambda s: [st.__setitem__("accepted", True) for st in at("read")(s)[1:2]]),
           "STATE_MISMATCH", "accepted")
    reject(mutate("timeout_run.itf.json", "m-timeout.json",
                  lambda s: [st.__setitem__("releaseEvents", big(1)) for st in at("hardExit")(s)]),
           "STATE_MISMATCH", "releaseEvents")
    reject(mutate("close_while_borrowed_run.itf.json", "m-borrowed-close.json",
                  lambda s: [st.__setitem__("phase", "Closed") for st in at("release")(s)[:1]]),
           "STATE_MISMATCH", "phase")
    reject(mutate("show_read_run.itf.json", "m-phase.json",
                  lambda s: s[1].__setitem__("phase", "SYNTHETIC-DETAIL-MARKER")), "DECODE")
    run("replay-restored", [exe, traces / "first_page_run.itf.json"])

    # Isolated production mutants. Each is its own build and must diverge at the
    # named field of its named witness.
    for mutant, (witness, field) in MUTANTS.items() if faults else ():
        mexe = RUN / f"mutant-{mutant}"
        built, _ = run(f"build-mutant-{mutant}", ["odin", "build", "odin/workdetail/replay", *check_modes.plain(), "-vet",
                                                  "-vet-packages:main,workdetail,runtimesession", ATTR,
                                                  f"-define:WD_MUTANT={mutant}", f"-out:{mexe}"])
        if not built:
            continue
        COUNTER[0] += 1
        p = subprocess.run([str(mexe), str(traces / f"{witness}_run.itf.json")], capture_output=True, text=True,
                           timeout=60)
        out = p.stdout + p.stderr
        (RUN / f"{COUNTER[0]:02d}-mutant-{mutant}.log").write_text(out)
        good = p.returncode == 1 and "STATE_MISMATCH" in out and field in out
        print(f"{'ok  ' if good else 'FAIL'} mutant {mutant} diverges at {witness} on {field}: exit {p.returncode}",
              flush=True)
        if not good:
            FAILURES.append(f"mutant {mutant} was not rejected at {witness} on {field}")
    # The pristine runner replays every witness again after all mutations.
    if faults:
        run("replay-pristine", [exe, *named])

if FAILURES:
    print("\nFAILED:\n" + "\n".join(f"  {f}" for f in FAILURES), flush=True)
    sys.exit(1)
print(f"\nworkdetail gate ok: {COUNTER[0]} commands, logs in {RUN}", flush=True)
