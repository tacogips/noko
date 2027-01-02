"""Gate of verify:specialist-serve (docs/migration/noko-specialist-serve.md).

Covers the settlement of cancelled unstarted jobs and `noko specialist serve`
without --once: the proof audit, native tests, both Quint models with production
replay and mutants, and the real CLI over private synthetic stores with the
scripted offline claude fixture. The store, catalog and process helpers come
from the specialist lifecycle gate.

Usage: check.py <noko binary>
"""
from concurrent.futures import ThreadPoolExecutor
import fcntl
import importlib.util
import json
import os
from pathlib import Path
import re
import shutil
import signal
import sqlite3
import subprocess
import sys
import time
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
sys.path.append(str(Path(__file__).resolve().parents[1]))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402
import owned  # noqa: E402
import verdicts  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
verdicts.refuse_optimized()
NOKO = None  # set by main from its argument

spec = importlib.util.spec_from_file_location("specialist_lifecycle_check",
                                              ROOT / "tests/specialist_lifecycle/check.py")
base = importlib.util.module_from_spec(spec)
spec.loader.exec_module(base)

PKG = "odin/specialist"
NATIVE_TESTS = {"odin/specialist": 20, "odin/specialisthost": 34}
LIMIT = 1800  # seconds, for every command and every wait
WORKERS = 2
MODE = b'{"mode":"durable_supervised_lanes"}\n'
LEASE = "SELECT holder,generation FROM specialist_service_leases WHERE name='noko-specialist'"


def run(label, cmd, expect=0):
    return base.run(label, cmd, expect=expect, timeout=LIMIT)


def until(what, predicate, service=None):
    """Polls one event. A service that ended meanwhile fails the wait."""
    deadline = time.monotonic() + LIMIT
    while time.monotonic() < deadline:
        value = predicate()
        if value:
            return value
        if service is not None:
            assert service.process.poll() is None, (what, service.process.returncode, service.errors())
        time.sleep(0.02)
    raise AssertionError(f"timed out waiting for {what}")


class Service:
    """One continuous serve. Its stderr goes to a file that can be polled."""

    def __init__(self, fixture, name, grant=()):
        self.fixture = fixture
        self.log = fixture.job / f"{name}.stderr"
        with open(self.log, "wb") as errors:
            self.process = subprocess.Popen([fixture.binary, "specialist", "serve", *grant], cwd=fixture.wd,
                                            env=fixture.env, stdin=subprocess.DEVNULL,
                                            stdout=subprocess.PIPE, stderr=errors)

    def errors(self):
        return self.log.read_bytes()

    def lease(self):
        """The lease row, or None. Read only: a plain connect would create an
        empty database with a mode that the store refuses."""
        try:
            db = sqlite3.connect(self.fixture.database.as_uri() + "?mode=ro", uri=True)
            try:
                return db.execute(LEASE).fetchone()
            finally:
                db.close()
        except sqlite3.OperationalError:
            return None

    def wait_leased(self):
        return until("the service lease", lambda: (self.lease() or (None,))[0], self)

    def end(self):
        out, _ = self.process.communicate(timeout=LIMIT)
        return self.process.returncode, out

    def stop(self, number=signal.SIGTERM):
        """A signal is the normal end."""
        self.process.send_signal(number)
        code, out = self.end()
        assert (code, out) == (0, MODE), (code, out, self.errors())
        got = self.fixture.sql(LEASE)
        assert got[0][0] is None

    def __enter__(self):
        return self

    def __exit__(self, *_):
        owned.reap([self.process])


def status(fixture, ident):
    return json.loads(fixture.call("status", ident))


def wait_state(service, ident, state):
    until(f"{ident} to be {state}", lambda: base.state_of(service.fixture, ident) == state, service)


def marker(service, agent, key):
    """The pid that the scripted claude writes when its turn starts."""
    path = agent.home / f"launch-{key}"
    return int(until(f"launch of {key}", lambda: path.exists() and path.read_text(), service))


def agent_fixture(name):
    fixture = base.Fixture(name, NOKO)
    return fixture, base.Agent(fixture)


def cancelled_before_start():
    f = base.Fixture("cancelled-before-start", NOKO)
    f.submit("a")
    reply = base.line({"owner": None, "state": "cancel_requested", "taskId": "a", "version": 1})
    got = f.call("cancel", "a")
    assert got == reply
    got = f.call("serve", "--once")
    assert got == base.line(
        {"acceptedInbound": [], "continuations": [], "deliveries": [], "executed": [],
         "mode": "durable_supervised_lanes"})
    settled = {"owner": None, "state": "cancelled", "taskId": "a", "version": 2}
    assert status(f, "a") == settled
    before = f.dump()
    f.call("execute", "a", code=1)
    f.call("cancel", "a", code=1)
    assert f.dump() == before
    got = f.sql("SELECT count(*) FROM specialist_dispatches")
    assert got == [(0,)]

    f.submit("b")
    f.call("cancel", "b")
    got = f.call("reconcile")
    assert got == base.line({"fenced": 0, "runningDispatchesRequireRecovery": 0})
    assert status(f, "b") == dict(settled, taskId="b")


def picks_up_new_jobs():
    f = base.Fixture("picks-up", NOKO)
    with Service(f, "serve") as service:
        service.wait_leased()
        for ident in ("m", "a"):  # "a" sorts before the job that already ran
            f.submit(ident)
            wait_state(service, ident, "completed")
        assert status(f, "m")["version"] == 3
        holder = f.sql(LEASE)
        time.sleep(6.5)  # longer than the five second term of the lease
        assert service.process.poll() is None, service.errors()
        got = f.call("serve", "--once", code=1)
        assert b"lease is held" in got
        got = f.sql(LEASE)
        assert got == holder
        f.submit("z")
        wait_state(service, "z", "completed")
        service.stop()
        assert service.errors() == b""


def cancel_while_busy():
    f, agent = agent_fixture("cancel-while-busy")
    agent.script("gate", "g")
    with agent, Service(f, "serve", agent.grant) as service:
        service.wait_leased()
        f.submit("g", workflow="agent")
        marker(service, agent, "g")
        f.submit("x")
        f.call("cancel", "x")
        (agent.home / "release-g").write_text("")
        wait_state(service, "g", "completed")
        wait_state(service, "x", "cancelled")
        assert base.dispatch_state(f, "x") == []
        service.stop()


def bad_jobs_do_not_stop_the_service():
    f, agent = agent_fixture("bad-jobs")
    agent.script("exit", "bad")
    with agent, Service(f, "serve", agent.grant) as service:
        service.wait_leased()
        f.submit("bad", workflow="agent")
        wait_state(service, "bad", "failed")
        f.submit("next")
        wait_state(service, "next", "completed")
        assert base.dispatch_state(f, "bad") == [("recovery_required", 3)]
        service.stop()
        lines = service.errors().splitlines()
        assert len([x for x in lines if x.startswith(b'specialist: job "bad" failed:')]) == 1, lines
        assert len(lines) == 1, lines


def job_cancelled_while_running():
    f, agent = agent_fixture("cancel-running")
    agent.script("stall", "c")
    with agent, Service(f, "serve", agent.grant) as service:
        service.wait_leased()
        f.submit("c", workflow="agent")
        child = marker(service, agent, "c")
        got = f.call("cancel", "c")
        assert got == base.line(
            {"owner": "specialist-runner", "state": "cancel_requested", "taskId": "c", "version": 3})
        until("the dispatch of c to need recovery",
              lambda: base.dispatch_state(f, "c") == [("recovery_required", 3)], service)
        assert base.gone(child), child
        f.submit("d")
        wait_state(service, "d", "completed")
        assert base.state_of(f, "c") == "cancel_requested"
        service.stop()
        assert service.errors() == b'specialist: job "c" cancelled\n', service.errors()


def held_without_grant():
    f, _ = agent_fixture("held")
    waits = b'specialist: job "h" waits: specialist workflow requires --authorize-launch\n'
    with Service(f, "serve") as service:
        service.wait_leased()
        f.submit("h", workflow="agent")
        until("h to be reported", lambda: waits in service.errors(), service)
        for ident in ("i", "j"):
            f.submit(ident)
            wait_state(service, ident, "completed")
        assert base.state_of(f, "h") == "queued" and base.dispatch_state(f, "h") == []
        f.call("cancel", "h")
        wait_state(service, "h", "cancelled")
        service.stop()
        assert service.errors() == waits, service.errors()


def signal_during_a_job():
    f, agent = agent_fixture("signals")
    agent.script("stall", "u")
    with agent, Service(f, "serve", agent.grant) as service:
        service.wait_leased()
        f.submit("u", workflow="agent")
        child = marker(service, agent, "u")
        f.submit("v")
        service.stop(signal.SIGTERM)
        assert base.gone(child), child
    assert base.state_of(f, "u") == "failed" and base.dispatch_state(f, "u") == [("recovery_required", 3)]
    assert base.state_of(f, "v") == "queued" and base.dispatch_state(f, "v") == []
    assert len(agent.launches()) == 1
    # The next service takes the queued job, then SIGINT ends it while idle.
    with Service(f, "again") as service:
        wait_state(service, "v", "completed")
        service.stop(signal.SIGINT)


def lost_lease():
    f = base.Fixture("lost-lease", NOKO)
    with Service(f, "serve") as service:
        service.wait_leased()
        f.sql("UPDATE specialist_service_leases SET holder='other',stale_after='2999-01-01T00:00:00Z'")
        taken = f.sql("SELECT * FROM specialist_service_leases")
        code, out = service.end()
        assert (code, out) == (1, b""), (code, out, service.errors())
        assert service.errors() == b"specialist: specialist service lease is held\n", service.errors()
        got = f.sql("SELECT * FROM specialist_service_leases")
        assert got == taken


def lease_lost_in_preflight():
    f = base.Fixture("lost-in-preflight", NOKO)
    f.submit("q")
    # The preflight reads the catalog, so a held writer lock keeps it waiting.
    with open(f.catalog_store / "catalog.lock", "rb") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        try:
            with Service(f, "serve") as service:
                service.wait_leased()
                f.sql("UPDATE specialist_service_leases SET holder='other',stale_after='2999-01-01T00:00:00Z'")
                taken = f.sql("SELECT * FROM specialist_service_leases")
                fcntl.flock(lock, fcntl.LOCK_UN)
                code, out = service.end()
                assert (code, out) == (1, b""), (code, out, service.errors())
        finally:
            fcntl.flock(lock, fcntl.LOCK_UN)
    assert base.state_of(f, "q") == "queued" and base.dispatch_state(f, "q") == []
    got = f.sql("SELECT * FROM specialist_service_leases")
    assert got == taken


def mock_needs_once():
    f = base.Fixture("mock-once", NOKO)
    got = f.call("serve", "--mock-scenario", "x.json", code=1)
    assert got == b"specialist: mock transport requires --once\n"
    assert not (f.home / ".noko").exists()


def proofs():
    proof = ROOT / PKG / "proofs/Specialist.lean"
    for banned in ("sorry", "admit", "native_decide", "axiom "):
        assert not re.search(r"^\s*" + banned, proof.read_text(), re.M), banned
    audit = run("lean-axioms", ["lean", proof])
    for theorem in ("settle_never_relaunches", "started_cancel_is_not_settled"):
        assert f"Specialist.{theorem}" in audit, (theorem, audit)
    assert "warning" not in audit and "sorryAx" not in audit and "ofReduceBool" not in audit, audit


def native(pool):
    # open_store refuses a root below a directory that others can write.
    os.environ.update(TMPDIR=str(base.FIXTURES), TMP=str(base.FIXTURES), TEMP=str(base.FIXTURES))

    def one(package, count, mode):
        name = Path(package).name
        out = run(f"native-{name}-{mode}", ["odin", "test", package, "-vet", f"-o:{mode}",
                                            "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
                                            "-define:ODIN_TEST_THREADS=1", f"-out:{base.RUN}/{name}-{mode}"])
        assert re.search(rf"Finished {count} tests\b", out) and "successful" in out, out

    jobs = [pool.submit(one, package, count, mode)
            for mode in check_modes.select(("none", "speed")) for package, count in NATIVE_TESTS.items()]
    for job in jobs:
        job.result()


def models():
    """Invariants, witnesses, production replay and one mutant per model."""
    models = (("model", "specialist_lifecycle", "replay", ("settle",)),
              ("service", "specialist_service", "service_replay", ("late", "takeover")))
    mutants = {"model": (("settle", "settle_started"),),
               "service": (("late", "late_mark"), ("takeover", "unfenced_claim"))}
    faults = fault_controls.wanted("verify:specialist-serve", [
        *fault_controls.defines("SPECIALIST_MUTANT", (name for _, name in mutants["model"]), f"{PKG}/replay"),
        *fault_controls.defines("SPECIALIST_MUTANT", (name for _, name in mutants["service"]), f"{PKG}/service_replay"),
    ])
    for model, module, replay_package, witnesses in models:
        path = f"{PKG}/{model}.qnt"
        traces = base.RUN / f"itf-{model}"
        traces.mkdir()
        run(f"quint-invariant-{model}", ["quint", "run", path, f"--main={module}", "--invariant=inv",
                                         "--max-samples=1000", "--max-steps=20", "--seed=12345",
                                         "--backend", "rust", "--verbosity=1"])
        run(f"quint-test-{model}", ["quint", "test", path, f"--main={module}", "--match=_run$", "--backend",
                                    "rust", "--seed=12345", "--out-itf", f"{traces}/{{test}}.itf.json"])
        clean = base.RUN / f"replay-{model}"
        run(f"build-replay-{model}", ["odin", "build", f"{PKG}/{replay_package}", *check_modes.plain(), "-vet",
                                      f"-out:{clean}"])
        for witness in witnesses:
            trace = traces / f"{witness}_run.itf.json"
            run(f"replay-{witness}", [clean, trace])
        for witness, mutant in mutants[model] if faults else ():
            trace = traces / f"{witness}_run.itf.json"
            broken = base.RUN / f"replay-{mutant}"
            run(f"build-{mutant}", ["odin", "build", f"{PKG}/{replay_package}", *check_modes.plain(), "-vet",
                                    f"-define:SPECIALIST_MUTANT={mutant}", f"-out:{broken}"])
            out = run(f"reject-{mutant}", [broken, trace], expect=1)
            assert "STATE_MISMATCH" in out, (mutant, out)


CASES = (cancelled_before_start, picks_up_new_jobs, cancel_while_busy, bad_jobs_do_not_stop_the_service,
         job_cancelled_while_running, held_without_grant, signal_during_a_job, lost_lease,
         lease_lost_in_preflight, mock_needs_once)


def main():
    global NOKO
    if len(sys.argv) != 2:
        sys.exit("usage: check.py <noko binary>")
    NOKO = Path(sys.argv[1]).resolve(strict=True)
    for needed in ("quint", "lean", "odin"):
        if not shutil.which(needed):
            sys.exit(f"missing pinned tool {needed}")
    context = base.default()
    context.activate()
    base.import_control(Path(__file__).resolve(), context.run / "import-control")
    base.context_control(context.run / "context-control", NOKO)
    with ThreadPoolExecutor(max_workers=WORKERS) as pool:
        proofs()
        native(pool)
        models()
        jobs = [(case.__name__, pool.submit(case)) for case in CASES]
        for name, job in jobs:
            job.result()
            print(f"ok   {name}", flush=True)
    print("specialist serve gate passed")


if __name__ == "__main__":
    main()
