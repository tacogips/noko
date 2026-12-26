#!/usr/bin/env python3
"""Process journeys of agent workflows run by noko instances
(docs/migration/noko-instance-agents.md, section 9.2).

    python -B tests/instance_agents/check.py EMPTY_RUN_DIR BINARY [BINARY ...]

NOKO_INSTANCE_CASES=A2,A4 selects cases. Node settings are written through the
real public GraphQL server over loopback. Agents are offline fixtures
(fake.py). Every child has a private HOME below the run folder. Expected values
are literals or are computed here from the fixture's own text.
"""
import importlib.util
import json
import os
from pathlib import Path
import signal
import sqlite3
import subprocess
import sys
import threading
import time
from concurrent.futures import ThreadPoolExecutor

ROOT = Path(__file__).resolve().parents[2]
sys.path.append(str(ROOT / "tests"))
from private_scratch import private_scratch  # noqa: E402
import verdicts  # noqa: E402
HERE = Path(__file__).resolve().parent
RUN = Path(sys.argv[1]).resolve()
BINARIES = [Path(p).resolve() for p in sys.argv[2:] if p]
ONLY = os.environ.get("NOKO_INSTANCE_CASES", "")
FAKE = (HERE / "fake.py").read_text(encoding="utf-8")
LIMIT_SECONDS = 1800

# Distinct words, so a leak of a patch key or a configured value is visible.
NODE = "agentnode7q"
MODEL = "fixture-m"
OTHER_MODEL = "other-model-9z"
LITERAL = "literal-text-4k"

AGENT_RECORD = '{"id":"%s","kind":"agent"}' % NODE
SOURCE = ('{"format":"noko-local-v1","id":"report","entryStepId":"s","nodes":[{"id":"n","kind":"literal",'
          '"text":"%s"},%s],"steps":[{"id":"s","nodeId":"n"},{"id":"t","nodeId":"%s"}],"transitions":'
          '[{"fromStepId":"s","target":{"kind":"local","toStepId":"t"}}]}') % (LITERAL, AGENT_RECORD, NODE)
PATCHED = SOURCE.replace(AGENT_RECORD, '{"agentSandbox":"read-only","id":"%s","kind":"agent"}' % NODE)


def load_journey():
    spec = importlib.util.spec_from_file_location("instance_graphql_journey",
                                                  ROOT / "tests/instance_graphql_legacy/journey.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


journey = load_journey()
UPDATE, data, check, private_dir, private_file = (journey.UPDATE, journey.data, journey.check,
                                                  journey.private_dir, journey.private_file)

failures = []
printed = []  # (case, text) of every instance command
bases = []
lock = threading.Lock()


class Case:
    """One private instance store with an agent instance "nightly" at revision 1."""

    def __init__(self, work, binary, name, scenario="ok"):
        fx = journey.Fixture(work, binary, name)
        private_file(fx.project / "report.json", SOURCE)
        fx.catalog("import", "report", "report.json", "--request", os.urandom(16).hex(), "--reason", "fixture")
        self.fx, self.base, self.store = fx, fx.world.base, fx.store
        with lock:
            bases.append(self.base)
        self.work = private_dir(self.base / "work")
        self.agent_home = private_dir(self.base / "agent-home")
        self.bin = private_dir(self.base / "bin")
        self.definition = private_file(self.base / "agents.json", SOURCE)
        self.claude = self.launcher("claude", scenario)
        self.ok("create", "nightly", "--workflow", "report", "--definition", self.definition,
                "--display-name", "Nightly", "--if-revision", "0")

    def launcher(self, name, scenario="ok"):
        exe = self.bin / name
        interpreter = sys.executable
        head = f"#!{interpreter}" if len(interpreter) < 100 and " " not in interpreter else \
            f'#!/bin/sh\n"exec" "{interpreter}" "$0" "$@"'
        private_file(exe, f"{head}\n{FAKE}", 0o700)
        private_file(Path(f"{exe}.cfg"), json.dumps({"scenario": scenario}))
        return exe

    def argv(self, verb, identity, *rest):
        return [self.fx.world.binary, "instance", verb, "--store", str(self.store), "--profile", "default",
                "--scope", "user", "--identity", identity, *map(str, rest)]

    def command(self, verb, identity, *rest):
        done = subprocess.run(self.argv(verb, identity, *rest), env=self.fx.world.env, cwd=self.base,
                              stdin=subprocess.DEVNULL, capture_output=True, timeout=LIMIT_SECONDS)
        out, err = done.stdout.decode(), done.stderr.decode()
        with lock:
            printed.append((self.base, out + err))
        return done.returncode, out, err

    def ok(self, verb, identity, *rest, status=0):
        code, out, err = self.command(verb, identity, *rest)
        check(code == status and err == "", f"{verb}: exit {code} {err!r}")
        return json.loads(out)

    def refused(self, verb, identity, reason, *rest):
        code, out, err = self.command(verb, identity, *rest)
        check(code == 1 and out == "" and err == f"noko: instance: {reason}\n",
              f"{verb}: want {reason}, got {code} {err!r}")

    def configure(self, configuration):
        with self.fx.server() as server:
            data(server, UPDATE, {"i": {"identity": "nightly", "configuration": configuration}})
            server.stop()

    def reload(self, revision, identity="nightly", definition=None):
        return self.ok("reload", identity, "--if-revision", revision, "--definition",
                       definition or self.definition)

    def grant(self, *extra):
        return ["--authorize-launch", "--claude", self.claude, "--workdir", self.work, "--home",
                self.agent_home, *extra]

    def run_args(self, revision, grant):
        return ["--if-revision", revision, "--wait", *grant]

    def run(self, revision, grant=None, identity="nightly", status=0):
        return self.ok("run", identity, *self.run_args(revision, self.grant() if grant is None else grant),
                       status=status)

    def records(self, exe=None):
        path = Path(f"{exe or self.claude}.obs")
        if not path.exists():
            return []
        return [json.loads(line) for line in path.read_text().splitlines() if line.endswith("}")]

    def launches(self, exe=None):
        return [r["argv"] for r in self.records(exe) if "argv" in r]

    def image(self):
        return (self.store / "instances.img").read_bytes()

    def listing(self):
        return sorted(str(p.relative_to(self.store)) for p in self.store.rglob("*"))


def mode_of(argv):
    return argv[argv.index("--permission-mode") + 1] if "--permission-mode" in argv else None


def model_of(argv):
    return argv[argv.index("--model") + 1] if "--model" in argv else None


def a1(work, binary):
    c = Case(work, binary, "a1")
    c.reload("1")
    got = c.run("1")
    check(got["status"] == "completed" and got["sessionId"] == "1", f"run {got}")
    launches = c.launches()
    check(len(launches) == 1, "one launch")
    check(mode_of(launches[0]) == "bypassPermissions" and model_of(launches[0]) is None, f"argv {launches[0]}")
    stdin = "".join(r["stdin"] for r in c.records() if "stdin" in r)
    check(LITERAL in stdin, "the literal text reaches the agent")


def a2(work, binary):
    c = Case(work, binary, "a2")
    plain = c.reload("1")["planInstance"]
    c.configure({"nodePatches": {NODE: {"agentSandbox": "read-only"}}})
    patched = c.reload("2")["planInstance"]
    got = c.run("2")
    launches = c.launches()
    check(got["status"] == "completed" and len(launches) == 1 and mode_of(launches[0]) == "plan",
          f"read-only run {got} {launches}")
    manual = private_file(c.base / "patched.json", PATCHED)
    c.ok("create", "manual", "--workflow", "report", "--definition", manual, "--display-name", "Manual",
         "--if-revision", "0")
    by_hand = c.reload("1", "manual", manual)["planInstance"]
    check(patched == by_hand and patched != plain and got["planInstance"] == patched, "plan instances")


def a3(work, binary):
    c = Case(work, binary, "a3")
    c.configure({"nodePatches": {NODE: {"model": MODEL}}})
    c.reload("2")
    got = c.run("2")
    launches = c.launches()
    check(got["status"] == "completed" and len(launches) == 1 and model_of(launches[0]) == MODEL,
          f"model {got} {launches}")


def a4(work, binary):
    c = Case(work, binary, "a4")
    c.configure({"nodePatches": {NODE: {"model": MODEL}}})
    c.reload("2")
    before = (c.image(), c.listing())
    c.refused("run", "nightly", "NodeSettingConflict: model",
              *c.run_args("2", c.grant("--model", OTHER_MODEL)))
    check((c.image(), c.listing()) == before and c.launches() == [], "a refusal changed the store or launched")


def a5(work, binary):
    c = Case(work, binary, "a5")
    c.configure({"nodePatches": {NODE: {"executionBackend": "codex-agent", "model": MODEL}}})
    c.reload("2")
    c.refused("run", "nightly", "NodeSettingConflict: executionBackend", *c.run_args("2", c.grant()))
    codex = c.launcher("codex")
    root = private_dir(c.work / "codex-root")
    grant = ["--authorize-launch", "--workdir", c.work, "--default-profile", "codex",
             "--profile", "codex", codex, root, "--grant-model", MODEL]
    got = c.run("2", grant)
    check(got["status"] == "completed" and len(c.launches(codex)) == 1 and c.launches() == [], f"codex {got}")


def a6(work, binary):
    c = Case(work, binary, "a6")
    c.reload("1")
    c.configure({"nodePatches": {NODE: {"agentSandbox": "read-only"}}})
    c.refused("run", "nightly", "Stale", *c.run_args("1", c.grant()))
    c.refused("run", "nightly", "Unselected", *c.run_args("2", c.grant()))
    c.reload("2")
    check(c.run("2")["status"] == "completed", "run after reload")


def a7(work, binary):
    c = Case(work, binary, "a7")
    c.configure({"workingDirectory": str(c.work)})
    c.reload("2")
    check(c.run("2")["status"] == "completed", "equal working directory")
    c.configure({"workingDirectory": str(c.agent_home)})
    c.reload("3")
    c.refused("run", "nightly", "NodeSettingConflict: workingDirectory", *c.run_args("3", c.grant()))


def gone(pid):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return True
    return False


def wait_until(predicate, seconds):
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        if predicate():
            return True
        time.sleep(0.05)
    return False


def a8(work, binary):
    c = Case(work, binary, "a8", "stall")
    c.reload("1")
    process = subprocess.Popen(c.argv("run", "nightly", *c.run_args("1", c.grant())), env=c.fx.world.env,
                               cwd=c.base, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                               stderr=subprocess.PIPE, start_new_session=True)
    try:
        # The agent stalls for 40 seconds, so the cancel lands while it runs.
        check(wait_until(lambda: any("stdin" in r for r in c.records()), 30), "the agent did not start")
        answer = c.ok("cancel", "nightly", "--if-revision", "1", "--session", "1", "--reason", "operator stop")
        check(answer["cancellationRequested"] is True, f"cancel {answer}")
        out, err = process.communicate(timeout=LIMIT_SECONDS)
    finally:
        if process.poll() is None:
            os.killpg(process.pid, signal.SIGKILL)
            process.wait()
    with lock:
        printed.append((c.base, out.decode() + err.decode()))
    check(process.returncode == 1 and json.loads(out)["status"] == "cancelled", f"{process.returncode} {out!r}")
    rows = c.ok("executions", "nightly")
    check(rows == [{"sessionId": "1", "status": "cancelled", "exitCode": 1, "reason": "operator stop"}],
          f"history {rows}")
    agent = next(r for r in c.records() if "pid" in r)
    check(wait_until(lambda: gone(agent["pid"]), 10), "the agent survived the cancel")


def a9(work, binary):
    c = Case(work, binary, "a9", "fail")
    c.reload("1")
    got = c.run("1", status=1)
    check(got["status"] == "failed", f"run {got}")
    rows = c.ok("executions", "nightly")
    check([(r["status"], r["exitCode"]) for r in rows] == [("failed", 1)], f"history {rows}")


def selection_of(c):
    """The stored selection, read from a copy of the image."""
    copy = private_file(c.base / "selection-copy.db", c.image())
    connection = sqlite3.connect(copy)
    try:
        row = connection.execute("SELECT source,workflow_revision,plan_instance FROM selections "
                                 "WHERE identity='nightly'").fetchone()
    finally:
        connection.close()
        copy.unlink()
    return row


def a10(work, binary):
    plain = Case(work, binary, "a10-plain")
    plain.reload("1")
    old = selection_of(plain)
    check(bytes(old[0]) == SOURCE.encode(), "the unpatched selection stores the authored bytes")
    c = Case(work, binary, "a10")
    c.configure({"nodePatches": {NODE: {"agentSandbox": "read-only"}}})
    c.reload("2")
    # A binary that ignored settings would have stored the authored bytes.
    edited = private_file(c.base / "older.db", c.image())
    connection = sqlite3.connect(edited)
    try:
        connection.execute("UPDATE selections SET source=?,workflow_revision=?,plan_instance=? "
                           "WHERE identity='nightly'", old)
        connection.commit()
    finally:
        connection.close()
    private_file(c.store / "instances.img", edited.read_bytes())
    edited.unlink()
    c.refused("run", "nightly", "Unselected", *c.run_args("2", c.grant()))
    check(c.launches() == [], "a stale selection launched")


CASES = {"A1": a1, "A2": a2, "A3": a3, "A4": a4, "A5": a5, "A6": a6, "A7": a7, "A8": a8, "A9": a9,
         "A10": a10}


def one(job):
    name, work, binary = job
    try:
        CASES[name](work, binary)
        print("ok", name, binary.parent.name, flush=True)
    except Exception as error:
        with lock:
            failures.append(f"{name} {binary.parent.name}: {type(error).__name__}: {str(error)[:1500]}")
        print("FAIL", name, binary.parent.name, flush=True)


def a11():
    for base in bases:
        check(not list((base / "instances").glob("run-*.json")), f"a run file remains in {base.name}")
    for base, text in printed:
        for secret in (NODE, MODEL, OTHER_MODEL, str(base)):
            check(secret not in text, "a command printed a patch key, a configured value or a private path")


def main():
    try:
        selected = verdicts.selection(ONLY, list(CASES), "NOKO_INSTANCE_CASES")
    except verdicts.Rejected as error:
        sys.exit(str(error))
    if not BINARIES:
        sys.exit("instance_agents: no binary was given, so no case can run")
    RUN.mkdir(parents=True, exist_ok=True)
    fixtures = private_scratch(RUN)
    jobs = []
    for index, binary in enumerate(BINARIES):
        work = private_dir(fixtures / f"binary-{index}")
        jobs += [(name, work, binary) for name in selected]
    with ThreadPoolExecutor(max_workers=2) as pool:
        list(pool.map(one, jobs))
    # A11 holds for whatever ran.
    try:
        a11()
    except AssertionError as error:
        failures.append(f"A11: {error}")
    if failures:
        sys.exit("FAILED:\n" + "\n".join(failures))
    print(f"instance_agents: {len(jobs)} cases passed")


main()
