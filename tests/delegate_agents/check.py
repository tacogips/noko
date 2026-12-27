#!/usr/bin/env python3
"""Native checks of `noko send` and `noko drone` with fixture agents
(docs/migration/noko-delegate-agents.md, section 12).

usage: check.py [--cases D4,D7] EMPTY_DIR NOKO...

Without --cases every case runs for every binary and must complete; no
environment variable narrows that. --cases is for mutations.py and other
targeted runs. Every case has a private HOME and private folders below the run
directory and runs offline agents (fake.py). Expected values are literals from
the design or computed by Python from the fixture's own text. Every command is
an owned child. A fixture and its child hold a lock in the agent's folder and end
when that folder has the file `closed`, so their end is witnessed and no PID is
signalled. tests/adapters_test.py is the control of this ownership.

Exit 0 is a pass and exit 1 a run that completed and saw wrong behaviour. Exit 3
is an invalid run, which says nothing about the product: an unexpected signal,
a missing prerequisite, an exception, an incomplete case or a failed cleanup.
The last line, printed after the cleanup, is the record that mutations.py reads.
"""
import collections
import itertools
import json
import os
import shutil
import signal
import subprocess
import sys
import threading
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from tempfile import TemporaryDirectory

sys.path.append(str(Path(__file__).resolve().parents[1]))
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import owned  # noqa: E402
import verdicts  # noqa: E402

RUN = None  # the run folder, set by main
# One line that a command announces itself with.
LINE_SECONDS = 40.0
# A sender that is told to stop is inside one bounded command at most.
SENDER_SECONDS = 120.0
FAKE = (Path(__file__).resolve().parent / "fake.py").read_text(encoding="utf-8")
LIMIT = 1048576
RECORD = "delegate_agents: record "

failures = []
# What each failed check saw, for the verdict of a mutation control.
observations = []
# Why the run is not a verdict.
invalid = []
checked = 0
lock = threading.Lock()
worlds = []


class Missing(Exception):
    """A prerequisite of a case does not hold, so its checks would mean nothing."""


def check(cond, what, detail="", observed=None):
    global checked
    with lock:
        checked += 1
        if not cond:
            failures.append(what)
            observations.append({"check": what, "observed": observed})
            print(f"FAIL: {what} {str(detail)[:1500]}", flush=True)


def require(cond, what, detail=""):
    check(cond, what, detail)
    if not cond:
        raise Missing(what)


def spoil(why):
    with lock:
        invalid.append(why)
        print(f"INVALID: {why[:1500]}", flush=True)


def record(jobs, completed, binaries):
    """The final line: the cases, what failed with what it saw, and why the run
    would be invalid."""
    with lock:
        return RECORD + json.dumps({"binaries": binaries, "jobs": jobs, "completed": completed, "checks": checked,
                                    "failed": observations, "invalid": invalid}, sort_keys=True)


class Agent:
    """One fixture executable in its own private folder."""

    def __init__(self, world, kind, scenario="ok", answer=None, models=(), db=True, name=None):
        self.dir = world.dir / f"bin-{name or kind}-{len(world.agents)}"
        self.dir.mkdir(mode=0o700)
        self.exe = self.dir / kind
        interpreter = sys.executable
        head = f"#!{interpreter}" if len(interpreter) < 100 and " " not in interpreter else \
            f'#!/bin/sh\n"exec" "{interpreter}" "$0" "$@"'
        self.exe.write_text(f"{head}\n{FAKE}", encoding="utf-8")
        self.exe.chmod(0o700)
        self.cfg = {"scenario": scenario, "models": list(models)}
        if db:
            self.cfg["db"] = str(world.db)
        if answer is not None:
            path = self.dir / "answer.txt"
            path.write_bytes(answer.encode("utf-8"))
            self.cfg["answer_file"] = str(path)
        Path(f"{self.exe}.cfg").write_text(json.dumps(self.cfg))
        world.agents.append(self)

    def records(self):
        path = Path(f"{self.exe}.obs")
        if not path.exists():
            return []
        return [json.loads(line) for line in path.read_text().splitlines() if line.endswith("}")]

    def launches(self):
        return [r for r in self.records() if "argv" in r]

    def release(self):
        Path(f"{self.exe}.release").touch()

    def ended(self, seconds=10.0):
        """True once no fixture of this agent, nor a child of one, runs. Asked
        before World.close, so that a failed cancellation is not hidden."""
        if not (self.dir / "fixture.lock").exists():
            return False
        try:
            owned.wait_unlocked(self.dir, seconds)
        except owned.RaceFailed:
            return False
        return True


class World:
    def __init__(self, name):
        self.dir = RUN / name
        self.dir.mkdir(mode=0o700)
        self.home, self.work, self.agent_home = (self.dir / d for d in ("home", "work", "agent-home"))
        for d in (self.home, self.work, self.agent_home):
            d.mkdir(mode=0o700)
        self.store = self.home / ".noko" / "nokoapp" / "drones"
        self.db = self.store / "drones.db"
        self.agents = []
        self.processes = []
        with lock:
            worlds.append(self)

    def env(self):
        return {"PATH": "/usr/bin:/bin", "HOME": str(self.home), "TMPDIR": os.environ.get("TMPDIR", "/tmp")}

    def noko(self, binary, *args, cwd=None, timeout=90):
        done = subprocess.run([str(binary), *map(str, args)], cwd=cwd or self.work, env=self.env(),
                              capture_output=True, timeout=timeout, stdin=subprocess.DEVNULL)
        if done.returncode < 0:
            spoil(f"signal {-done.returncode} ended {args[:2]}")
        return done

    def start(self, binary, *args, cwd=None):
        proc = subprocess.Popen([str(binary), *map(str, args)], cwd=cwd or self.work, env=self.env(),
                                stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        self.processes.append(proc)
        return proc

    def line(self, proc):
        """The next stderr line of a started command, under one deadline, read
        from the pipe without a buffer, so that the rest stays for finish. A
        command that does not write one is reaped before this raises."""
        try:
            return owned.started(proc, lambda p: owned.read_line(p.stderr, LINE_SECONDS))
        except BaseException:
            self.processes.remove(proc)
            raise

    def finish(self, proc, seconds=60, killed=False):
        """Collects a started command once. With killed the caller ended it with
        SIGKILL, and no other end is expected."""
        self.processes.remove(proc)
        ended = owned.settle(proc, seconds)
        if ended.timed_out or ended.errors:
            raise owned.RaceFailed(owned.evidence("command", ended))
        if killed and ended.code != -signal.SIGKILL:
            spoil(f"the killed command ended with {ended.code}")
        elif not killed and ended.code < 0:
            spoil(f"signal {-ended.code} ended a held command")
        return subprocess.CompletedProcess(proc.args, ended.code, ended.out, ended.err)

    def reap(self):
        """Ends and collects the commands that are still held."""
        held, self.processes = self.processes, []
        return [error for left in owned.reap(held) for error in left.errors]

    def close(self):
        """The cleanup after every product check. Publishes the end to the
        fixtures of every agent, reaps the commands, then waits for the
        fixtures' exit. Returns what went wrong."""
        errors = []
        for agent in self.agents:
            owned.guarded(errors, f"close {agent.dir.name}", (agent.dir / "closed").touch)
        errors += self.reap()
        for agent in self.agents:
            owned.guarded(errors, f"fixtures of {agent.dir.name}", lambda: owned.wait_unlocked(agent.dir))
        return errors

    def claude(self, scenario="ok", answer=None, model="fixture-model", **kw):
        agent = Agent(self, "claude", scenario, answer, **kw)
        args = ["--agent", "claude-code", "--executable", agent.exe, "--home", self.agent_home, "--model", model]
        return agent, args

    def send(self, binary, text, args, *extra, **kw):
        return self.noko(binary, "send", text, "--authorize-launch", *args, *extra, **kw)

    def rows(self):
        import sqlite3
        if not self.db.exists():
            return []
        con = sqlite3.connect(f"file:{self.db}?mode=ro", uri=True, timeout=10)
        try:
            return [dict(zip(("id", "state", "reason", "length"), r)) for r in
                    con.execute("SELECT id, state, reason, length(answer) FROM drones ORDER BY id")]
        finally:
            con.close()

    def status(self, binary, drone, *extra):
        r = self.noko(binary, "drone", "status", drone, "--output", "json", *extra)
        return (json.loads(r.stdout)["record"] if r.returncode == 0 else {}), r


def drone_of(proc_stderr):
    for line in proc_stderr.decode("utf-8", "replace").splitlines():
        if line.startswith("Drone: "):
            return line[len("Drone: "):]
    return ""


def wait(predicate, seconds=40.0):
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        value = predicate()
        if value:
            return value
        time.sleep(0.05)
    return predicate()


def running(world):
    """True once a drone row reads Running (state 2)."""
    return [r for r in world.rows() if r["state"] == 2]


# --- D1 and D2: every agent answers, access default and stated -------------

def prepare(world, kind, level=None):
    """An agent of one profile and the send arguments for it."""
    model = "openrouter/fixture-model" if kind == "pi-rpc" else "fixture-model"
    exe_name = {"claude-code": "claude", "codex": "codex", "antigravity": "agy", "cursor": "cursor",
                "pi-rpc": "pi"}.get(kind, "acp")
    agent = Agent(world, exe_name, models=[model], name=kind)
    args = ["--agent", kind, "--executable", agent.exe, "--model", model]
    cwd = None
    if kind == "claude-code":
        args += ["--home", world.agent_home]
    elif kind == "codex":
        home = world.work / "codex-home"
        home.mkdir(mode=0o700, exist_ok=True)
        args += ["--home", home, "--working-dir", world.work]
    elif kind == "antigravity":
        args += ["--working-dir", world.work]
    if level:
        args += ["--access", level]
    return agent, args, model, cwd


KINDS = ["claude-code", "codex", "antigravity", "cursor", "pi-rpc", "cursor-acp", "kiro-acp", "opencode-acp",
         "muse-acp"]


def d1(binary, tag):
    for kind in KINDS:
        world = World(f"{tag}-d1-{kind}")
        agent, args, model, _ = prepare(world, kind)
        r = world.send(binary, "say it", args)
        name = agent.exe.name
        label = f"D1 {kind}"
        check(r.returncode == 0 and r.stdout == f"answer-of-{name}".encode(), label, (r.returncode, r.stdout, r.stderr))
        check(len(agent.launches()) == 1, label + " one launch", len(agent.launches()))
        wire = json.dumps(agent.records())
        check(model.split("/")[-1] in wire, label + " model on the wire", wire[:800])
        check(b"Progress: Completed" in r.stderr, label + " progress", r.stderr)


def d2(binary, tag):
    cases = [("claude-code", None, "bypassPermissions"), ("claude-code", "read-only", "plan"),
             ("codex", None, "danger-full-access"), ("codex", "read-only", "read-only"),
             ("pi-rpc", None, "bash,edit,find,grep,ls,read,write"), ("pi-rpc", "read-only", "find,grep,ls,read")]
    for i, (kind, level, expected) in enumerate(cases):
        world = World(f"{tag}-d2-{i}")
        agent, args, _, _ = prepare(world, kind, level)
        r = world.send(binary, "say it", args)
        label = f"D2 {kind} {level}"
        check(r.returncode == 0 and len(agent.launches()) == 1, label, r.stderr)
        if not agent.launches():
            continue
        argv = agent.launches()[0]["argv"]
        if kind == "claude-code":
            got = argv[argv.index("--permission-mode") + 1] if "--permission-mode" in argv else None
        elif kind == "pi-rpc":
            got = argv[argv.index("--tools") + 1] if "--tools" in argv else None
        else:
            start = next((x["stdin"] for x in agent.records() if '"thread/start"' in x.get("stdin", "")), "")
            got = expected if f'"sandbox":"{expected}"' in start else start
        check(got == expected, label + " level on the wire", got)


# --- D3: the model comes from --model or the stored default ------------------

def d3(binary, tag):
    world = World(f"{tag}-d3-none")
    agent = Agent(world, "claude")
    args = ["--agent", "claude-code", "--executable", agent.exe, "--home", world.agent_home]
    r = world.send(binary, "say it", args)
    check(r.returncode == 2 and r.stdout == b"" and b"needs a model" in r.stderr, "D3 no model", (r.returncode, r.stderr))
    check(not agent.launches() and not world.store.exists(), "D3 no model writes nothing")
    world = World(f"{tag}-d3-stored")
    agent = Agent(world, "claude")
    args = ["--agent", "claude-code", "--executable", agent.exe, "--home", world.agent_home]
    stored = world.noko(binary, "model", "default", "set", "--route", "claude-code", "stored-model-7")
    check(stored.returncode == 0, "D3 store a default", stored.stderr)
    r = world.send(binary, "say it", args)
    check(r.returncode == 0 and agent.launches() and "stored-model-7" in agent.launches()[0]["argv"],
          "D3 the stored default reaches the agent", (r.returncode, r.stderr))


# --- D4: recorded before the launch ------------------------------------------

def d4(binary, tag):
    world = World(f"{tag}-d4")
    agent, args = world.claude()
    r = world.send(binary, "say it", args)
    drone = drone_of(r.stderr)
    seen = [x["rows"] for x in agent.records() if "rows" in x]
    check(r.returncode == 0 and seen == [[[drone, 1]]], "D4 the row is Starting when the agent starts", (seen, r.stderr),
          {"seen": seen, "drone": drone, "launches": len(agent.launches())})
    rows = world.rows()
    check(len(rows) == 1 and rows[0]["state"] == 3, "D4 settled once as completed", rows)


# --- D5: output bytes --------------------------------------------------------

def d5(binary, tag):
    text = 'say "hi" \\ now\nline two\ttab \u2713'
    escaped = 'say \\"hi\\" \\\\ now\\nline two\\ttab \u2713'
    for fmt in ("text", "json", "jsonl"):
        world = World(f"{tag}-d5-{fmt}")
        agent, args = world.claude(answer=text)
        r = world.send(binary, "say it", args, "--output", fmt)
        lines = r.stderr.decode().splitlines()
        rows = world.rows()
        drone = rows[0]["id"] if rows else ""
        label = f"D5 {fmt}"
        check(r.returncode == 0, label, r.stderr)
        if fmt == "text":
            check(r.stdout == text.encode(), label + " stdout", r.stdout)
            check(lines[0] == f"Drone: {drone}" and lines[1] == "Progress: Starting" and
                  lines[-1] == "Progress: Completed", label + " stderr", lines)
        elif fmt == "json":
            want = f'{{"drone_id":"{drone}","output":"{escaped}"}}\n'.encode()
            check(r.stdout == want and lines == [f"Drone: {drone}"], label + " bytes", (r.stdout, lines))
            check(json.loads(r.stdout)["output"] == text, label + " parses")
        else:
            frames = [json.loads(line) for line in r.stdout.decode().splitlines()]
            check([f["type"] for f in frames][0] == "routing" and frames[-1] == {"drone_id": drone, "type": "completed"},
                  label + " frames", frames)
            check(r.stdout.decode().splitlines()[0] ==
                  f'{{"data":{{"drone_id":"{drone}","placement_node":"local","topic":"topic:general"}},"type":"routing"}}',
                  label + " routing bytes", r.stdout)
            check({"body": text, "type": "output"} in frames, label + " output frame")
            progress = [f for f in frames if f["type"] == "progress"]
            check(progress and sorted(progress[0]) == ["drone_id", "elapsed_ms", "events", "state", "type"],
                  label + " progress frame", progress)
        status = world.noko(binary, "drone", "status", drone)
        check(status.returncode == 0 and f"Status: Completed\n" in status.stdout.decode() and
              b"Attempt: 1\nPending escalations: 0\n" in status.stdout, label + " status text", status.stdout)
        listed = world.noko(binary, "drone", "list")
        check(listed.stdout == f"{drone} Completed topic:general\n".encode(), label + " list", listed.stdout)
        listed = json.loads(world.noko(binary, "drone", "list", "--output", "json", "--status", "completed").stdout)
        record = listed["drones"][0]
        check(sorted(record) == ["access", "access_source", "agent", "answer_bytes", "answer_total_bytes", "attempt",
                                 "cancel_requested", "created_at", "detail", "id", "model", "reason", "state", "topic",
                                 "truncated", "updated_at", "usage", "working_dir"], label + " record keys",
              sorted(record))
        check(record["access"] == "danger-full-access" and record["model"] == "fixture-model" and
              record["usage"].startswith("noko: claude usage"), label + " record values", record)
        follow = world.noko(binary, "drone", "status", drone, "--follow")
        check(follow.returncode == 0 and follow.stdout == text.encode(), label + " follow", follow.stdout)


# --- D6: failure and doubt ----------------------------------------------------

def d6(binary, tag):
    for scenario, state, number in (("fail", "FailedError", 5), ("tool_then_fail", "Unknown", 7)):
        world = World(f"{tag}-d6-{scenario}")
        agent, args = world.claude(scenario)
        r = world.send(binary, "say it", args)
        drone = drone_of(r.stderr)
        rows = world.rows()
        check(r.returncode == 1 and r.stdout == b"" and f"drone {drone} ended: {state}: ".encode() in r.stderr,
              f"D6 {scenario}", (r.returncode, r.stderr))
        check(len(agent.launches()) == 1 and len(rows) == 1 and rows[0]["state"] == number, f"D6 {scenario} row", rows)


# --- D7: the answer limit -----------------------------------------------------

def d7(binary, tag):
    texts = [("exact", "a" * LIMIT, LIMIT), ("over", "a" * (LIMIT + 1), LIMIT),
             ("char", "a" * (LIMIT - 1) + "\u20ac", LIMIT - 1)]
    for name, text, kept in texts:
        world = World(f"{tag}-d7-{name}")
        agent, args = world.claude(answer=text)
        r = world.send(binary, "say it", args)
        total = len(text.encode())
        rows = world.rows()
        label = f"D7 {name}"
        if total <= LIMIT:
            check(r.returncode == 0 and len(r.stdout) == total and rows[0]["state"] == 3, label,
                  (r.returncode, len(r.stdout), r.stderr[-400:]))
            continue
        drone = drone_of(r.stderr)
        want = f"noko: drone {drone}: answer truncated: {kept} of {total} bytes stored\n".encode()
        check(r.returncode == 1 and len(r.stdout) == kept and r.stdout == text.encode()[:kept] and want in r.stderr,
              label, (r.returncode, len(r.stdout), r.stderr[-400:]))
        check(len(rows) == 1 and rows[0]["state"] == 4 and rows[0]["length"] == kept, label + " row", rows,
              {"rows": rows})
        record, _ = world.status(binary, drone)
        check(record.get("truncated") is True and record.get("answer_total_bytes") == total, label + " record", record)
        js = world.noko(binary, "drone", "status", drone, "--follow", "--output", "jsonl")
        check(js.returncode == 2, label + " status has no jsonl", js.returncode)
        jsonl = world.noko(binary, "drone", "status", drone, "--follow", "--output", "json")
        check(jsonl.returncode == 1 and json.loads(jsonl.stdout)["truncated"] is True, label + " json",
              jsonl.stdout[:200])
    world = World(f"{tag}-d7-jsonl")
    agent, args = world.claude(answer="b" * (LIMIT + 2))
    r = world.send(binary, "say it", args, "--output", "jsonl")
    kinds = [json.loads(line)["type"] for line in r.stdout.decode().splitlines()]
    check(r.returncode == 1 and "truncated" in kinds and "completed" not in kinds, "D7 jsonl has no completed", kinds)


# --- D8: a killed owner is never launched again ------------------------------

def d8(binary, tag):
    world = World(f"{tag}-d8")
    agent, args = world.claude("stall")
    proc = world.start(binary, "send", "say it", "--authorize-launch", *args)
    require(wait(lambda: running(world)) and wait(lambda: agent.launches()), "D8 the drone runs")
    proc.kill()
    world.finish(proc, killed=True)
    drone = world.rows()[0]["id"]
    record, r = world.status(binary, drone)
    check(record.get("state") == "Unknown" and record.get("reason") == "owner_lost", "D8 owner lost", (record, r.stderr),
          {"code": r.returncode, "state": record.get("state"), "reason": record.get("reason")})
    host = world.noko(binary, "send", "--serve", "--once")
    check(host.returncode == 0, "D8 host pass", host.stderr)
    record, _ = world.status(binary, drone)
    check(record.get("state") == "Unknown" and len(agent.launches()) == 1, "D8 no second launch",
          (record.get("state"), len(agent.launches())))
    follow = world.noko(binary, "drone", "status", drone, "--follow")
    check(follow.returncode == 1 and b"the agent may still be running or may have finished" in follow.stderr,
          "D8 message", follow.stderr)


# --- D9: cancel ends the agent's process group --------------------------------

def d9(binary, tag):
    for how in ("command", "interrupt"):
        world = World(f"{tag}-d9-{how}")
        agent, args = world.claude("stall_with_child")
        proc = world.start(binary, "send", "say it", "--authorize-launch", *args)
        require(wait(lambda: running(world)) and wait(lambda: any("child" in r for r in agent.records())),
                f"D9 {how} the drone runs")
        drone = world.rows()[0]["id"]
        if how == "command":
            cancel = world.noko(binary, "drone", "cancel", drone)
            check(cancel.returncode == 0 and cancel.stdout == b"Status: Cancelled\n", "D9 cancel command",
                  (cancel.returncode, cancel.stdout, cancel.stderr),
                  {"code": cancel.returncode, "stdout": cancel.stdout.decode("utf-8", "replace")})
            r = world.finish(proc)
            check(r.returncode == 1 and f"drone {drone} ended: Cancelled".encode() in r.stderr, "D9 sender", r.stderr)
        else:
            proc.send_signal(signal.SIGINT)
            r = world.finish(proc)
            check(r.returncode == 1 and f"interrupted; drone {drone}".encode() in r.stderr, "D9 interrupt",
                  (r.returncode, r.stderr))
        record, _ = world.status(binary, drone)
        check(record.get("state") == "Cancelled", f"D9 {how} state", record.get("state"))
        check(agent.launches() and agent.ended(), f"D9 {how} the agent and its child are gone")
        check(len(agent.launches()) == 1, f"D9 {how} one launch")


# --- D10: detach, host, follow -------------------------------------------------

def d10(binary, tag):
    world = World(f"{tag}-d10-nohost")
    agent, args = world.claude()
    r = world.send(binary, "say it", args, "--detach")
    check(r.returncode == 1 and r.stderr == b"detach requires a persistent host\n" and r.stdout == b"",
          "D10 detach without a host", (r.returncode, r.stderr))
    check(not world.store.exists() and not agent.launches(), "D10 nothing is created")

    world = World(f"{tag}-d10-host")
    agent, args = world.claude("gate", answer="from the host")
    host = world.start(binary, "send", "--serve")
    require(world.line(host) == b"noko: send: host ready\n", "D10 host ready")
    second = world.noko(binary, "send", "--serve")
    check(second.returncode == 1 and b"a send host is already running" in second.stderr, "D10 one host", second.stderr)
    r = world.send(binary, "say it", args, "--detach", "--output", "json")
    check(r.returncode == 0, "D10 receipt", (r.returncode, r.stderr))
    receipt = json.loads(r.stdout)
    drone = receipt.get("drone_id", "")
    check(r.stdout == f'{{"drone_id":"{drone}","placement_node":"local","topic":"topic:general"}}\n'.encode(),
          "D10 receipt bytes", r.stdout)
    text = world.send(binary, "say it", args, "--detach", "--topic", "alpha")
    lines = text.stdout.decode().splitlines()
    check(lines[0] == "topic: topic:alpha" and lines[2] == "placement_node: local" and lines[1].startswith("drone_id: "),
          "D10 text receipt", lines)
    require(wait(lambda: running(world)), "D10 the host runs it")
    agent.release()
    follow = world.noko(binary, "drone", "status", drone, "--follow")
    check(follow.returncode == 0 and follow.stdout == b"from the host" and b"Progress: Completed" in follow.stderr,
          "D10 follow", (follow.returncode, follow.stdout, follow.stderr))
    waiting = world.send(binary, "say it", args)
    check(waiting.returncode == 0 and waiting.stdout == b"from the host", "D10 a waiting send through the host",
          (waiting.returncode, waiting.stderr))

    # A signal cancels what the host owns; a queued drone stays queued.
    agent_stall, stall_args = world.claude("stall")
    ids = []
    for _ in range(5):
        sent = world.send(binary, "say it", stall_args, "--detach", "--output", "json")
        ids.append(json.loads(sent.stdout)["drone_id"])
    check(wait(lambda: len(running(world)) == 4), "D10 four at once", world.rows())
    host.send_signal(signal.SIGTERM)
    host = world.finish(host)
    check(host.returncode == 0, "D10 host exit", (host.returncode, host.stderr))
    states = sorted(r["state"] for r in world.rows() if r["id"] in ids)
    check(states == [0, 6, 6, 6, 6], "D10 cancelled and still queued", states)
    check(len(agent_stall.launches()) == 4 and agent_stall.ended(), "D10 the agents are gone")
    queued = next(r["id"] for r in world.rows() if r["state"] == 0)
    cancel = world.noko(binary, "drone", "cancel", queued)
    check(cancel.returncode == 0 and cancel.stdout == b"Status: Cancelled\n" and len(agent_stall.launches()) == 4,
          "D10 cancel of a queued drone launches nothing", (cancel.stdout, len(agent_stall.launches())))


# --- D11: two drones are independent -----------------------------------------

def d11(binary, tag):
    world = World(f"{tag}-d11")
    first, first_args = world.claude("stall_with_child")
    second, second_args = world.claude("gate", answer="second done")
    a = world.start(binary, "send", "say it", "--authorize-launch", *first_args)
    b = world.start(binary, "send", "say it", "--authorize-launch", *second_args)
    require(wait(lambda: len(running(world)) == 2), "D11 both run", world.rows())
    # The first line a sender prints names its own drone.
    first_id = drone_of(world.line(a))
    cancel = world.noko(binary, "drone", "cancel", first_id)
    check(cancel.returncode == 0, "D11 cancel one", cancel.stderr)
    a = world.finish(a)
    second.release()
    b = world.finish(b)
    check(a.returncode == 1 and b.returncode == 0 and b.stdout == b"second done", "D11 the other still completes",
          (a.returncode, b.returncode, b.stderr))


# --- D12: shared folders -------------------------------------------------------

def d12(binary, tag):
    world = World(f"{tag}-d12")
    base = world.work / "p"
    nested = base / "sub"
    sibling = world.work / "pq"
    for d in (base, nested, sibling):
        d.mkdir(mode=0o700)
    held, held_args = world.claude("gate", answer="held")
    owner = world.start(binary, "send", "say it", "--authorize-launch", *held_args, "--working-dir", base)
    require(wait(lambda: running(world)), "D12 the first drone runs")
    first = world.rows()[0]["id"]
    for name, folder, extra, warned in (("same", base, [], True), ("nested", nested, [], True),
                                        ("sibling", sibling, [], False), ("read-only", base, ["--access", "read-only"],
                                                                          False)):
        agent, args = world.claude()
        r = world.send(binary, "say it", args, "--working-dir", folder, *extra)
        line = f"noko: warning: drone {first} may also write to {folder}\n".encode()
        check(r.returncode == 0 and (line in r.stderr) == warned, f"D12 {name}", r.stderr,
              {"code": r.returncode, "warned": line in r.stderr})
    held.release()
    check(world.finish(owner).returncode == 0, "D12 the first drone completes")


# --- D13: refusals cost nothing -----------------------------------------------

def d13(binary, tag):
    world = World(f"{tag}-d13")
    agent, args = world.claude()
    base = ["send", "say it", "--authorize-launch", *args]
    pi = Agent(world, "pi")
    link = world.dir / "link"
    link.symlink_to(agent.exe)
    cases = [
        (2, ["send", "say it", "--authorize-launch", "--agent", "openai", "--executable", agent.exe]),
        (2, ["send", "say it", "--agent", "claude-code", "--executable", agent.exe, "--home", world.agent_home]),
        (2, ["send", "say it", "--authorize-launch", "--agent", "claude-code", "--executable", agent.exe]),
        (2, ["send"]),
        (2, ["send", "x"]),
        (1, [*base, "--node", "far"]),
        (1, [*base, "--workflow", "w"]),
        (1, [*base, "--after", "0"]),
        (1, ["send", "say it", "--authorize-launch", "--agent", "pi-rpc", "--executable", pi.exe, "--model",
             "openrouter/m", "--access", "workspace-write"]),
        (1, ["send", "say it", "--authorize-launch", "--agent", "claude-code", "--executable", link, "--home",
             world.agent_home, "--model", "m"]),
        (1, ["send", "say it", "--authorize-launch", "--agent", "antigravity", "--executable", agent.exe, "--model",
             "m"]),
        (1, ["send", "say it", "--authorize-launch", "--agent", "codex", "--executable", agent.exe, "--home",
             world.agent_home, "--model", "m"]),
        (2, ["send", "say it", "--authorize-launch", "--agent", "claude-code", "--executable", agent.exe, "--home",
             world.agent_home, "--model", "-bad model"]),
    ]
    for code, argv in cases:
        r = world.noko(binary, *argv)
        check(r.returncode == code and r.stdout == b"", f"D13 exit {code} {argv[1:4]}", (r.returncode, r.stdout,
                                                                                        r.stderr))
    r = world.noko(binary, *cases[8][1])
    check(r.stderr == b"noko: send: access_unsupported route=pi-rpc agentSandbox=workspace-write\n",
          "D13 access message", r.stderr)
    check(not world.store.exists() and not agent.launches() and not pi.launches(), "D13 no store and no launch")
    r = world.noko(binary, "drone", "list")
    check(r.returncode == 0 and r.stdout == b"" and not world.store.exists(), "D13 list creates nothing",
          (r.returncode, r.stderr))
    r = world.noko(binary, "drone", "status", "019b5f0e-0000-7000-8000-000000000000")
    check(r.returncode == 1 and r.stderr == b"drone not found\n", "D13 unknown drone", r.stderr)


# --- D15: concurrent senders ----------------------------------------------------

def d15(binary, tag):
    world = World(f"{tag}-d15")
    agents = [world.claude(answer=f"n{i}") for i in range(4)]
    procs = [world.start(binary, "send", "say it", "--authorize-launch", *args, "--working-dir", world.work)
             for _, args in agents]
    results = [world.finish(p) for p in procs]
    check([r.returncode for r in results] == [0] * 4 and [r.stdout for r in results] == [b"n0", b"n1", b"n2", b"n3"],
          "D15 four direct sends", [(r.returncode, r.stderr) for r in results])
    check(all(len(a.launches()) == 1 for a, _ in agents) and all(r["state"] == 3 for r in world.rows()),
          "D15 one launch each", world.rows())
    fresh = World(f"{tag}-d15-detach")
    agents = [fresh.claude() for _ in range(4)]
    procs = [fresh.start(binary, "send", "say it", "--authorize-launch", *args, "--detach") for _, args in agents]
    results = [fresh.finish(p) for p in procs]
    check([r.returncode for r in results] == [1] * 4 and
          all(r.stderr == b"detach requires a persistent host\n" for r in results), "D15 detach without a host",
          [r.stderr for r in results])
    check(not fresh.store.exists(), "D15 no store folder")


# --- D16: host start and stop under load ----------------------------------------

def d16_launches(sent, rows, launched):
    """Judges the launches of accepted submissions. sent is (drone ID, private
    working dir) of each accepted one, rows the stored drones and launched the
    working dir of every launch that the fixture recorded."""
    identities = [drone for drone, _ in sent]
    check(bool(sent) and len(set(identities)) == len(sent), "D16 every accepted ID is its own", identities)
    check(sorted(r["id"] for r in rows) == sorted(identities), "D16 the stored drones are the accepted ones",
          (identities, [r["id"] for r in rows]))
    submitted = {folder: drone for drone, folder in sent}
    check(len(submitted) == len(sent), "D16 every submission has its own working dir", sent)
    counts = collections.Counter(submitted.get(folder) for folder in launched)
    check(None not in counts and all(n == 1 for n in counts.values()), "D16 no drone is launched twice",
          (launched, sent))
    # A drone that was cancelled before its start was never launched.
    check({r["id"] for r in rows if r["state"] == 3} <= set(counts), "D16 completed drones were launched",
          (rows, launched))


def d16(binary, tag, thread_factory=threading.Thread):
    world = World(f"{tag}-d16")
    agent, args = world.claude()
    stop = threading.Event()
    sent, broken, busy = [], [], []
    numbers = itertools.count()

    def sender():
        try:
            while not stop.is_set() and len(sent) < 60:
                # One working dir per submission names its launch.
                folder = world.work / f"s{next(numbers)}"
                folder.mkdir(mode=0o700)
                r = world.send(binary, "say it", args, "--working-dir", folder, "--detach", "--output", "json")
                if r.returncode == 0:
                    sent.append((json.loads(r.stdout)["drone_id"], os.path.realpath(folder)))
                elif r.stderr != b"detach requires a persistent host\n":
                    check(False, "D16 a sender failed otherwise", r.stderr)
                time.sleep(0.05)
        except Exception as error:  # Judged after the join.
            broken.append(repr(error))
            spoil(f"a D16 sender raised: {error!r}")

    threads = []
    try:
        for _ in range(2):
            thread = thread_factory(target=sender, daemon=True)
            thread.start()
            threads.append(thread)
        for i in range(10):
            host = world.start(binary, "send", "--serve")
            first = world.line(host)
            if first != b"noko: send: host ready\n":
                busy.append(first)
            time.sleep(0.3)
            if i == 0:
                second = world.noko(binary, "send", "--serve")
                check(second.returncode == 1 and b"a send host is already running" in second.stderr,
                      "D16 second host", second.stderr)
            host.send_signal(signal.SIGINT)
            r = world.finish(host)
            check(r.returncode == 0, "D16 host exit", (r.returncode, r.stderr))
    finally:
        stop.set()
        for thread in threads:
            thread.join(SENDER_SECONDS)
        alive = any(thread.is_alive() for thread in threads)
        check(not alive, "D16 the senders stop")
        errors = world.reap()
        check(not errors, "D16 the hosts are collected", errors)
        if alive or errors:
            spoil(f"D16 cleanup failed: {errors}")
    check(not broken, "D16 no sender raised", broken)
    check(not busy, "D16 every host starts", busy)
    last = world.noko(binary, "send", "--serve", "--once", timeout=120)
    check(last.returncode == 0, "D16 drain", last.stderr)
    rows = world.rows()
    check(sent and len(rows) == len(sent) and not [r for r in rows if r["state"] == 0], "D16 none stays queued",
          (len(sent), len(rows), [r["state"] for r in rows]))
    d16_launches(sent, rows, [os.path.realpath(r["cwd"]) for r in agent.launches()])


def edit_topic(world, binary, action, revision):
    topics = world.store.parent / "topics"
    result = world.noko(binary, "topic", action, "--store", topics, "--bot", "1", "--topic", "topic:side",
                        "--profile", "local", "--target", "local", "--operation", f"noko.topic.{action}",
                        "--write", "--expected", revision)
    require(result.returncode == 0, f"topic {action} committed", (result.stdout, result.stderr))


def create_side(world, binary):
    created = world.noko(binary, "topic", "create", "side")
    require(created.returncode == 0, "side topic created", (created.stdout, created.stderr))
    task = world.noko(binary, "board", "create", "--topic", "side", "--title", "Held fixture task", "--status", "todo")
    require(task.returncode == 0, "side board seeded", (task.stdout, task.stderr))


def topic_bytes(world):
    return (world.store.parent / "topics" / "topics.img").read_bytes()


def board_bytes(world):
    tasks = world.store.parent / "tasks"
    return {p.name: p.read_bytes() for p in tasks.glob("tasks.sqlite*") if p.is_file()}


def start_host(world, binary):
    host = world.start(binary, "send", "--serve")
    require(world.line(host) == b"noko: send: host ready\n", "topic test host ready")
    return host


def stop_host(world, host):
    host.send_signal(signal.SIGTERM)
    result = world.finish(host)
    check(result.returncode == 0, "topic test host reaped", (result.returncode, result.stderr))


def paused_send_direct(binary, tag):
    world = World(f"{tag}-paused-direct")
    create_side(world, binary)
    edit_topic(world, binary, "pause", 1)
    image, board = topic_bytes(world), board_bytes(world)
    agent, args = world.claude("gate", model=os.urandom(6).hex())
    agent.release()
    args += ["--topic", "side"]
    denied = world.send(binary, "paused implicit", args)
    check(denied.returncode == 1 and denied.stderr == b"noko: send: topic_inactive\n"
          and denied.stdout == b"" and not world.rows() and not agent.launches(),
          "paused implicit direct leaves no row", (denied.returncode, denied.stderr, world.rows()))
    host = start_host(world, binary)
    denied = world.send(binary, "paused local", args, "--local")
    rows = world.rows()
    seen = {"code": denied.returncode, "rows": rows, "launches": len(agent.launches())}
    check(denied.returncode == 1 and denied.stderr == b"noko: send: topic_inactive\n"
          and denied.stdout == b"" and not rows and not agent.launches(),
          "paused local leaves no row", (denied.stderr, seen), observed=seen)
    check(image == topic_bytes(world) and board == board_bytes(world), "paused direct leaves authority and board intact")
    stop_host(world, host)

    edit_topic(world, binary, "resume", 2)
    held, held_args = world.claude("gate", answer="once", model=os.urandom(6).hex())
    child = world.start(binary, "send", "fresh", "--authorize-launch", *held_args, "--topic", "side", "--local")
    drone = drone_of(world.line(child))
    require(drone and wait(lambda: held.launches() and running(world)), "fresh direct worker started")
    edit_topic(world, binary, "pause", 3)
    image = topic_bytes(world)
    current, _ = world.status(binary, drone)
    check(current.get("state") == "Running", "pause after start preserves readable running state", current)
    held.release()
    result = world.finish(child)
    check(result.returncode == 0 and result.stdout == b"once" and len(held.launches()) == 1 and held.ended(),
          "fresh direct completes once after pause", (result.returncode, result.stdout, result.stderr))
    check(not [r for r in world.rows() if r["state"] < 3] and image == topic_bytes(world)
          and board == board_bytes(world), "fresh direct settles and leaves authority and board intact")


def saturate_host(world, binary):
    host = start_host(world, binary)
    filler, args = world.claude("stall", model=os.urandom(6).hex())
    for _ in range(4):
        queued = world.send(binary, "occupy a slot", args, "--detach", "--output", "json")
        require(queued.returncode == 0, "one filler accepted", queued.stderr)
    require(wait(lambda: len(running(world)) == 4 and len(filler.launches()) == 4), "all host slots held")
    return host, filler


def paused_send_claim(binary, tag):
    for scenario in ("paused", "resumed", "owner", "revoked", "cancel"):
        world = World(f"{tag}-paused-claim-{scenario}")
        create_side(world, binary)
        target, args = world.claude("gate", answer="fresh", model=os.urandom(6).hex())
        target_work = world.dir / "target-work"
        target_work.mkdir(mode=0o700)
        args += ["--topic", "side", "--working-dir", target_work]
        denied = world.send(binary, "without host", args, "--detach")
        check(denied.returncode == 1 and denied.stderr == b"detach requires a persistent host\n"
              and not world.rows(), "detached target needs a host")
        host, filler = saturate_host(world, binary)
        waiting = None
        if scenario == "paused":
            waiting = world.start(binary, "send", "waiting target", "--authorize-launch", *args)
            drone = drone_of(world.line(waiting))
        else:
            queued = world.send(binary, "detached target", args, "--detach", "--output", "json")
            require(queued.returncode == 0, "detached target accepted", queued.stderr)
            drone = json.loads(queued.stdout)["drone_id"]
        require(drone and wait(lambda: any(r["id"] == drone and r["state"] == 0 for r in world.rows())),
                "target queued behind observed held workers", world.rows())

        expected = "topic_stale"
        if scenario in ("paused", "resumed", "cancel"):
            edit_topic(world, binary, "pause", 1)
        if scenario == "resumed":
            edit_topic(world, binary, "resume", 2)
        if scenario == "owner":
            import shutil
            topics = world.store.parent / "topics"
            topics.rename(topics.with_name("prior-topics"))
            shutil.copytree(topics.with_name("prior-topics"), topics)
            expected = "topic_wrong_owner"
        if scenario == "revoked":
            target.exe.chmod(0o600)
            expected = "launch_grant_invalid"
        if scenario == "cancel":
            cancelled = world.noko(binary, "drone", "cancel", drone)
            check(cancelled.returncode == 0 and cancelled.stdout == b"Status: Cancelled\n", "inactive queue is cancellable")
            expected = "cancelled"
        image, board = topic_bytes(world), board_bytes(world)
        if waiting is not None:
            first = running(world)[0]["id"]
            cancelled = world.noko(binary, "drone", "cancel", first)
            require(cancelled.returncode == 0, "one slot released for paused target", cancelled.stderr)
            result = world.finish(waiting)
            check(result.returncode == 1 and not result.stdout and b"topic_stale" in result.stderr,
                  "hosted wait sees refusal", (result.returncode, result.stdout, result.stderr))
            stop_host(world, host)
        else:
            stop_host(world, host)
            if scenario != "cancel":
                check(any(r["id"] == drone and r["state"] == 0 for r in world.rows()), "detached target survives stopped host")
            result = world.noko(binary, "send", "--serve", "--once")
            check(result.returncode == 0, "restarted host settled target", (result.returncode, result.stderr))
        require(filler.ended(), "saturation fixtures ended")
        rows = world.rows()
        row = next((r for r in rows if r["id"] == drone), {})
        seen = {"state": row.get("state"), "reason": row.get("reason"), "launches": len(target.launches())}
        check(row.get("state") == 6 and row.get("reason") == expected and not target.launches()
              and not [r for r in rows if r["state"] < 3],
              f"{scenario} claim withdraws without starting", seen, observed=seen)
        visible, status = world.status(binary, drone)
        check(status.returncode == 0 and visible.get("reason") == expected, "withdrawn row remains readable", visible)
        check(image == topic_bytes(world) and board == board_bytes(world), "claim preserves authority and board")
        if scenario == "resumed":
            host = start_host(world, binary)
            target.release()
            fresh = world.send(binary, "fresh", args)
            check(fresh.returncode == 0 and fresh.stdout == b"fresh" and len(target.launches()) == 1 and target.ended(),
                  "fresh hosted request completes once", (fresh.returncode, fresh.stdout, fresh.stderr))
            stop_host(world, host)
            rows = world.rows()
            check(any(r == row for r in rows) and not [r for r in rows if r["state"] < 3]
                  and image == topic_bytes(world) and board == board_bytes(world), "fresh request leaves stale refusal intact")


CASES = {"D1": d1, "D2": d2, "D3": d3, "D4": d4, "D5": d5, "D6": d6, "D7": d7, "D8": d8, "D9": d9,
         "D10": d10, "D11": d11, "D12": d12, "D13": d13, "D15": d15, "D16": d16}
TOPIC_CASES = {"paused_send_direct": paused_send_direct, "paused_send_claim": paused_send_claim}


def cleanup():
    errors = []
    for world in worlds:
        errors += world.close()
    check(not errors, "every command and fixture ended", errors)
    if errors:
        spoil(f"cleanup failed: {errors}")


def arguments(argv, environ):
    """Returns (run folder, binaries, case names) or refuses. argv has no
    program name."""
    if environ.get("NOKO_DELEGATE_CASES"):
        raise verdicts.Rejected("NOKO_DELEGATE_CASES is not read: every case runs; select with --cases")
    names = list(CASES)
    if argv[:1] == ["--cases"]:
        names = argv[1].split(",") if len(argv) > 1 else []
        if not names or len(set(names)) != len(names) or any(name not in CASES and name not in TOPIC_CASES for name in names):
            raise verdicts.Rejected(f"--cases needs known cases, each once: {names}")
        argv = argv[2:]
    if len(argv) < 2:
        raise verdicts.Rejected("usage: check.py [--cases D4,D7] EMPTY_DIR NOKO...")
    run = Path(argv[0]).resolve()
    # The optimized build is an empty argument outside a release check.
    binaries = [Path(p).resolve() for p in argv[1:] if p]
    if not binaries or not all(b.is_file() and os.access(b, os.X_OK) for b in binaries):
        raise verdicts.Rejected(f"missing executable: {argv[1:]}")
    if run.exists() and (not run.is_dir() or any(run.iterdir())):
        raise verdicts.Rejected(f"the run folder is not empty: {run}")
    return run, binaries, names


TOPIC_WITNESSES = (
    "pausedAdmission", "pausedDirectStart", "pausedClaim", "staleClaim", "pausedClaimedStart",
    "revokedStart", "replacedOwner", "cancelStarting", "startThenPause", "resumedProgress",
)


def topic_gate(environ):
    root = RUN.parent
    traces = [root / "traces" / f"{name}Test.itf.json" for name in TOPIC_WITNESSES]
    if not all(p.is_file() and p.stat().st_size for p in traces):
        raise verdicts.Rejected("one or more required topic witnesses are missing")
    with TemporaryDirectory(prefix="topic-verify-", dir=RUN) as home:
        env = dict(environ, HOME=home, TMPDIR=home, TMP=home, TEMP=home)

        def checked(command, *, env=env, required=None):
            done = subprocess.run(command, env=env, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                  stderr=subprocess.STDOUT, text=True, timeout=300)
            print(f"{list(map(str, command))} exit {done.returncode}\n{done.stdout.rstrip()}", flush=True)
            verdicts.succeeded(str(command[0]), done.returncode, done.stdout)
            if required is not None and required not in done.stdout:
                raise verdicts.Rejected(f"missing completed test verdict: {command}")

        checked([root / "replay", *traces], required=f"Replayed {len(traces)} traces")
        vet = ["-vet", "-vet-nil-deref", "-vet-uninitialized", "-vet-atomic-access"]
        name = "main.delegate_topic_guards_real_claim_copy_and_path_refusals"
        checked(["odin", "check", "odin/cmd/noko", *vet, "-vet-packages:main,delegate,delegatestore,topicstore"])
        for label, sanitizer in (("native", []), ("address", ["-sanitize:address"]), ("thread", ["-sanitize:thread"])):
            with TemporaryDirectory(prefix=f"topic-{label}-", dir=RUN) as isolated:
                isolated_env = dict(env, HOME=isolated, TMPDIR=isolated, TMP=isolated, TEMP=isolated,
                                    ASAN_OPTIONS="detect_stack_use_after_return=1")
                package = Path("odin/cmd/noko")
                extra_flags = []
                if label == "address":
                    # The production webcollect marker supplies the Darwin ASan symbol.
                    checkout = Path(__file__).resolve().parents[2]
                    source = Path(isolated).resolve() / "source"
                    shutil.copytree(checkout / "odin", source / "odin", symlinks=True,
                                    ignore=shutil.ignore_patterns(".raven", "*.bin", "proofs", "*_test.odin"))
                    for shared in ("vendor", "examples", "tests"):
                        (source / shared).symlink_to(checkout / shared)
                    for fixture in ("delegate_topic_darwin_test.odin", "records_owner_darwin_test.odin"):
                        shutil.copy2(checkout / package / fixture, source / package / fixture)
                    package = source / package
                    extra_flags = ["-define:NOKO_DELEGATE_TOPIC_WEB_ASAN=true"]
                checked(["odin", "test", package, "-debug", *check_modes.plain(), *sanitizer, *extra_flags,
                         "-vet", "-vet-packages:main,delegatestore,topicstore",
                         "-define:ODIN_TEST_THREADS=1", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
                         f"-define:ODIN_TEST_NAMES={name}", f"-out:{root / f'topic-{label}-test'}"],
                        env=isolated_env, required="Finished 1 test")


def main(argv, environ):
    global RUN
    try:
        RUN, binaries, names = arguments(argv, environ)
    except verdicts.Rejected as refusal:
        print(f"delegate_agents: {refusal}", file=sys.stderr)
        return 2
    RUN.mkdir(parents=True, exist_ok=True)
    if argv[:1] != ["--cases"]:
        names += list(TOPIC_CASES)
        try:
            topic_gate(environ)
        except (verdicts.Rejected, OSError, subprocess.TimeoutExpired) as error:
            spoil(f"topic verification prerequisites failed: {error}")
    handlers = CASES | TOPIC_CASES
    jobs = []
    for i, binary in enumerate(binaries):
        jobs += [(name, binary, f"b{i}") for name in names]
    completed = []

    def one(job):
        name, binary, tag = job
        try:
            handlers[name](binary, tag)
            completed.append(job)
        except Exception as error:  # A crashed case is a failure, not a skip.
            import traceback
            check(False, f"{name} raised", "".join(traceback.format_exception(error)))
            spoil(f"{name} {tag} raised {type(error).__name__}")

    try:
        # D16 runs two senders of its own, so it runs alone.
        with ThreadPoolExecutor(max_workers=2) as pool:
            list(pool.map(one, [job for job in jobs if job[0] != "D16"]))
        for job in jobs:
            if job[0] == "D16":
                one(job)
    finally:
        cleanup()
    missing = [f"{name} {tag}" for name, binary, tag in jobs if (name, binary, tag) not in completed]
    check(not missing, "every case completed", missing)
    if missing:
        spoil(f"incomplete cases: {missing}")
    print(f"delegate_agents: {len(completed)} of {len(jobs)} cases, {len(binaries)} binaries, {len(names)} cases each")
    print(f"delegate_agents: {checked} checks, {len(failures)} failures")
    for name in failures:
        print(f"  {name}")
    print(record([[name, tag] for name, _, tag in jobs], [[name, tag] for name, _, tag in completed], len(binaries)),
          flush=True)
    return 3 if invalid else 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:], os.environ))
