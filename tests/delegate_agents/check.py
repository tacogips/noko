#!/usr/bin/env python3
"""Native checks of `noko send` and `noko drone` with fixture agents
(docs/migration/noko-delegate-agents.md, section 12).

Arguments: an absent or empty run directory and one or more noko binaries.
Every case has a private HOME and private folders below the run directory and
runs offline agents (fake.py). Expected values are literals from the design or
computed by Python from the fixture's own text. Every process group that a
fixture recorded is killed at the end and must be gone. With one binary argument
and NOKO_DELEGATE_CASES=D4,D7 only those cases run (used by mutations.py).
"""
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

RUN = Path(sys.argv[1]).resolve()
BINARIES = [Path(p).resolve() for p in sys.argv[2:] if p]  # the optimized build is empty outside a release check
ONLY = [c for c in os.environ.get("NOKO_DELEGATE_CASES", "").split(",") if c]
FAKE = (Path(__file__).resolve().parent / "fake.py").read_text(encoding="utf-8")
LIMIT = 1048576

failures = []
checked = 0
lock = threading.Lock()
groups = set()
worlds = []


def check(cond, what, detail=""):
    global checked
    with lock:
        checked += 1
        if not cond:
            failures.append(what)
            print(f"FAIL: {what} {str(detail)[:1500]}", flush=True)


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
        return subprocess.run([str(binary), *map(str, args)], cwd=cwd or self.work, env=self.env(),
                              capture_output=True, timeout=timeout, stdin=subprocess.DEVNULL)

    def start(self, binary, *args, cwd=None):
        proc = subprocess.Popen([str(binary), *map(str, args)], cwd=cwd or self.work, env=self.env(),
                                stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        self.processes.append(proc)
        return proc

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


def finish(proc, seconds=60):
    out, err = proc.communicate(timeout=seconds)
    return subprocess.CompletedProcess(proc.args, proc.returncode, out, err)


def note_groups(world):
    for agent in world.agents:
        for r in agent.records():
            if "pgid" in r:
                with lock:
                    groups.add(r["pgid"])


def group_gone(pgid):
    def gone():
        try:
            os.killpg(pgid, 0)
        except ProcessLookupError:
            return True
        except PermissionError:
            return False
        return False
    return wait(gone, 10.0)


def only_group(world, agent):
    launches = agent.launches()
    return launches[0]["pgid"] if launches else 0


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
        note_groups(world)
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
        note_groups(world)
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
    note_groups(world)
    check(r.returncode == 0 and agent.launches() and "stored-model-7" in agent.launches()[0]["argv"],
          "D3 the stored default reaches the agent", (r.returncode, r.stderr))


# --- D4: recorded before the launch ------------------------------------------

def d4(binary, tag):
    world = World(f"{tag}-d4")
    agent, args = world.claude()
    r = world.send(binary, "say it", args)
    note_groups(world)
    drone = drone_of(r.stderr)
    seen = [x["rows"] for x in agent.records() if "rows" in x]
    check(r.returncode == 0 and seen == [[[drone, 1]]], "D4 the row is Starting when the agent starts", (seen, r.stderr))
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
        note_groups(world)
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
        note_groups(world)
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
        note_groups(world)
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
        check(len(rows) == 1 and rows[0]["state"] == 4 and rows[0]["length"] == kept, label + " row", rows)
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
    note_groups(world)
    kinds = [json.loads(line)["type"] for line in r.stdout.decode().splitlines()]
    check(r.returncode == 1 and "truncated" in kinds and "completed" not in kinds, "D7 jsonl has no completed", kinds)


# --- D8: a killed owner is never launched again ------------------------------

def d8(binary, tag):
    world = World(f"{tag}-d8")
    agent, args = world.claude("stall")
    proc = world.start(binary, "send", "say it", "--authorize-launch", *args)
    check(wait(lambda: running(world)) and wait(lambda: agent.launches()), "D8 the drone runs")
    note_groups(world)
    proc.kill()
    finish(proc)
    drone = world.rows()[0]["id"]
    record, r = world.status(binary, drone)
    check(record.get("state") == "Unknown" and record.get("reason") == "owner_lost", "D8 owner lost", (record, r.stderr))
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
        check(wait(lambda: running(world)) and wait(lambda: any("child" in r for r in agent.records())),
              f"D9 {how} the drone runs")
        note_groups(world)
        group = only_group(world, agent)
        drone = world.rows()[0]["id"]
        if how == "command":
            cancel = world.noko(binary, "drone", "cancel", drone)
            check(cancel.returncode == 0 and cancel.stdout == b"Status: Cancelled\n", "D9 cancel command",
                  (cancel.returncode, cancel.stdout, cancel.stderr))
            r = finish(proc)
            check(r.returncode == 1 and f"drone {drone} ended: Cancelled".encode() in r.stderr, "D9 sender", r.stderr)
        else:
            proc.send_signal(signal.SIGINT)
            r = finish(proc)
            check(r.returncode == 1 and f"interrupted; drone {drone}".encode() in r.stderr, "D9 interrupt",
                  (r.returncode, r.stderr))
        record, _ = world.status(binary, drone)
        check(record.get("state") == "Cancelled", f"D9 {how} state", record.get("state"))
        check(group != 0 and group_gone(group), f"D9 {how} the process group is gone", group)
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
    check(wait(lambda: host.stderr.readline() == b"noko: send: host ready\n"), "D10 host ready")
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
    check(wait(lambda: running(world)), "D10 the host runs it")
    agent.release()
    follow = world.noko(binary, "drone", "status", drone, "--follow")
    note_groups(world)
    check(follow.returncode == 0 and follow.stdout == b"from the host" and b"Progress: Completed" in follow.stderr,
          "D10 follow", (follow.returncode, follow.stdout, follow.stderr))
    waiting = world.send(binary, "say it", args)
    note_groups(world)
    check(waiting.returncode == 0 and waiting.stdout == b"from the host", "D10 a waiting send through the host",
          (waiting.returncode, waiting.stderr))

    # A signal cancels what the host owns; a queued drone stays queued.
    agent_stall, stall_args = world.claude("stall")
    ids = []
    for _ in range(5):
        sent = world.send(binary, "say it", stall_args, "--detach", "--output", "json")
        ids.append(json.loads(sent.stdout)["drone_id"])
    check(wait(lambda: len(running(world)) == 4), "D10 four at once", world.rows())
    note_groups(world)
    host.send_signal(signal.SIGTERM)
    host = finish(host)
    check(host.returncode == 0, "D10 host exit", (host.returncode, host.stderr))
    states = sorted(r["state"] for r in world.rows() if r["id"] in ids)
    check(states == [0, 6, 6, 6, 6], "D10 cancelled and still queued", states)
    for launch in agent_stall.launches():
        check(group_gone(launch["pgid"]), "D10 the group is gone")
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
    check(wait(lambda: len(running(world)) == 2), "D11 both run", world.rows())
    note_groups(world)
    # The first line a sender prints names its own drone.
    first_id = drone_of(a.stderr.readline())
    cancel = world.noko(binary, "drone", "cancel", first_id)
    check(cancel.returncode == 0, "D11 cancel one", cancel.stderr)
    a = finish(a)
    second.release()
    b = finish(b)
    note_groups(world)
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
    check(wait(lambda: running(world)), "D12 the first drone runs")
    note_groups(world)
    first = world.rows()[0]["id"]
    for name, folder, extra, warned in (("same", base, [], True), ("nested", nested, [], True),
                                        ("sibling", sibling, [], False), ("read-only", base, ["--access", "read-only"],
                                                                          False)):
        agent, args = world.claude()
        r = world.send(binary, "say it", args, "--working-dir", folder, *extra)
        note_groups(world)
        line = f"noko: warning: drone {first} may also write to {folder}\n".encode()
        check(r.returncode == 0 and (line in r.stderr) == warned, f"D12 {name}", r.stderr)
    held.release()
    check(finish(owner).returncode == 0, "D12 the first drone completes")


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
    results = [finish(p) for p in procs]
    note_groups(world)
    check([r.returncode for r in results] == [0] * 4 and [r.stdout for r in results] == [b"n0", b"n1", b"n2", b"n3"],
          "D15 four direct sends", [(r.returncode, r.stderr) for r in results])
    check(all(len(a.launches()) == 1 for a, _ in agents) and all(r["state"] == 3 for r in world.rows()),
          "D15 one launch each", world.rows())
    fresh = World(f"{tag}-d15-detach")
    agents = [fresh.claude() for _ in range(4)]
    procs = [fresh.start(binary, "send", "say it", "--authorize-launch", *args, "--detach") for _, args in agents]
    results = [finish(p) for p in procs]
    check([r.returncode for r in results] == [1] * 4 and
          all(r.stderr == b"detach requires a persistent host\n" for r in results), "D15 detach without a host",
          [r.stderr for r in results])
    check(not fresh.store.exists(), "D15 no store folder")


# --- D16: host start and stop under load ----------------------------------------

def d16(binary, tag):
    world = World(f"{tag}-d16")
    agent, args = world.claude()
    stop = threading.Event()
    sent = []

    def sender():
        while not stop.is_set() and len(sent) < 60:
            r = world.send(binary, "say it", args, "--detach", "--output", "json")
            if r.returncode == 0:
                sent.append(json.loads(r.stdout)["drone_id"])
            elif r.stderr != b"detach requires a persistent host\n":
                check(False, "D16 a sender failed otherwise", r.stderr)
            time.sleep(0.05)

    threads = [threading.Thread(target=sender) for _ in range(2)]
    for t in threads:
        t.start()
    busy = []
    for i in range(10):
        host = world.start(binary, "send", "--serve")
        first = host.stderr.readline()
        if first != b"noko: send: host ready\n":
            busy.append(first)
        time.sleep(0.3)
        if i == 0:
            second = world.noko(binary, "send", "--serve")
            check(second.returncode == 1 and b"a send host is already running" in second.stderr, "D16 second host",
                  second.stderr)
        host.send_signal(signal.SIGINT)
        r = finish(host)
        check(r.returncode == 0, "D16 host exit", (r.returncode, r.stderr))
    stop.set()
    for t in threads:
        t.join()
    check(not busy, "D16 every host starts", busy)
    last = world.noko(binary, "send", "--serve", "--once", timeout=120)
    note_groups(world)
    check(last.returncode == 0, "D16 drain", last.stderr)
    rows = world.rows()
    check(sent and len(rows) == len(sent) and not [r for r in rows if r["state"] == 0], "D16 none stays queued",
          (len(sent), len(rows), [r["state"] for r in rows]))
    seen = [r["rows"] for r in agent.records() if "rows" in r]
    check(len(agent.launches()) <= len(rows), "D16 no drone is launched twice",
          (len(agent.launches()), len(rows), len(seen)))
    # Every completed drone was launched, and nothing was launched more often.
    completed = [r for r in rows if r["state"] == 3]
    check(len(agent.launches()) >= len(completed), "D16 completed drones were launched")


CASES = {"D1": d1, "D2": d2, "D3": d3, "D4": d4, "D5": d5, "D6": d6, "D7": d7, "D8": d8, "D9": d9,
         "D10": d10, "D11": d11, "D12": d12, "D13": d13, "D15": d15, "D16": d16}


def cleanup():
    for world in worlds:
        for proc in world.processes:
            if proc.poll() is None:
                proc.kill()
                proc.wait()
        note_groups(world)
    for pgid in groups:
        try:
            os.killpg(pgid, signal.SIGKILL)
        except (ProcessLookupError, PermissionError):
            pass
    left = [pgid for pgid in groups if not group_gone(pgid)]
    check(not left, "no fixture process group remains", left)


def main():
    assert BINARIES and (not RUN.exists() or not any(RUN.iterdir())), "usage: check.py EMPTY_DIR NOKO..."
    RUN.mkdir(parents=True, exist_ok=True)
    names = ONLY or list(CASES)
    jobs = []
    for i, binary in enumerate(BINARIES):
        jobs += [(name, binary, f"b{i}") for name in names]

    def one(job):
        name, binary, tag = job
        try:
            CASES[name](binary, tag)
        except Exception as error:  # A crashed case is a failure, not a skip.
            import traceback
            check(False, f"{name} raised", "".join(traceback.format_exception(error)))

    try:
        with ThreadPoolExecutor(max_workers=3) as pool:
            list(pool.map(one, jobs))
    finally:
        cleanup()
    print(f"delegate_agents: {checked} checks, {len(failures)} failures")
    for name in failures:
        print(f"  {name}")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
