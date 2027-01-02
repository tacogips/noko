"""Focused real topic-job consumer with an owned synthetic clock driver."""

from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
import http.client
import fcntl
import json
import os
import socket
from pathlib import Path
import select
import signal
import struct
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
sys.path.insert(0, str(ROOT / "tests"))
import check_modes
import fault_controls
from schedules.check import Box, agent_workflow, compact, private, require, routine_create, wait_until
import services_agent

ROUTE = "/events/schedules/topic"
TOPIC = "topic:alpha"
BOT = 42


class World:
    def __init__(self, scratch, binary, driver):
        self.box = Box(scratch, binary)
        self.driver = driver
        self.topics = private(self.box.base / "topics")
        self.policy = 1
        self.generation = 1
        self.workflow = "topic-maintenance"
        graph = agent_workflow(self.workflow, ["task", "memoryRevision", "memoryVersion", "firedAt"])
        graph["nodes"][1]["agentSandbox"] = "read-only"
        self.box.register(graph, "--param", "task=fixture", "--param", "memoryRevision=0",
                          "--param", "memoryVersion=0", "--param", "firedAt=fixture")
        self.grant = [*self.box.grant, "--max-agent-sandbox", "read-only"]
        self.topic("create", 0, "--title", "Alpha", "--order", 0)
        self.bound_at = int(time.time())

    def topic(self, action, expected, *tail):
        return self.call("topic", action, "--store", self.topics, "--bot", BOT, "--topic", TOPIC,
                         "--profile", "local", "--target", "local", "--write", "--operation",
                         "noko.topic." + action, "--expected", expected, *tail)

    def call(self, *args, data=b"", status=0, binary=None):
        env = dict(self.box.env)
        env["TMP"] = env["TEMP"] = env["TMPDIR"]
        cmd = [binary or self.box.binary, *map(str, args)]
        accepted = status if isinstance(status, tuple) else (status,)
        deadline = time.monotonic() + 10
        while True:
            result = subprocess.run(cmd, input=data, capture_output=True, env=env, cwd=self.box.cwd, timeout=30)
            busy = (b"topic_job_busy" in result.stderr or b"topic store is locked" in result.stderr)
            if 0 not in accepted or result.returncode != 1 or not busy or time.monotonic() > deadline:
                break
            time.sleep(0.02)
        require(result.returncode in accepted, cmd[1:7], "wanted", status, "got", result.returncode,
                result.stdout[:300], result.stderr[-1200:])
        if result.returncode:
            require(not result.stdout, "refusal disclosed stdout", cmd[1:7])
        return result.stdout

    def scope(self, kind="upkeep", policy=None, topic=TOPIC, bot=BOT, path=None, service=False):
        return ["--topic-jobs" if service else "--topics", path or self.topics,
                "--bot", bot, "--topic", topic, "--revision", policy or self.policy, "--job", kind]

    def job_args(self, action, *tail, request=None, base=1, generation=None, **scope):
        args = ["events", "schedules", "topic", action, *self.scope(**scope)]
        if request is not None:
            args += ["--profile", "local", "--target", "local", "--write",
                     "--operation", "noko.events.topic." + action, "--request", request,
                     "--base", base, "--generation", self.generation if generation is None else generation]
        return [*args, *tail]

    def jobs(self, action, *tail, data=b"", status=0, **options):
        result = self.call(*self.job_args(action, *tail, **options), data=data, status=status)
        return json.loads(result) if result else None

    def bind(self, kind="upkeep"):
        r = self.jobs("bind", "--workflow", self.workflow, "--catalog-token", self.box.heads[self.workflow],
                      "--every", "1m", *self.grant, request=1, base=0, generation=0,
                      data=b"inspect the selected topic", kind=kind)
        require(r["id"] == 1, "first generation", r)
        self.bound_at = int(time.time())
        return ((self.bound_at // 60) + 2) * 60

    def rebind(self):
        r = self.jobs("rebind", "--workflow", self.workflow, "--catalog-token", self.box.heads[self.workflow],
                      "--every", "1m", *self.grant, request=101)
        self.generation = r["id"]

    def release(self):
        self.box.release()
        for row in self.box.starts():
            services_agent.wake(self.box.record, row["pid"])

    def memory_read(self, action):
        return self.call("memory", "topic", action, "--topics", self.topics, "--bot", BOT,
                         "--topic", TOPIC, "--revision", self.policy)

    def export(self):
        return self.memory_read("export")

    def memory_snapshot(self):
        return tuple(self.memory_read(action) for action in ("show", "history", "export"))

    def memory_edit(self):
        return self.call("memory", "topic", "edit", "--topics", self.topics, "--bot", BOT,
                         "--topic", TOPIC, "--revision", self.policy, "--profile", "local",
                         "--target", "local", "--write", "--operation", "noko.memory.topic.edit",
                         "--expected", 0, "--head", 0, "--request", 1,
                         data=b'## Instructions\n## Preferences\n## Notes\n- {"id":"fixture","text":"independent edit"}\n## History\n')

    def body(self, action, **extra):
        return dict(action=action, bot=BOT, topic=TOPIC, revision=self.policy, job="upkeep", **extra)

    def finished(self, count):
        def probe():
            rows, cursor = [], None
            while True:
                tail = ("--cursor", cursor) if cursor else ()
                page = self.jobs("history", "--limit", 100, *tail)
                rows.extend(page["items"])
                cursor = page["cursor"]
                if cursor is None:
                    break
            finished = [row for row in rows if row["stage"] == "Finished"]
            return finished if len(finished) >= count else None
        return wait_until("terminal job occurrences", probe, seconds=20)


class Server:
    def __init__(self, world, now=None, rights="history,suggestions,run,feedback,accept,dismiss,fire",
                 opt_in=True, *, generation=None, extra=(), clock_grant=None, initial_hold=None, kind="upkeep"):
        self.world, self.now = world, now
        self.cut = False
        self.fds = []
        self.log = world.box.base / ("listener-%d.log" % time.monotonic_ns())
        self.log.touch(mode=0o600)
        args = ["events", "serve"]
        if opt_in:
            args += [*world.scope(service=True, kind=kind), "--generation", generation or world.generation, "--job-rights", rights]
        if "fire" in rights.split(",") and opt_in:
            args += world.grant if clock_grant is None else clock_grant
        args += extra
        env = dict(world.box.env)
        env["TMP"] = env["TEMP"] = env["TMPDIR"]
        if now is None:
            inherited = ()
            binary = world.box.binary
        else:
            binary = world.driver
            read_in, self.clock_in = os.pipe()
            self.clock_out, write_out = os.pipe()
            self.fds = [self.clock_in, self.clock_out]
            inherited = (read_in, write_out)
            env.update(NOKO_TOPIC_JOBS_CLOCK_IN=str(read_in), NOKO_TOPIC_JOBS_CLOCK_OUT=str(write_out))
            os.write(self.clock_in, struct.pack("<q", now))
            if initial_hold is not None:
                os.write(self.clock_in, struct.pack("<q", initial_hold))
        try:
            self.process = subprocess.Popen([binary, *map(str, args)], cwd=world.box.cwd, env=env,
                                            stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                            stderr=subprocess.PIPE, pass_fds=inherited)
        finally:
            for fd in inherited:
                os.close(fd)

    def ready(self):
        deadline = time.monotonic() + 20
        buffer = b""
        while time.monotonic() < deadline:
            reading, _, _ = select.select([self.process.stderr], [], [], max(0, deadline - time.monotonic()))
            if not reading:
                break
            data = os.read(self.process.stderr.fileno(), 65536)
            if not data:
                break
            buffer += data
            while b"\n" in buffer:
                line, buffer = buffer.split(b"\n", 1)
                if line.startswith(b'{"ready"'):
                    ready = json.loads(line)
                    self.port = ready["port"]
                    self.token = ready.get("job_token")
                    self.probe = ready["probe_token"]
                    return
                with self.log.open("ab") as output:
                    output.write(line + b"\n")
        require(False, "listener failed to become ready", self.process.poll(), self.log.read_bytes(), buffer[:300])

    def send_clock(self, value):
        require(os.write(self.clock_in, struct.pack("<q", value)) == 8, "clock pipe write")

    def clock_reply(self, expected):
        ready, _, _ = select.select([self.clock_out], [], [], 20)
        require(ready, "clock acknowledgment missing", expected, self.process.poll())
        value = os.read(self.clock_out, 8)
        require(value == struct.pack("<q", expected), "clock acknowledgment", expected, value)

    def tick(self, value):
        self.send_clock(value)
        self.clock_reply(value)

    def request(self, action=None, body=None, *, token=None, expected=200, method="POST", path=ROUTE, origin=None):
        data = compact(body if body is not None else self.world.body(action))
        deadline = time.monotonic() + 10
        while True:
            connection = http.client.HTTPConnection("127.0.0.1", self.port, timeout=20)
            try:
                headers = {"Authorization": "Bearer " + (token or self.token or self.probe),
                           "Content-Type": "application/json"}
                if origin is not None:
                    headers["Origin"] = origin
                connection.request(method, path, data, headers=headers)
                reply = connection.getresponse()
                payload = json.loads(reply.read())
            finally:
                connection.close()
            if reply.status != 503 or payload != {"error": "topic_job_busy"} or time.monotonic() >= deadline:
                break
            time.sleep(0.02)
        accepted = expected if isinstance(expected, tuple) else (expected,)
        require(reply.status in accepted, "job HTTP status", reply.status, expected, payload)
        if reply.status != 200:
            require(set(payload) == {"error"}, "refusal disclosed rows", payload)
        return payload

    def drop_reply(self, body):
        data = compact(body).encode()
        headers = (f"POST {ROUTE} HTTP/1.1\r\nHost: 127.0.0.1:{self.port}\r\n"
                   f"Authorization: Bearer {self.token}\r\nContent-Type: application/json\r\n"
                   f"Content-Length: {len(data)}\r\n\r\n").encode()
        with socket.create_connection(("127.0.0.1", self.port), timeout=5) as sock:
            sock.sendall(headers + data)
            sock.shutdown(socket.SHUT_WR)

    def power_cut(self):
        self.process.kill()
        self.cut = True
        self.process.wait(timeout=10)

    def close(self, failure=None):
        try:
            if self.process.poll() is None:
                self.process.send_signal(signal.SIGTERM)
            try:
                stdout, stderr = self.process.communicate(timeout=15)
            except subprocess.TimeoutExpired:
                self.process.kill()
                stdout, stderr = self.process.communicate(timeout=10)
                if failure is None:
                    raise
            # Ready tokens are consumed by ready() and never written to a log.
            with self.log.open("ab") as output:
                for line in stderr.splitlines():
                    if not line.startswith(b'{"ready"'):
                        output.write(line + b"\n")
                output.write(("exit %d " % self.process.returncode).encode() + stdout)
            if failure is None:
                if self.cut:
                    require(self.process.returncode == -signal.SIGKILL and not stdout, "power cut", self.log)
                else:
                    require(self.process.returncode == 0 and stdout == b'{"stopped":true}\n',
                            "topic listener shutdown", self.log, self.log.read_bytes()[-1000:])
        finally:
            for fd in self.fds:
                os.close(fd)


@contextmanager
def serve(world, now=None, **opts):
    server = Server(world, now, **opts)
    error = None
    try:
        server.ready()
        yield server
    except BaseException as exc:
        error = exc
        raise
    finally:
        server.close(error)


def selectors(world, parent=None):
    target = world.topics / "missing"
    for action, tail in (("history", ()), ("suggestions", ()), ("run", ()),
                         ("feedback", ("--occurrence", 1, "--rating", "helpful")),
                         ("accept", ("--suggestion", 1, "--digest", "1" * 64)),
                         ("dismiss", ("--suggestion", 1, "--digest", "1" * 64))):
        args = world.job_args(action, *tail, request=None if action in ("history", "suggestions") else 1, path=target)
        world.call(*args, status=1)
        if parent:
            world.call(*args, status=2, binary=parent)
    world.call("events", "schedules", "topic", status=2)
    world.call("events", "schedules", "--help")
    preview = world.call("events", "schedules", "cancel", "fixture", "--dry-run", status=2)
    if parent:
        parent_preview = world.call("events", "schedules", "cancel", "fixture", "--dry-run", status=2, binary=parent)
        require(preview == parent_preview, "ordinary cancel preview output changed")
    with serve(world, rights="", opt_in=False) as srv:
        for action in ("history", "suggestions", "run", "feedback", "accept", "dismiss"):
            srv.request(action, expected=404)


def service_refusals(world):
    world.bind()
    generation = world.generation
    operations = {
        "history": {},
        "suggestions": {},
        "run": {"request": 1, "base": 1, "generation": generation},
        "feedback": {"request": 1, "base": 1, "generation": generation, "occurrence": 1, "rating": "helpful"},
        "accept": {"request": 1, "base": 1, "generation": generation, "suggestion": 1, "digest": "1" * 64},
        "dismiss": {"request": 1, "base": 1, "generation": generation, "suggestion": 1, "digest": "1" * 64},
    }
    before = (world.topics / "topic-jobs" / "image").read_bytes()
    allowed = ",".join(operations)
    with serve(world, rights=allowed) as srv:
        for action, fields in operations.items():
            body = world.body(action, **fields)
            srv.request(body=body, token=srv.probe, expected=401)
            srv.request(body=body | {"operation": "noko.events.topic.other"}, expected=400)
            srv.request(body=body | {"job": "look-around"}, expected=403)
        srv.request(body=world.body("history") | {"oversized": "x" * 65536}, expected=413)
        srv.request("history", method="GET", expected=405)
    with serve(world, rights="history") as srv:
        for action, fields in operations.items():
            if action != "history":
                srv.request(body=world.body(action, **fields), expected=403)
    opts = [*world.scope(service=True), "--generation", generation, "--job-rights", "run"]
    world.call("events", "serve", *opts, "--read-only", status=2)
    path = world.box.base / "unsafe-ready"
    with path.open("xb") as sink:
        p = subprocess.run([world.box.binary, "events", "serve", *map(str, opts)],
                           cwd=world.box.cwd, env=world.box.env, stdin=subprocess.DEVNULL,
                           stdout=subprocess.PIPE, stderr=sink, timeout=15)
    require(p.returncode == 1 and not p.stdout and b"job_token" not in path.read_bytes(), "unsafe ready sink")
    require((world.topics / "topic-jobs" / "image").read_bytes() == before and not world.box.starts() and
            not world.box.receipts(), "service refusal changed job state")


def due_job_history(world):
    boundary = world.bind()
    empty = world.export()
    store = private(world.box.base / "ordinary-routines")
    ordinary = routine_create(world.box, store, "ordinary", "plain", "pure fixture")
    simulated = json.loads(world.call("routine", "inspect", ordinary["id"], "--routine-store", store,
                                     "--active", 0, "--queued", 0))
    require("simulation" in simulated and not world.box.starts() and not world.box.receipts(),
            "ordinary routine simulation produced an effect")
    with serve(world, boundary - 1) as srv:
        srv.tick(boundary)
        first = world.finished(1)[0]
        require(first["scheduledAt"] == boundary and first["firedAt"] == boundary, "first real due", first)
        srv.tick(boundary + 197)
        world.finished(2)
        starts = len(world.box.starts())
        srv.tick(boundary - 1)
        require(len(world.box.starts()) == starts == 2, "rollback started a child")
    with serve(world, boundary + 377) as srv:
        srv.tick(boundary + 419)
        require(len(world.box.starts()) == 2, "restart backfilled")
        srv.tick(boundary + 420)
        world.finished(3)
    with serve(world, boundary + 420) as srv:
        srv.tick(boundary + 421)
        require(len(world.box.starts()) == 3, "restart duplicated a due key")
    rows = world.jobs("history")["items"]
    require([(r["scheduledAt"], r["outcome"]) for r in rows if r["stage"] == "Skipped"] ==
            [(boundary + 60, "Collapsed"), (boundary + 120, "Collapsed")], "collapse history", rows)
    receipts = world.box.receipts()
    require([r["envelope"]["occurred_at"] for r in receipts] ==
            [boundary, boundary + 180, boundary + 420], "independent receipts", receipts)
    require(receipts[1]["envelope"]["payload"]["firedAt"] == time.strftime(
        "%Y-%m-%dT%H:%M:%SZ", time.gmtime(boundary + 197)), "pinned fired time", receipts[1])
    require(world.export() == empty, "scheduler changed memory")


def run_topic_job_once(world):
    boundary = world.bind()
    before = world.export()
    with serve(world, rights="history,run") as receiver:
        receiver.drop_reply(world.body("run", request=7, base=1, generation=1))
        wait_until("manual admission after response loss", lambda: world.jobs("history")["items"], seconds=10)
        with ThreadPoolExecutor(max_workers=2) as pool:
            service = pool.submit(receiver.request, body=world.body("run", request=7, base=1, generation=1))
            cli = pool.submit(world.jobs, "run", request=7)
            identity = service.result()
            require(identity == cli.result(), "cross-transport manual deduplication")
        receiver.request("feedback", world.body("feedback", request=8, base=1, generation=1,
                                               occurrence=identity["id"], rating="helpful"), expected=403)
        receiver.request("history", token=receiver.probe, expected=401)
        receiver.request("history", world.body("history") | {"bot": BOT + 1}, expected=403)
        receiver.request("history", origin="https://example.invalid", expected=403)
        require(not world.box.starts() and not world.box.receipts(), "read listener drained requests")
    with serve(world, boundary - 2) as srv:
        world.finished(1)
        srv.tick(boundary)
        world.finished(2)
    with serve(world, boundary + 2) as srv:
        require(srv.request(body=world.body("run", request=7, base=1, generation=1)) == identity,
                "manual retry changed identity on restart")
        srv.request(body=world.body("run", request=7, base=2, generation=1), expected=409)
        srv.tick(boundary + 3)
    require(len(world.box.starts()) == len(world.box.receipts()) == 2 and world.export() == before,
            "manual changed schedule or duplicated work")
    require(world.box.receipts()[0]["event_id"].startswith("manual-") and
            world.box.receipts()[1]["envelope"]["occurred_at"] == boundary, "manual drifted scheduled clock")


def paused_job_restart(world):
    boundary = world.bind()
    world.box.hold()
    with serve(world, boundary - 1) as srv:
        srv.tick(boundary)
        wait_until("held child", lambda: world.box.starts(), seconds=15)
        srv.tick(boundary + 60)
        require(any(row["stage"] == "Queued" and row["scheduledAt"] == boundary + 60
                    for row in world.jobs("history")["items"]), "no journaled queue")
        world.topic("pause", 1)
        world.policy = 2
        srv.tick(boundary + 61)
        world.release()
    with serve(world, boundary + 62) as srv:
        srv.tick(boundary + 120)
        require(len(world.box.starts()) == 1, "paused restart started a child")
    world.topic("resume", 2)
    world.policy = 3
    world.rebind()
    require(any(item["stage"] == "Skipped" and item["outcome"] == "Stale"
                for item in world.jobs("history")["items"]), "prior queue not fenced")
    with serve(world, boundary + 179) as srv:
        srv.tick(boundary + 180)
        world.finished(2)
        require(len(world.box.starts()) == 2, "fresh schedule failed after reauthorization")


def feedback_and_decisions(world):
    boundary = world.bind()
    job = world.jobs("run", request=11)["id"]
    world.jobs("feedback", "--occurrence", job, "--rating", "helpful", request=1, status=1)
    other = world.jobs("run", request=12)["id"]
    with serve(world, boundary - 9) as srv:
        world.finished(2)
        before = world.memory_snapshot()
        f = world.jobs("feedback", "--occurrence", job, "--rating", "too-frequent", request=21)
        require(world.jobs("feedback", "--occurrence", job, "--rating", "too-frequent", request=21) == f,
                "feedback duplicate did not replay")
        world.jobs("feedback", "--occurrence", job, "--rating", "helpful", request=21, status=1)
        world.jobs("feedback", "--occurrence", other, "--rating", "too-frequent", request=22)
        first = srv.request(body=world.body("suggestions", limit=1))
        cursor = first["cursor"]
        require(len(first["items"]) == 1 and cursor, "pending suggestion paging")
        page = srv.request(body=world.body("suggestions", cursor=cursor, limit=1))
        require(len(page["items"]) == 1 and page["cursor"] is None, "second suggestion page", page)
        srv.request(body=world.body("history", cursor=cursor), expected=400)
        selected, stale = first["items"][0], page["items"][0]
        def decision(action, suggestion, request):
            return world.body(action, generation=1, base=suggestion["base"], request=request,
                              suggestion=suggestion["suggestion"], digest=suggestion["digest"])
        accept, dismiss = decision("accept", selected, 31), decision("dismiss", selected, 32)
        require(world.memory_snapshot() == before, "feedback changed memory")
        world.memory_edit()
        edited = world.memory_snapshot()
        require(edited != before, "fixture memory edit had no effect")
        def accept_local():
            return world.jobs("accept", "--suggestion", selected["suggestion"], "--digest", selected["digest"],
                              request=31, base=1)
        with ThreadPoolExecutor(max_workers=2) as pool:
            service = pool.submit(srv.request, body=accept)
            cli = pool.submit(accept_local)
            receipt = service.result()
            require(cli.result() == receipt, "two accepts returned different decisions")
        srv.request(body=dismiss, expected=409)
        srv.request(body=decision("accept", stale, 33), expected=409)
        require(world.memory_snapshot() == edited, "acceptance consumed a memory version")
    with serve(world, boundary - 5) as srv:
        require(srv.request(body=accept) == receipt, "accepted retry lost on restart")
        srv.request(body=dismiss, expected=409)
        require(not any(row["suggestion"] == selected["suggestion"]
                        for row in srv.request("suggestions")["items"]), "decided row still pending")
        world.box.hold()
        srv.tick(boundary)
        wait_until("held due after acceptance", lambda: len(world.box.starts()) == 3, seconds=15)
        srv.tick(boundary + 60)
        skipped = [item for item in world.jobs("history")["items"] if item["scheduledAt"] == boundary + 60]
        require(skipped and skipped[-1]["stage"] == "Skipped" and skipped[-1]["base"] == 2,
                "accepted overlap did not skip held work", skipped)
        world.release()
        world.finished(3)


def dismiss_and_queue(world):
    boundary = world.bind()
    job = world.jobs("run", request=1)["id"]
    with serve(world, boundary - 4) as srv:
        world.finished(1)
        world.jobs("feedback", "--occurrence", job, "--rating", "too-frequent", request=6)
        suggestion = world.jobs("suggestions")["items"][0]
        target = suggestion["suggestion"]
        digest = suggestion["digest"]
        dismiss = world.body("dismiss", generation=1, base=1, request=7, suggestion=target, digest=digest)
        accept = dismiss | {"action": "accept", "request": 8}
        before = world.memory_snapshot()
        srv.drop_reply(dismiss)
        wait_until("published dismissal", lambda: not world.jobs("suggestions")["items"], seconds=10)
    with serve(world, boundary - 1) as srv:
        original = srv.request(body=dismiss)
        require(world.jobs("dismiss", "--suggestion", target, "--digest", digest, request=7) == original,
                "dismissed choice changed across restart or transport")
        srv.request(body=accept, expected=409)
        world.box.hold()
        srv.tick(boundary)
        wait_until("held due after dismissal", lambda: len(world.box.starts()) == 2, seconds=15)
        srv.tick(boundary + 60)
        queue = [item for item in world.jobs("history")["items"] if item["scheduledAt"] == boundary + 60]
        require(queue and queue[-1]["stage"] == "Queued" and queue[-1]["base"] == 1, "dismissal changed overlap", queue)
        world.release()
        world.finished(3)
        require(world.memory_snapshot() == before, "dismissal changed memory")


def revoked_after_publication(world):
    boundary = world.bind()
    with serve(world, boundary - 1) as srv:
        srv.tick(-1)
        srv.send_clock(boundary)
        srv.clock_reply(-2)
        world.jobs("revoke", request=23)
        srv.send_clock(-3)
        srv.clock_reply(boundary)
        rows = world.finished(1)
        require(rows[0]["outcome"] == "Refused", "last-moment launch refusal not reconciled", rows)
        require(not world.box.starts(), "revoked attempt started after publication")
        require(len(world.box.receipts()) == 2, "launch correction not journaled")
        srv.request("history", expected=403)
    world.generation = 2
    world.rebind()
    world.jobs("feedback", "--occurrence", rows[0]["occurrence"], "--rating", "helpful", request=101, status=1)
    with serve(world, boundary + 59) as srv:
        srv.tick(boundary + 60)
        world.finished(2)
        require(len(world.box.starts()) == 1, "fresh grant failed after correction")


def opposite_race(world):
    boundary = world.bind()
    occurrence = world.jobs("run", request=9)["id"]
    with serve(world, boundary - 3) as srv:
        world.finished(1)
        world.jobs("feedback", "--occurrence", occurrence, "--rating", "too-frequent", request=2)
        suggestion = world.jobs("suggestions")["items"][0]
        target, digest = suggestion["suggestion"], suggestion["digest"]
        dismiss = world.body("dismiss", request=4, generation=1, base=1, suggestion=target, digest=digest)
        def cli():
            return world.jobs("accept", "--suggestion", target, "--digest", digest, request=3, status=(0, 1))
        with ThreadPoolExecutor(max_workers=2) as pool:
            local = pool.submit(cli)
            service = pool.submit(srv.request, body=dismiss, expected=(200, 409))
            response, decision = service.result(), local.result()
        require((decision is None) != ("error" in response), "opposite decisions had no unique winner", response, decision)
    with serve(world, boundary - 1) as srv:
        if decision is None:
            require(srv.request(body=dismiss) == response, "dismissal race winner lost on restart")
        else:
            require(world.jobs("accept", "--suggestion", target, "--digest", digest, request=3) == decision,
                    "acceptance race winner lost on restart")


def publication_cuts(world):
    boundary = world.bind()
    request = 30
    first = world.jobs("run", request=request)
    with serve(world, boundary - 4, rights="history,run") as receiver:
        lock = world.topics / "topic-jobs" / "lock"
        with lock.open("rb") as held:
            fcntl.flock(held, fcntl.LOCK_EX | fcntl.LOCK_NB)
            args = world.job_args("run", request=31)
            world.call(*args, status=1)
        require(receiver.request(body=world.body("run", request=request, base=1, generation=1)) == first,
                "manual receipt changed after contention")
    # Install the hook in the initial clock command so the first manual claim
    # can be interrupted after its transaction and before entering the writer.
    with serve(world, boundary - 3, initial_hold=-4) as srv:
        srv.clock_reply(-5)
        srv.power_cut()
    require(not world.box.starts() and not world.box.receipts(), "pre-offer cut published work")
    with serve(world, boundary - 2) as srv:
        world.finished(1)
        standby = Server(world, boundary - 2)
        try:
            out, error = standby.process.communicate(timeout=15)
            require(standby.process.returncode == 1 and not out and b"scope refused" in error,
                    "second listener acquired the same firing slot")
        finally:
            standby.close(True)
        require(world.jobs("run", request=request) == first, "pre-offer recovery issued a new occurrence")
        srv.tick(-1)
        second = world.jobs("run", request=31)
        srv.clock_reply(-2)
        srv.power_cut()
    require(len(world.box.starts()) == 1 and len(world.box.receipts()) == 2,
            "post-publication cut did not leave exactly one unresolved event")
    with serve(world, boundary - 1) as srv:
        require(srv.request(body=world.body("run", request=31, base=1, generation=1)) == second,
                "unconfirmed manual replay changed its ID")
        srv.tick(boundary)
        rows = world.jobs("history")["items"]
        require(any(row["occurrence"] == second["id"] and row.get("terminal") == "unconfirmed"
                    for row in rows), "uncertain launch not shown", rows)
        require(len(world.box.starts()) == 1 and len(world.box.receipts()) == 2,
                "unknown publication allowed another start")


def inaccessible_plan(world):
    denied = agent_workflow("write-plan", ["task"])
    denied["nodes"][1]["agentSandbox"] = "workspace-write"
    world.box.register(denied, "--param", "task=seed")
    world.jobs("bind", "--workflow", denied["id"], "--catalog-token", world.box.heads[denied["id"]],
               "--every", "1m", *world.grant, request=1, base=0, generation=0,
               data=b"fixture task", kind="look-around", status=1)
    require(not (world.topics / "topic-jobs").exists(), "denied plan left a partial binding")
    boundary = world.bind(kind="look-around")
    require(not world.box.starts() and not world.box.receipts() and boundary > world.bound_at,
            "binding a read-only look-around started work")
    before = world.memory_snapshot()
    with serve(world, boundary - 1, kind="look-around") as srv:
        srv.tick(boundary)
        def complete():
            return [row for row in world.jobs("history", kind="look-around")["items"]
                    if row["stage"] == "Finished" and row["outcome"] == "Succeeded"]
        wait_until("look-around terminal receipt", complete, seconds=20)
        require(len(world.box.starts()) == 1 and world.box.receipts()[0]["agent_access"] == "read-only",
                "look-around lacked a read-only launch")
    require(world.memory_snapshot() == before, "look-around changed memory")


def late_authority_changes(world):
    boundary = world.bind()
    displaced = world.topics.with_name("old-topics")
    agent = world.box.claude
    original = agent.with_name("original-claude")
    for i in range(3):
        second = boundary + 60 * i
        with serve(world, second - 1) as srv:
            srv.tick(-1)
            srv.send_clock(second)
            srv.clock_reply(-2)
            if i == 0:
                world.topics.rename(displaced)
                private(world.topics)
            elif i == 1:
                agent.rename(original)
                agent.write_bytes(b"#!/bin/sh\nexit 99\n")
                agent.chmod(0o700)
            else:
                graph = agent_workflow(world.workflow, ["task", "memoryRevision", "memoryVersion", "firedAt"])
                graph["nodes"][1]["agentSandbox"] = "read-only"
                graph["nodes"][0]["text"] = "new workflow head"
                world.box.update(graph, "--param", "task=fixture", "--param", "memoryRevision=0",
                                 "--param", "memoryVersion=0", "--param", "firedAt=fixture")
            srv.send_clock(-3)
            srv.clock_reply(second)
            if i == 0:
                world.topics.rmdir()
                displaced.rename(world.topics)
            elif i == 1:
                agent.unlink()
                original.rename(agent)
            results = world.finished(i + 1)
            require(results[-1]["outcome"] == "Refused", "late path or catalog change was not recorded", results)
            require(not world.box.starts(), "stale path or workflow started a child")
        if i < 2:
            world.rebind()


def age_boundary(world):
    boundary = world.bind()
    with serve(world, boundary - 1) as srv:
        srv.tick(boundary + 3660)
        world.finished(1)
        rows, cursor = [], None
        while True:
            tail = ("--cursor", cursor) if cursor else ()
            page = world.jobs("history", "--limit", 29, *tail)
            rows.extend(page["items"])
            cursor = page["cursor"]
            if cursor is None:
                break
        due = [item["scheduledAt"] for item in rows if item["stage"] == "Due"]
        require(due == list(range(boundary + 60, boundary + 3661, 60)), "bounded due window", due)
        require(len(world.box.starts()) == len(world.box.receipts()) == 1, "collapsed minutes launched work")


def corrupt_and_crossed(world):
    world.bind()
    world.bind(kind="look-around")
    before = world.export()
    target = world.jobs("run", request=101)["id"]
    world.jobs("feedback", "--occurrence", target, "--rating", "helpful",
               kind="look-around", request=1, status=1)
    for action in ("history", "suggestions"):
        world.jobs(action, bot=BOT + 1, status=1)
        world.jobs(action, topic="topic:different", status=1)
    image = world.topics / "topic-jobs" / "image"
    original = image.read_bytes()
    changed = bytearray(original)
    changed[len(changed) // 2] ^= 1
    image.write_bytes(changed)
    world.jobs("history", status=1)
    world.jobs("run", request=3, status=1)
    require(image.read_bytes() == changed, "corrupt image was replaced")
    image.write_bytes(original)
    lock = world.topics / "topic-jobs" / "lock"
    displaced = lock.with_name("displaced")
    lock.rename(displaced)
    lock.touch(mode=0o600)
    world.jobs("history", status=1)
    lock.unlink()
    displaced.rename(lock)
    require(world.jobs("history")["items"][0]["occurrence"] == target and world.export() == before,
            "restore of original files lost the scoped journal")


CASES = (service_refusals, due_job_history, run_topic_job_once, paused_job_restart, feedback_and_decisions,
         dismiss_and_queue, revoked_after_publication, corrupt_and_crossed, inaccessible_plan,
         late_authority_changes, age_boundary, opposite_race, publication_cuts)


def exercise(root, binary, driver, parent=None, names=()):
    if not names or "selectors" in names:
        world = World(private(root / "selectors"), binary, driver)
        try:
            selectors(world, parent)
        finally:
            services_agent.close(world.box.record)
        print("topic jobs selectors passed", flush=True)
    for case in CASES:
        if names and case.__name__ not in names:
            continue
        world = World(private(root / case.__name__), binary, driver)
        error = None
        try:
            case(world)
        except BaseException as exc:
            error = exc
            raise
        finally:
            services_agent.close(world.box.record, error)
        print(case.__name__, "passed", flush=True)



def proofs_and_replay(run, work):
    mutants = (("generation", "stage"), ("second-decision", "choice"))
    faults = fault_controls.wanted("verify:schedules", fault_controls.defines(
        "TOPIC_JOBS_MUTANT", (name for name, _ in mutants), "odin/topicjobs"))
    """Replay each recorded operation and reject both seeded defects."""
    package = ROOT / "odin/topicjobs"
    source = package / "jobs.qnt"
    proof = package / "proofs/Jobs.lean"
    theorems = ("start_requires_current", "decision_is_terminal", "accept_advances_schedule_once",
                "dismissal_keeps_schedule", "decision_keeps_memory",
                "admit_queued_preserves_covered", "admit_skip_preserves_covered",
                "claim_current_preserves_covered", "dispatch_preserves_covered",
                "finish_preserves_covered", "bulk_fence_queued_reduces_total",
                "fence_unoffered_or_refuse_reduces_total", "checked_remaining_equiv",
                "covered_implies_completion_room",
                "decDigits_mono", "header_telescoping", "checked_byte_budget_equiv",
                "dispatch_leaves_finish_room", "finish_releases_byte_reserve",
                "close_or_refuse_releases_byte_reserve", "legacy_byte_exception_unreachable")
    run("topic-jobs-package", [sys.executable, "-B", ".agents/skills/odin-package-design/scripts/deps.py",
                              "odin/topicjobs", "--require", "odin/routine", "--forbid", "odin/topicjobs/store",
                              "--forbid", "odin/cmd", "--forbid", "odin/runhost", "--forbid", "vendor"])
    audited = run("topic-jobs-lean", [sys.executable, "-B", "scripts/migration/formal.py",
                                      "bin/raven", "lean", "prove", proof])
    for name in theorems:
        require(f"'TopicJobs.{name}'" in audited, "missing topic-job Lean audit", name)
    require("sorryAx" not in audited and "warning:" not in audited, "topic-job proof warning")
    traces = work / "topic-job-traces"
    traces.mkdir()
    named = [traces / f"{name}_run.itf.json" for name in ("accept", "dismiss", "paused")]
    run("topic-jobs-named", ["quint", "test", source, "--main=topic_jobs", "--match=_run$",
                            "--backend", "rust", "--seed=12345", "--out-itf", traces / "{test}.itf.json"])
    run("topic-jobs-safe", [sys.executable, "-B", "scripts/migration/formal.py",
                            "quint", "run", source, "--main=topic_jobs", "--backend", "rust", "--seed=12345",
                            "--invariant=safe", "--max-samples=2000", "--max-steps=20"])
    replay = work / "topic-jobs-replay"
    build = ["odin", "build", "tests/topic_jobs/replay", check_modes.tool(), "-vet",
             "-custom-attribute:raven_checked,raven_wrap"]
    regressions = {name: Path(__file__).with_name(name + ".itf.json")
                   for name in ("generation", "second-decision")}
    run("topic-jobs-replay-build", [*build, f"-out:{replay}"])
    run("topic-jobs-replay", [replay, *named, *regressions.values()])
    for mutant, field in mutants if faults else ():
        binary = work / ("topic-jobs-replay-" + mutant)
        trace = regressions[mutant]
        run("topic-jobs-mutant-" + mutant, [*build, f"-define:TOPIC_JOBS_MUTANT={mutant}", f"-out:{binary}"])
        run("topic-jobs-rejects-" + mutant, [binary, trace], replay=(trace, field))

if __name__ == "__main__":
    scratch, binary, driver, *names = sys.argv[1:]
    exercise(private(Path(scratch)).resolve(), str(Path(binary).resolve()),
             str(Path(driver).resolve()), names=names)
