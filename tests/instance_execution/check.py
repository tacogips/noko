#!/usr/bin/env python3
"""Gate for local instance execution and command history.

Run through `.raven/raven builds run -- python -B tests/instance_execution/check.py`
so RAVEN_RUN_DIR names private scratch. TMPDIR must be a private run directory.
Stages: package boundaries, Lean, native tests with exact names and counts,
Quint witnesses and simulation, ITF replay through the production decision, a
compiled mutant and a journey over the real debug and speed executables. The
journey uses literal local plans only, with no provider or external service.
"""
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
from noko_simulation import run_dir, simulation_dir  # noqa: E402
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
sys.path.append(str(ROOT / "tests"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

faults = fault_controls.wanted("verify:workflow-instances", fault_controls.defines(
        "IE_MUTANT", ("session",), "odin/instanceexecution/replay"))
import mutant_tests  # noqa: E402
import native_tests  # noqa: E402

if not os.environ.get("RAVEN_RUN_DIR") or not os.environ.get("TMPDIR"):
    sys.exit("run through .raven/raven builds run with a private TMPDIR")
os.chdir(ROOT)
RUN = run_dir(ROOT) / "instance-execution-check"
RUN.mkdir()
TRACES = RUN / "traces"
TRACES.mkdir()
DEPS = ".agents/skills/odin-package-design/scripts/deps.py"
PACKAGE = "odin/instanceexecution"
FAILURES = []
COUNTER = [0]

NAMED = ["reload", "duplicate", "denial", "stale_completion", "wrong_session", "cancel_race", "settlement", "reopen",
         "patched_selection"]
DECISION_TESTS = ["execution_first_selection_must_match_birth", "execution_one_reservation_per_key",
                  "execution_denials_have_no_effect", "execution_cancel_is_bound_to_its_session",
                  "execution_completion_wins_and_settled_is_final", "execution_start_and_abandon_recheck",
                  "execution_selection_stores_the_applied_digests"]
HOST_TESTS = ["instance_execution_runs_the_saved_selection", "instance_execution_cancels_the_active_run_only",
              "instance_execution_isolates_edits_and_recreation", "instance_execution_rejects_unsupported_input",
              "instance_execution_refuses_unsafe_and_foreign_targets",
              "instance_execution_upgrades_only_on_write_and_keeps_crud",
              "instance_executions_skip_a_reservation_without_a_journal"]
MARKER = "SYNTHETIC-EXECUTION-MARKER"
# The minimized wrong-session witness, replayed even when the model changes.
RETAINED = ROOT / "tests/instance_execution/traces/wrong_session.itf.json"
# The applied digests differ from the authored file.
PATCHED = ROOT / "tests/instance_agents/traces/patched_selection.itf.json"


def run(label, cmd, expect=(0,), timeout=1800):
    """Run to exit, keep the complete log and report its path and status."""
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
    text = out.decode("utf-8", "replace")
    if not ok:
        print(text[-6000:], flush=True)
        FAILURES.append(f"{label}: exit {code}, log {log}")
    return ok, text


def require(cond, what):
    if not cond:
        FAILURES.append(what)
        print(f"FAIL {what}", flush=True)
    return cond


def snapshot(base):
    """Every entry below base with its mode and bytes."""
    seen = {}
    for path in sorted(base.rglob("*")):
        info = path.lstat()
        data = path.read_bytes() if path.is_file() and not path.is_symlink() else b""
        seen[str(path.relative_to(base))] = (info.st_mode, data)
    return seen


def plan(node):
    return json.dumps({"format": "noko-local-v1", "id": "report", "entryStepId": "s", "nodes": [node],
                       "steps": [{"id": "s", "nodeId": "n"}], "transitions": []})


FIRST = plan({"id": "n", "kind": "literal", "text": MARKER})
SECOND = plan({"id": "n", "kind": "fail"})


def journey(binary, profile, scope, identity):
    base = Path(tempfile.mkdtemp(prefix="journey.", dir=os.environ["TMPDIR"])).resolve()
    store, home = base / "store", base / "home"
    store.mkdir(mode=0o700)
    home.mkdir(mode=0o700)
    definition = base / "plan.json"
    env = {"PATH": "/usr/bin:/bin", "HOME": str(home), "TMPDIR": str(base), "TMP": str(base), "TEMP": str(base)}

    def write(text):
        definition.write_text(text)
        definition.chmod(0o600)

    def cli(verb, *rest):
        argv = [str(binary), "instance", verb, "--store", str(store), "--profile", profile, "--scope", scope,
                "--identity", identity, *rest]
        p = subprocess.run(argv, capture_output=True, env=env, cwd=base, timeout=60)
        out, err = p.stdout.decode(), p.stderr.decode()
        require(MARKER not in out + err and str(base) not in out + err, f"{verb} printed private data")
        return p.returncode, out, err

    def answer(verb, rest, status=0):
        code, out, err = cli(verb, *rest)
        if not require(code == status and err == "", f"{binary.name} {verb} {rest}: exit {code} {err!r}"):
            return {}
        return json.loads(out)

    def refuse(verb, rest, reason):
        before = snapshot(base)
        code, out, err = cli(verb, *rest)
        require(code == 1 and out == "" and err == f"noko: instance: {reason}\n",
                f"{binary.name} {verb} {rest}: want {reason}, got {code} {err!r}")
        require(snapshot(base) == before, f"{verb} {rest}: a refusal changed the store")

    def reads(rest=()):
        before = snapshot(base)
        first = answer("executions", list(rest))
        require(answer("executions", list(rest)) == first, "two reads differ")
        require(snapshot(base) == before, "a history read changed the store")
        return first

    write(FIRST)
    answer("create", ["--workflow", "report", "--definition", str(definition), "--display-name", "Nightly",
                      "--if-revision", "0"])
    require(reads() == [], "a new instance has history")
    select = ["--if-revision", "1", "--definition", str(definition)]
    start = ["--if-revision", "1", "--wait"]
    refuse("run", start, "Unselected")
    write(SECOND)
    refuse("reload", select, "SelectionMismatch")
    write(FIRST)
    require(answer("reload", select).get("reloaded") is True, "reload did not confirm")
    write(SECOND)
    first = answer("run", start)
    require(first.get("status") == "completed", f"the saved selection did not run {first}")
    answer("reload", select)
    second = answer("run", start, status=1)
    third = answer("run", ["--if-revision", "1"], status=1)
    require(second.get("status") == "failed" and second.get("planInstance") != first.get("planInstance"),
            f"the second version did not run {second}")
    ids = [first.get("sessionId"), second.get("sessionId"), third.get("sessionId")]
    require(len(set(ids)) == 3, f"sessions repeat {ids}")
    newest = reads(["--limit", "2"])
    require([row["sessionId"] for row in newest] == [ids[2], ids[1]], f"newest two {newest}")
    everything = reads()
    require([(row["sessionId"], row["status"], row["exitCode"]) for row in everything] ==
            [(ids[2], "failed", 1), (ids[1], "failed", 1), (ids[0], "completed", 0)], f"history {everything}")
    refuse("cancel", ["--if-revision", "1", "--session", ids[0]], "Settled")
    refuse("cancel", ["--if-revision", "2", "--session", ids[0]], "Stale")
    refuse("cancel", ["--if-revision", "1", "--session", "999"], "NotFound")
    refuse("run", ["--if-revision", "0"], "Stale")
    write(plan({"id": "n", "kind": "agent"}))
    refuse("reload", select, "InvalidDefinition")
    for verb, rest in (("run", ["--if-revision", "1", "--server", "x"]), ("executions", ["--limit", "101"]),
                       ("cancel", ["--if-revision", "1", "--session", "01"]),
                       ("reload", [*select, "--token-file", "x"])):
        before = snapshot(base)
        code, out, err = cli(verb, *rest)
        require(code == 2 and out == "" and err.startswith("usage: noko instance"), f"{verb} {rest}: {code} {err!r}")
        require(snapshot(base) == before, f"{verb} {rest}: invalid syntax touched the store")
    require(answer("show", []).get("revision") == "1", "execution changed the instance revision")
    # A settled row without its saved run fails closed.
    receipt = next(store.glob(f"run-{ids[0]}/h-*/receipt"))
    receipt.write_bytes(receipt.read_bytes()[:-1])
    refuse("executions", [], "Corrupt")


run("deps-decision", ["python", "-B", DEPS, PACKAGE, "--forbid", "odin/instances", "--forbid", "odin/runhost",
                      "--forbid", "odin/cmd", "--forbid", "vendor"])
run("deps-host", ["python", "-B", DEPS, "odin/cmd/noko", "--require", PACKAGE, "--require", "odin/runhost"])

proof_path = f"{PACKAGE}/proofs/Execution.lean"
proof = (ROOT / proof_path).read_text()
require(re.search(r"\b(sorry|admit|native_decide)\b|^\s*axiom\b", proof, re.M) is None, "the proof has a hole or axiom")
run("lean", [".raven/raven", "lean", "prove", proof_path])



def checked(label, cmd):
    ok, out = run(label, cmd)
    if not ok:
        raise native_tests.Rejected(f"{label} failed")
    return out


broken = mutant_tests.selection_controls()
require(not broken, f"selection controls: {broken}")
suites = native_tests.Binaries(RUN, checked)
binaries = []
for mode in check_modes.select(("none", "speed")):
    for label, package, prefix, names, vet in (
            ("decision", PACKAGE, "instanceexecution", DECISION_TESTS, "instanceexecution"),
            ("host", "odin/cmd/noko", "main", HOST_TESTS, "main,instances,instanceexecution")):
        flags = ["-vet", f"-vet-packages:{vet}", f"-o:{mode}", "-define:ODIN_TEST_THREADS=1",
                 "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true"]
        # One binary for each package, mode and flags; the names are selected
        # when it runs and each must be recorded as run and successful.
        try:
            suites.select(f"unit-{label}-{mode}", package, flags, [f"{prefix}.{n}" for n in names])
        except native_tests.Rejected as error:
            require(False, f"unit-{label}-{mode}: {str(error).splitlines()[0]}")
    binary = RUN / f"noko-{mode}"
    ok, _ = run(f"build-noko-{mode}", ["python", "-IB", str(ROOT / "scripts/noko_artifact.py"), "build", "--", "odin", "build", "odin/cmd/noko", "-vet",
                                       "-vet-packages:main,instances,instanceexecution", f"-o:{mode}",
                                       f"-out:{binary}"])
    if ok:
        binaries.append(binary)

spec = f"{PACKAGE}/model.qnt"
run("raven-quint-check", [".raven/raven", "quint", "check", spec])
run("quint-named-runs", ["quint", "test", spec, "--match", "_run$", "--backend", "rust",
                         "--seed=12345", "--out-itf", f"{TRACES}/{{test}}.itf.json"])
run("quint-invariant", ["quint", "run", spec, "--invariant=safe", "--max-samples=1000",
                        "--max-steps=30", "--seed=12345", "--backend", "rust", "--verbosity=1"])
ok, text = run("raven-simulate", [".raven/raven", "quint", "simulate", spec, "safe", "100", "30", "12345"])
simulated = None
if ok:
    try:
        simulated = simulation_dir(ROOT, text)
    except (ValueError, OSError) as exc:
        require(False, f"simulation validation: {exc}")


def build(label, *defines):
    exe = RUN / label
    ok, _ = run(f"build-{label}", ["odin", "build", f"{PACKAGE}/replay", "-vet",
                                   "-vet-packages:main,instanceexecution",
                                   "-custom-attribute:raven_checked,raven_wrap", *check_modes.plain(), *defines, f"-out:{exe}"])
    return exe if ok else None


exe = build("replay")
if exe:
    named = [TRACES / f"{n}_run.itf.json" for n in NAMED]
    require(all(p.is_file() for p in named), "a named witness trace is missing")
    require(len(list(TRACES.glob("*_run.itf.json"))) == len(NAMED), f"the witness count is not exactly {len(NAMED)}")
    run("replay-named", [exe, *named, RETAINED, PATCHED])
    if simulated:
        files = sorted(simulated.glob("*.itf.json"))
        require(len(files) == 100, f"expected 100 simulated traces, found {len(files)}")
        run("replay-simulated", [exe, *files])
    # The control must build and then diverge at the wrong-session cancellation.
    if faults:
        mutated = build("mutant-session", "-define:IE_MUTANT=session")
        if mutated:
            for label, trace in (("mutant-session", TRACES / "wrong_session_run.itf.json"),
                                 ("mutant-session-retained", RETAINED)):
                ok, out = run(label, [mutated, trace], expect=(1,))
                require(ok and "STATE_MISMATCH" in out, f"{label} was not rejected")

if require(len(binaries) == len(check_modes.select(("none", "speed"))), "every selected build is required"):
    # Both journeys run in both settings: one build takes both, two builds one each.
    for binary, where in zip((binaries[0], binaries[-1]), (("local", "user", "nightly"), ("other", "project", "weekly"))):
        journey(binary, *where)

if FAILURES:
    print("\nFAILED:\n" + "\n".join(f"  {f}" for f in FAILURES), flush=True)
    sys.exit(1)
print(f"\ninstance execution gate ok: {COUNTER[0]} commands, logs in {RUN}", flush=True)
