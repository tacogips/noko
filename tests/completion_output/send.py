"""Darwin send delivery acceptance with private, offline native fixtures.

Run with the trusted project Python, -B, and a private empty run directory.
The binaries are the coordinator's existing CLI and scoped Odin test binary,
plus the offline forge and catalog consumer from the turn proposal gate.
No services or accounts outside the run directory are used.
"""

import argparse
import fcntl
import json
import os
from pathlib import Path
import re
import secrets
import signal
import sqlite3
import subprocess
import sys
import time
from contextlib import ExitStack, closing, contextmanager

TESTS = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(TESTS))
import owned
from delegate_agents.check import Agent
from turn_proposals.check import World as ProposalWorld

ANSWER = 'say "hi" \\ now\nline two\ttab ✓'
LIMIT = 1_048_576
LONG_ANSWER = "a" * (LIMIT - 1) + "€"
REQUEST = "offline acceptance"
ID = re.compile(r"[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}\Z")
TEST_NAME = "main.delegate_send_reports_incomplete_jsonl_through_launch"
WAIT = 20

STATE = {0: "Queued", 1: "Starting", 2: "Running", 3: "Completed", 4: "Truncated",
         5: "FailedError", 6: "Cancelled", 7: "Unknown"}
ROW_SQL = """SELECT id, topic, state, reason, detail, usage, cancel_requested,
                    events, elapsed_ms, answer, answer_total, text FROM drones ORDER BY id"""


def wire(frame):
    return json.dumps(frame, ensure_ascii=False, separators=(",", ":")).encode() + b"\n"


def envelope(kind, row):
    return wire({"data": {"drone_id": row["id"], "placement_node": "local", "topic": row["topic"]}, "type": kind})


def progress(row, state):
    return wire({"drone_id": row["id"], "elapsed_ms": row["elapsed_ms"],
                 "events": row["events"], "state": state, "type": "progress"})


def incomplete(row):
    return f'noko: send: incomplete JSONL output for drone {row["id"]}\n'.encode()


def ended_message(row):
    msg = f'drone {row["id"]} ended: {STATE[row["state"]]}'
    return msg + (f': {row["reason"]}' if row["reason"] else "")


def trailer(row):
    if row["state"] not in (3, 4):
        return wire({"message": ended_message(row), "type": "error"})
    output = wire({"body": row["answer"].decode(), "type": "output"})
    if row["state"] == 4:
        return output + wire({"drone_id": row["id"], "total_bytes": row["answer_total"], "type": "truncated"})
    return output + wire({"drone_id": row["id"], "type": "completed"})


def truncation(row):
    return (f'noko: drone {row["id"]}: answer truncated: '
            f'{len(row["answer"])} of {row["answer_total"]} bytes stored\n').encode()


def diagnostics(result, row, *, lost=False, extra=b""):
    expected = extra + (incomplete(row) if lost else b"")
    assert result.err == expected, (result.err, expected)


def await_event(predicate, label, proc=None):
    until = time.monotonic() + WAIT
    while time.monotonic() < until:
        if value := predicate():
            return value
        if proc is not None and proc.poll() is not None:
            break
        time.sleep(0.02)
    raise AssertionError(f"event missing: {label}")


class World:
    def __init__(self, path, binary):
        self.dir, self.binary = path, binary
        path.mkdir(mode=0o700)
        self.home, self.work, self.tmp = [self.directory(name) for name in ("home", "work", "tmp")]
        self.env = {"HOME": str(self.home), "PATH": "/usr/bin:/bin", "LC_ALL": "C",
                    **{key: str(self.tmp) for key in ("TMP", "TEMP", "TMPDIR")},
                    **{f"XDG_{key}_HOME": str(self.directory(f"xdg-{key.lower()}"))
                       for key in ("CONFIG", "DATA", "CACHE", "STATE")}}
        self.store = self.home / ".noko/nokoapp/drones"
        self.db = self.store / "drones.db"
        self.model = secrets.token_hex(8)
        self.agents = []
        self.processes = []
        self.read = {}
        self.proposal = None

    def directory(self, name):
        path = self.dir / name
        path.mkdir(mode=0o700)
        return path

    def prepare_preview(self, forge, consumer):
        class PrivateProposal(ProposalWorld):
            def execute(inner, args, *other, **kw):
                inner.env.update({key: value for key, value in self.env.items() if key.startswith("XDG_")})
                return super().execute(args, *other, **kw)

        self.proposal = p = PrivateProposal(self.directory("proposal"), self.binary, forge, consumer)
        self.env.update(p.env)
        self.home, self.work = p.home, p.project
        self.db, self.store = p.drones, p.drones.parent
        self.catalog_before = p.catalog_state()

    def fixture(self, scenario="gate", answer=ANSWER):
        agent = Agent(self, "claude", scenario=scenario, answer=answer)
        # The agent's own HOME is inside the private fixture directory.
        args = ("--authorize-launch", "--agent", "claude-code", "--executable", agent.exe,
                "--home", agent.dir, "--model", self.model, "--deadline-ms", "30000")
        return agent, args

    def start(self, name, *args, binary=None, stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=None):
        argv = [str(binary or self.binary), *map(str, args)]
        proc = subprocess.Popen(argv, cwd=self.work, env=self.env if env is None else env,
                                stdin=subprocess.DEVNULL, stdout=stdout, stderr=stderr, restore_signals=True)
        self.processes.append((name, proc))
        self.read[proc] = {"stdout": bytearray(), "stderr": bytearray()}
        return proc

    def line(self, proc, stream="stdout"):
        prefix = self.read[proc][stream]
        try:
            chunk = owned.read_line(getattr(proc, stream), WAIT)
        except owned.NotReady as error:
            prefix.extend(error.read)
            raise
        prefix.extend(chunk)
        return chunk

    def log(self, name, proc, result):
        (self.dir / f"{name}.stdout").write_bytes(self.read[proc]["stdout"] + result.out)
        (self.dir / f"{name}.stderr").write_bytes(self.read[proc]["stderr"] + result.err)
        (self.dir / f"{name}.json").write_text(json.dumps({
            "argv": proc.args, "exit": result.code, "timedOut": result.timed_out, "errors": result.errors
        }) + "\n")

    def finish(self, name, proc):
        result = owned.settle(proc, WAIT + 15)
        self.log(name, proc, result)
        assert not result.errors and not result.timed_out and result.code >= 0, (name, result)
        return result

    def run(self, name, *args):
        return self.finish(name, self.start(name, *args))

    def host(self):
        host = self.start("host", "send", "--serve")
        ready = self.line(host, "stderr")
        assert ready == b"noko: send: host ready\n", ready
        return host

    def stop_host(self, host):
        host.send_signal(signal.SIGTERM)
        result = self.finish("host", host)
        assert result.code == 0 and result.out == b"", result

    def rows(self):
        if not self.db.exists():
            return []
        with closing(sqlite3.connect(self.db.as_uri() + "?mode=ro", uri=True, timeout=2)) as db:
            db.row_factory = sqlite3.Row
            # The file may have just been created by the other process.
            if not db.execute("SELECT 1 FROM sqlite_master WHERE name='drones'").fetchone():
                return []
            return [dict(row) for row in db.execute(ROW_SQL)]

    def single(self):
        rows = self.rows()
        assert len(rows) == 1 and ID.fullmatch(rows[0]["id"]), rows
        return rows[0]

    def running(self, agent, proc=None):
        row = await_event(lambda: next((r for r in self.rows() if r["state"] == 2 and r["events"] > 0), None),
                          "Running with stored events", proc)
        assert proc is None or proc.poll() is None, "waiter exited with a live worker"
        assert agent.launches(), "Running without the fixture launch"
        assert not Path(f"{agent.exe}.release").exists()
        with (self.store / f'run-{row["id"]}.lock').open("rb") as lock:
            try:
                fcntl.flock(lock, fcntl.LOCK_SH | fcntl.LOCK_NB)
            except BlockingIOError:
                pass
            else:
                raise AssertionError("Running without the owner lock")
        return row

    def released(self):
        assert not list(self.store.glob("run-*.lock")), "run lock leaf survived owner release"
        lock = self.store / "host.lock"
        if lock.exists():
            with lock.open("rb") as handle:
                fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)

    def reopen(self, agent, *, launches=1):
        before = self.rows()
        def admissions():
            with closing(sqlite3.connect(self.db.as_uri() + "?mode=ro", uri=True)) as db:
                return db.execute("SELECT id, grant FROM launch_evidence ORDER BY id").fetchall()
        grants = admissions()
        assert [drone for drone, _ in grants] == [row["id"] for row in before]
        assert all(grant for _, grant in grants)
        self.released()
        checked = self.run("replay-host", "send", "--serve", "--once")
        assert checked.code == 0, checked
        listed = self.run("reopen-list", "drone", "list", "--output", "json")
        assert listed.code == 0
        assert {r["id"] for r in json.loads(listed.out)["drones"]} == {r["id"] for r in before}
        for i, row in enumerate(before):
            seen = self.run(f"reopen-status-{i}", "drone", "status", row["id"], "--output", "json")
            assert seen.code == 0, seen
            value = json.loads(seen.out)
            record = value["record"]
            assert (record["id"], record["attempt"], record["state"], record["usage"]) == (
                row["id"], 1, STATE[row["state"]], row["usage"])
            assert (record["answer_bytes"], record["answer_total_bytes"]) == (len(row["answer"]), row["answer_total"])
            assert value["output"] == (row["answer"].decode() if row["state"] in (3, 4) else None)
            expected = {"elapsed_ms": row["elapsed_ms"], "events": row["events"]}
            assert value["latest_progress"] == (expected if any(expected.values()) else None)
        assert len(agent.launches()) == launches, agent.records()
        assert self.rows() == before, "reopen changed durable state"
        assert admissions() == grants, "reopen changed admission evidence"
        self.released()

    def close(self):
        errors = []
        for agent in self.agents:
            owned.guarded(errors, "close fixture", (agent.dir / "closed").touch)
        pending = [(name, proc) for name, proc in self.processes if owned.collected(proc) is None]
        for (name, proc), result in zip(pending, owned.reap([proc for _, proc in pending], grace=0.0)):
            self.log(name, proc, result)
            errors.extend(result.errors)
        for agent in self.agents:
            owned.guarded(errors, "wait for fixture exit", lambda: owned.wait_unlocked(agent.dir))
        assert not errors, errors


@contextmanager
def world(root, name, binary):
    case = World(root / name, binary)
    try:
        yield case
    finally:
        case.close()


@contextmanager
def output_fds(world, loss):
    with ExitStack() as stack:
        def broken():
            reader, writer = os.pipe()
            stack.callback(os.close, writer)
            os.close(reader)
            return writer

        if loss == "readonly":
            leaf = world.dir / "stdout.readonly"
            leaf.write_bytes(b"sentinel\n")
            with leaf.open("rb") as handle:
                yield handle, subprocess.PIPE
            assert leaf.read_bytes() == b"sentinel\n"
        elif loss == "both":
            yield broken(), broken()
        elif loss == "closed":
            yield broken(), subprocess.PIPE
        else:
            yield subprocess.PIPE, subprocess.PIPE


def through_running(world, proc, prefix=b""):
    while len(prefix) < 4096:
        frame = world.line(proc)
        prefix += frame
        if json.loads(frame).get("state") == "Running":
            return prefix
    raise AssertionError("no observed Running progress frame")


def check_progress(raw, row, *, direct=False):
    """Check exact encoding, schemas, state transitions and persisted counters."""
    frames = raw.splitlines(keepends=True)
    snapshots = [json.loads(chunk) for chunk in frames]
    states = [f["state"] for f in snapshots]
    order = ["Starting", "Running"] if direct else ["Queued", "Starting", "Running"]
    if row["state"] >= 3:
        order.append(STATE[row["state"]])
    assert states == [s for s in order if s in states], states
    if direct:
        assert states and states[0] == "Starting", states
    prior = (0, 0)
    for raw_frame, frame in zip(frames, snapshots):
        now = frame["events"], frame["elapsed_ms"]
        assert all(type(n) is int and n >= 0 for n in now)
        assert all(a <= b <= c for a, b, c in zip(prior, now, (row["events"], row["elapsed_ms"])))
        assert raw_frame == progress({**row, "events": now[0], "elapsed_ms": now[1]}, frame["state"]), frame
        if frame["state"] == "Running":
            assert now[0] > 0
        if frame["state"] == STATE[row["state"]] and row["state"] >= 3:
            assert now == (row["events"], row["elapsed_ms"]), (frame, row)
        prior = now
    return states


def complete_wire(data, row, *, direct, held=True, tail=None):
    route = envelope("routing", row)
    tail = trailer(row) if tail is None else tail
    assert data.startswith(route) and data.endswith(tail), data[:700]
    states = check_progress(data[len(route):len(data)-len(tail)], row, direct=direct)
    assert states and states[-1] == STATE[row["state"]], states
    if held:
        assert "Running" in states, states


def completed(row, answer=ANSWER):
    assert row["state"] == 3 and row["cancel_requested"] == 0 and not row["reason"], row
    assert row["answer"] == answer.encode(), row["answer"][:100]
    assert row["answer_total"] == len(answer.encode()) and row["events"] > 0, row
    assert row["elapsed_ms"] > 0 and row["usage"].startswith("noko: claude usage"), row


def observation(row):
    # Elapsed wall time, generated IDs, and private paths vary across controls.
    return tuple(row[key] for key in ("topic", "state", "reason", "detail", "usage", "cancel_requested",
                                      "events", "answer", "answer_total", "text"))


def physical(world, mode, loss):
    hosted = mode != "direct"
    agent, args = world.fixture()
    host = world.host() if hosted else None
    switch = {"direct": ("--local",), "detach": ("--detach",)}.get(mode, ())
    prefix = b""
    with output_fds(world, loss) as (stdout, stderr):
        proc = world.start("send", "send", REQUEST, *args, "--output", "jsonl", *switch,
                           stdout=stdout, stderr=stderr)
        if mode == "detach":
            # The client has already returned while its authorized worker is held.
            result = world.finish("send", proc)
            world.running(agent)
        else:
            if loss in ("healthy", "after-routing"):
                prefix = world.line(proc)
            live = world.running(agent, proc)
            if prefix:
                assert prefix == envelope("routing", live), prefix
            if loss == "after-routing":
                proc.stdout.close()
            if loss == "healthy":
                prefix = through_running(world, proc, prefix)
            if mode == "interrupt":
                proc.send_signal(signal.SIGINT)
                result = world.finish("send", proc)
                assert world.single()["state"] == 2, "client interruption released or cancelled host work"
        agent.release()
        if mode not in ("detach", "interrupt"):
            result = world.finish("send", proc)

    await_event(lambda: world.rows() and world.rows()[0]["state"] == 3, "host/direct completed")
    assert agent.ended(), "fixture still held after completion"
    if host is not None:
        world.stop_host(host)
    row = world.single()
    completed(row)
    assert len(agent.launches()) == 1
    assert [r["rows"] for r in agent.records() if "rows" in r] == [[[row["id"], 1]]]
    assert result.code == (0 if loss == "healthy" else 1), result
    if loss == "both":
        diagnostics(result, row)
    elif loss != "healthy":
        diagnostics(result, row, lost=True)
    else:
        diagnostics(result, row)
    if loss == "healthy":
        if mode == "detach":
            assert result.out == envelope("detached", row), result.out
        elif mode == "interrupt":
            route = envelope("routing", row)
            assert prefix.startswith(route) and result.out == envelope("detached", row)
            assert check_progress(prefix[len(route):], row)[-1] == "Running"
        else:
            complete_wire(prefix + result.out, row, direct=not hosted)
    else:
        assert result.out == b"", result.out[:300]
    world.reopen(agent)
    return observation(row)


def healthy_format(world, fmt, long=False):
    answer = LONG_ANSWER if long else ANSWER
    agent, args = world.fixture(answer=answer)
    proc = world.start("send", "send", REQUEST, *args, "--output", fmt, "--local")
    live = world.running(agent, proc)
    prefix = through_running(world, proc) if fmt == "jsonl" else b""
    if fmt == "text":
        assert world.line(proc, "stderr") == f'Drone: {live["id"]}\n'.encode()
        assert world.line(proc, "stderr") == b"Progress: Starting\n"
        assert world.line(proc, "stderr") == b"Progress: Running\n"
    agent.release()
    result = world.finish("send", proc)
    row = world.single()
    assert row["id"] == live["id"] and agent.ended()
    if long:
        kept = b"a" * (LIMIT - 1)
        assert (row["state"], row["answer"], row["answer_total"]) == (4, kept, LIMIT + 2)
        assert result.code == 1
        diagnostics(result, row, extra=truncation(row))
        assert b'"type":"completed"' not in result.out
        complete_wire(prefix + result.out, row, direct=True)
    else:
        completed(row)
        assert result.code == 0
        drone = row["id"].encode()
        if fmt == "text":
            assert result.out == ANSWER.encode()
            assert result.err == b"Progress: Completed\n", result.err
        else:
            assert result.out == wire({"drone_id": row["id"], "output": ANSWER}), result.out
            assert result.err == b"Drone: " + drone + b"\n"
    world.reopen(agent)


def preview_args(p, args):
    return p.preview_args((*args, "--local", "--topic", p.launch_args[-1], "--output", "jsonl"))


def proposal_witness(world, row):
    p = world.proposal
    assert p.counts() == (1, 0, 0, 0, 0), p.counts()
    with closing(sqlite3.connect(p.proposals.as_uri() + "?mode=ro", uri=True)) as db:
        [(proposal, drone, status, admission)] = db.execute(
            """SELECT proposal_id, drone_id, status, admission FROM proposals
               JOIN turn_proposal_binding ON proposal=proposal_id""").fetchall()
    assert drone == row["id"] and status == "Pending" and re.fullmatch(r"(?!0{64})[0-9a-f]{64}", admission)
    assert p.catalog_state() == world.catalog_before
    reopened = world.run("reopen-preview", "send", "--turn-proposal", "show", "--store", p.board, "--proposal", proposal)
    assert reopened.code == 0 and reopened.out.startswith(f"proposal {proposal} review ".encode())
    assert p.counts() == (1, 0, 0, 0, 0)
    return reopened.out


def physical_preview(world, loss, forge, consumer):
    world.prepare_preview(forge, consumer)
    agent, args = world.fixture()
    with output_fds(world, loss) as (stdout, stderr):
        proc = world.start("preview", *preview_args(world.proposal, args), stdout=stdout, stderr=stderr)
        prefix = world.line(proc) if loss in ("healthy", "after-routing") else b""
        live = world.running(agent, proc)
        if prefix:
            assert prefix == envelope("routing", live)
        if loss == "after-routing":
            proc.stdout.close()
        elif loss == "healthy":
            prefix = through_running(world, proc, prefix)
        agent.release()
        result = world.finish("preview", proc)
    completed(world.single())
    row = world.single()
    assert agent.ended()
    tail = proposal_witness(world, row)
    assert result.code == (0 if loss == "healthy" else 1)
    diagnostics(result, row, lost=loss not in ("healthy", "both"))
    if loss == "healthy":
        complete_wire(prefix + result.out, row, direct=True, tail=tail)
    else:
        assert result.out == b""
    world.reopen(agent)
    assert world.proposal.counts() == (1, 0, 0, 0, 0)
    assert row["text"] == world.proposal.message
    return observation(row)


def verify_prefix(data, row, cut, live, preview_tail):
    route = envelope("routing", row)
    # Cuts before the first complete routing/progress line.
    if cut in ("routing-zero", "signal-after-loss", "stderr", "fresh", "stage-routing"):
        assert data == b"", data
        return
    if cut in ("routing-prefix", "settle", "refusal", "preview-routing"):
        assert data == route[:19], data
        return
    if cut == "detach":
        assert data == envelope("detached", row)[:19], data
        return
    assert data.startswith(route), data[:200]
    data = data[len(route):]

    # The fixed leading bytes of a progress frame do not depend on the
    # scheduler's exact elapsed time or how many events the worker emitted.
    if cut in ("starting", "stage-progress"):
        assert data == (progress(row, "Starting")[:17] if cut == "starting" else b""), data
        return
    if cut == "running":
        assert data == progress({**row, "events": 0, "elapsed_ms": 0}, "Starting") + progress(live, "Running")[:17], data
        return
    if cut == "terminal":
        tail = progress(row, STATE[row["state"]])[:17]
    elif cut == "output":
        tail = trailer(row)[:14]
    elif cut == "between":
        tail = wire({"body": row["answer"].decode(), "type": "output"})
    elif cut == "truncated":
        body = wire({"body": row["answer"].decode(), "type": "output"})
        tail = body + trailer(row)[len(body):len(body)+17]
    elif cut == "error":
        tail = trailer(row)[:18]
    elif cut == "interrupt":
        tail = wire({"message": f'interrupted; drone {row["id"]}', "type": "error"})[:25]
    elif cut == "host-interrupt":
        tail = envelope("detached", row)[:19]
    elif cut == "preview":
        tail = preview_tail[:13]
    elif cut == "preview-body":
        tail = preview_tail[:preview_tail.index(b"\n")+2]
    else:
        assert cut == "stage-result", cut
        tail = b""
    assert data.endswith(tail), (cut, data[-250:], tail[-250:])
    accepted = data[:-len(tail)] if tail else data
    states = check_progress(accepted, live if cut == "host-interrupt" else row, direct=cut != "host-interrupt")
    if cut == "terminal":
        assert states == ["Starting", "Running"], states
    elif cut == "host-interrupt":
        assert states and states[-1] == "Running", states
    elif cut == "error":
        assert states[-1] == "FailedError", states
    else:
        assert states == ["Starting", "Running", STATE[row["state"]]], states


def block_settlement(world):
    with closing(sqlite3.connect(world.db, timeout=2)) as db, db:
        db.execute("""CREATE TRIGGER completion_refuse_settle BEFORE UPDATE OF state ON drones
                      WHEN NEW.state >= 3 BEGIN SELECT RAISE(ABORT, 'offline settle refusal'); END""")


def native(world, binary, cut, forge, consumer, control):
    preview = cut.startswith("preview")
    if preview:
        world.prepare_preview(forge, consumer)
    scenario = {"interrupt": "stall", "signal-after-loss": "stall", "error": "fail"}.get(cut, "gate")
    agent, _ = world.fixture(scenario, LONG_ANSWER if cut == "truncated" else ANSWER)
    env = {**world.env, "NOKO_TEST_SEND_CUT": cut, "NOKO_TEST_SEND_ROOT": str(world.dir),
           "NOKO_TEST_SEND_EXEC": str(agent.exe), "NOKO_TEST_SEND_AGENT_HOME": str(agent.dir),
           "NOKO_TEST_SEND_MODEL": world.model}
    if preview:
        p = world.proposal
        env.update(NOKO_TEST_SEND_BOARD=str(p.board), NOKO_TEST_SEND_VERSION=str(p.version),
                   NOKO_TEST_SEND_REVISION=str(p.revision), NOKO_TEST_SEND_MESSAGE=p.message)
    hosted = cut in ("detach", "host-interrupt")
    host = world.host() if hosted else None
    proc = world.start("native", f"-tests:{TEST_NAME}", binary=binary, env=env)
    result, live = None, None
    if cut == "detach":
        result = world.finish("native", proc)
    if cut not in ("refusal", "error"):
        live = world.running(agent, None if cut == "detach" else proc)
        # For early cuts there can be no later callback. Use the stored Running
        # event in those cases. Otherwise witness the command observing Running
        # before permitting the worker to finish or interrupting the client.
        if cut in ("running", "terminal", "output", "between", "truncated", "interrupt", "stage-result",
                   "host-interrupt", "preview", "preview-body"):
            await_event((world.work / "running-observed").exists, "launch sink observed Running", proc)
        if cut in ("interrupt", "signal-after-loss", "host-interrupt"):
            proc.send_signal(signal.SIGINT)
        if cut == "host-interrupt":
            result = world.finish("native", proc)
            assert world.single()["state"] == 2, "hosted interruption affected owned work"
        if cut == "settle":
            block_settlement(world)
        if scenario == "gate":
            agent.release()
    if result is None:
        result = world.finish("native", proc)
    assert result.code == 0, (result.out[-2000:], result.err[-2000:])
    if hosted:
        await_event(lambda: world.rows() and world.rows()[0]["state"] == 3, "host completed")
        world.stop_host(host)

    if cut == "fresh":
        rows = world.rows()
        assert len(rows) == 2 and rows[0]["id"] != rows[1]["id"], rows
        first, second = rows
        completed(first)
        completed(second)
        assert observation(first) == observation(second) == control
        complete_wire((world.work / "fresh.stdout").read_bytes(), second, direct=True, held=False)
        assert result.err.count(incomplete(first)) == 1 and b"incomplete JSONL output" not in result.err.replace(incomplete(first), b"")
        assert (world.work / "accepted.stdout").read_bytes() == b""
        assert agent.ended()
        assert [r["rows"] for r in agent.records() if "rows" in r] == [
            [[first["id"], 1]], [[first["id"], 3], [second["id"], 1]]]
        world.reopen(agent, launches=2)
        return

    row = world.single()
    if live is not None:
        assert row["id"] == live["id"], (row, live)
    if cut == "refusal":
        assert not agent.launches() and row["state"] == 5 and row["reason"] in (
            "launch_paths_refused", "launch_grant_invalid"), row
    else:
        assert agent.ended() and len(agent.launches()) == 1, agent.records()
        assert [r["rows"] for r in agent.records() if "rows" in r] == [[[row["id"], 1]]]
    preview_tail = proposal_witness(world, row) if preview else b""
    data = (world.work / "accepted.stdout").read_bytes()
    verify_prefix(data, row, cut, live, preview_tail)

    details = b""
    generic = b"noko: error: writing the result failed\n"
    if cut == "truncated":
        assert (row["state"], row["answer"], row["answer_total"]) == (4, b"a" * (LIMIT-1), LIMIT+2)
        details = truncation(row) + generic
    elif cut in ("error", "refusal"):
        assert row["state"] == 5 and row["answer"] == b"" and row["answer_total"] == 0
        details = (ended_message(row) + "\n").encode() + (generic if cut == "error" else b"")
    elif cut in ("interrupt", "signal-after-loss"):
        assert row["state"] == 6 and row["answer"] == b"" and row["answer_total"] == 0
        details = f'interrupted; drone {row["id"]}\n'.encode()
    elif cut == "settle":
        assert row["state"] == 2 and row["events"] >= live["events"] and not row["answer"], row
        details = f'noko: send: drone {row["id"]}: the outcome could not be recorded\n'.encode() * 2
    else:
        completed(row)
        if not preview:
            assert observation(row) == control, (cut, observation(row), control)
        if cut in ("output", "between", "stage-result"):
            details = generic

    # The runner may have its own logs on stderr. Pin every production
    # diagnostic line in order, including the total number of occurrences.
    production = b"".join(chunk for chunk in result.err.splitlines(keepends=True)
                          if chunk.startswith((b"noko: ", b"drone ", b"interrupted; drone ")))
    assert production == (b"" if cut == "stderr" else details + incomplete(row)), result.err
    if cut == "settle":
        world.released()
        with closing(sqlite3.connect(world.db, timeout=2)) as db, db:
            db.execute("DROP TRIGGER completion_refuse_settle")
        recovered = world.run("recover", "drone", "status", row["id"], "--output", "json")
        assert recovered.code == 0 and json.loads(recovered.out)["record"]["reason"] == "owner_lost"
        recovered_row = world.single()
        assert recovered_row == {**row, "state": 7, "reason": "owner_lost"}, recovered_row
    world.reopen(agent, launches=0 if cut == "refusal" else 1)


def executable(text):
    path = Path(text).resolve(strict=True)
    if not path.is_file() or not os.access(path, os.X_OK):
        raise argparse.ArgumentTypeError(f"expected executable: {path}")
    return path


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("run", type=Path)
    parser.add_argument("noko", type=executable)
    parser.add_argument("native_test", type=executable)
    parser.add_argument("forge", type=executable)
    parser.add_argument("catalog_consumer", type=executable)
    args = parser.parse_args()
    if not __debug__:
        parser.error("assertions must be enabled")
    if sys.platform != "darwin" or sys.version_info[:3] != (3, 13, 18):
        parser.error("use the trusted Darwin Python pinned in mise.toml")
    interpreter = Path(sys.executable).resolve(strict=True)
    if interpreter.is_relative_to("/usr/bin") or "Xcode" in str(interpreter) or not re.fullmatch(
            r"/[A-Za-z0-9_./+ -]+", sys.executable):
        parser.error("the fixture interpreter must be an explicit trusted project Python")
    root = args.run.resolve(strict=True)
    if not root.is_dir() or any(root.iterdir()) or root.stat().st_uid != os.getuid() or root.stat().st_mode & 0o077:
        parser.error("run must be an empty, private directory owned by this user")
    if root.is_relative_to(Path.home() / ".noko"):
        parser.error("run must be outside the real Noko store")
    # Popen restores Python's ignored SIGPIPE to default. An inherited thread
    # mask must not hide a signal death in any of the broken-pipe controls.
    signal.pthread_sigmask(signal.SIG_UNBLOCK, {signal.SIGPIPE})

    controls = {}
    for mode in ("direct", "wait", "interrupt", "detach"):
        for loss in ("healthy", "readonly", "closed", "both", "after-routing"):
            if mode == "detach" and loss == "after-routing":
                continue  # detach deliberately publishes a receipt without routing
            name = f"fd-{mode}-{loss}"
            with world(root, name, args.noko) as case:
                seen = physical(case, mode, loss)
                if loss == "healthy":
                    controls[mode] = seen
                else:
                    assert seen == controls[mode], (name, seen, controls[mode])
            print(f"PASS {name}", flush=True)
    for fmt, long in (("text", False), ("json", False), ("jsonl", True)):
        name = f"wire-{fmt}"
        with world(root, name, args.noko) as case:
            healthy_format(case, fmt, long)
        print(f"PASS {name}", flush=True)
    preview_control = None
    for loss in ("healthy", "readonly", "closed", "both", "after-routing"):
        name = f"fd-preview-{loss}"
        with world(root, name, args.noko) as case:
            # The signed private request has a fresh nonce for each proposal.
            seen = physical_preview(case, loss, args.forge, args.catalog_consumer)[:-1]
            if loss == "healthy":
                preview_control = seen
            else:
                assert seen == preview_control, (name, seen, preview_control)
        print(f"PASS {name}", flush=True)
    for cut in ("routing-zero", "routing-prefix", "starting", "running", "terminal", "output", "between",
                "error", "truncated", "interrupt", "signal-after-loss", "detach", "host-interrupt",
                "preview-routing", "preview", "preview-body", "stage-routing", "stage-progress", "stage-result",
                "stderr", "refusal", "settle", "fresh"):
        name = f"sink-{cut}"
        with world(root, name, args.noko) as case:
            native(case, args.native_test, cut, args.forge, args.catalog_consumer, controls["direct"])
        print(f"PASS {name}", flush=True)


if __name__ == "__main__":
    main()
