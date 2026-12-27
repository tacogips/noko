#!/usr/bin/env python3
"""Real `noko research` and `noko mesh serve` processes with offline agents
(docs/migration/noko-research-mesh.md, section 11).

usage: check.py RUN_DIR SEED BINARY...

Every HOME, store and agent is a synthetic fixture below RUN_DIR. The agent is
odin/flowrun/tests/claude_fixture.py, which answers by the exact prompt. The
only network is the loopback address a served process announces. Expected
values are literals from the design or computed here. Every wait is for a row,
file or reply with a limit. NOKO_RESEARCH_MESH_CASES=R1,M2 runs only those.
"""
import hashlib
import importlib.util
import json
import os
import signal
import socket
import sqlite3
import subprocess
import sys
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.append(str(ROOT / "tests"))
import policy_cases
import owned  # noqa: E402
import verdicts  # noqa: E402
from private_scratch import private_scratch  # noqa: E402
RUN = Path(sys.argv[1]).resolve()
SEED = Path(sys.argv[2]).resolve()
BINARIES = [Path(p).resolve() for p in sys.argv[3:] if p]  # the optimized build is empty outside a release check
ONLY = os.environ.get("NOKO_RESEARCH_MESH_CASES", "")
TOKEN = "0123456789abcdef0123456789abcdef"
FINDINGS = "The cache entry was never invalidated."
PLAN = "Inspect the cache log"
# The fixture ends by the files of its own HOME (owned.FIXTURE_PRELUDE).
FIXTURE = owned.FIXTURE_PRELUDE + (ROOT / "odin/flowrun/tests/claude_fixture.py").read_text(encoding="utf-8")
LIMIT = 120.0

failures = []


def check(ok, what, detail=""):
    if not ok:
        failures.append(what)
        print(f"FAIL: {what} {str(detail)[:1500]}", flush=True)


def wait(predicate, seconds=LIMIT):
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        value = predicate()
        if value:
            return value
        time.sleep(0.02)
    return predicate()


def gone(pid):
    def dead():
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            return True
        return False
    return wait(dead, 30.0)


def interpreter_head():
    """A shebang that also works when the interpreter path has spaces."""
    exe = sys.executable
    if len(exe) < 100 and " " not in exe:
        return f"#!{exe}"
    return f'#!/bin/sh\n"exec" "{exe}" "$0" "$@"'


def launches_of(home):
    log = home / "launches.log"
    if not log.exists():
        return []
    return [json.loads(line) for line in log.read_text().splitlines() if line.endswith("}")]


def drone_rows(store):
    path = store / "drones.db"
    if not path.exists():
        return []
    con = sqlite3.connect(f"file:{path}?mode=ro", uri=True, timeout=30)
    try:
        return con.execute("SELECT id, state, reason FROM drones ORDER BY id").fetchall()
    finally:
        con.close()


def close_fixtures(home):
    """Ends the fixtures of one HOME for good. No PID of the log is signalled."""
    try:
        (home / "closed").touch()
        owned.wait_unlocked(home)
    except (OSError, owned.RaceFailed) as error:
        check(False, "fixture cleanup", repr(error))


# --- Research --------------------------------------------------------------

def research_module(binary, label):
    """The folders of tests/research/check.py, bound to one binary."""
    base = RUN / f"research-{label}"
    base.mkdir(mode=0o700)
    saved = sys.argv
    sys.argv = ["check.py", str(binary), str(binary), str(SEED), str(base)]
    try:
        spec = importlib.util.spec_from_file_location(f"research_env_{label}", ROOT / "tests/research/check.py")
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
    finally:
        sys.argv = saved
    return module


def drone_request(plan=PLAN):
    return json.dumps({"answer_markdown": "", "cited_doc_keys": [], "needs_research_drone": True, "research_plan": plan})


def final_answer(text):
    return json.dumps({"answer_markdown": text, "cited_doc_keys": [], "needs_research_drone": False, "research_plan": ""})


class Research:
    def __init__(self, module, binary, name):
        self.env = module.Env(name)
        self.binary = binary
        self.agent_home = self.env.root / "agenthome"
        # The environment's fixture, with the owned end of its processes.
        self.env.agent.write_text(f"{interpreter_head()}\n{FIXTURE}", encoding="utf-8")
        self.store = self.env.root / "home" / ".noko" / "nokoapp" / "drones"

    def script(self, rules, default):
        (self.agent_home / "script.json").write_text(json.dumps({"rules": rules, "default": default}))

    def run(self, *args):
        return self.env.run(*args, binary=self.binary)

    def threads(self):
        return self.env.rows().get("threads", [])


def plan_mode(launch):
    argv = launch["argv"]
    return argv[argv.index("--permission-mode") + 1] if "--permission-mode" in argv else ""


def r1(module, binary, label):
    r = Research(module, binary, "r1")
    r.script([], {"action": "reply", "text": final_answer("plain")})
    first = r.run("research", "evidence")
    check(first.returncode == 0, f"R1 ordinary question {label}", first.stderr)
    prompt = launches_of(r.agent_home)[0]["prompt"]
    check(prompt.count('"drone_outputs":[]') == 1, f"R1 first request {label}", prompt)
    second = prompt.replace('"drone_outputs":[]', '"drone_outputs":' + json.dumps([FINDINGS]))
    r.script([{"prompt": prompt, "action": "reply", "text": drone_request()},
              {"prompt": PLAN, "action": "reply", "text": FINDINGS},
              {"prompt": second, "action": "reply", "text": final_answer("The fix landed.")}],
             {"action": "exit", "code": 93})
    before = len(launches_of(r.agent_home))
    asked = r.run("research", "evidence", "--output", "json")
    check(asked.returncode == 0, f"R1 question with a drone {label}", asked.stderr)
    if asked.returncode != 0:
        return
    value = json.loads(asked.stdout)
    drones = [line[len("Drone: "):] for line in asked.stderr.splitlines() if line.startswith("Drone: ")]
    check(value["answer_markdown"] == "The fix landed.", f"R1 answer {label}", value)
    check(len(drones) == 1 and value["drone_refs"] == drones, f"R1 drone refs {label}", (drones, value))
    launched = launches_of(r.agent_home)[before:]
    check([item["prompt"] for item in launched] == [prompt, PLAN, second], f"R1 turn order {label}", launched)
    if len(launched) == 3:
        check(plan_mode(launched[1]) == "plan", f"R1 drone is read-only {label}", launched[1]["argv"])
    shown = json.loads(r.run("research", "show", value["thread_ref"], "--output", "json").stdout)
    turns = [(t["role"], t["drone_id"]) for t in shown["turns"]]
    check(turns == [("User", None), ("DroneRef", drones[0] if drones else None), ("Bot", None)],
          f"R1 stored turns {label}", turns)
    if drones:
        status = subprocess.run([str(binary), "drone", "status", drones[0], "--output", "json"],
                                env=r.env.variables(), cwd=r.env.root / "home", capture_output=True, text=True,
                                timeout=LIMIT)
        check(status.returncode == 0 and json.loads(status.stdout)["output"] == FINDINGS,
              f"R1 drone status {label}", (status.stdout, status.stderr))


def r2(module, binary, label):
    r = Research(module, binary, "r2")
    r.script([], {"action": "reply", "text": drone_request()})
    result = r.run("research", "evidence")
    check(result.returncode == 1 and "research round limit exceeded" in result.stderr, f"R2 limit {label}",
          result.stderr)
    drones = [launch for launch in launches_of(r.agent_home) if launch["prompt"] == PLAN]
    turns = len(launches_of(r.agent_home)) - len(drones)
    check(turns == 3 and len(drones) == 2, f"R2 three turns and two drones {label}", (turns, len(drones)))
    check(r.threads() == [], f"R2 no thread {label}")


def r3(module, binary, label):
    for action, message in (("error_result", "FailedError: "), ("exit", "Unknown: outcome_unknown")):
        r = Research(module, binary, f"r3-{action}")
        r.script([{"prompt": PLAN, "action": action, "code": 7}], {"action": "reply", "text": drone_request()})
        result = r.run("research", "evidence")
        check(result.returncode == 1 and f"research drone failed: {message}" in result.stderr,
              f"R3 message {action} {label}", result.stderr)
        check(len(drone_rows(r.store)) == 1, f"R3 one drone row {action} {label}", drone_rows(r.store))
        check(r.threads() == [], f"R3 no thread {action} {label}")


def r4(module, binary, label):
    r = Research(module, binary, "r4")
    r.script([{"prompt": PLAN, "action": "stall", "key": "drone"}], {"action": "reply", "text": drone_request()})
    child = subprocess.Popen([str(binary), "research", "evidence"], env=r.env.variables(), cwd=r.env.root / "home",
                             stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    try:
        started = wait(lambda: (r.agent_home / "launch-drone").exists())
        check(started, f"R4 drone started {label}")
        if started:
            child.send_signal(signal.SIGINT)
        out, err = child.communicate(timeout=LIMIT)
        check(child.returncode == 1 and out == "" and "cancelled" in err, f"R4 interrupt {label}", (out, err))
        rows = drone_rows(r.store)
        check([row[1] for row in rows] == [6], f"R4 the drone is Cancelled {label}", rows)
        drone = [launch for launch in launches_of(r.agent_home) if launch["prompt"] == PLAN]
        check(len(drone) == 1 and gone(drone[0]["pid"]), f"R4 the agent is gone {label}")
        check(r.threads() == [], f"R4 no thread {label}")
    finally:
        owned.reap([child], grace=0.0)
        close_fixtures(r.agent_home)


def r5(module, binary, label):
    r = Research(module, binary, "r5")
    r.store.mkdir(mode=0o755)
    r.store.chmod(0o755)
    r.script([], {"action": "reply", "text": drone_request()})
    result = r.run("research", "evidence")
    check(result.returncode == 1 and "research drone execution is unavailable" in result.stderr,
          f"R5 unsafe folder {label}", result.stderr)
    check(len(launches_of(r.agent_home)) == 1, f"R5 no drone launch {label}")
    check(r.threads() == [], f"R5 no thread {label}")


# --- Mesh ------------------------------------------------------------------

class Node:
    """A configured sub node below its own HOME, with a fixture agent."""

    def __init__(self, binary, label, name):
        self.binary = binary
        self.dir = RUN / f"mesh-{label}-{name}"
        self.dir.mkdir(mode=0o700)
        self.home, self.agent_home, self.work = (self.dir / d for d in ("home", "agent-home", "work"))
        for d in (self.home, self.agent_home, self.work):
            d.mkdir(mode=0o700)
        self.agent = self.dir / "claude"
        self.agent.write_text(f"{interpreter_head()}\n{FIXTURE}", encoding="utf-8")
        self.agent.chmod(0o700)
        self.database = self.home / ".noko" / "nokoapp" / "mesh" / "mesh.sqlite"
        self.servers = []
        self.script({})
        made = self.noko("mesh", "init", "--env-id", "sub-1", "--role", "sub", "--listen", "100.64.0.1:4000",
                         "--tailscale-socket", "/var/run/tailscale.sock")
        check(made.returncode == 0, f"mesh init {label} {name}", made.stderr)

    def script(self, rules):
        default = {"action": "exit", "code": 93}
        (self.agent_home / "script.json").write_text(
            json.dumps({"rules": [dict(rule, prompt=prompt) for prompt, rule in rules.items()], "default": default}))

    def env(self, **extra):
        env = {"PATH": "/usr/bin:/bin", "HOME": str(self.home), "TMPDIR": os.environ.get("TMPDIR", "/tmp")}
        env.update(extra)
        return {k: v for k, v in env.items() if v is not None}

    def noko(self, *args, **extra):
        return subprocess.run([str(self.binary), *args], env=self.env(**extra), cwd=self.work, capture_output=True,
                              text=True, timeout=LIMIT, stdin=subprocess.DEVNULL)

    def agent_args(self, model=True):
        args = ["mesh", "serve", "--authorize-launch", "--agent", "claude-code", "--executable", str(self.agent),
                "--home", str(self.agent_home), "--working-dir", str(self.work)]
        return args + (["--model", "fixture-model"] if model else [])

    def serve(self, agent=True, **extra):
        args = self.agent_args() if agent else ["mesh", "serve"]
        env = self.env(NOKO_MESH_LOCAL_BIND="127.0.0.1:0", NOKO_MESH_LOCAL_TOKEN=TOKEN, **extra)
        server = Server(self.binary, args, env, self.work)
        self.servers.append(server)
        return server

    def launches(self):
        return launches_of(self.agent_home)

    def query(self, sql, *args):
        con = sqlite3.connect(f"file:{self.database}?mode=ro", uri=True, timeout=30)
        try:
            return con.execute(sql, args).fetchall()
        finally:
            con.close()

    def result_of(self, task):
        rows = self.query("SELECT CAST(payload AS TEXT) FROM outbox WHERE message_key = ?", f"sub-result:{task}")
        return [json.loads(row[0]) for row in rows]

    def close(self):
        for server in self.servers:
            server.kill()
        close_fixtures(self.agent_home)


class Server:
    def __init__(self, binary, args, env, cwd):
        self.process = subprocess.Popen([str(binary), *args], env=env, cwd=cwd, stdin=subprocess.DEVNULL,
                                        stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        owned.reap_at_exit(self.process)

        def ready(process):
            line = owned.read_line(process.stdout, LIMIT).decode().strip()
            if not line.startswith("listening 127.0.0.1:"):
                raise AssertionError(f"server did not listen: {line!r}")
            self.port = int(line.rsplit(":", 1)[1])

        owned.started(self.process, ready)

    def raw(self, data):
        with socket.create_connection(("127.0.0.1", self.port), timeout=30) as sock:
            sock.sendall(data)
            reply = b""
            while True:
                chunk = sock.recv(65536)
                if not chunk:
                    break
                reply += chunk
        head, _, body = reply.partition(b"\r\n\r\n")
        return int(head.split()[1]), json.loads(body)

    def request(self, method, path, body="", tokens=(TOKEN,)):
        data = body.encode()
        headers = "".join(f"Authorization: Bearer {token}\r\n" for token in tokens)
        head = f"{method} {path} HTTP/1.1\r\n{headers}Content-Length: {len(data)}\r\n\r\n"
        return self.raw(head.encode() + data)

    def submit(self, task, payload):
        return self.request("POST", "/sub/task",
                            json.dumps({"task_id": task, "topic": "topic:ops", "payload": payload}))

    def status(self, task):
        return self.request("GET", f"/sub/task/{task}")[1]

    def terminal(self, task):
        def done():
            value = self.status(task)
            return value if value.get("status") == "terminal" else None
        return wait(done) or {}

    def exit(self):
        try:
            return self.process.wait(timeout=LIMIT)
        except subprocess.TimeoutExpired:
            return None

    def kill(self):
        owned.reap([self.process], grace=0.0)

    def crash(self):
        """SIGKILL with no chance to cancel or settle anything."""
        owned.crash(self.process)


def m1(node, label):
    node.script({"Run the tests": {"action": "reply", "text": FINDINGS}})
    server = node.serve()
    check(server.submit("t-1", "Run the tests") == (201, {"task_id": "t-1", "status": "pending"}),
          f"M1 accepted {label}")
    value = server.terminal("t-1")
    check(value.get("terminal_status") == "Completed" and value.get("output") == FINDINGS
          and value.get("output_bytes") == len(FINDINGS) and value.get("truncated") is False,
          f"M1 the task ran {label}", value)
    want = {"task_id": "t-1", "attempt_id": 1,
            "receipt": {"status": "Completed", "exit_code": None, "steps_completed": 1, "artifact_count": 0},
            "output": {"purpose": "output", "task_id": "t-1", "attempt_id": 1,
                       "sha256": hashlib.sha256(FINDINGS.encode()).hexdigest(), "byte_len": len(FINDINGS),
                       "media_type": "text/plain"},
            "patch": None, "epoch": 0}
    check(node.result_of("t-1") == [want], f"M1 one result record {label}", node.result_of("t-1"))


def m2(node, label):
    node.script({"Run the tests": {"action": "reply", "text": FINDINGS}})
    server = node.serve()
    body = json.dumps({"task_id": "t-1", "topic": "topic:ops", "payload": "Run the tests"})
    check(server.request("POST", "/sub/task", body, tokens=())[0] == 401, f"M2 no token {label}")
    check(server.request("POST", "/sub/launch", body, tokens=("x" * 32,))[0] == 401, f"M2 wrong token {label}")
    check(server.request("POST", "/sub/task", body, tokens=(TOKEN, TOKEN))[0] == 400, f"M2 repeated token {label}")
    check(server.request("GET", "/health", tokens=())[0] == 200, f"M2 health is open {label}")
    check(node.query("SELECT count(*) FROM sub_tasks") == [(0,)] and node.launches() == [],
          f"M2 nothing was accepted {label}")


def m3(node, label):
    node.script({"Wait": {"action": "stall", "key": "wait"}})
    first = node.serve()
    first.submit("t-1", "Wait")
    check(wait(lambda: (node.agent_home / "launch-wait").exists()), f"M3 the agent started {label}")
    first.crash()
    second = node.serve()
    value = second.terminal("t-1")
    check(value.get("terminal_status") == "Unknown" and value.get("reason") == "owner_lost",
          f"M3 the lost task is Unknown {label}", value)
    check(len(node.launches()) == 1, f"M3 one launch {label}", len(node.launches()))


def m4(node, label):
    node.script({"A": {"action": "gate", "key": "a", "text": "a done"},
                 "B": {"action": "gate", "key": "b", "text": "b done"}})
    plain = node.serve(agent=False, NOKO_MESH_SERVE_MAX_REQUESTS="2")
    for task, payload in (("t-a", "A"), ("t-b", "B")):
        check(plain.submit(task, payload)[0] == 201, f"M4 stored without an agent {label}")
    check(plain.exit() == 0, f"M4 the plain server ends {label}")
    server = node.serve()
    check(wait(lambda: (node.agent_home / "launch-a").exists()), f"M4 the oldest runs first {label}")
    check(server.status("t-b").get("status") == "pending" and not (node.agent_home / "launch-b").exists(),
          f"M4 never two at once {label}")
    (node.agent_home / "release-a").write_text("")
    check(wait(lambda: (node.agent_home / "launch-b").exists()), f"M4 the next one runs {label}")
    (node.agent_home / "release-b").write_text("")
    check(server.terminal("t-b").get("output") == "b done", f"M4 both finish {label}")
    check([launch["prompt"] for launch in node.launches()] == ["A", "B"], f"M4 order {label}")


def m5(node, label):
    node.script({"Wait": {"action": "stall", "key": "wait"}})
    server = node.serve()
    server.submit("t-1", "Wait")
    check(wait(lambda: (node.agent_home / "launch-wait").exists()), f"M5 the agent started {label}")
    reply = server.request("POST", "/sub/cancel", '{"task_id":"t-1"}')
    check(reply == (200, {"task_id": "t-1", "result": "cancel_pending"}), f"M5 cancel {label}", reply)
    value = server.terminal("t-1")
    check(value.get("terminal_status") == "Cancelled", f"M5 ends Cancelled {label}", value)
    launches = node.launches()
    check(len(launches) == 1 and gone(launches[0]["pid"]), f"M5 the agent is gone {label}")


def m6(node, label):
    first = node.serve()
    second = node.noko(*node.agent_args(), NOKO_MESH_LOCAL_BIND="127.0.0.1:0", NOKO_MESH_LOCAL_TOKEN=TOKEN)
    check(second.returncode == 1 and "a mesh agent host is already running" in second.stderr,
          f"M6 a second agent server {label}", (second.returncode, second.stderr))
    check(first.request("GET", "/health")[0] == 200, f"M6 the first still answers {label}")


def m7(node, label):
    node.script({"Wait": {"action": "stall", "key": "wait"}})
    server = node.serve()
    server.submit("t-1", "Wait")
    check(wait(lambda: (node.agent_home / "launch-wait").exists()), f"M7 the agent started {label}")
    server.process.send_signal(signal.SIGTERM)
    check(server.exit() == 0, f"M7 clean stop {label}")
    rows = node.query("SELECT t.status, r.terminal_status FROM sub_tasks t JOIN sub_runs r USING (task_id)")
    check(rows == [("terminal", "Cancelled")], f"M7 the task is Cancelled {label}", rows)


def m8(node, label):
    node.script({"Run the tests": {"action": "reply", "text": FINDINGS}})
    server = node.serve(NOKO_MESH_SERVE_MAX_REQUESTS="1")
    check(server.submit("t-1", "Run the tests")[0] == 201, f"M8 accepted {label}")
    check(server.exit() == 0, f"M8 exit after the accepted task {label}")
    rows = node.query("SELECT t.status, r.terminal_status FROM sub_tasks t JOIN sub_runs r USING (task_id)")
    check(rows == [("terminal", "Completed")] and len(node.result_of("t-1")) == 1,
          f"M8 completed and stored {label}", rows)


def files(node):
    return sorted(str(p.relative_to(node.home)) for p in node.home.rglob("*"))


def m9(node, label):
    before = files(node)
    for name, token, model, codes in (("missing token", None, True, (1,)), ("short token", "short", True, (1,)),
                                      ("missing model", TOKEN, False, (1, 2))):
        result = node.noko(*node.agent_args(model), NOKO_MESH_LOCAL_BIND="127.0.0.1:0", NOKO_MESH_LOCAL_TOKEN=token)
        check(result.returncode in codes and result.stdout == "", f"M9 {name} {label}",
              (result.returncode, result.stderr))
        check(files(node) == before, f"M9 {name} creates no file {label}", files(node))
        check(token is None or token not in result.stderr, f"M9 the token is not printed {label}")


RESEARCH = {"R1": r1, "R2": r2, "R3": r3, "R4": r4, "R5": r5, **policy_cases.cases(sys.modules[__name__])}
MESH = {"M1": m1, "M2": m2, "M3": m3, "M4": m4, "M5": m5, "M6": m6, "M7": m7, "M8": m8, "M9": m9}


def selected(cases, names):
    return {name: case for name, case in cases.items() if name in names}


def guarded(label, function, *args):
    try:
        function(*args)
    except Exception as error:  # a crash of a case is its failure
        check(False, label, repr(error))


def main():
    global RUN
    try:
        names = verdicts.selection(ONLY, [*RESEARCH, *MESH], "NOKO_RESEARCH_MESH_CASES")
    except verdicts.Rejected as error:
        sys.exit(str(error))
    if not BINARIES:
        sys.exit("research_mesh: no binary was given, so no case can run")
    os.umask(0o077)
    RUN.mkdir(mode=0o700, parents=True, exist_ok=True)
    assert not any(RUN.iterdir()), f"scratch is not empty: {RUN}"
    RUN = private_scratch(RUN)
    for index, binary in enumerate(BINARIES):
        label = f"b{index}"
        research = selected(RESEARCH, names)
        module = research_module(binary, label) if research else None
        for name, case in research.items():
            guarded(f"{name} {label}", case, module, binary, label)

        def mesh(item):
            name, case = item
            node = None
            try:
                node = Node(binary, label, name.lower())
                case(node, label)
            except Exception as error:  # a crash of a case is its failure
                check(False, f"{name} {label}", repr(error))
            finally:
                if node:
                    node.close()

        with ThreadPoolExecutor(max_workers=2) as pool:
            list(pool.map(mesh, selected(MESH, names).items()))
    if failures:
        print(f"research_mesh: {len(failures)} failures", flush=True)
        sys.exit(1)
    print("research_mesh CLI checks passed")


main()
