#!/usr/bin/env python3
"""Gate for `noko workflow checkout|create` (`mise run verify:workflow-copy`).

Run through `.raven/raven builds run -- python -B odin/workflowcopy/check.py`
so RAVEN_RUN_DIR names private scratch. Every stage is a foreground command run
to exit. Its command line, exit status and complete log path are printed.
Standard library only. No network, account or desktop.
"""
import contextlib
import io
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
import check_modes  # noqa: E402

if not os.environ.get("RAVEN_RUN_DIR"):
    sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
os.chdir(ROOT)
RUN = Path(tempfile.mkdtemp(prefix="workflow-copy-", dir=run_dir(ROOT))).resolve()
SCRATCH = RUN / "scratch"
SCRATCH.mkdir(mode=0o700)
ENV = dict(os.environ, TMPDIR=str(SCRATCH), TMP=str(SCRATCH), TEMP=str(SCRATCH))
DEPS = ".agents/skills/odin-package-design/scripts/deps.py"
PKG = ROOT / "odin" / "workflowcopy"
TEST_FLAGS = ["-define:ODIN_TEST_THREADS=1", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true"]
FAILURES = []
COUNTER = [0]
# The bound on one command of this gate, and on reaping it after a kill.
PROCESS_LIMIT = 1800


def judge(code, expect, timeout, timed_out, interrupt):
    """(passed, status) of one command. No terminal status, a timeout or an interrupted
    wait never passes."""
    status = "incomplete: no terminal status" if code is None else f"exit {code}"
    if timed_out:
        status += f", timeout after {timeout} s"
    if interrupt is not None:
        status += f", interrupted by {type(interrupt).__name__}"
    ok = code is not None and not timed_out and interrupt is None and code in expect
    return ok, status


def reap(label, child, log, timeout):
    """The one owner of `child`. Returns only after a wait delivered its terminal status,
    so the caller cannot touch the shared log or start a command while the child runs.
    A wait that times out or raises kills the child once, then waits on in bounded
    steps. Gives (status, timed out, first exception a wait or the cleanup raised)."""
    code, timed_out, interrupt, killed, first = None, False, None, False, True
    while code is None:
        expired = False
        try:
            code = child.wait(timeout=timeout if first else PROCESS_LIMIT)
        except subprocess.TimeoutExpired:
            expired = True
        except BaseException as error:
            interrupt = interrupt or error
        try:
            if expired and first:
                timed_out = True
            elif expired:
                status = judge(None, (), timeout, timed_out, interrupt)[1]
                print(f"INCOMPLETE {label}: {status}; still waiting after the kill, log: {log}", flush=True)
            if code is None and not killed:
                child.kill()
                killed = True
        except BaseException as error:
            interrupt = interrupt or error
        first = False
    return code, timed_out, interrupt


def run(label, cmd, expect=(0,), timeout=PROCESS_LIMIT, popen=subprocess.Popen, failures=FAILURES):
    """Streams one command into its private log, reaps the child and records its actual
    terminal status before judging it. A timed out command never passes. An exception
    from a wait is raised again once the child is reaped and its evidence is written.
    The returned text is what the command wrote."""
    COUNTER[0] += 1
    log = RUN / f"{COUNTER[0]:02d}-{label}.log"
    cmd = [str(c) for c in cmd]
    started = time.monotonic()
    with log.open("x+b") as output:
        output.write(b"$ " + " ".join(cmd).encode() + b"\n")
        output.flush()
        begin = output.tell()
        child = popen(cmd, cwd=ROOT, env=ENV, stdout=output, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL)
        code, timed_out, interrupt = reap(label, child, log, timeout)
        output.seek(begin)
        out = output.read()
        ok, status = judge(code, expect, timeout, timed_out, interrupt)
        output.seek(0, os.SEEK_END)
        output.write(f"\n[{status}]\n".encode())
    print(f"{'ok  ' if ok else 'FAIL'} {label}: {status} in {time.monotonic() - started:.1f}s log: {log}", flush=True)
    text = out.decode("utf-8", "replace")
    if not ok:
        print(text[-6000:], flush=True)
        failures.append(f"{label}: {status}, log {log}")
    if interrupt is not None:
        raise interrupt
    return ok, text


def diverged(text, trace, step, action, kind, line):
    """True only when one driver failure names this trace, step, action and kind and
    holds this exact line. Other genuine lines may stand beside it."""
    lines = text.splitlines()
    head = f"{trace} step {step} action {action} kind {kind}"
    for at, found in enumerate(lines):
        if found != head:
            continue
        for detail in lines[at + 1:]:
            if not detail.startswith("  "):
                break
            if detail == line:
                return True
    return False


# mutant: (named trace, step, action, the field its divergence must show)
MUTANT_WITNESSES = {
    "sequence": ("stale_select", 3, "validate", "  field phase: expected done actual validated"),
    "extra": ("extra", 3, "validate", "  field phase: expected done actual validated"),
    "scope": ("user_scope", 2, "admit", "  field phase: expected done actual selected"),
    "nested": ("create_rename", 4, "stage", "  field edits: expected 1 actual 3"),
    "race": ("race", 5, "publish", "  field leaf: expected foreign actual new"),
    "rollback": ("rollback_exchange", 6, "break", "  field leaf: expected old actual new"),
}
# altered checkout_new trace: (step, action, kind, line)
ALTERED_LEAF = (6, "commit", "STATE_MISMATCH", "  field leaf: expected absent actual new")
UNKNOWN_OP = (1, "?", "DECODE", "  detail: action: Type_Mismatch: unknown op (offset 0)")


def check_witnesses():
    """Before any build: each verdict accepts its failure and nothing that resembles it."""
    rows = [(f"/t/{trace}.itf.json", step, action, "STATE_MISMATCH", line)
            for trace, step, action, line in MUTANT_WITNESSES.values()]
    rows += [("/t/m-leaf.json", *ALTERED_LEAF), ("/t/m-op.json", *UNKNOWN_OP)]
    for trace, step, action, kind, line in rows:
        head = f"{trace} step {step} action {action} kind {kind}"
        genuine = f"{head}\n  detail: differs\n{line}\n  replay: r {trace}\n"
        require(diverged(genuine, trace, step, action, kind, line), f"witness {trace}: the genuine failure was refused")
        for what, text in (
                ("a path only", f"{trace}: mismatch DECODE {line.strip()}\n"),
                ("another row", genuine.replace(f" step {step} ", f" step {step + 1} ")),
                ("another action", genuine.replace(f" action {action} ", " action idle ")),
                ("another kind", genuine.replace(f" kind {kind}", " kind PARSE")),
                ("another value", genuine.replace(line, line + "x")),
                ("another field", genuine.replace(line, "  field reason: expected none actual failed")),
                ("a line of another failure", f"{head}\nother\n{line}\n")):
            require(not diverged(text, trace, step, action, kind, line), f"witness {trace}: {what} was accepted")


class ScriptedChild:
    """A `run` child for check_evidence. It writes `said`, then answers each wait with
    the next of `waits`: None times out and an exception is raised. Before a terminal
    status it notes the log and the gate output so far, then writes `late`."""

    def __init__(self, said, waits, late):
        self.said, self.waits, self.late = said, list(waits), late
        self.kills, self.limits = 0, []
        self.log_before, self.printed_before = None, ""

    def __call__(self, cmd, stdout, **options):
        self.output = stdout
        stdout.write(self.said)
        stdout.flush()
        return self

    def wait(self, timeout):
        self.limits.append(timeout)
        status = self.waits.pop(0)
        if status is None:
            raise subprocess.TimeoutExpired("scripted", timeout)
        if isinstance(status, BaseException):
            raise status
        self.log_before = Path(self.output.name).read_bytes()
        self.printed_before = sys.stdout.getvalue()
        self.output.write(self.late)
        self.output.flush()
        return status

    def kill(self):
        self.kills += 1


def check_evidence():
    """Before any build: a command is reaped before its log is finished, keeps all it
    wrote and its real status, and is rejected after a timeout or an interrupted wait."""
    marker = "/t/x step 1 action admit kind STATE_MISMATCH\n  field leaf: expected a actual b\n"
    said = marker + "late\n"
    stop = KeyboardInterrupt()
    for name, waits, passes, status, kills, reports in (
            ("late", (None, -15), False, "exit -15, timeout after 1800 s", 1, 0),
            ("lost", (None, None, 1), False, "exit 1, timeout after 1800 s", 1, 1),
            ("interrupted", (stop, None, 1), False, "exit 1, interrupted by KeyboardInterrupt", 1, 1),
            ("real", (1,), True, "exit 1", 0, 0)):
        child, failures = ScriptedChild(marker.encode(), waits, b"late\n"), []
        printed, result, raised = io.StringIO(), None, None
        with contextlib.redirect_stdout(printed):
            try:
                result = run(f"evidence-{name}", ["scripted", name], expect=(1,), popen=child, failures=failures)
            except KeyboardInterrupt as error:
                raised = error
        print(printed.getvalue(), end="", flush=True)
        path = RUN / f"{COUNTER[0]:02d}-evidence-{name}.log"
        if name == "interrupted":
            require(raised is stop and result is None, f"evidence {name}: raised {raised!r}, result {result!r}")
        else:
            require(raised is None and result == (passes, said), f"evidence {name}: raised {raised!r}, result {result!r}")
        require(child.kills == kills and not child.waits and len(child.limits) == len(waits)
                and all(limit >= 1800 for limit in child.limits),
                f"evidence {name}: {child.kills} kills, waits {child.limits}, left {child.waits}")
        require(child.log_before == f"$ scripted {name}\n{marker}".encode(),
                f"evidence {name}: the log before the terminal status was {child.log_before!r}")
        waiting = [line for line in child.printed_before.splitlines() if line.startswith("INCOMPLETE ")]
        require(len(waiting) == reports and all("no terminal status" in line and line.endswith(f"log: {path}")
                                                for line in waiting), f"evidence {name}: reports {waiting}")
        log = path.read_text()
        require(log == f"$ scripted {name}\n{said}\n[{status}]\n", f"evidence {name}: log {log!r}")
        require(failures == ([] if passes else [f"evidence-{name}: {status}, log {path}"]),
                f"evidence {name}: failures {failures}")
    require(judge(None, (1,), 1800, True, None) == (False, "incomplete: no terminal status, timeout after 1800 s"),
            "a timed out command without a status was judged otherwise")
    require(judge(None, (None,), 1800, False, None) == (False, "incomplete: no terminal status"),
            "a command without a status was judged otherwise")


def require(cond, what):
    if not cond:
        FAILURES.append(what)
        print(f"FAIL {what}", flush=True)
    return cond


def deps(label, entry, require_dirs=(), forbid_dirs=()):
    cmd = ["python", "-B", DEPS, entry]
    for d in require_dirs:
        cmd += ["--require", d]
    for d in forbid_dirs:
        cmd += ["--forbid", d]
    run(label, cmd)


# 0. The gate's own judgments.
check_evidence()
check_witnesses()
# Both Python entry points refuse to run without assertions, before any setup.
for name, script in (("consumer", "tests/workflow_copy/consumer_check.py"), ("cli", "tests/workflow_copy/check.py")):
    ok, out = run(f"optimized-{name}", ["python", "-O", "-B", script, f"{RUN}/inert"], expect=(1,))
    require(ok and out == f"{script}: assertions are disabled, run without -O\n", f"{name} ran without assertions: {out!r}")

# 1. Package boundaries, import scan and hardcoded fixture values.
deps("deps-policy", "odin/workflowcopy", forbid_dirs=(
    "odin/workflowcopy/local", "odin/catalog", "odin/cmd", "odin/planhost", "odin/flowplan", "vendor/hako", "vendor/miko"))
deps("deps-local", "odin/workflowcopy/local", require_dirs=("odin/workflowcopy",),
     forbid_dirs=("odin/catalog", "odin/cmd", "odin/planhost", "vendor/hako", "vendor/miko"))
deps("deps-host", "odin/cmd/noko", require_dirs=("odin/catalog", "odin/workflowcopy", "odin/workflowcopy/local"))
deps("deps-consumer", "tests/workflow_copy/consumer", require_dirs=("odin/workflowcopy/local",),
     forbid_dirs=("odin/catalog", "odin/cmd"))
deps("deps-replay", "odin/workflowcopy/replay", require_dirs=("odin/workflowcopy", "vendor/raven/quint-odin"),
     forbid_dirs=("odin/workflowcopy/local", "odin/catalog", "odin/cmd"))
IMPORT = re.compile(r'^\s*import\s+(?:\w+\s+)?"([^"]+)"', re.M)
policy = [p for p in PKG.glob("*.odin") if not p.name.endswith("_test.odin")]
require(len(policy) == 2, f"unexpected policy sources {policy}")
for source in policy:
    for imp in IMPORT.findall(source.read_text()):
        require(imp == "core:mem", f"{source.name} imports {imp}")
production = [*policy, *(PKG / "local").glob("*.odin"), *(ROOT / "odin/cmd/noko").glob("workflow_copy*.odin")]
require(sorted(p.name for p in production) == ["identity.odin", "policy.odin", "publish_darwin.odin", "tree_darwin.odin",
                                              "workflow_copy_args.odin", "workflow_copy_darwin.odin"],
        f"unexpected production sources {production}")
for source in production:
    text = source.read_text()
    for fixture in ("newname", "checked-out", "alias-a", "wfc-", "NOKO_TEST", "/Users/", "/Volumes/"):
        require(fixture not in text, f"{source.name} holds the fixture value {fixture}")

# 2. Private helpers stay inaccessible.
ok, out = run("private-probe", ["odin", "build", "tests/workflow_copy/probe_private", *check_modes.plain(), "-vet", "-max-error-count:20",
                                f"-out:{RUN}/probe-private"], expect=(1,))
for name in ("walk", "retire", "restore", "remove_empty", "write_file", "Job"):
    require(f"'{name}' is not exported" in out, f"the private probe did not refuse {name}")

# 3. Lean, with an axiom audit.
ok, out = run("lean", [".raven/raven", "lean", "prove", "odin/workflowcopy/proofs/WorkflowCopy.lean"])
proof = (PKG / "proofs" / "WorkflowCopy.lean").read_text()
for banned in ("sorry ", "admit", "native_decide", "\naxiom "):
    require(banned not in proof.split("namespace WorkflowCopy", 1)[1], f"the proof uses {banned.strip()}")

# 4. Native tests with an exact count in both modes, and the vetted publisher.
run("vet-local", ["odin", "check", "odin/workflowcopy/local", "-vet", "-no-entry-point"])
for mode in check_modes.select(("none", "speed")):
    ok, out = run(f"unit-{mode}", ["odin", "test", "odin/workflowcopy", "-vet", f"-o:{mode}", *TEST_FLAGS,
                                   f"-out:{RUN}/unit-{mode}"])
    require("Finished 7 tests" in out, f"unit-{mode} did not finish exactly 7 tests")

# 5. Model, witnesses, invariant, production replay and mutants.
spec = "odin/workflowcopy/workflowcopy.qnt"
traces = RUN / "traces"
traces.mkdir()
NAMED = ["checkout_new", "create_rename", "create_same_name", "replace_current", "replace_prior", "exists", "foreign",
         "extra", "user_scope", "unbound", "stale_select", "stale_publish", "race", "edited_target",
         "rollback_exchange", "rollback_withdraw", "blocked_restore", "interrupt"]
run("raven-quint-check", [".raven/raven", "quint", "check", spec])
run("quint-named-runs", ["quint", "test", spec, "--match", "_run$", "--backend", "rust", "--seed=12345",
                         "--out-itf", f"{traces}/{{test}}.itf.json"])
run("quint-invariant", ["quint", "run", spec, "--invariant=safe", "--max-samples=1000", "--max-steps=20",
                        "--seed=12345", "--backend", "rust", "--verbosity=1"])
ok, text = run("raven-simulate", [".raven/raven", "quint", "simulate", spec, "safe", "100", "20", "12345"])
simulated = None
if ok:
    try:
        simulated = simulation_dir(ROOT, text)
    except (ValueError, OSError) as exc:
        require(False, f"simulation validation: {exc}")

replay = RUN / "replay"
built, _ = run("replay-build", ["odin", "build", "odin/workflowcopy/replay", *check_modes.plain(), "-vet", "-vet-packages:main,workflowcopy",
                                f"-out:{replay}"])
named = [traces / f"{n}_run.itf.json" for n in NAMED]
if built and require(all(p.is_file() for p in named), "a named trace is missing"):
    run("replay-named", [replay, *named])
    if simulated:
        files = sorted(simulated.glob("*.itf.json"))
        require(len(files) == 100, f"expected 100 simulated traces, found {len(files)}")
        if files:
            run("replay-simulated", [replay, *files])

    def altered(src, name, edit):
        data = json.loads((traces / src).read_text())
        edit(data["states"])
        path = RUN / name
        path.write_text(json.dumps(data))
        return path

    bad = altered("checkout_new_run.itf.json", "m-leaf.json", lambda s: s[-1]["s"].__setitem__("leaf", "absent"))
    ok, out = run("reject-leaf", [replay, bad], expect=(1,))
    require(ok and diverged(out, bad, *ALTERED_LEAF), "an altered leaf was not reported at its commit")
    bad = altered("checkout_new_run.itf.json", "m-op.json", lambda s: s[1]["inp"].__setitem__("op", "unknown"))
    ok, out = run("reject-op", [replay, bad], expect=(1,))
    require(ok and diverged(out, bad, *UNKNOWN_OP), "an unknown operation was not a decode fault")

    for mutant, (trace, step, action, line) in MUTANT_WITNESSES.items():
        exe = RUN / f"replay-mutant-{mutant}"
        mb, _ = run(f"mutant-build-{mutant}", ["odin", "build", "odin/workflowcopy/replay", *check_modes.plain(),
                                               f"-define:WFC_MUTANT={mutant}", f"-out:{exe}"])
        if mb:
            witness = traces / f"{trace}_run.itf.json"
            ok, out = run(f"mutant-diverges-{mutant}", [exe, witness], expect=(1,))
            require(ok and diverged(out, witness, step, action, "STATE_MISMATCH", line),
                    f"the {mutant} mutant did not diverge at step {step} {action}")
    run("replay-restored", [replay, *named])

# 6. Publisher faults, races and interruption through an independent consumer,
#    then the real CLI, both without any probe in the shipped sources.
binaries = []
for mode in check_modes.select(("none", "speed")):
    consumer = RUN / f"consumer-{mode}"
    # The fault table exists only in this consumer. The CLI builds below never define it.
    ok, _ = run(f"consumer-build-{mode}", ["odin", "build", "tests/workflow_copy/consumer", "-vet",
                                           "-vet-packages:main", "-define:WFC_FAULTS=true", f"-o:{mode}",
                                           f"-out:{consumer}"])
    if ok:
        run(f"consumer-{mode}", ["python", "-B", "tests/workflow_copy/consumer_check.py", consumer])
    noko = RUN / f"noko-{mode}"
    ok, _ = run(f"noko-build-{mode}", ["odin", "build", "odin/cmd/noko", "-vet",
                                       "-vet-packages:main,workflowcopy,cliargs", f"-o:{mode}", f"-out:{noko}"])
    if ok:
        binaries.append(noko)
if require(len(binaries) == len(check_modes.select(("none", "speed"))), "every selected build is required"):
    run("cli", ["python", "-B", "tests/workflow_copy/check.py", *binaries])

if FAILURES:
    print("\nFAILED:", *FAILURES, sep="\n  ")
    sys.exit(1)
print(f"workflow copy gate ok, logs in {RUN}")
