#!/usr/bin/env python3
"""Gate for the typed public library calls.

Run through `.raven/raven builds run -- python -B tests/workflow_library/check.py`
so RAVEN_RUN_DIR names private scratch. Stages run in the foreground and write
complete logs. They cover import boundaries and visibility probes, the Lean proof, the
Quint model with directed and simulated traces, production decision replay in
both builds, targeted source mutants, native tests with exact counts, and both
public consumers with the real CLI in both builds. A missing tool, trace or
log fails the gate.
"""
import atexit
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
HOST = ROOT / "odin" / "runhost"
SPEC = HOST / "library.qnt"
LEAN = HOST / "proofs" / "LibraryAdmission.lean"
SEED = 12345
SIMULATED = 200
DEPS = ".agents/skills/odin-package-design/scripts/deps.py"

if not os.environ.get("RAVEN_RUN_DIR"):
    sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
os.chdir(ROOT)
RUN = Path(os.environ["RAVEN_RUN_DIR"]).resolve(strict=True) / "workflow-library"
RUN.mkdir()
FAILURES = []
COUNTER = [0]


def private_run_dir():
    """A private run directory below the AGENTS build root, removed at exit."""
    root = subprocess.run(["python3", "-B", "scripts/odin_paths.py"], check=True, stdout=subprocess.PIPE,
                          timeout=60).stdout.decode().strip()
    path = Path(tempfile.mkdtemp(prefix="run.", dir=root))
    atexit.register(shutil.rmtree, path, True)
    return path


PRIVATE = private_run_dir()
ENV = dict(os.environ, TMPDIR=str(PRIVATE), TMP=str(PRIVATE), TEMP=str(PRIVATE))


def require(cond, what):
    if not cond:
        FAILURES.append(what)
        print(f"FAIL {what}", flush=True)
    return bool(cond)


def run(label, cmd, expect=0, cwd=ROOT, extra=None):
    COUNTER[0] += 1
    log = RUN / f"{COUNTER[0]:02d}-{label}.log"
    cmd = [str(c) for c in cmd]
    try:
        p = subprocess.run(cmd, cwd=cwd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL,
                           timeout=1800, env={**ENV, **(extra or {})})
        code, out = p.returncode, p.stdout.decode("utf-8", "replace")
    except subprocess.TimeoutExpired:
        code, out = -9, "TIMEOUT\n"
    log.write_text(f"$ {' '.join(cmd)}\n{out}\n[exit {code}]\n")
    ok = code == expect
    print(f"{'ok  ' if ok else 'FAIL'} {label}: exit {code} log: {log}", flush=True)
    if not ok:
        print(out[-4000:], flush=True)
        FAILURES.append(f"{label}: exit {code}, log {log}")
    return ok, out


def boundaries():
    run("deps-host", ["python", "-B", DEPS, "odin/runhost", "--require", "odin/flowrun", "--require", "odin/runstate",
                      "--require", "odin/runstore", "--require", "odin/rerunevidence", "--forbid", "odin/cmd",
                      "--forbid", "odin/flowapi"])
    run("deps-inspect", ["python", "-B", DEPS, "tests/workflow_library/inspect", "--require", "odin/flowgraph",
                         "--require", "odin/planhost", "--forbid", "odin/runhost", "--forbid", "odin/runstore",
                         "--forbid", "odin/cmd", "--forbid", "odin/flowapi"])
    run("deps-durable", ["python", "-B", DEPS, "tests/workflow_library/durable", "--require", "odin/runhost",
                         "--forbid", "odin/cmd", "--forbid", "odin/flowapi", "--forbid", "odin/serviceapi",
                         "--forbid", "odin/workcli", "--forbid", "odin/planhost/cli"])
    run("deps-replay", ["python", "-B", DEPS, "odin/runhost/library_replay", "--require", "odin/runhost",
                        "--require", "vendor/raven/quint-odin", "--forbid", "odin/cmd", "--forbid", "odin/flowapi"])
    probe = RUN / "probe"
    head = f'package main\nimport runhost "noko:runhost"\n'
    collection = f"-collection:noko={ROOT / 'odin'}"
    public = ("library_create", "library_resume", "library_derive", "library_route", "session_read",
              "session_status", "rerun_derive", "rerun_derive_fenced")
    (probe / "good").mkdir(parents=True)
    (probe / "good" / "main.odin").write_text(
        head + "main :: proc() {\n" + "".join(f"\t_ = runhost.{n}\n" for n in public) + "}\n")
    run("probe-public", ["odin", "check", probe / "good", collection, "-vet"])
    for name in ("execute", "execute_with", "library_admit", "native_platform", "Session", "library_expected_ok"):
        folder = probe / f"bad-{name}"
        folder.mkdir()
        (folder / "main.odin").write_text(head + f"main :: proc() {{\n\t_ = runhost.{name}\n}}\n")
        ok, out = run(f"probe-private-{name}", ["odin", "check", folder, collection], expect=1)
        require(f"'{name}' is not exported" in out, f"probe {name} failed for another reason")


LEAN_FENCE = "| some e, some o => decide (e = o)"


def proof(faults):
    run("lean", [".raven/raven", "lean", "prove", LEAN])
    text = LEAN.read_text()
    for banned in ("sorry", "native_decide"):
        require(re.search(rf"\b{banned}\b", text) is None, f"LibraryAdmission.lean uses {banned}")
    require(re.search(r"^\s*axiom\b", text, re.M) is None, "LibraryAdmission.lean declares an axiom")
    log = next(RUN.glob("*-lean.log")).read_text()
    require("sorryAx" not in log, "the proof depends on sorryAx")
    # A weakened fence must not prove, and the restored copy must.
    if not faults:
        return
    anchor = LEAN_FENCE
    require(text.count(anchor) == 1, "Lean mutation anchor")
    for label, body, expect in (("lean-mutant", text.replace(anchor, "| some _, some _ => true"), 1),
                                ("lean-restored", text, 0)):
        folder = RUN / label
        folder.mkdir()
        (folder / LEAN.name).write_text(body)
        run(label, [".raven/raven", "lean", "prove", folder / LEAN.name], expect=expect,
            extra={"RAVEN_LEAN_SRC": str(folder)})


DIRECTED = ["create_run", "ids_run", "mixed_run", "invalid_grant_run", "denied_run", "status_run", "stale_run",
            "park_run", "crash_run", "ambiguous_run", "cancel_run", "derive_run", "inspect_run"]

# name, witness, production text, defective text
MUTANTS = [
    ("mixed-modes", "mixed_run", "if grant != (fr.Grant{}) {return .Invalid}", "_ = grant"),
    ("ignored-revision", "stale_run", "if fenced && seen && expected != observed {return .Refuse}",
     "if fenced && seen && expected != observed && false {return .Refuse}"),
    ("implicit-consent", "invalid_grant_run", "if !fr.grant_valid(&g) {return .Invalid}", "_ = fr.grant_valid(&g)"),
    ("writable-status", "status_run", "case .Status: return .Status", "case .Status: return .Resume"),
    ("parent-reuse", "derive_run", " && req.parent != req.child &&", " &&"),
]


def model():
    run("quint-check", [".raven/raven", "quint", "check", SPEC])
    out = RUN / "directed"
    out.mkdir()
    run("quint-runs", ["quint", "test", SPEC, "--match", "_run$", "--backend", "rust", f"--seed={SEED}",
                       "--out-itf", f"{out}/{{test}}.itf.json"])
    directed = {p.name[: -len(".itf.json")]: p for p in out.glob("*_run.itf.json")}
    require(set(directed) == set(DIRECTED), f"directed traces {sorted(directed)}")
    ok, text = run("quint-simulate", [".raven/raven", "quint", "simulate", SPEC, "safe", str(SIMULATED), "40", str(SEED)])
    found = re.search(r"^ITF directory (\S+)", text, re.M)
    random = sorted((ROOT / found.group(1)).glob("*.itf.json")) if ok and found else []
    require(len(random) == SIMULATED, f"{len(random)} simulated traces, seed {SEED}")
    print(f"witnesses: {len(directed)} directed, {len(random)} simulated, seed {SEED}", flush=True)
    return directed, random


def replay_ok(label, binary, traces):
    ok, out = run(label, [binary, *traces])
    want = f"Replayed {len(traces)} traces (library) leaks=0 bad_frees=0"
    return require(ok and want in out, f"{label}: missing {want!r}")


def build_replay(label, tree, out, mode):
    ok, _ = run(label, ["odin", "build", tree / "odin" / "runhost" / "library_replay", "-vet", f"-o:{mode}",
                        f"-out:{out}"])
    return ok


def replay(directed, random, faults):
    for mode in check_modes.select(("none", "speed")):
        exe = RUN / f"replay-{mode}"
        if build_replay(f"replay-build-{mode}", ROOT, exe, mode):
            replay_ok(f"replay-{mode}", exe, [*directed.values(), *random])
    for name, witness, old, new in MUTANTS if faults else ():
        tree = PRIVATE / f"mutant-{name}"
        shutil.copytree(ROOT / "odin", tree / "odin")
        (tree / "vendor").symlink_to(ROOT / "vendor")
        # Package test files #load ../../examples. Only the odin copy is ever written.
        (tree / "examples").symlink_to(ROOT / "examples")
        source = tree / "odin" / "runhost" / "library_decide.odin"
        text = source.read_text()
        if not require(text.count(old) == 1, f"mutant {name}: anchor"):
            continue
        source.write_text(text.replace(old, new))
        exe = RUN / f"replay-{name}"
        if witness in directed and build_replay(f"mutant-build-{name}", tree, exe, "none"):
            ok, out = run(f"mutant-rejected-{name}", [exe, directed[witness]], expect=1)
            require("STATE_MISMATCH" in out or "mismatch" in out.lower(),
                    f"mutant {name} did not diverge on its witness")
        source.write_text(text)
        restored = RUN / f"replay-restored-{name}"
        if witness in directed and build_replay(f"restored-build-{name}", tree, restored, "none"):
            replay_ok(f"restored-{name}", restored, [directed[witness]])


NATIVE = ["library_route_admits_only_guarded_requests", "library_bad_shapes_refuse_before_effects",
          "library_fence_leaves_parent_and_child_unaffected", "library_allocation_failures_release_every_block"]


def native_and_processes():
    names = ",".join(f"runhost.{n}" for n in NATIVE)
    for mode in check_modes.select(("none", "speed")):
        fixture = RUN / f"native-fixture-{mode}"
        (fixture / ".raven").mkdir(parents=True)
        ok, out = run(f"native-{mode}", ["odin", "test", HOST, "-vet", f"-o:{mode}",
                                         "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
                                         "-define:ODIN_TEST_THREADS=1", f"-define:ODIN_TEST_NAMES={names}",
                                         f"-out:{RUN}/native-{mode}"], cwd=fixture)
        require(re.search(rf"Finished {len(NATIVE)} tests", out) is not None, f"native-{mode}: exact test count")
        driver = "-define:RUNHOST_DRIVER=true"
        targets = [("inspect", "tests/workflow_library/inspect", []), ("durable", "tests/workflow_library/durable", []),
                   ("durable-driver", "tests/workflow_library/durable", [driver]), ("noko", "odin/cmd/noko", []),
                   ("noko-driver", "odin/cmd/noko", [driver])]
        built = []
        for name, package, flags in targets:
            exe = RUN / f"{name}-{mode}"
            ok, _ = run(f"build-{name}-{mode}", ["odin", "build", package, "-vet", f"-o:{mode}", *flags,
                                                 f"-out:{exe}"])
            if ok:
                built.append(exe)
        if require(len(built) == len(targets), f"{mode}: every binary builds"):
            run(f"process-{mode}", ["python", "-B", "tests/workflow_library/process.py", *built])


faults = fault_controls.wanted("verify:workflow-library", [
    ("Lean fence", LEAN, LEAN_FENCE),
    *((name, "odin/runhost/library_decide.odin", old) for name, _, old, _ in MUTANTS),
])
boundaries()
proof(faults)
replay(*model(), faults)
native_and_processes()
if FAILURES:
    print("\nFAILED:", *FAILURES, sep="\n  ")
    print(f"logs: {RUN}")
    sys.exit(1)
print(f"workflow library gate ok, logs: {RUN}")
