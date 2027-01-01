"""Gate of verify:specialist-lifecycle (docs/migration/noko-cli-specialist-lifecycle.md).

Covers submit, status, cancel, smoke, reconcile, execute and serve with real
noko executables, a real catalog, private synthetic rows and the scripted
offline claude fixture. The execute and serve cases run last so that the other
evidence is collected first.

Not covered here: Codex, Antigravity and protocol grants at run time, Matrix
delivery over HTTP, and continuous serve, which verify:specialist-serve owns.
"""
import atexit
import importlib.util
import json
import os
from pathlib import Path
import re
import shutil
import signal
import sqlite3
import stat
import subprocess
import sys
import tempfile
import threading
import time
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
sys.path.append(str(Path(__file__).resolve().parents[1]))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402
import owned  # noqa: E402
import verdicts  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
verdicts.refuse_optimized()
DEPS = ".agents/skills/odin-package-design/scripts/deps.py"
PKG = "odin/specialist"
NATIVE_TESTS = {"odin/specialist": 20, "odin/specialistcli": 9}
COUNT = [0]


def ancestors_private(path):
    """The rule the CLI applies to a private root: no ancestor others can write."""
    for directory in path.parents:
        info = os.stat(directory)
        if info.st_uid not in (0, os.geteuid()) or stat.S_IMODE(info.st_mode) & 0o022:
            return False
    return True


def private_scratch(run):
    """A new fixture directory below the run directory when the CLI accepts
    private roots there, else below the same checkout-hashed layout in the
    per-user temporary directory."""
    base = run
    if not ancestors_private(base / "x"):
        user_tmp = subprocess.run(["getconf", "DARWIN_USER_TEMP_DIR"], check=True, stdout=subprocess.PIPE,
                                  stdin=subprocess.DEVNULL, timeout=30).stdout.decode().strip()
        env = dict(os.environ, ODIN_BUILD_ROOT=os.path.join(os.path.realpath(user_tmp), "odin"))
        root = subprocess.run([sys.executable, "-B", str(ROOT / "scripts" / "odin_paths.py")], check=True, env=env,
                              cwd=ROOT, stdout=subprocess.PIPE, stdin=subprocess.DEVNULL, timeout=60)
        base = Path(root.stdout.decode().strip())
    if not ancestors_private(base / "x"):
        sys.exit(f"no private scratch base for fixtures: {base} has an ancestor others can write")
    path = Path(tempfile.mkdtemp(prefix="run.", dir=base)).resolve()
    path.chmod(0o700)
    print(f"fixtures: {path}", flush=True)
    return path


class Context:
    """The scratch of one run, owned by its creator: logs in run, temporary
    files in tmp and private fixture roots in fixtures. close removes the
    fixtures and keeps the logs. A startup that fails removes its fixtures."""

    def __init__(self, run_root, started=None):
        self.run = Path(run_root).resolve() / "specialist-lifecycle"
        self.run.mkdir(mode=0o700)
        self.tmp = self.run / "tmp"
        self.fixtures = None
        try:
            self.tmp.mkdir(mode=0o700)
            self.fixtures = private_scratch(self.run)
            if started:
                started(self)
        except BaseException:
            self.close()
            raise
        atexit.register(self.close)

    def close(self):
        if self.fixtures:
            shutil.rmtree(self.fixtures, True)
            self.fixtures = None

    def activate(self):
        """For the gate that owns this process: its cwd and temporary files."""
        os.chdir(ROOT)
        os.environ.update(TMPDIR=str(self.tmp), TMP=str(self.tmp), TEMP=str(self.tmp))


DEFAULT = []
DEFAULT_LOCK = threading.Lock()


def default():
    """The context of RAVEN_RUN_DIR, made on first use. Loading makes nothing."""
    with DEFAULT_LOCK:
        if not DEFAULT:
            if not os.environ.get("RAVEN_RUN_DIR"):
                sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
            DEFAULT.append(Context(os.environ["RAVEN_RUN_DIR"]))
        return DEFAULT[0]


def __getattr__(name):
    """RUN and FIXTURES for verify:matrix, which reads them after loading."""
    if name == "RUN":
        return default().run
    if name == "FIXTURES":
        return default().fixtures
    raise AttributeError(name)


def loading_state(directory):
    return os.getcwd(), dict(os.environ), sorted(str(path) for path in directory.rglob("*"))


def import_control(path, directory):
    """Loads a gate twice under one run root. Neither load may change the cwd,
    the environment or what the run root holds."""
    directory.mkdir(mode=0o700)
    previous = os.environ.get("RAVEN_RUN_DIR")
    os.environ["RAVEN_RUN_DIR"] = str(directory)
    try:
        before = loading_state(directory)
        for number in (1, 2):
            spec = importlib.util.spec_from_file_location(f"import_control_{number}", path)
            spec.loader.exec_module(importlib.util.module_from_spec(spec))
            after = loading_state(directory)
            assert after == before, (str(path), number, after[0], after[2],
                                     sorted(set(after[1].items()) ^ set(before[1].items())))
    finally:
        if previous is None:
            del os.environ["RAVEN_RUN_DIR"]
        else:
            os.environ["RAVEN_RUN_DIR"] = previous
    print(f"ok   loading {path.parent.name} twice changes nothing", flush=True)


class StartupFault(Exception):
    pass


def context_control(directory, binary):
    """Two contexts, one of which fails while it starts. The failed one removes
    its own fixtures only and the other one keeps working."""
    directory.mkdir(mode=0o700)
    for name in ("kept", "faulted"):
        (directory / name).mkdir(mode=0o700)
    kept = Context(directory / "kept")
    made = []

    def fault(context):
        made.append(context.fixtures)
        assert context.fixtures.is_dir() and context.fixtures != kept.fixtures
        raise StartupFault

    try:
        Context(directory / "faulted", started=fault)
    except StartupFault:
        pass
    else:
        raise AssertionError("the faulted startup returned a context")
    assert len(made) == 1 and not made[0].exists(), made
    fixture = Fixture("continued", binary, context=kept)
    got = fixture.call("smoke")
    assert got == line({"state": "running", "store": "ok", "version": 2}), got
    fixtures = kept.fixtures
    kept.close()
    assert not fixtures.exists() and (directory / "kept/specialist-lifecycle").is_dir()
    print("ok   a failed startup leaves the other context working", flush=True)


def run(label, cmd, expect=0, timeout=900):
    COUNT[0] += 1
    log = default().run / f"{COUNT[0]:02d}-{label}.log"
    cmd = [str(c) for c in cmd]
    result = subprocess.run(cmd, cwd=ROOT, stdin=subprocess.DEVNULL, capture_output=True, timeout=timeout)
    out = result.stdout + result.stderr
    log.write_bytes(b"$ " + " ".join(cmd).encode() + b"\n" + out + f"\n[exit {result.returncode}]\n".encode())
    passed = result.returncode == expect
    print(f"{'ok  ' if passed else 'FAIL'} {label}: exit {result.returncode} log: {log}", flush=True)
    if not passed:
        sys.exit(out.decode("utf-8", "replace")[-6000:] + f"\n{label} failed, complete log {log}")
    return out.decode("utf-8", "replace")


def line(value):
    return (json.dumps(value, separators=(",", ":"), sort_keys=True) + "\n").encode()


class Fixture:
    def __init__(self, name, binary, context=None):
        fixtures = (context or default()).fixtures
        self.binary = str(binary)
        self.job = fixtures / name
        self.wd = self.job / "wd"
        self.config = self.wd / ".noko" / "config"
        self.catalog_store = self.wd / "state"
        self.project = self.job / "project"
        self.home = self.job / "home"
        for directory in (self.job, self.wd, self.wd / ".noko", self.config, self.catalog_store,
                          self.project, self.home):
            directory.mkdir(mode=0o700)
        self.env = {"PATH": os.environ["PATH"], "TMPDIR": str(fixtures), "HOME": str(self.home),
                    "NOKO_STATE_DIR": str(self.job / "ignored")}
        self.database = self.home / ".noko/nokoapp/sessions/runtime-message-log.sqlite"
        self.catalog("init")
        source = {"format": "noko-local-v1", "id": "flow", "entryStepId": "s",
                  "nodes": [{"id": "n", "kind": "literal", "text": "a"}],
                  "steps": [{"id": "s", "nodeId": "n"}], "transitions": []}
        path = self.project / "flow.json"
        path.write_text(json.dumps(source, separators=(",", ":")))
        os.chmod(path, 0o600)
        self.catalog("import", "flow", "flow.json", "--request", f"{1:032x}", "--reason", "gate")
        (self.wd / "specialist.json").write_text('{"name":"synthetic"}')

    def catalog(self, *args):
        env = dict(self.env, NOKO_CATALOG_CONFIG=str(self.config), NOKO_CATALOG_STORE=str(self.catalog_store),
                   NOKO_CATALOG_PROJECT=str(self.project))
        result = subprocess.run([self.binary, "workflow", "catalog", *args], cwd=self.project, env=env,
                                capture_output=True, timeout=60)
        assert result.returncode == 0, (args, result.returncode, result.stdout, result.stderr)

    def call(self, *args, code=0):
        result = subprocess.run([self.binary, "specialist", *args], cwd=self.wd, env=self.env,
                                capture_output=True, timeout=60)
        assert result.returncode == code, (args, result.returncode, result.stdout, result.stderr)
        if code != 0:
            assert result.stdout == b"", (args, result.stdout)
        return result.stdout if code == 0 else result.stderr

    def submit(self, ident, *extra, code=0, workflow="flow"):
        return self.call("submit", ident, "--workflow", workflow, "--specialist-config", "specialist.json",
                         *extra, code=code)

    def sql(self, statement, *args):
        db = sqlite3.connect(self.database)
        try:
            with db:
                return db.execute(statement, args).fetchall()
        finally:
            db.close()

    def dump(self):
        db = sqlite3.connect(self.database)
        try:
            return list(db.iterdump())
        finally:
            db.close()


def cli_cases(label, binary):
    f = Fixture(f"{label}-main", binary)

    # Refusals before any store exists write nothing.
    for args in (("status",), ("status", "a", "b"), ("smoke", "a"), ("status", "a", "--workflow", "w"),
                 ("reconcile", "--event-id", "e"), ("cancel", "a", "--state-root", "x", "--state-root", "x")):
        got = f.call(*args, code=2)
        assert got == b"specialist: invalid specialist arguments\n"
    got = f.call("status", "a", code=1)
    assert got == b"specialist: not found\n"
    got = f.call("cancel", "a", code=1)
    assert got == b"specialist: not found\n"
    got = f.call("reconcile")
    assert got == line({"fenced": 0, "runningDispatchesRequireRecovery": 0})
    f.call("submit", "a", code=1)
    f.submit("a", "--variables", "{", code=1)
    f.call("submit", "a", "--workflow", "missing", "--specialist-config", "specialist.json", code=1)
    for overlapping in ("state", "state/jobs", ".noko/config", "."):
        got = f.submit("a", "--state-root", overlapping, code=1)
        assert b"overlaps" in got, overlapping
    assert not (f.home / ".noko").exists() and not (f.job / "ignored").exists()

    # Two independent jobs, idempotent retry and conflicting retry.
    variables = '{"z":{"b":1,"a":2}}'
    got = f.submit("a", "--variables", variables)
    assert got == line({"created": True, "state": "queued", "taskId": "a"})
    got = f.submit("b")
    assert got == line({"created": True, "state": "queued", "taskId": "b"})
    before = f.dump()
    got = f.submit("a", '--variables={"z":{"a":2,"b":1}}')
    assert got == line({"created": False, "state": "queued", "taskId": "a"})
    got = f.submit("a", "--variables", "{}", code=1)
    assert b"conflicts" in got
    assert f.dump() == before
    got = f.sql("SELECT payload FROM specialist_continuations WHERE id='a'")
    assert got == [
        ('{"specialistConfig":"{\\"name\\":\\"synthetic\\"}","variables":{"z":{"a":2,"b":1}},"workflow":"flow"}',)]
    got = f.sql("SELECT task_id,workflow_id,snapshot_sequence>0 FROM specialist_task_catalog_bindings ORDER BY 1")
    assert got == [
        ("a", "flow", 1), ("b", "flow", 1)]

    # Fresh processes read and cancel one job without touching the other.
    queued = {"owner": None, "state": "queued", "taskId": "a", "version": 0}
    got = f.call("status", "a")
    assert got == line(queued)
    cancelled = dict(queued, state="cancel_requested", version=1)
    got = f.call("cancel", "a")
    assert got == line(cancelled)
    before = f.dump()
    got = f.call("cancel", "a", code=1)
    assert got == b"specialist: invalid state transition\n"
    got = f.call("status", "a")
    assert got == line(cancelled)
    got = f.call("status", "b")
    assert got == line(dict(queued, taskId="b"))
    assert f.dump() == before

    # Smoke leaves no rows.
    got = f.call("smoke")
    assert got == line({"state": "running", "store": "ok", "version": 2})
    got = f.sql("SELECT count(*) FROM specialist_tasks")
    assert got[0][0] == 2
    got = f.sql("SELECT count(*) FROM specialist_outbox WHERE destination='smoke'")
    assert got[0][0] == 0

    # Synthetic interrupted run and interrupted delivery, then reconciliation.
    f.sql("UPDATE specialist_tasks SET state='running',owner='specialist-runner',version=2 WHERE task_id='b'")
    f.sql("INSERT INTO specialist_dispatches VALUES('b','b','specialist-child','recovery_required',3)")
    f.sql("UPDATE specialist_outbox SET state='delivering',generation=4,event_id='event-b',"
          "stale_after='2000-01-01T00:00:00Z' WHERE task_id='b' AND seq=(SELECT max(seq) FROM specialist_outbox WHERE task_id='b')")
    got = f.call("reconcile")
    assert got == line({"fenced": 1, "runningDispatchesRequireRecovery": 0})
    delivery = ("reconcile", "--event-id", "event-b", "--expected-generation", "4", "--remote-receipt-id", "receipt")
    before = f.dump()
    f.call("reconcile", "--event-id", "event-b", "--expected-generation", "3", "--remote-receipt-id", "receipt", code=1)
    f.call("reconcile", "--event-id", "event-b", "--expected-generation", "x", "--remote-receipt-id", "receipt", code=1)
    assert f.dump() == before
    got = f.call(*delivery)
    assert got == line({"eventId": "event-b", "reconciled": True})
    before = f.dump()
    got = f.call(*delivery, code=1)
    assert got == b"specialist: delivery fence refused\n"
    assert f.dump() == before

    def dispatch(version="2", outcome="confirmed_no_effect", evidence="checked", code=0):
        return f.call("reconcile", "--task-id", "b", "--request-id", "b", "--expected-version", version,
                      "--outcome", outcome, "--evidence", evidence, code=code)

    before = f.dump()
    dispatch(version="1", code=1)
    dispatch(outcome="unknown", code=1)
    dispatch(evidence=" ", code=1)
    assert f.dump() == before
    settled = line({"reconciled": True, "taskId": "b"})
    got = dispatch()
    assert got == settled
    after = f.dump()
    got = dispatch()
    assert got == settled
    got = dispatch(evidence="different", code=1)
    assert b"conflicts" in got
    assert f.dump() == after
    got = f.call("status", "b")
    assert got == line({"owner": "specialist-runner", "state": "failed", "taskId": "b", "version": 3})

    # Unsafe and foreign stores are refused unchanged.
    foreign = f.job / "foreign"
    foreign.mkdir(mode=0o700)
    other = foreign / "runtime-message-log.sqlite"
    db = sqlite3.connect(other)
    with db:
        db.execute("CREATE TABLE keep(x)")
    db.close()
    os.chmod(other, 0o600)
    saved = other.read_bytes()
    for leaf in (("smoke",), ("status", "a"), ("cancel", "a"), ("reconcile",)):
        got = f.call(*leaf, "--state-root", str(foreign), code=1)
        assert b"foreign" in got, leaf
    assert other.read_bytes() == saved
    link = f.job / "link"
    link.symlink_to(foreign)
    got = f.call("smoke", "--state-root", str(link), code=1)
    assert b"unsafe" in got
    print(f"ok   CLI cases {label}", flush=True)


def execution_cases(label, binary):
    f = Fixture(f"{label}-execute", binary)

    # Incomplete launch grants and misplaced flags are usage errors with no writes.
    for args in (("execute",), ("execute", "a", "--authorize-launch"), ("execute", "a", "--claude", "/synthetic"),
                 ("serve", "--once", "--authorize-launch"), ("serve", "--once", "--mock-workflow", "flow"),
                 ("serve", "--once", "--event-id", "e")):
        f.call(*args, code=2)
    assert not (f.home / ".noko").exists()
    for leaf in ("execute", "serve"):
        got = f.call(leaf, "--help")
        assert got, leaf

    # A workflow without agent nodes needs no grant and runs exactly once.
    f.submit("a")
    f.submit("b")
    done = {"dispatchId": "a", "state": "completed", "taskId": "a", "workingDir": str(f.wd)}
    got = f.call("execute", "a")
    assert got == line(done)
    completed = line({"owner": "specialist-runner", "state": "completed", "taskId": "a", "version": 3})
    got = f.call("status", "a")
    assert got == completed
    f.call("cancel", "b")
    before = f.dump()
    f.call("execute", "a", code=1)
    f.call("execute", "b", code=1)
    assert f.dump() == before
    got = f.sql("SELECT count(*) FROM specialist_dispatches")
    assert got[0][0] == 1

    # One pass over an empty store.
    s = Fixture(f"{label}-serve", binary)
    empty = {"acceptedInbound": [], "continuations": [], "deliveries": [], "executed": [],
             "mode": "durable_supervised_lanes"}
    got = s.call("serve", "--once")
    assert got == line(empty)

    # Mock events page by limit, resume by cursor and do not run twice.
    events = [{"id": f"e{n}", "taskId": f"task{n}", "principal": "mock", "payload": {}, "cursor": str(n)}
              for n in (1, 2)]
    (s.wd / "two.json").write_text(json.dumps({"provider": "mock", "events": events}))
    mock = ("serve", "--mock-scenario", "two.json", "--mock-workflow", "flow")
    refused = subprocess.run([s.binary, "specialist", *mock], cwd=s.wd, env=s.env, capture_output=True, timeout=60)
    assert refused.returncode != 0 and refused.stdout == b"" and b"--once" in refused.stderr, refused
    got = s.call(*mock, "--once", "--cursor", "unknown", code=1)
    assert b"cursor" in got
    before = s.dump()
    got = s.call("serve", "--once", "--mock-scenario", "two.json", code=1)
    assert b"requires workflow" in got
    assert s.dump() == before
    for limit in ("0", "201", "x"):
        got = s.call(*mock, "--once", "--limit", limit, code=1)
        assert b"invalid --limit" in got, limit
    # The whole slice is checked first, so a bad later event leaves the earlier one out too.
    late = [events[0], dict(events[1], payload={"workflow": "missing"})]
    (s.wd / "late.json").write_text(json.dumps({"provider": "mock", "events": late}))
    got = s.call("serve", "--once", "--mock-scenario", "late.json",
                                                  "--mock-workflow", "flow", code=1)
    assert b"workflow selection failed" in got
    assert s.dump() == before
    for accepted in (["e1"], ["e2"], []):
        reply = json.loads(s.call(*mock, "--once", "--limit", "1"))
        assert reply["mode"] == "durable_supervised_lanes" and reply["continuations"] == [], reply
        assert reply["acceptedInbound"] == accepted and len(reply["executed"]) == len(accepted), reply
        if accepted == ["e1"]:
            got = s.call("status", "task1")
            assert json.loads(got)["state"] == "completed"
            s.call("status", "task2", code=1)
    got = s.call("status", "task2")
    assert json.loads(got)["state"] == "completed"
    got = s.sql("SELECT count(*) FROM specialist_dispatches")
    assert got[0][0] == 2
    got = s.sql("SELECT count(*) FROM specialist_outbox WHERE state!='delivered'")
    assert got[0][0] == 0
    print(f"ok   execute and serve cases {label}", flush=True)


PROMPT = "ask the offline fixture"


class Agent:
    """One agent workflow and the scripted claude that serves it. Leaving the
    context ends every command it started and every fixture of its home."""

    def __init__(self, fixture):
        self.fixture = fixture
        source = {"format": "noko-local-v1", "id": "agent", "entryStepId": "s1",
                  "nodes": [{"id": "ask", "kind": "literal", "text": PROMPT}, {"id": "work", "kind": "agent"}],
                  "steps": [{"id": "s1", "nodeId": "ask"}, {"id": "s2", "nodeId": "work"}],
                  "transitions": [{"fromStepId": "s1", "target": {"kind": "local", "toStepId": "s2"}}]}
        path = fixture.project / "agent.json"
        path.write_text(json.dumps(source, separators=(",", ":")))
        os.chmod(path, 0o600)
        fixture.catalog("import", "agent", "agent.json", "--request", f"{2:032x}", "--reason", "gate")
        self.claude = fixture.job / "claude"
        self.claude.write_text(f"#!{sys.executable}\n" + owned.FIXTURE_PRELUDE
                               + (ROOT / "odin/flowrun/tests/claude_fixture.py").read_text())
        os.chmod(self.claude, 0o700)
        self.home = fixture.job / "agent-home"
        self.home.mkdir(mode=0o700)
        self.grant = ("--authorize-launch", "--claude", str(self.claude), "--home", str(self.home))
        self.owner = owned.Launches(self.home)

    def __enter__(self):
        return self

    def __exit__(self, *exception):
        self.owner.__exit__(*exception)

    def script(self, action, key):
        rule = {"prompt": PROMPT, "action": action, "key": key, "text": "green"}
        (self.home / "script.json").write_text(json.dumps({"rules": [rule]}))

    def launches(self):
        log = self.home / "launches.log"
        return [json.loads(row) for row in log.read_text().splitlines()] if log.exists() else []

    def start(self, *args):
        return self.owner.start([self.fixture.binary, "specialist", *args, *self.grant], cwd=self.fixture.wd,
                                env=self.fixture.env)

    def launched(self, key, process):
        return int(self.owner.launched(key, process))


def finish(process, code=0):
    out, err = process.communicate(timeout=60)
    assert process.returncode == code, (process.returncode, out, err)
    if code != 0:
        assert out == b"", out
        return err
    return out


def gone(pid):
    deadline = time.monotonic() + 10
    while time.monotonic() < deadline:
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            return True
        time.sleep(0.02)
    return False


def dispatch_state(fixture, ident):
    return fixture.sql("SELECT state,launch_phase FROM specialist_dispatches WHERE dispatch_id=?", ident)


def done_line(fixture, ident):
    return line({"dispatchId": ident, "state": "completed", "taskId": ident, "workingDir": str(fixture.wd)})


def state_of(fixture, ident):
    return json.loads(fixture.call("status", ident))["state"]


def agent_cases(label, binary):
    f = Fixture(f"{label}-agent", binary)
    with Agent(f) as agent:
        agent_scenarios(f, agent)
    print(f"ok   agent grant, cancel, timeout, lease and termination cases {label}", flush=True)


def agent_scenarios(f, agent):
    # An agent workflow without a safe grant writes nothing and starts nothing.
    f.submit("g", workflow="agent")
    before = f.dump()
    got = f.call("execute", "g", code=1)
    assert b"--authorize-launch" in got
    got = f.call("serve", "--once", code=1)
    assert b"--authorize-launch" in got
    os.chmod(agent.home, 0o755)
    got = f.call("execute", "g", *agent.grant, code=1)
    assert b"unsafe launch grant path" in got
    os.chmod(agent.home, 0o700)
    inner = f.wd / "inner-home"
    inner.mkdir(mode=0o700)
    got = f.call("execute", "g", "--authorize-launch", "--claude",
                                                 str(agent.claude), "--home", str(inner), code=1)
    assert b"unsafe launch grant path" in got
    # Other routes parse, but the host refuses a wrong driver name or an unknown profile.
    home, driver = str(agent.home), str(agent.claude)
    for grant in (("--antigravity", driver, "--scratch-root", home, "--model", "m", "--node", "work"),
                  ("--protocol", "unknown", "--grant-launcher", "unknown", "--executable", driver,
                   "--scratch-root", home, "--model", "m", "--grant-model", "m", "--node", "work")):
        got = f.call("execute", "g", "--authorize-launch", *grant, code=1)
        assert b"launch grant refused" in got, grant
    assert f.dump() == before and agent.launches() == []

    agent.script("reply", "g")
    got = f.call("execute", "g", *agent.grant)
    assert got == done_line(f, "g")
    assert [row["prompt"] for row in agent.launches()] == [PROMPT]
    assert state_of(f, "g") == "completed" and dispatch_state(f, "g") == [("completed", 3)]

    # A cancel from another process stops and reaps the blocked child.
    f.submit("c", workflow="agent")
    agent.script("stall", "c")
    running = agent.start("execute", "c")
    child = agent.launched("c", running)
    assert state_of(f, "c") == "running"
    got = f.call("execute", "c", *agent.grant, code=1)
    assert b"already running" in got
    cancelled = line({"owner": "specialist-runner", "state": "cancel_requested", "taskId": "c", "version": 3})
    got = f.call("cancel", "c")
    assert got == cancelled
    got = finish(running, 1)
    assert b"task cancelled" in got
    assert gone(child), child
    got = f.call("status", "c")
    assert got == cancelled and dispatch_state(f, "c") == [("recovery_required", 3)]

    # A short deadline ends a hung turn and reaps the child.
    f.submit("t", workflow="agent")
    agent.script("stall", "t")
    hung = agent.start("execute", "t", "--deadline-ms", "5000")
    child = agent.launched("t", hung)
    got = finish(hung, 1)
    assert b"timeout" in got
    assert gone(child), child
    assert state_of(f, "t") == "failed" and dispatch_state(f, "t") == [("recovery_required", 3)]

    # Serve leaves a live run alone, then recovers it once its process is gone.
    f.submit("o", workflow="agent")
    agent.script("stall", "o")
    orphaned = agent.start("execute", "o")
    agent.launched("o", orphaned)
    f.call("serve", "--once")
    assert dispatch_state(f, "o") == [("running", 3)]
    orphaned.kill()
    orphaned.communicate(timeout=30)
    f.call("serve", "--once")
    assert dispatch_state(f, "o") == [("recovery_required", 3)] and state_of(f, "o") == "running"
    owned.end_fixtures(agent.home)

    # The lease stays exclusive past its five second term while a turn runs.
    f.submit("q", workflow="agent")
    agent.script("gate", "q")
    serving = agent.start("serve", "--once")
    agent.launched("q", serving)
    got = f.call("serve", "--once", code=1)
    assert b"lease is held" in got
    time.sleep(6.5)
    got = f.call("serve", "--once", code=1)
    assert b"lease is held" in got
    (agent.home / "release-q").write_text("")
    got = finish(serving)
    assert json.loads(got)["executed"] == ["q"]
    assert state_of(f, "q") == "completed"
    got = f.sql("SELECT holder FROM specialist_service_leases")
    assert got == [(None,)]

    # A termination signal ends the pass, reaps the child, releases the lease
    # and leaves the next queued task unstarted.
    f.submit("u", workflow="agent")
    f.submit("v", workflow="agent")
    agent.script("stall", "u")
    launched_before = len(agent.launches())
    terminated = agent.start("serve", "--once")
    child = agent.launched("u", terminated)
    terminated.send_signal(signal.SIGTERM)
    got = finish(terminated, 1)
    assert b"cancelled" in got
    assert gone(child), child
    assert state_of(f, "u") == "failed" and dispatch_state(f, "u") == [("recovery_required", 3)]
    assert state_of(f, "v") == "queued" and dispatch_state(f, "v") == []
    assert len(agent.launches()) == launched_before + 1
    got = f.sql("SELECT holder FROM specialist_service_leases")
    assert got == [(None,)]


def store_cases(label, binary):
    f = Fixture(f"{label}-store", binary)
    tables = "SELECT count(*) FROM sqlite_master WHERE type='table' AND name LIKE 'specialist_%'"

    # A six table store reads unchanged and gains the four tables on the first write.
    f.submit("a")
    f.sql("DROP TRIGGER specialist_outbox_recipient")  # it names the metadata table
    f.sql("DROP TABLE specialist_intake_metadata")
    f.sql("DROP TABLE specialist_matrix_sends")
    f.sql("DROP TABLE specialist_provider_cursors")
    f.sql("DROP TABLE specialist_service_leases")
    before = f.dump()
    assert state_of(f, "a") == "queued"
    got = f.sql(tables)
    assert f.dump() == before and got == [(6,)]
    got = f.call("execute", "a")
    assert got == done_line(f, "a")
    got = f.sql(tables)
    assert got == [(10,)]

    # The submitted catalog revision is required, and it is found from another working directory.
    f.submit("b")
    bound = f.sql("SELECT revision_digest FROM specialist_task_catalog_bindings WHERE task_id='b'")[0][0]
    change = "UPDATE specialist_task_catalog_bindings SET revision_digest=? WHERE task_id='b'"
    f.sql(change, "0" * len(bound))
    before = f.dump()
    got = f.call("execute", "b", code=1)
    assert b"workflow selection failed" in got
    assert f.dump() == before
    f.sql(change, bound)
    other = f.job / "other"
    other.mkdir(mode=0o700)
    got = f.call("execute", "b", "--working-dir", str(other))
    assert got == line(
        {"dispatchId": "b", "state": "completed", "taskId": "b", "workingDir": str(other)})

    # A live lease refuses the pass without writes and an expired one is taken.
    f.sql("INSERT INTO specialist_service_leases VALUES('noko-specialist','other',7,'2999-01-01T00:00:00Z')")
    before = f.dump()
    got = f.call("serve", "--once", code=1)
    assert b"lease is held" in got
    assert f.dump() == before
    f.sql("UPDATE specialist_service_leases SET stale_after='2000-01-01T00:00:00Z'")
    f.call("serve", "--once")
    got = f.sql("SELECT holder,generation FROM specialist_service_leases")
    assert got == [(None, 8)]


def transport_cases(label, binary):
    f = Fixture(f"{label}-transport", binary)
    token = "synthetic-token-7f3a"
    matrix = {"homeserver": "http://127.0.0.1:8008", "accountId": "a", "localUserId": "u", "roomId": "r",
              "fixtureAccessToken": token}
    bad = [{"matrix": dict(matrix, homeserver=url)} for url in (
        "https://127.0.0.1:8008", "http://localhost:8008", "http://10.0.0.1:8008", "http://127.0.0.1",
        "http://127.0.0.1:0", "http://127.0.0.1:65536", "http://user@127.0.0.1:8008",
        "http://127.0.0.1:8008/?q=1")]
    bad += [{"matrix": dict(matrix, roomId=" ")}, {"matrix": dict(matrix, accessTokenEnvironment="TOKEN")},
            {"matrix": dict(matrix, fixtureAccessToken="")}, {"matrix": matrix, "wrike": {}}]
    path = f.wd / "transport.json"
    for config in [*bad, "{"]:
        path.write_text(config if isinstance(config, str) else json.dumps(config))
        reason = f.call("serve", "--once", "--transport-config", "transport.json", code=1)
        assert token.encode() not in reason, (config, reason)
    for url in ("http://127.0.0.1:8008", "http://[::1]:8008"):
        path.write_text(json.dumps({"matrix": dict(matrix, homeserver=url)}))
        reason = f.call("serve", "--once", "--transport-config", "transport.json", code=1)
        assert b"must be an HTTPS URL" in reason and token.encode() not in reason, reason
    # A bare serve keeps running, so only the mock form still refuses without --once.
    got = f.call("serve", "--mock-scenario", "x.json", code=1)
    assert b"--once" in got
    assert not (f.home / ".noko").exists()


REPLAY_MUTANTS = (("intake", "intake"), ("cancel", "racing"), ("version", "replay"), ("receipt", "replay"),
                          ("stale_finish", "cancel_race"))


def main():
    faults = fault_controls.wanted("verify:specialist-lifecycle", fault_controls.defines(
        "SPECIALIST_MUTANT", (row[0] for row in REPLAY_MUTANTS), f"{PKG}/replay"))
    for needed in ("quint", "lean", "odin"):
        if not shutil.which(needed):
            sys.exit(f"missing pinned tool {needed}")
    context = default()
    context.activate()
    RUN = context.run
    import_control(Path(__file__).resolve(), RUN / "import-control")
    for package in ("odin/specialist", "odin/specialistcli"):
        run(f"deps-{Path(package).name}", ["python", "-B", DEPS, package, "--forbid", "odin/cmd",
                                           "--forbid", "odin/catalog", "--forbid", "odin/adapter",
                                           "--forbid", "vendor/miko"])
    run("deps-host", ["python", "-B", DEPS, "odin/specialisthost", "--require", PKG, "--forbid", "odin/cmd",
                      "--forbid", "vendor/miko"])

    proof = ROOT / PKG / "proofs/Specialist.lean"
    for banned in ("sorry", "admit", "native_decide", "axiom "):
        assert not re.search(r"^\s*" + banned, proof.read_text(), re.M), banned
    run("lean-raven", [".raven/raven", "lean", "prove", proof])
    audit = run("lean-axioms", ["lean", proof])
    for theorem in ("cancel_consumes_eligibility", "settled_is_stable", "at_most_one_effect",
                    "launch_consumes_eligibility", "stale_finish_rejected_after_cancel"):
        assert f"Specialist.{theorem}" in audit, (theorem, audit)
    assert "warning" not in audit and "sorryAx" not in audit and "ofReduceBool" not in audit, audit

    for mode in check_modes.select(("none", "speed")):
        for package, count in NATIVE_TESTS.items():
            name = Path(package).name
            out = run(f"native-{name}-{mode}", ["odin", "test", package, "-vet", f"-o:{mode}",
                                                 "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
                                                 "-define:ODIN_TEST_THREADS=1", f"-out:{RUN}/{name}-{mode}"])
            assert re.search(rf"Finished {count} tests\b", out) and "successful" in out, out
        binary = RUN / f"noko-{mode}"
        run(f"build-{mode}", ["odin", "build", "odin/cmd/noko", "-vet",
                              "-vet-packages:main,specialist,specialistcli,specialisthost", f"-o:{mode}",
                              f"-out:{binary}"])
        run(f"link-{mode}", ["python", "-B", "odin/catalog/check_link.py", binary])
        cli_cases(mode, binary)
    context_control(RUN / "context-control", RUN / f"noko-{check_modes.select(('none', 'speed'))[0]}")

    model = f"{PKG}/model.qnt"
    run("quint-check", [".raven/raven", "quint", "check", model])
    traces = RUN / "itf"
    traces.mkdir()
    run("quint-runs", ["quint", "test", model, "--main=specialist_lifecycle", "--match=_run$", "--backend", "rust",
                       "--seed=12345", "--out-itf", f"{traces}/{{test}}.itf.json"])
    run("quint-invariant", ["quint", "run", model, "--main=specialist_lifecycle", "--invariant=inv",
                            "--max-samples=1000", "--max-steps=20", "--seed=12345", "--backend", "rust",
                            "--verbosity=1"])
    names = ("intake", "racing", "missing", "replay", "cancelled", "launch_finish", "cancel_race")
    replay = RUN / "replay"
    run("build-replay", ["odin", "build", f"{PKG}/replay", *check_modes.plain(), "-vet", f"-out:{replay}"])
    for name in names:
        run(f"replay-{name}", [replay, traces / f"{name}_run.itf.json"])
    for mutant, trace in REPLAY_MUTANTS if faults else ():
        binary = RUN / f"replay-{mutant}"
        run(f"build-{mutant}", ["odin", "build", f"{PKG}/replay", *check_modes.plain(), "-vet", f"-define:SPECIALIST_MUTANT={mutant}",
                                f"-out:{binary}"])
        out = run(f"reject-{mutant}", [binary, traces / f"{trace}_run.itf.json"], expect=1)
        assert "STATE_MISMATCH" in out, (mutant, out)
    for mode in check_modes.select(("none", "speed")):
        for cases in (execution_cases, agent_cases, store_cases, transport_cases):
            cases(mode, RUN / f"noko-{mode}")
    print("specialist lifecycle gate passed")


if __name__ == "__main__":
    main()
