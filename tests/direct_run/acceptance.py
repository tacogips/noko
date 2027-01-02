"""Real `noko run` and `noko workflow-call` acceptance on one executable.

Usage: python3 -B tests/direct_run/acceptance.py SCRATCH DEBUG_BINARY SPEED_BINARY

SCRATCH is a private directory the caller owns and removes. Catalog workflows
enter through the real catalog CLI. The only agent is the offline fixture.
The fixture and the ownership of an interrupted run are checked first, without
a binary under test.
"""
import contextlib
import json
import os
import shlex
import signal
import sqlite3
import subprocess
import sys
import tempfile
import time
import uuid
from contextlib import ExitStack
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
sys.path.insert(0, str(ROOT / "odin" / "catalog"))
from fixture_fds import fd_env, fixture_fds  # noqa: E402
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
sys.path.append(str(ROOT / "tests" / "command_steps"))
from children import reap  # noqa: E402
sys.path.insert(0, str(ROOT / "tests"))
from package_store.cli import Host, package  # noqa: E402
from call_inputs.cases import verify as verify_call_inputs  # noqa: E402

FAILING_APPEND = str(ROOT / "tests" / "command_steps" / "failing_append.py")
REQUEST_KEY = "%032x"
# A name no provider has: the checks only compare it.
MODEL = "fixture-model-direct"
# Seconds a started fixture has to end once its driver is gone.
EXIT_SECONDS = 5


def complete_starts(record):
    """Every complete record of the ledger below `record`. A line that is still
    being written is none."""
    ledger = record / "ledger"
    if not ledger.exists():
        return []
    return [json.loads(line) for line in ledger.read_bytes().split(b"\n")[:-1] if line]


def pids_of(starts):
    return [s["pid"] for s in starts if type(s.get("pid")) is int and s["pid"] > 1]


def running(pid):
    """Whether a process answers to `pid`. It may be another one by now, so this
    is an observation and no authority to signal it."""
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    return True


def lingering(pids, seconds):
    """Those of `pids` that still answer after `seconds`. Signals nothing."""
    left, end = list(pids), time.monotonic() + seconds
    while True:
        left = [pid for pid in left if running(pid)]
        if not left or time.monotonic() >= end:
            return tuple(left)
        time.sleep(0.02)


def cleanup_failed(problem, passed):
    """A failed cleanup fails a case that passed and replaces no other failure."""
    if passed:
        raise AssertionError(problem)
    print("FAIL " + problem, flush=True)


class Cleanup:
    """What one launch left behind. The caller owns it, so it is there after an
    exception. What was never observed is a failure."""

    def __init__(self):
        self.reaped = self.closed = False
        self.starts, self.error = [], None
        # Fixtures of this launch alive after the grace period and before any
        # fallback, and those still alive after it. None is not observed.
        self.survivors = self.remaining = None

    def problem(self):
        if self.survivors is None or self.remaining is None:
            return "no exit evidence: %r" % (self.error,)
        if not self.reaped or not self.closed:
            return "driver reaped %r, pipes closed %r" % (self.reaped, self.closed)
        if self.survivors:
            return "fixtures outlived the driver %r, after the stop %r" % (self.survivors, self.remaining)
        return None


class Launches:
    """The owner of a record directory, as driven() uses it. `record` is that
    directory and spawn(argv) starts one driver."""

    exit_seconds = EXIT_SECONDS

    def starts(self):
        return complete_starts(self.record)

    def new_launch(self):
        """A name the fixtures of the next launch read when they start."""
        token = uuid.uuid4().hex
        (self.record / "launch").write_text(token)
        return token

    def stop_launch(self, token):
        """Asks the holding fixtures of that launch alone to end."""
        (self.record / ("stop-" + token)).write_text("")

    def ready(self, child):
        pass


def retire(fx, child, before, token, seconds, result):
    """Bounded cleanup of one launch. Only the driver is signalled, through its
    handle. Only the records this launch added are looked at."""
    try:
        if child is None:
            result.reaped = result.closed = True
        else:
            result.reaped = reap(child, grace=seconds)
            result.closed = all(p is None or p.closed for p in (child.stdin, child.stdout, child.stderr))
        result.starts = fx.starts()[before:]
        pids = pids_of(result.starts)
        if len(pids) != len(result.starts):
            result.error = "a start names no process %r" % result.starts
            return
        result.survivors = lingering(pids, fx.exit_seconds)
        if result.survivors:
            fx.stop_launch(token)
        # The stopped fixtures get the whole grace, whatever a control waits above.
        result.remaining = lingering(result.survivors, EXIT_SECONDS)
    except Exception as error:
        result.error = error


def driven(fx, argv, body, seconds, result=None, *, spawn=None):
    """body(child, starts before) over a driver that is owned from its start."""
    result = Cleanup() if result is None else result
    before = len(fx.starts())
    token = fx.new_launch()
    child, passed = None, False
    try:
        child = fx.spawn(argv) if spawn is None else spawn(argv)
        fx.ready(child)
        value = body(child, before)
        passed = True
    finally:
        retire(fx, child, before, token, seconds, result)
        problem = result.problem()
        if problem:
            cleanup_failed(problem, passed)
    return value


def completed(fx, argv, seconds, result=None, *, spawn=None):
    """A launch that ends by itself."""
    def body(child, _):
        out, err = child.communicate(timeout=seconds)
        return subprocess.CompletedProcess(child.args, child.returncode, out, err)

    return driven(fx, argv, body, seconds, result, spawn=spawn)


def one_start(starts):
    assert len(starts) == 1 and len(pids_of(starts)) == 1, ("not exactly one fixture start", starts)


def literal(node, text):
    return {"id": node, "kind": "literal", "text": text}


def step(ident, node, **extra):
    return {"id": ident, "nodeId": node, **extra}


def local(source, destination):
    return {"fromStepId": source, "target": {"kind": "local", "toStepId": destination}}


def workflow(ident, nodes, steps, transitions, **extra):
    document = {"format": "noko-plan-1", "id": ident, "entryStepId": "a", "nodes": nodes,
                "steps": steps, "transitions": transitions, **extra}
    return json.dumps(document, separators=(",", ":")).encode()


ASK = {"id": "ask", "kind": "agent"}
ASK_STEP = step("q", "ask", input={"kind": "prefix", "value": "ASK:"})
CALLER = workflow("caller", [literal("n", "SENTINEL-CALLER")], [step("a", "n")], [])
PLAIN = workflow("plain", [literal("n", "SENTINEL-PLAIN")], [step("a", "n")], [])
TWO = workflow("two", [literal("seed", "SENTINEL-FIRST"), literal("end", "SENTINEL-LAST")],
               [step("a", "seed"), step("b", "end")], [local("a", "b")])
BOUND = workflow("bound", [literal("n", {"param": "p"}), ASK], [step("a", "n"), ASK_STEP], [local("a", "q")],
                 parameters=[{"name": "p", "type": "text"}])
AGENT = workflow("agent", [literal("seed", "SENTINEL-ENTRY"), ASK], [step("a", "seed"), ASK_STEP],
                 [local("a", "q")])


class Fixture(Launches):
    def __init__(self, binary, job, stack):
        self.binary, self.job, self.requests, self.run_id = binary, job, 0, 0
        self.record = job / "record"
        job.chmod(0o700)
        for name in ("config", "store", "project", "cwd", "home", "tmp", "receipts", "durable", "record", "work",
                     "agent-home"):
            (job / name).mkdir(mode=0o700)
            (job / name).chmod(0o700)
        self.fds = stack.enter_context(fixture_fds(job))
        self.env = {"PATH": "/usr/bin:/bin", "HOME": str(job / "home"), "XDG_CONFIG_HOME": str(job / "home" / ".config"),
                    "TMPDIR": str(job / "tmp"), "TMP": str(job / "tmp"), "TEMP": str(job / "tmp")}
        fd_env(self.env, self.fds)
        # No model name is built in: the grant takes the user's configured default.
        for part in ("home/.noko", "home/.noko/nokoapp"):
            (job / part).mkdir(mode=0o700)
            (job / part).chmod(0o700)
        models = job / "home" / ".noko" / "nokoapp" / "models.conf"
        models.write_text(f"format=noko-models-1\nrevision=1\nroute=claude-code\nuser={MODEL}\n")
        models.chmod(0o600)
        self.claude = job / "claude"
        command = [sys.executable, "-IB", str(HERE / "fake_claude.py"), str(job / "record")]
        self.claude.write_text("#!/bin/sh\nexec " + shlex.join(command) + ' "$@"\n')
        self.claude.chmod(0o700)
        self.heads = {}

    def process(self, argv, result=None):
        return completed(self, argv, 60, result)

    def spawn(self, argv, *, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE):
        return subprocess.Popen([self.binary, *argv], cwd=self.job / "cwd", env=self.env, pass_fds=self.fds,
                                stdin=stdin, stdout=stdout, stderr=subprocess.PIPE)

    def catalog(self, *args):
        done = self.process(["workflow", "catalog", *args])
        assert done.returncode == 0, (args, done.returncode, done.stderr)
        return done.stdout

    def write(self, directory, name, data):
        path = self.job / directory / name
        path.write_bytes(data)
        path.chmod(0o600)
        return name

    def publish(self, name, source, *inputs):
        self.write("project", name + ".json", source)
        self.requests += 1
        out = self.catalog("import", name, name + ".json", *inputs, "--request", REQUEST_KEY % self.requests,
                           "--reason", "direct")
        self.heads[name] = json.loads(out)["snapshots"][0]

    def next_run(self):
        self.run_id += 1
        return str(self.run_id)

    def grant(self, model=False):
        tokens = ["--authorize-launch", "--claude", str(self.claude), "--workdir", str(self.job / "work"),
                  "--home", str(self.job / "agent-home")]
        return tokens + (["--model", MODEL] if model else [])

    def durable(self, run=None):
        return ["--store", str(self.job / "durable"), "--run-id", run or self.next_run()]

    def bound(self, *extra, run=None, expected=None):
        return ["run", "bound", *self.durable(run), "--catalog-snapshot", expected or self.heads["bound"], *extra]

    def call(self, target, *extra, caller="caller", run=None, timeout="20000", caller_expected=None,
             target_expected=None):
        return ["workflow-call", caller, target,
                "--caller-expected", caller_expected or self.heads[caller],
                "--target-expected", target_expected or self.heads[target],
                "--store", str(self.job / "receipts"), "--run-id", run or self.next_run(),
                "--timeout-ms", timeout, "--max-steps", "8", *extra]

    def rows(self):
        database = self.job / "receipts" / "callstep-v1.sqlite"
        if not database.exists():
            return []
        with sqlite3.connect(database.as_uri() + "?mode=ro", uri=True) as db:
            return db.execute("SELECT run_id, phase, status, issues, output FROM receipts ORDER BY run_id").fetchall()

    def effects(self):
        stores = sorted(str(p.relative_to(self.job)) for name in ("durable", "receipts")
                        for p in (self.job / name).rglob("*"))
        return (stores, self.rows(), len(self.starts()), {n: self.catalog("versions", n) for n in self.heads})

    def refused(self, argv, code=2):
        before = self.effects()
        done = self.process(argv)
        assert done.returncode == code and done.stdout == b"", (argv, done.returncode, done.stdout, done.stderr)
        assert done.stderr.startswith(("noko: " + argv[0]).encode()), (argv, done.stderr)
        assert b"SENTINEL" not in done.stderr and str(self.job).encode() not in done.stderr, done.stderr
        assert self.effects() == before, ("refusal had an effect", argv)


def help_and_dispatch(fx):
    for command in ("run", "workflow-call"):
        done = fx.process([command, "--help"])
        assert done.returncode == 0 and done.stdout.startswith(("usage: noko " + command + " ").encode()), done
        assert b"--supervisor-mode" not in done.stdout
        fx.refused([command])


def unsupported_and_conflicts(fx):
    fx.write("cwd", "plain.json", PLAIN)
    flags = (["--mock-scenario", "m"], ["--resume-step-exec", "x"], ["--continue-session", "x"],
             ["--prompt-variant", "v"], ["--save-conversation"], ["--supervisor-mode"], ["--endpoint", "u"], ["--session-store", "d"],
             ["--stall-timeout-ms", "1"], ["--output", "jsonl"])
    for extra in flags:
        fx.refused(["run", "plain.json", *extra])
        fx.refused(["run", "plain.json", *fx.durable(), *extra])
        fx.refused(fx.call("plain", *extra))
    for extra in (["--timeout-ms", "1", "--deadline-ms", "1"], ["--mock-scenario", "m", "--resume-step-exec", "x"],
                  ["--timeout-ms", "0"], ["--max-steps", "257"], ["--variables", "{}"], ["--var", "a=b"],
                  ["--authorize-launch"]):
        fx.refused(["run", "plain.json", *extra])
    fx.refused(fx.call("plain", "--message-json", "1", "--message-file", "absent"))


def standalone_and_durable(fx):
    fx.write("cwd", "plain.json", PLAIN)
    for extra in ([], ["--timeout-ms", "20000"], ["--max-steps", "4"]):
        done = fx.process(["run", "plain.json", *extra])
        assert (done.returncode, done.stdout) == (0, b"SENTINEL-PLAIN\n"), done
    run = fx.next_run()
    done = fx.process(["run", "plain.json", *fx.durable(run)])
    assert done.returncode == 0 and json.loads(done.stdout)["id"] == run, done

    fx.write("cwd", "agent.json", AGENT)
    before = len(fx.starts())
    done = fx.process(["run", "agent.json", *fx.grant(model=True)])
    assert (done.returncode, done.stdout) == (0, b"answer\n"), done
    assert [s["prompt"] for s in fx.starts()[before:]] == ["ASK:SENTINEL-ENTRY"], fx.starts()

    mode = fx.job / "record" / "mode"
    mode.write_text("hold")
    before = len(fx.starts())
    done = fx.process(["run", "agent.json", "--timeout-ms", "2000", *fx.grant(model=True)])
    assert done.returncode != 0 and done.stdout == b"", done
    one_start(fx.starts()[before:])
    before = len(fx.starts())
    done = fx.process(["run", "agent.json", *fx.durable(), "--timeout-ms", "3000", *fx.grant(model=True)])
    assert done.returncode == 124, done
    one_start(fx.starts()[before:])
    interrupted(fx, ["run", "agent.json", *fx.durable(), *fx.grant(model=True)])
    mode.unlink()


def interrupted(fx, argv, seconds=30, result=None):
    """SIGINT once this launch has recorded its one fixture."""
    def body(child, before):
        deadline = time.monotonic() + seconds
        while True:
            current = fx.starts()[before:]
            if current or child.poll() is not None or time.monotonic() >= deadline:
                break
            time.sleep(0.02)
        one_start(current)
        child.send_signal(signal.SIGINT)
        out, err = child.communicate(timeout=seconds)
        assert fx.starts()[before:] == current, ("the launch started again", fx.starts()[before:])
        return child.returncode, out, err

    code, out, err = driven(fx, argv, body, seconds, result)
    assert code == 130, (argv, code, out, err)
    return out, err


def catalog_variables(fx):
    fx.write("project", "wrong.json", b'{"p":"file"}')
    fx.write("project", "right.json", b'{"p":"alpha"}')
    # A readable file outside the project, so only the path escape refuses it.
    fx.write("project", "../outside", b'{"p":"alpha"}')
    for extra in (["--variables", '{"p":"alpha"}'], ["--variables", "@right.json"],
                  ["--variables-file", "right.json"], ["--var", "p=alpha"],
                  ["--variables", '{"p":"inline"}', "--variables-file", "right.json"],
                  ["--variables", '{"p":"inline"}', "--variables-file", "wrong.json", "--var", "p=alpha"]):
        before = len(fx.starts())
        done = fx.process(fx.bound(*extra, *fx.grant(model=True)))
        assert done.returncode == 0, (extra, done)
        assert [s["prompt"] for s in fx.starts()[before:]] == ["ASK:alpha"], (extra, fx.starts())
    for bad in (["--variables", "{"], ["--variables", "[]"], ["--variables", '{"p":1}'],
                ["--variables", '{"p":"a","p":"b"}'], ["--variables", "@absent"],
                ["--variables-file", "../outside"], ["--var", "p=1"], ["--var", "p"]):
        fx.refused(fx.bound(*bad, *fx.grant(model=True)))
    fx.refused(["run", "plain", *fx.durable(), "--catalog-snapshot", fx.heads["bound"]])
    absent = fx.heads["bound"].replace("/bound/", "/absent/")
    before = len(fx.starts())
    done = fx.process(["run", "absent", *fx.durable(), "--catalog-snapshot", absent, *fx.grant(model=True)])
    assert done.returncode != 0 and len(fx.starts()) == before, done
    stale = fx.heads["bound"] + "9"
    before = len(fx.starts())
    done = fx.process(fx.bound("--var", "p=alpha", *fx.grant(model=True), expected=stale))
    assert done.returncode != 0 and len(fx.starts()) == before, done
    done = fx.process(fx.bound("--var", "p=beta", *fx.grant(model=True)))
    assert done.returncode != 0 and len(fx.starts()) == before, done


def reported(fx, argv, code, status, output):
    run = argv[argv.index("--run-id") + 1]
    done = fx.process(argv)
    want = json.dumps({"output": output, "sessionId": run, "status": status}, separators=(",", ":")).encode() + b"\n"
    assert (done.returncode, done.stdout) == (code, want), (argv, done.returncode, done.stdout, done.stderr)
    row = [r for r in fx.rows() if r[0] == int(run)]
    assert len(row) == 1 and row[0][1] == 3, row


def call_refuses_bad_inputs(fx):
    for bad in (["--variables", "@absent"], ["--variables", "@../outside"], ["--variables", "[]"],
                ["--variables", '{"p":1}'], ["--variables", '{"p":"a","p":"b"}'], ["--message-json", "{"],
                ["--message-json", "@absent"], ["--message-file", "absent"], ["--message-file", "../outside"]):
        fx.refused(fx.call("plain", *bad))


def call_binds_variables(fx):
    for extra in (["--variables", '{"p":"alpha"}'], ["--variables", "@right.json"]):
        before = len(fx.starts())
        reported(fx, fx.call("bound", *extra, *fx.grant()), 0, "completed", "answer")
        assert [s["prompt"] for s in fx.starts()[before:]] == ["ASK:alpha"], (extra, fx.starts())
    fx.refused(fx.call("bound", "--variables", '{"p":"beta"}', *fx.grant()))
    fx.refused(fx.call("bound", "--variables", '{"p":"alpha","message":"hi"}', *fx.grant()))


def calls(fx):
    head = fx.heads["plain"]
    # A missing or stale caller leaves the receipt store untouched.
    absent = fx.heads["caller"].replace("/caller/", "/absent/")
    fx.refused(fx.call("plain", caller="absent", caller_expected=absent))
    fx.refused(fx.call("plain", caller_expected=fx.heads["caller"] + "9"))
    assert not list((fx.job / "receipts").iterdir()), "a refused caller touched the receipt store"
    call_refuses_bad_inputs(fx)
    reported(fx, fx.call("plain"), 0, "completed", "SENTINEL-PLAIN")
    reported(fx, fx.call("plain", "--message-json", '"ignored"'), 0, "completed", "SENTINEL-PLAIN")
    fx.write("project", "message.json", b'"ignored"')
    reported(fx, fx.call("plain", "--message-file", "message.json"), 0, "completed", "SENTINEL-PLAIN")
    reported(fx, fx.call("two"), 0, "completed", "SENTINEL-LAST")
    call_binds_variables(fx)
    fx.refused(fx.call("two", "--message-json", '"hi"'))

    fx.refused(fx.call("plain", target_expected=head + "9"))
    fx.refused(fx.call("absent", target_expected=head.replace("/plain/", "/absent/")))
    other = "f" * 32 if not head.startswith("f" * 32) else "e" * 32
    fx.refused(fx.call("plain", target_expected=other + head[32:]))
    fx.refused(fx.call("caller", caller="caller"))
    fx.refused(fx.call("plain", "--variables", "{"))

    run = fx.next_run()
    reported(fx, fx.call("plain", run=run), 0, "completed", "SENTINEL-PLAIN")
    fx.refused(fx.call("plain", run=run), 1)
    fx.refused(fx.call("two", run=run), 1)

    fx.refused(fx.call("agent"), 1)
    before = len(fx.starts())
    reported(fx, fx.call("agent", *fx.grant()), 0, "completed", "answer")
    started = fx.starts()[before:]
    assert [s["prompt"] for s in started] == ["ASK:SENTINEL-ENTRY"], started
    argv = started[0]["argv"]
    assert argv[argv.index("--model") + 1] == MODEL and argv[argv.index("--effort") + 1] == "medium", argv

    mode = fx.job / "record" / "mode"
    mode.write_text("hold")
    run = fx.next_run()
    before = len(fx.starts())
    reported(fx, fx.call("agent", *fx.grant(), run=run, timeout="3000"), 124, "timed_out", None)
    one_start(fx.starts()[before:])
    # The spent run ID stays closed and a new one recovers.
    mode.unlink()
    fx.refused(fx.call("agent", *fx.grant(), run=run), 1)
    reported(fx, fx.call("agent", *fx.grant()), 0, "completed", "answer")
    mode.write_text("hold")
    run = fx.next_run()
    out, _ = interrupted(fx, fx.call("agent", *fx.grant(), run=run))
    assert json.loads(out) == {"output": None, "sessionId": run, "status": "cancelled"}, out
    mode.unlink()


def echoed(output):
    """The model of the init record and the models of the usage record."""
    events = [json.loads(line) for line in output.splitlines()]
    init = [e["model"] for e in events if e["type"] == "system"]
    usage = [list(e["modelUsage"]) for e in events if e["type"] == "result"]
    return init, usage


def require_echo(output, model):
    assert echoed(output) == ([model], [[model]]), ("the fixture echoes another model", model, echoed(output))


def rejected(check):
    try:
        check()
    except AssertionError:
        return True
    return False


PROMPT = json.dumps({"message": {"content": [{"type": "text", "text": "control"}]}}) + "\n"


def echo_controls(scratch):
    """Two selections, each read back from both records; a mismatch in either
    one is refused."""
    record = Path(tempfile.mkdtemp(prefix="echo.", dir=scratch))
    for model in ("synthetic-model-one", "synthetic-model-two"):
        done = subprocess.run([sys.executable, "-IB", str(HERE / "fake_claude.py"), str(record), "--model", model],
                              input=PROMPT.encode(), capture_output=True, timeout=60)
        assert done.returncode == 0, done
        require_echo(done.stdout, model)
        for kind, field, wrong in (("system", "model", "other"), ("result", "modelUsage", {"other": {}})):
            events = [json.loads(line) for line in done.stdout.splitlines()]
            next(e for e in events if e["type"] == kind)[field] = wrong
            changed = "\n".join(json.dumps(e) for e in events)
            assert rejected(lambda: require_echo(changed, model)), ("a mismatched echo passes", kind)


def append_controls(scratch):
    """The fixture appends one whole line and closes once. After a failed or
    short append it neither holds nor replies, and writes no rest."""
    for mode in ("zero", "short", "raise", "none"):
        record = Path(tempfile.mkdtemp(prefix="append.", dir=scratch))
        log = record / "appends"
        if mode != "none":
            (record / "mode").write_text("hold")
        child = subprocess.Popen([sys.executable, "-IB", FAILING_APPEND, mode, "ledger", str(log),
                                  str(HERE / "fake_claude.py"), str(record), "--model", "fixture-model"],
                                 stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        try:
            # Shorter than the hold, so a fixture that holds is seen.
            out, err = child.communicate(PROMPT.encode(), timeout=20)
        finally:
            reap(child)
        assert log.read_text() == "write\nclose\n", (mode, log.read_text(), err)
        ledger = (record / "ledger").read_bytes()
        if mode == "none":
            want = json.dumps({"prompt": "control", "argv": ["--model", "fixture-model"], "pid": child.pid}) + "\n"
            assert child.returncode == 0 and out and ledger == want.encode(), (mode, child.returncode, ledger, err)
            continue
        assert child.returncode not in (0, 94) and out == b"", (mode, child.returncode, out)
        assert b"\n" not in ledger and (mode == "short") == bool(ledger), (mode, ledger)


# A driver for the ownership controls. It starts `count` real fixtures and then
# holds until it is signalled, or ends with status `finish` once they have.
# "detached" puts a process between, which outlives the driver, so the fixture
# does not end with it. "foreign" records a process nobody here started.
CONTROL_DRIVER = """
import json, os, signal, subprocess, sys, time
fake, record, count, finish, how, prompt = sys.argv[1:7]
signal.signal(signal.SIGINT, lambda *_: sys.exit(130))
quiet = dict(stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
between = ("import subprocess, sys; subprocess.run([sys.executable, '-IB', sys.argv[1], sys.argv[2]], "
           "input=sys.argv[3].encode(), stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=60)")
children = []
for _ in range(int(count)):
    if how == "detached":
        subprocess.Popen([sys.executable, "-IB", "-c", between, fake, record, prompt], stdin=subprocess.DEVNULL,
                         **quiet)
        continue
    child = subprocess.Popen([sys.executable, "-IB", fake, record], stdin=subprocess.PIPE, **quiet)
    child.stdin.write(prompt.encode())
    child.stdin.close()
    children.append(child)
if how.startswith("foreign:"):
    with open(os.path.join(record, "ledger"), "a") as out:
        out.write(json.dumps({"prompt": "foreign", "argv": [], "pid": int(how[8:])}) + "\\n")
if finish:
    for child in children:
        child.wait(timeout=60)
    sys.exit(int(finish))
time.sleep(100)
"""
# A process id no system gives out here. The recorder answers for it as a live
# process of somebody else, so no real process stands in for a reused number.
SIMULATED = 1 << 30
SLEEPER = [sys.executable, "-IB", "-c", "import time; time.sleep(100)"]


@contextlib.contextmanager
def recorded_signals():
    sent, real = [], os.kill

    def kill(pid, number):
        sent.append((pid, number))
        if pid != SIMULATED:
            real(pid, number)

    os.kill = kill
    try:
        yield sent
    finally:
        os.kill = real


def refuse_wait(child):
    """Makes reap() fail for `child`. Returns the real wait for the control."""
    real = child.wait

    def never(*_, timeout=None, **__):
        raise subprocess.TimeoutExpired("control", timeout)

    child.wait = child.communicate = never
    return real


class SetupError(Exception):
    """The fixtures of a control did not record the starts it is about, so
    whatever it would do next proves nothing."""


class Control(Launches):
    """One launch of CONTROL_DRIVER. With `held` the control starts a second
    writer of the driver's output pipe and owns it itself. `count` starts are
    configured; `launched`, when given, is how many the driver really makes."""

    def __init__(self, record, owned, count=1, finish="", how="child", held=False, abort=None, broken=None,
                 exit_seconds=EXIT_SECONDS, launched=None, ready_seconds=60):
        self.record, self.owned, self.count, self.finish, self.how = record, owned, count, finish, how
        self.launched, self.ready_seconds = count if launched is None else launched, ready_seconds
        self.held, self.abort, self.broken, self.exit_seconds = held, abort, broken, exit_seconds
        self.child = self.writer = self.reader = self.end = self.real_wait = None
        self.writer_wait = None

    def spawn(self, argv):
        output = subprocess.PIPE
        if self.held:
            read, write = os.pipe()
            self.reader = self.owned.enter_context(os.fdopen(read, "rb"))
            self.end = output = self.owned.enter_context(os.fdopen(write, "wb"))
            self.writer = subprocess.Popen(SLEEPER, stdin=subprocess.DEVNULL, stdout=output,
                                           stderr=subprocess.DEVNULL)
            self.owned.callback(reap, self.writer, 30)
            if self.broken == "writer":
                self.writer_wait = refuse_wait(self.writer)
        if self.broken == "spawn":
            raise KeyError("spawn")
        self.child = subprocess.Popen(
            [sys.executable, "-IB", "-c", CONTROL_DRIVER, str(HERE / "fake_claude.py"), str(self.record),
             str(self.launched), self.finish, self.how, PROMPT],
            stdin=subprocess.DEVNULL, stdout=output, stderr=subprocess.PIPE)
        self.owned.callback(reap, self.child, 30)
        if self.held:
            self.end.close()
            self.child.stdout = self.reader
        if self.broken == "driver":
            self.real_wait = refuse_wait(self.child)
        if self.abort:
            def send(number, real=self.child.send_signal):
                # reap() kills through the same call.
                if number == signal.SIGINT:
                    raise self.abort
                real(number)
            self.child.send_signal = send
        return self.child

    def wanted(self):
        """The records this launch adds: its fixtures and the foreign line."""
        return self.count + (1 if self.how.startswith("foreign:") else 0)

    def ready(self, child):
        # Every record of this launch exists before the body looks, so what it
        # finds does not depend on the speed of the fixtures. The one record of
        # an earlier launch is already there.
        expected = 1 + self.wanted()
        deadline = time.monotonic() + self.ready_seconds
        while len(self.starts()) < expected and time.monotonic() < deadline:
            time.sleep(0.02)
        added = self.starts()[1:]
        if len(added) != self.wanted() or len(pids_of(added)) != len(added):
            raise SetupError("%d of %d starts" % (len(added), self.wanted()))
        if self.broken == "ready":
            raise KeyError("ready")


def verdict(result, raised, failure, reason, writer_reaped, wanted):
    """Why a control row fails, or None. The one judge of every row. `wanted`
    is how many starts the launch must have recorded."""
    if isinstance(raised, SetupError):
        return "setup: %s" % raised
    if len(result.starts) != wanted:
        return "%d starts, not %d" % (len(result.starts), wanted)
    if failure is None:
        if raised is not None:
            return "raised %r" % raised
    elif not isinstance(raised, failure) or reason not in str(raised):
        return "not the intended failure: %r" % raised
    if not writer_reaped:
        return "the writer was not reaped"
    return result.problem()


# name, how it is run, the Control, the failure and its text, why it is refused
FOREIGN = "foreign:%d" % SIMULATED
ROWS = [
    ("a prior record", "interrupted", {}, None, "", None),
    ("no current record", "interrupted", {"count": 0}, AssertionError, "not exactly one fixture start", None),
    ("two current records", "interrupted", {"count": 2}, AssertionError, "not exactly one fixture start", None),
    ("an abort after the start", "interrupted", {"abort": KeyError("abort")}, KeyError, "abort", None),
    ("a failed readiness wait", "interrupted", {"broken": "ready"}, KeyError, "ready", None),
    ("a held pipe", "interrupted", {"held": True}, subprocess.TimeoutExpired, "", None),
    ("a failed start after the writer", "interrupted", {"count": 0, "held": True, "broken": "spawn"}, KeyError,
     "spawn", None),
    ("a completed launch", "completed", {"finish": "0"}, None, "", None),
    ("a nonzero exit", "completed", {"finish": "7"}, None, "", None),
    ("a timeout", "completed", {"count": 0}, subprocess.TimeoutExpired, "", None),
    ("a survivor the fallback ends", "interrupted",
     {"how": "detached", "abort": KeyError("abort"), "exit_seconds": 1}, KeyError, "abort", "outlived"),
    ("a live process nobody owns", "completed", {"count": 0, "how": FOREIGN, "finish": "0", "exit_seconds": 1},
     AssertionError, "outlived", "outlived"),
    ("a driver that is not reaped", "interrupted", {"abort": KeyError("abort"), "broken": "driver"}, KeyError,
     "abort", "driver reaped False"),
    ("a writer that is not reaped", "interrupted", {"held": True, "broken": "writer"}, subprocess.TimeoutExpired,
     "", "writer was not reaped"),
    # Nothing outlives these two, and they still fail.
    ("both starts withheld", "interrupted", {"count": 2, "launched": 0, "ready_seconds": 2}, AssertionError,
     "not exactly one fixture start", "setup: 0 of 2 starts"),
    ("one of two starts withheld", "interrupted",
     {"count": 2, "launched": 1, "ready_seconds": 10, "broken": "ready"}, KeyError, "ready",
     "setup: 1 of 2 starts"),
]


def ownership_controls(scratch):
    """Each row ends in bounded time. An accepted one has its driver reaped, its
    pipes closed and no fixture left before any fallback. The earlier record of
    every row names a live process, which is never looked at or signalled."""
    empty = Cleanup()
    empty.reaped = empty.closed = True
    empty.survivors = empty.remaining = ()
    assert verdict(empty, None, None, "", True, 0) is None, "a clean launch without a start"
    assert verdict(empty, None, None, "", True, 2) == "0 starts, not 2", "missing starts pass"
    for name, mode, options, failure, reason, refused in ROWS:
        record = Path(tempfile.mkdtemp(prefix="own.", dir=scratch))
        if "finish" not in options:
            (record / "mode").write_text("hold")
        prior = json.dumps({"prompt": "prior", "argv": [], "pid": SIMULATED}) + "\n"
        # A line another writer has not finished is no record.
        cut = options.get("count", 1) == 0 and options.get("how", "child") == "child"
        (record / "ledger").write_text(prior + ('{"prompt": "cut' if cut else ""))
        result, raised, began = Cleanup(), None, time.monotonic()
        with contextlib.ExitStack() as owned, recorded_signals() as sent:
            fx = Control(record, owned, **options)
            seconds = 5 if options.get("count", 1) else 2
            try:
                if mode == "completed":
                    done = completed(fx, ["control"], 60 if options.get("finish") else 2, result)
                    assert done.returncode == int(options["finish"]), (name, done)
                else:
                    interrupted(fx, ["control"], seconds, result)
            except (AssertionError, KeyError, subprocess.TimeoutExpired, SetupError) as error:
                raised = error
            writer_reaped = True
            if fx.writer is not None:
                # It stays alive through the drain, or the timeout proves nothing.
                assert fx.writer.poll() is None, (name, "the writer ended by itself")
                writer_reaped = reap(fx.writer, grace=5)
                if fx.writer_wait:
                    fx.writer_wait(timeout=60)
                assert fx.writer.returncode is not None or not writer_reaped, (name, "writer handle")
            if fx.real_wait:
                fx.real_wait(timeout=60)
            owned_pids = {p.pid for p in (fx.child, fx.writer) if p is not None}
        assert time.monotonic() - began < 90, (name, "unbounded")
        # A launch that never started its driver recorded nothing.
        why = verdict(result, raised, failure, reason, writer_reaped, fx.wanted())
        if refused is None:
            assert why is None, (name, why)
        else:
            assert why is not None and refused in why, (name, "accepted", why)
        assert all(handle is None or handle.closed for handle in (fx.reader, fx.end)), (name, "open pipe")
        assert all(pid != SIMULATED or number == 0 for pid, number in sent), (name, "signalled", sent)
        assert all(number == 0 or pid in owned_pids for pid, number in sent), (name, "signalled", sent)
        if options.get("how") == FOREIGN:
            assert result.survivors == result.remaining == (SIMULATED,), (name, result.survivors, result.remaining)
        else:
            assert (SIMULATED, 0) not in sent, (name, "an earlier record was looked at")
            # The final state, after any fallback.
            assert result.remaining == (), (name, result.remaining)
            assert not lingering(pids_of(fx.starts()[1:]), 0), (name, "a fixture is left", fx.starts())


def package_grant_refusal(binary, job):
    host = Host(str(binary), ("package",), job)
    source = host.sources / "agent"
    package(source, "agent", json.loads(AGENT))
    host.ok("install", str(source))
    host.route = ()
    before = host.state()
    result = host.run("run", "agent")
    assert result[0] == 1 and result[1] == "" and "denied" in result[2], result
    assert host.state() == before and not (host.home / ".noko/nokoapp/runs").exists(), result


def named_state(fx):
    runs = fx.job / "home/.noko/nokoapp/runs"
    listing = fx.process(["session", "list", "--output", "json"])
    assert listing.returncode == 0, listing
    files = {p.relative_to(runs): p.read_bytes() if p.is_file() else None for p in runs.rglob("*")}
    return runs.exists(), files, listing.stdout, fx.effects()


def named_refusals(fx, cases):
    before = named_state(fx)
    for argv, diagnostic in cases:
        # With an open writer and no bytes, any attempt to read stdin to EOF stalls.
        # Socket/profile submission must be refused without opening a live endpoint.
        read_fd, write_fd = os.pipe()
        try:
            result = completed(fx, argv, 5, spawn=lambda args: fx.spawn(args, stdin=read_fd))
        finally:
            os.close(read_fd)
            os.close(write_fd)
        assert (result.returncode, result.stdout) == (2, b""), (argv, result)
        assert (result.stderr.startswith(diagnostic) if diagnostic else result.stderr == b""), (argv, result)
        assert b"SENTINEL" not in result.stderr and str(fx.job).encode() not in result.stderr, result
        assert named_state(fx) == before, ("usage refusal changed state", argv)


def named_routes(fx):
    plain = workflow("plain", [literal("n", "standalone file")], [step("a", "n")], [])
    fx.write("cwd", "plain.json", plain)
    before = named_state(fx)
    alias = ["workflow", "run"]
    direct = b"noko: run "
    legacy = b"noko: workflow run: "
    help_text = (b"usage: noko workflow run [--max-steps N] [--deadline-ms N] "
                 b"[--authorize-launch --claude PATH --workdir DIR --home DIR [--model NAME]] FILE\n")
    result = fx.process([*alias, "--help"])
    assert (result.returncode, result.stdout, result.stderr) == (0, help_text, b""), result
    result = fx.process([*alias, "plain"])
    assert result.returncode == 1 and result.stdout == b"" and result.stderr.startswith(legacy), result
    fx.write("cwd", "plain", plain)
    for argv in ([*alias, "plain"], [*alias, "--max-steps", "4", "plain"], [*alias, "./plain"],
                 [*alias, "plain.json"], ["run", "./plain"], ["run", "plain.json"]):
        result = fx.process(argv)
        assert (result.returncode, result.stdout, result.stderr) == (0, b"standalone file\n", b""), result
    assert named_state(fx) == before, "standalone used the named run store"

    store = fx.durable()
    snapshot = ["--catalog-snapshot", fx.heads["plain"]]
    cases = [(fx.call("plain", "--output", "json"), b"noko: workflow-call unsupported option: --output\n")]
    for tail in ([*store, "plain.json"], [*store, "--media-grant", "offline", "plain.json"]):
        cases.append(([*alias, *tail, "--output=json"], legacy))
    cases.append(([*alias, *store, *snapshot, "--output=json"], b""))
    cases.append(([*alias, "--http", "--output=json", "plain.json"], legacy + b"usage"))
    for command in (["run"], alias):
        for tail, kind in (
                (["plain", "--output"], b"missing value: --output"),
                (["plain", "--output="], b"missing value: --output"),
                (["plain", "--output", "jsonl"], b"invalid selection: --output"),
                (["plain", "--output", "text"], b"invalid selection: --output"),
                (["--output=JSON", "plain"], b"invalid selection: --output"),
                (["plain", "--output=json", "--output", "json"], b"conflicting options: --output"),
                (["plain", "--output", "--output=json"], b"conflicting options: --output"),
                (["plain", "--output=json", "other"], b"invalid arguments"),
                (["plain", "--output=json", "--unknown-sentinel"], b"unknown option"),
                (["plain", "--output=json", "--variables-file", "absent", "--unknown-sentinel"], b"unknown option"),
                (["plain", "--output=json", "--timeout-ms", "9", "--deadline-ms", "9"], b"conflicting options"),
                (["plain", "--output=json", "--allow-dependency", "two", "--allow-dependency=two"],
                 b"conflicting options: --allow-dependency"),
                (["plain", "--output=json", "--stall-timeout-ms", "1"], b"unsupported option: --stall-"),
                (["plain", "--output=json", "--mock-scenario", "SENTINEL"], b"unsupported option: --mock-scenario"),
                (["plain", "--output=json", "--trusted-profile"], b"unsupported option: --trusted-profile"),
                (["plain", "--output=json", "--entry-step", "a"], b"unsupported option: --entry-step"),
                (["plain", "--output=json", "--scope", "user"], b"unsupported option: --scope\n"),
                (["agent", "--output=json", "--authorize-launch"], b"incomplete launch grant"),
                (["--output=json", "plain.json"], b"unsupported option: --output"),
                (["--output=json", "./plain"], b"unsupported option: --output"),
                (["--output=json", "bad!id"], b"unsupported option: --output"),
                (["plain", "--output=json", *store, *snapshot], b"unsupported option: --output"),
                (["plain", "--output=json", "--variables-file", "absent"], b"invalid input: unreadable or unsafe file")):
            cases.append(([*command, *tail], direct + kind))
        # Selector errors take precedence over local admission and stdin.
        for selector, kind in (
                (["--submit-stdin"], b"missing required option: remote selection"),
                (["--endpoint", "--submit-stdin"], b"missing value: --endpoint"),
                (["--selected", "--profile-dir", "absent", "--endpoint", "unused", "--submit-stdin"],
                 b"conflicting options: remote selection")):
            cases.append(([*command, "plain", "--output=json", *selector], direct + kind))
    for selector in (["--endpoint", "unused"], ["--profile-dir", "absent", "--selected"],
                     ["--profile-dir", "absent", "--remote", "offline"]):
        cases.append(([*alias, "plain", *selector, "--submit-stdin", "--output=json"],
                      direct + b"unsupported option: --output"))
    cases += [
        ([*alias, "--unknown-sentinel", "--output=json", "plain"], legacy + b"usage"),
        ([*alias, "--variables={\"p\":\"--output=json\"}", "plain"], legacy + b"usage"),
        ([*alias, "--output-file=json", "plain"], legacy + b"usage"),
    ]
    named_refusals(fx, cases)

    for argv in ([*alias, *store, "plain.json"], [*alias, *fx.durable(), *snapshot]):
        result = fx.process(argv)
        assert result.returncode == 0 and json.loads(result.stdout)["terminal"]["cause"] == "succeeded", result
    result = fx.process(["run", "plain"])
    assert result.returncode == 0 and json.loads(result.stdout)["id"] == "1", result
    assert "sessionId" not in json.loads(result.stdout), result
    assert not fx.starts(), fx.starts()


def explicit_reply(value, number):
    encoded = json.dumps(value, ensure_ascii=False, separators=(",", ":")).encode()
    suffix = f',"session":{{"sessionId":"{number}"}},"sessionId":"{number}","status":"completed"}}\n'
    return b'{"output":' + encoded + b',"rootOutput":' + encoded + suffix.encode()


def static_result(value, *, ident="public", **extra):
    return workflow(ident, [literal("seed", {"param": "p"}), ASK, literal("final", value)],
                    [step("a", "seed"), ASK_STEP, step("z", "final")], [local("a", "q"), local("q", "z")],
                    parameters=[{"name": "p", "type": "text"}], **extra)


def unrequired_dependency_refusals(fx, variable, permissions):
    def private_files():
        return {path.relative_to(fx.job): (path.lstat().st_mode, path.read_bytes() if path.is_file() else None)
                for root in ("home", "config", "store") for path in (fx.job / root).rglob("*")}

    before = named_state(fx)
    files = private_files()
    starts = fx.starts()
    inputs = [variable, *permissions]
    for argv in (["run", "public", *inputs], ["run", "--output=json", "public", *inputs],
                 ["workflow", "run", "--output=json", *inputs, "public"]):
        result = fx.process([*argv, *fx.grant(model=True)])
        assert (result.returncode, result.stdout, result.stderr) == (1, b"", b"Unauthorized\n"), result
        assert fx.starts() == starts, ("unrequired dependencies launched an agent", argv)
        assert private_files() == files, ("unrequired dependencies changed private files", argv)
        assert named_state(fx) == before, ("unrequired dependencies changed state", argv)


def named_inputs(fx):
    secret = "SENTINEL-variable"
    fx.publish("public", static_result("public end"), "--param", "p=" + secret)
    fx.write("project", "vars.json", json.dumps({"p": secret}).encode())
    variable = "--var=p=" + secret
    dependencies = ["plain", "two"]
    permissions = ["--allow-dependency=" + ident for ident in dependencies]
    unrequired_dependency_refusals(fx, variable, permissions)
    start_count = len(fx.starts())
    import_permissions = [arg for ident in dependencies for arg in ("--allow-dependency", ident)]
    fx.publish("public-required", static_result("public end", ident="public-required", requires=dependencies),
               "--param", "p=" + secret, *import_permissions)
    assert len(fx.starts()) == start_count, fx.starts()

    cases = [("public", options) for options in (
        ["--variables", json.dumps({"p": secret})], ["--variables", "@vars.json"],
        ["--variables-file", "vars.json"],
        ["--variables", '{"p":"unused"}', "--variables-file", "vars.json"],
        ["--var", "p=unused", "--var", "p=" + secret], [variable],
    )]
    cases.append(("public-required", [variable, *permissions]))
    for number, (ident, options) in enumerate(cases, start=2):
        argv = (["workflow", "run", "--output=json", *options, ident] if number % 2
                else ["run", ident, *options, "--output", "json"])
        result = fx.process([*argv, *fx.grant(model=True)])
        assert (result.returncode, result.stdout) == (0, explicit_reply("public end", number)), result
        err = (f"noko: run {number}: starting {ident} version 1\n"
               f"noko: see it again with: noko session show {number}\n"
               f"noko: run {number} uses model {MODEL}; resume it with the same grant and --model\n").encode()
        assert result.stderr == err, result
        started = fx.starts()[start_count:]
        one_start(started)
        assert started[0]["prompt"] == "ASK:" + secret, started
        assert started[0]["argv"][started[0]["argv"].index("--model") + 1] == MODEL, started
        start_count += 1
        store = fx.job / "home/.noko/nokoapp/runs" / str(number)
        shown = fx.process(["session", "show", str(number), "--output", "json"])
        assert shown.returncode == 0 and json.loads(shown.stdout) == {
            "sessionId": str(number), "workflowId": ident, "version": "1", "status": "completed", "store": str(store),
        }, shown
        status = fx.process(["workflow", "status", "--store", str(store), "--run-id", str(number)])
        assert status.returncode == 1 and status.stdout == b"" and b"invalid_input" in status.stderr, status
        assert secret.encode() not in shown.stdout + shown.stderr + status.stderr, (shown, status)
        assert len(fx.starts()) == start_count, fx.starts()


def named_write_failure(fx, partial):
    # This run uses a nonblank 4096-byte literal with an envelope larger than PIPE_BUF.
    value = "\n" * 4095 + "x"
    fx.publish("public", static_result(value), "--param", "p=SENTINEL-prompt")
    argv = ["run", "public", "--output=json", "--var", "p=SENTINEL-prompt", *fx.grant()]
    read_fd, write_fd = os.pipe()
    fill = 0
    block = 4096
    marker = b"!" * block
    with ExitStack() as descriptors:
        if partial:
            descriptors.callback(os.close, read_fd)
            os.set_blocking(write_fd, False)
        else:
            os.close(read_fd)
        with contextlib.closing(os.fdopen(write_fd, "wb", buffering=0)) as writer:
            if partial:
                while True:
                    try:
                        count = os.write(write_fd, marker)
                    except BlockingIOError:
                        break
                    assert count == block, count
                    fill += count
                # Leave exactly one block available. Keep the reader open and idle
                # so the first write can make progress and its continuation fails.
                assert fill >= block and os.read(read_fd, block) == marker, fill
                fill -= block
            result = completed(fx, argv, 60, spawn=lambda args: fx.spawn(args, stdout=writer))
        if partial:
            data = bytearray()
            while True:
                chunk = os.read(read_fd, 8192)
                if not chunk:
                    break
                data.extend(chunk)
            prefix = bytes(data[fill:])
            assert data[:fill] == b"!" * fill, data[:fill]
            line = explicit_reply(value, 1)
            assert 0 < len(prefix) < len(line) and prefix == line[:len(prefix)], repr(prefix)
    assert result.returncode == 1 and result.stdout is None, result
    assert result.stderr.endswith(b"noko: run: write_failed\n") and result.stderr.count(b"write_failed") == 1, result
    assert result.stderr.count(b"starting public version 1\n") == 1 and b"SENTINEL" not in result.stderr, result
    one_start(fx.starts())
    runs = fx.job / "home/.noko/nokoapp/runs"
    store = runs / "1"
    assert list(runs.iterdir()) == [store] and list(store.rglob("journal")) == [store / "0000000000000001/journal"]
    shown = fx.process(["session", "show", "1", "--output", "json"])
    assert shown.returncode == 0 and json.loads(shown.stdout) == {
        "sessionId": "1", "workflowId": "public", "version": "1", "status": "completed", "store": str(store),
    }, shown
    status = fx.process(["workflow", "status", "--store", str(store), "--run-id", "1"])
    assert status.returncode == 1 and b"invalid_input" in status.stderr, status
    one_start(fx.starts())


def named_json_acceptance(binary, scratch):
    job = Path(tempfile.mkdtemp(prefix="named-json.", dir=scratch))
    with ExitStack() as stack:
        fx = Fixture(str(binary), job, stack)
        fx.catalog("init")
        fx.publish("caller", CALLER)
        fx.publish("plain", PLAIN)
        fx.publish("two", TWO)
        fx.publish("agent", AGENT)
        named_routes(fx)
        named_inputs(fx)
    for partial in (False, True):
        job = Path(tempfile.mkdtemp(prefix="named-json-write.", dir=scratch))
        with ExitStack() as stack:
            fx = Fixture(str(binary), job, stack)
            fx.catalog("init")
            named_write_failure(fx, partial)


def launch_values_acceptance(binary, scratch):
    sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "launch_values"))
    from cases import direct_cases, independent_step_clocks, timeout_cases, width_cases
    direct_cases(binary, scratch)
    width_cases(binary, scratch)
    timeout_cases(binary, scratch)
    independent_step_clocks(binary, scratch)


def verify(label, binary, scratch):
    job = Path(tempfile.mkdtemp(prefix=label + ".", dir=scratch))
    with ExitStack() as stack:
        fx = Fixture(str(binary), job, stack)
        fx.catalog("init")
        fx.publish("caller", CALLER)
        fx.publish("plain", PLAIN)
        fx.publish("two", TWO)
        fx.publish("agent", AGENT)
        fx.publish("bound", BOUND, "--param", "p=alpha")
        help_and_dispatch(fx)
        unsupported_and_conflicts(fx)
        standalone_and_durable(fx)
        catalog_variables(fx)
        calls(fx)
        verify_call_inputs(fx)
        from service_submit.cases import verify as verify_submit
        fx.publish("demo", workflow("demo", [literal("n", "local collision")], [step("a", "n")], []))
        fx.root, fx.home = fx.job / "cwd", fx.job / "home"
        before = fx.effects()
        verify_submit(binary, scratch, fx)
        assert fx.effects() == before, "remote submit changed a local run or catalog"
    package_grant_refusal(binary, job / "package-grant")
    launch_values_acceptance(binary, scratch)
    named_json_acceptance(binary, scratch)
    print(f"direct run {label}: acceptance passed with {fx.run_id} run IDs and {len(fx.starts())} fixture starts")


def main(argv):
    if not __debug__:
        raise RuntimeError("Assertions are required")
    if len(argv) != 4:
        raise SystemExit(__doc__)
    scratch, debug, speed = (Path(a).resolve(strict=True) if a else "" for a in argv[1:])
    assert debug != speed, "the debug and speed binaries must differ"
    echo_controls(scratch)
    append_controls(scratch)
    ownership_controls(scratch)
    for label, binary in check_modes.given((("debug", debug), ("speed", speed))):
        verify(label, binary, scratch)


if __name__ == "__main__":
    main(sys.argv)
