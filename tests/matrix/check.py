"""Gate of verify:matrix (docs/migration/noko-matrix.md, section 13).

usage: check.py model <replay> <mutant replay> <new dir>
       check.py run <driver> <noko> <new dir>

model: the invariant and witnesses of odin/specialist/matrix.qnt, their replay
against the production decisions, and a mutant that must diverge.

run: the production lanes (tests/matrix/driver) against the scripted TLS server
on 127.0.0.1, and the real CLI without any network. The server is the authority
for what was sent; the store is read with sqlite3. Expected values are written by
hand from the design or computed with hashlib. Nothing leaves the machine.
"""
from concurrent.futures import ThreadPoolExecutor
import contextlib
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import signal
import sqlite3
import subprocess
import sys
import time
import traceback
from urllib.parse import parse_qs, urlsplit

ROOT = Path(__file__).resolve().parents[2]
LIMIT = 1800  # seconds, for every process and every wait
WORKERS = 2
GRACE = 10  # seconds a terminated driver gets before it is killed
HOST = "matrix.example.test"
ROOM = "!r:x"
ROOM_PATH = "%21r%3Ax"
TOKEN = "canary-matrix-token-7"
ROUTING = '{"body":"","specialistConfig":"{}","variables":{},"workflow":"w"}'
SYNC = "/_matrix/client/v3/sync"
SEND = f"/_matrix/client/v3/rooms/{ROOM_PATH}/send/m.room.message/"
SYNC_REFUSED = "Matrix sync was refused; check homeserver, token and --cursor"
SEND_REFUSED = "Matrix refused the access token"
FILTER = {"account_data": {"types": []}, "presence": {"types": []},
          "room": {"account_data": {"types": []}, "ephemeral": {"types": []}, "rooms": [ROOM],
                   "state": {"types": []}, "timeline": {"limit": 50, "types": ["m.room.message"]}}}


def require(ok, what):
    if not ok:
        raise AssertionError(what)


def equal(got, want, what):
    require(got == want, f"{what}: got {got!r}, want {want!r}")


def command(argv, expect=0, **extra):
    result = subprocess.run([str(a) for a in argv], stdin=subprocess.DEVNULL, capture_output=True,
                            timeout=LIMIT, **extra)
    out = (result.stdout + result.stderr).decode("utf-8", "replace")
    require(result.returncode == expect, f"{argv} exit {result.returncode}:\n{out[-4000:]}")
    return out


def stop(process):
    """Closes the pipes and, for a driver still running, terminates it, waits,
    kills it if needed and reaps it. A reaped driver is left alone."""
    for pipe in (process.stdin, process.stdout):
        if pipe is not None:
            with contextlib.suppress(OSError):
                pipe.close()
    if process.poll() is None:
        process.terminate()
        try:
            process.wait(GRACE)
        except subprocess.TimeoutExpired:
            process.kill()
            process.wait(LIMIT)


def model(clean, mutant, directory):
    directory.mkdir(parents=True)
    source = ROOT / "odin/specialist/matrix.qnt"
    quint = ["quint"]
    common = ["--main=specialist_matrix", "--backend", "rust", "--seed=12345"]
    command(quint + ["run", source, *common, "--invariant=inv", "--max-samples=5000", "--max-steps=16",
                     "--verbosity=1"], cwd=directory)
    command(quint + ["test", source, *common, "--match=_run$", "--out-itf", f"{directory}/{{test}}.itf.json"],
            cwd=directory)
    witnesses = ("accept", "rival", "crash", "unknown_then_sent", "late_settle", "expired",
                 "unknown_retry_expired", "crash_retry_expired", "known_retry")
    for witness in witnesses:
        trace = directory / f"{witness}_run.itf.json"
        require(trace.stat().st_size > 0, f"no trace for {witness}")
        command([clean, trace])
    command(quint + ["run", source, *common, "--max-samples=50", "--n-traces=50", "--max-steps=16",
                     "--verbosity=1", "--out-itf", f"{directory}/random-{{seq}}.itf.json"], cwd=directory)
    traces = sorted(directory.glob("random-*.itf.json"))
    require(len(traces) == 50, f"{len(traces)} random traces")
    for trace in traces:
        command([clean, trace])
    out = command([mutant, directory / "rival_run.itf.json"], expect=1)
    require("STATE_MISMATCH" in out, out)
    print("matrix model, replay and mutant passed")


# Everything below needs the specialist lifecycle helpers, which set up their
# scratch when they are loaded.
base = None
Server = reply = Pki = None


def load(directory):
    global base, Server, reply, Pki
    directory.mkdir(parents=True, mode=0o700)
    os.environ["RAVEN_RUN_DIR"] = str(directory)
    spec = importlib.util.spec_from_file_location("specialist_lifecycle_check",
                                                  ROOT / "tests/specialist_lifecycle/check.py")
    base = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(base)
    sys.path.insert(0, str(ROOT / "tests/connector_base"))
    sys.path.insert(0, str(ROOT / "tests/provider_transport/loopback_tls"))
    import pki
    import server
    Server, reply, Pki = server.Server, server.reply, pki.Pki


def event(ident, body, sender="@ann:x", thread=None):
    content = {"msgtype": "m.text", "body": body}
    if thread:
        content["m.relates_to"] = {"rel_type": "m.thread", "event_id": thread}
    return {"type": "m.room.message", "event_id": ident, "sender": sender, "content": content}


def page(position, events=(), room=ROOM):
    value = {"next_batch": position, "rooms": {"join": {room: {"timeline": {"events": list(events)}}}}}
    return reply(body=json.dumps(value).encode())


def receipt(name="$r"):
    return reply(body=json.dumps({"event_id": name}).encode())


def task_of(ident):
    return "matrix-" + hashlib.sha256(ident.encode()).hexdigest()[:48]


def since_of(request):
    return parse_qs(urlsplit(request["path"]).query).get("since", [None])[0]


def script(pages=None, put=None):
    """Sync answers by position (empty pages otherwise) and send answers."""
    pages = pages or {}

    def answer(request):
        if request["method"] == "PUT":
            return put(request) if put else receipt()
        since = since_of(request)
        return pages[since] if since in pages else page(since or "n0")
    return answer


def configuration(room=ROOM):
    return json.dumps({"matrix": {"homeserver": f"https://{HOST}", "roomId": room, "accountId": "acc",
                                  "localUserId": "@bot:x", "accessTokenEnvironment": "NOKO_MATRIX_TOKEN"}})


class Case:
    def __init__(self, run, name):
        self.run, self.name = run, name
        self.dir = base.FIXTURES / name
        self.dir.mkdir(mode=0o700)
        self.root = self.dir / "jobs"
        self.database = self.root / "runtime-message-log.sqlite"
        self.calls = 0
        self.output = b""
        self.popen = subprocess.Popen
        self.open = open

    def server(self, answer):
        return Server(*self.run.pki.leaves["good"], script=answer)

    def start(self, server, mode, routing="", position="", room=ROOM):
        self.calls += 1
        path = self.dir / f"input-{self.calls}.json"
        path.write_text(json.dumps({"config": configuration(room), "port": server.port,
                                    "ca": str(self.run.pki.ca_pem), "root": str(self.root), "routing": routing,
                                    "position": position, "mode": mode}))
        errors = self.dir / f"stderr-{self.calls}"
        process = None
        try:
            # Owned from the spawn on: the close of the parent's handle can fail.
            with self.open(errors, "wb") as sink:
                process = self.popen([str(self.run.driver), str(path)], cwd=self.dir,
                                     env={"HOME": str(self.dir), "TMPDIR": str(base.FIXTURES),
                                          "PATH": "/usr/bin:/bin"},
                                     stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=sink)
            process.stdin.write(TOKEN.encode())
            process.stdin.close()
        except BaseException:
            if process is not None:
                try:
                    stop(process)
                except (OSError, subprocess.TimeoutExpired) as error:
                    print(f"driver not confirmed reaped: {type(error).__name__}", flush=True)
            raise
        process.stdin = None
        return process, errors

    @contextlib.contextmanager
    def running(self, server, mode, **values):
        """A started driver that is reaped however the block ends."""
        started = self.start(server, mode, **values)
        try:
            yield started
        finally:
            stop(started[0])

    def finish(self, started, code=0):
        process, errors = started
        try:
            out, _ = process.communicate(timeout=LIMIT)
        finally:
            stop(process)
        text = errors.read_bytes()
        # Before anything parses or formats a stream.
        require(TOKEN.encode() not in out and TOKEN.encode() not in text, "a driver stream held the token")
        self.output += out + text
        require(process.returncode == code,
                f"driver exit {process.returncode}: {text.decode(errors='replace')[-1500:]}")
        result = json.loads(out)
        for key in ("accepted", "continuations", "delivered"):
            result[key] = result[key] or []
        return result, text.decode()

    def drive(self, server, mode, code=0, **values):
        return self.finish(self.start(server, mode, **values), code)

    def sql(self, statement, *args):
        db = sqlite3.connect(self.database.as_uri() + "?mode=ro", uri=True)
        try:
            return db.execute(statement, args).fetchall()
        finally:
            db.close()

    def until(self, what, predicate, started):
        deadline = time.monotonic() + LIMIT
        while time.monotonic() < deadline:
            try:
                if predicate():
                    return
            except sqlite3.OperationalError:
                pass
            require(started[0].poll() is None, f"driver ended while waiting for {what}")
            time.sleep(0.02)
        raise AssertionError(f"timed out waiting for {what}")


def puts(server):
    return [r for r in server.requests if r["method"] == "PUT"]


def first_start(c):
    pages = {None: page("n1", [event("$one", "old"), event("$two", "older")]),
             "n1": page("n2", [event("$three", "new")])}
    with c.server(script(pages)) as server:
        out, err = c.drive(server, "once-intake")
        equal((out["halt"], out["accepted"]), ("", []), "first pass")
        require("specialist: matrix: first start, only messages from now on become jobs\n" in err, err)
        equal(c.sql("SELECT count(*) FROM specialist_tasks"), [(0,)], "no job for old messages")
        equal(c.sql("SELECT cursor FROM specialist_provider_cursors"), [("n1",)], "position")
        out, _ = c.drive(server, "once-intake")
        equal(out["accepted"], ["$three"], "second pass")
        equal(c.sql("SELECT source_event_id FROM specialist_intake_metadata"), [("$three",)], "one job")
        equal([since_of(r) for r in server.requests], [None, "n1"], "positions asked")


def message_to_job(c):
    body = 'hello "there"\nünï'
    with c.server(script({"s0": page("s1", [event("$m1", body)])})) as server:
        out, _ = c.drive(server, "once-intake", position="s0", routing=ROUTING)
        equal((out["accepted"], out["continuations"]), (["$m1"], ["$m1"]), "report")
        equal(len(server.requests), 1, "one request")
        request = server.requests[0]
        parts = urlsplit(request["path"])
        query = parse_qs(parts.query)
        equal((request["method"], parts.path), ("GET", SYNC), "request line")
        equal((query["timeout"], query["since"]), (["0"], ["s0"]), "query")
        equal(json.loads(query["filter"][0]), FILTER, "filter")
        equal(server.header_values("authorization"), [["Bearer " + TOKEN]], "bearer")
    task = task_of("$m1")
    equal(c.sql("SELECT task_id,state,version FROM specialist_tasks"), [(task, "queued", 0)], "task")
    payload = c.sql("SELECT payload FROM specialist_continuations WHERE id='$m1'")[0][0]
    equal(json.loads(payload), dict(json.loads(ROUTING), body=body), "routed payload")
    equal(c.sql("SELECT task_id,account_id,actor_id,room_id,thread_id,route,source_event_id "
                "FROM specialist_intake_metadata"), [(task, "acc", "@ann:x", ROOM, "", "work", "$m1")], "metadata")
    equal(c.sql("SELECT cursor FROM specialist_provider_cursors"), [("s1",)], "position")


def control(c):
    job = task_of("$job")
    events = [event("$job", "do it", thread="$t"), event("$st", "/status", thread="$t"),
              event("$no", f"/cancel {job}", thread="$t")]
    with c.server(script({"s0": page("s1", events)})) as server:
        c.drive(server, "once-intake", position="s0")
        out, _ = c.drive(server, "once-delivery")
        equal(out["delivered"], ["outbox-1", "outbox-2", "outbox-3", "outbox-4"], "delivered")
        sent = puts(server)
        equal([json.loads(r["body"])["body"] for r in sent],
              [f"task {job} is queued", f"{job}: queued", f"Cancellation requested for {job}.",
               f"task {job} is cancel_requested"], "texts")
        for request in sent:
            value = json.loads(request["body"])
            equal((value["msgtype"], value["m.relates_to"]),
                  ("m.notice", {"event_id": "$t", "rel_type": "m.thread"}), "notice in the thread")
            require(request["path"].startswith(SEND) and len(request["path"]) == len(SEND) + 64, request["path"])
        equal(len({r["path"] for r in sent}), 4, "one transaction id each")
    equal(c.sql("SELECT DISTINCT state FROM specialist_outbox"), [("delivered",)], "states")


def redeliver(c):
    events, attempts = {}, []

    def put(request):
        attempts.append(request)
        if len(attempts) == 1:
            events[request["path"]] = request["body"]  # posted, but the answer is lost
            return reply(close=True)
        if len(attempts) == 2:
            return reply(status=503)
        events.setdefault(request["path"], request["body"])
        return receipt()

    with c.server(script({"s0": page("s1", [event("$m", "go")])}, put)) as server:
        c.drive(server, "once-intake", position="s0")
        with c.running(server, "serve") as started:
            c.until("delivery", lambda: c.sql("SELECT state FROM specialist_outbox") == [("delivered",)], started)
            started[0].send_signal(signal.SIGTERM)
            c.finish(started)
        sent = puts(server)
        equal(len(sent), 3, "three attempts")
        equal(len({(r["path"], r["body"]) for r in sent}), 1, "same id and body")
        equal(len(events), 1, "one event at the server")
    equal(c.sql("SELECT remote_receipt_id FROM specialist_outbox"), [("$r",)], "receipt")
    equal(c.sql("SELECT count(*) FROM specialist_matrix_sends"), [(0,)], "first-sent row removed")


def refused_page(c, broken):
    """A refused page keeps the stored position and makes no job; the same page is asked again."""
    with c.server(script({None: page("s0")})) as server:
        out, _ = c.drive(server, "once-intake")
        equal((out["halt"], out["accepted"]), ("", []), "first pass")
    equal(c.sql("SELECT cursor FROM specialist_provider_cursors"), [("s0",)], "stored position")
    equal(c.sql("SELECT count(*) FROM specialist_tasks"), [(0,)], "no job yet")

    asked, stored = [], []

    def answer(request):  # on a server thread: record only, assert on the case thread
        if request["method"] == "PUT":
            return receipt()
        since = since_of(request)
        asked.append(since)
        if len(asked) == 1:
            return reply(body=json.dumps(broken).encode())
        if len(asked) == 2:
            # What the broken page left behind, before anything else can change it.
            try:
                stored.append((c.sql("SELECT cursor FROM specialist_provider_cursors"),
                               c.sql("SELECT count(*) FROM specialist_tasks")))
            except sqlite3.Error as error:
                stored.append(repr(error))
        return page("s1", [event("$m", "go")] if since == "s0" else [])

    with c.server(answer) as server, c.running(server, "serve") as started:
        c.until("the job", lambda: c.sql("SELECT count(*) FROM specialist_tasks") == [(1,)], started)
        started[0].send_signal(signal.SIGTERM)
        c.finish(started)
    equal(asked[:2], ["s0", "s0"], "the page is asked again")
    equal(stored, [([("s0",)], [(0,)])], "position and jobs after the broken page")
    equal(c.sql("SELECT cursor FROM specialist_provider_cursors"), [("s1",)], "position")
    equal(c.sql("SELECT count(*) FROM specialist_tasks"), [(1,)], "one task")
    equal(c.sql("SELECT source_event_id FROM specialist_intake_metadata"), [("$m",)], "one job")


def malformed_page(c):
    """A timeline of the wrong type."""
    refused_page(c, {"next_batch": "s1", "rooms": {"join": {ROOM: {"timeline": {"events": {}}}}}})


def oversized_position(c):
    """A next_batch of the longest length that no following request could carry,
    with a message that must not become a job."""
    held = {"timeline": {"events": [event("$held", "too early")]}}
    refused_page(c, {"next_batch": "+" * 4096, "rooms": {"join": {ROOM: held}}})


def unauthorized_send(c):
    with c.server(script({"s0": page("s1", [event("$m", "go")])}, lambda _: reply(status=401))) as server:
        c.drive(server, "once-intake", position="s0")
        out, _ = c.drive(server, "once-delivery", code=1)
        equal(out["halt"], SEND_REFUSED, "halt")
        equal(len(puts(server)), 1, "one request")
    equal(c.sql("SELECT state FROM specialist_outbox"), [("retryable_failure",)], "the message stays")


def sync_refused(c):
    for number, answer in enumerate((reply(status=400),
                                     reply(status=302, headers=[("Location", f"https://{HOST}/elsewhere")]))):
        with c.server(lambda _, answer=answer: answer) as server:
            out, _ = c.drive(server, "once-intake", code=1, position=f"s{number}")
            equal(out["halt"], SYNC_REFUSED, "halt")
            equal(len(server.requests), 1, "one request and no redirect")


def outage(c):
    answers = [reply(status=503), reply(status=503), reply(status=429, headers=[("Retry-After", "1")]),
               page("s1", [event("$m", "go")])]

    def answer(request):
        if request["method"] == "PUT":
            return receipt()
        since = since_of(request)
        if since != "s0":
            return page(since)
        return answers.pop(0) if len(answers) > 1 else answers[0]

    with c.server(answer) as server, c.running(server, "serve", position="s0") as started:
        c.until("the job", lambda: c.sql("SELECT count(*) FROM specialist_tasks") == [(1,)], started)
        started[0].send_signal(signal.SIGTERM)
        _, err = c.finish(started)
    lines = err.splitlines()
    equal(lines.count("specialist: matrix: sync failed: status 503"), 1, f"one note for 503 in {lines}")
    equal(lines.count("specialist: matrix: sync failed: status 429"), 1, f"one note for 429 in {lines}")
    equal(len(lines), 2, f"nothing else noted: {lines}")


def foreign_rows(c):
    other = "!other:x"
    with c.server(script({"s0": page("s1", [event("$m", "go")], room=other)})) as server:
        out, _ = c.drive(server, "once-intake", position="s0", room=other)
        equal(out["accepted"], ["$m"], "job of the other room")
        out, _ = c.drive(server, "once-delivery")
        equal((out["halt"], out["delivered"], len(puts(server))), ("", [], 0), "nothing sent")
    equal(c.sql("SELECT room_id,state FROM specialist_outbox"), [(other, "pending")], "row untouched")


def stop_during_long_poll(c):
    with c.server(lambda _: reply(silent=True)) as server, c.running(server, "serve", position="s0") as started:
        c.until("the long poll", lambda: len(server.requests) >= 1, started)
        require("timeout=25000" in server.requests[0]["path"], server.requests[0]["path"])
        begun = time.monotonic()
        started[0].send_signal(signal.SIGTERM)
        c.finish(started)
        require(time.monotonic() - begun < 5, f"stop took {time.monotonic() - begun:.1f} s")


def secrets(c):
    with c.server(script({"s0": page("s1", [event("$m", "go")])})) as server:
        c.drive(server, "once-intake", position="s0", routing=ROUTING)
        c.drive(server, "once-delivery")
        require(server.requests, "no request")
        for request in server.requests:
            require(TOKEN not in request["path"] and TOKEN.encode() not in request["body"], request["path"])
            for name, value in request["headers"]:
                require(TOKEN not in value or name.lower() == "authorization", name)
    require(TOKEN.encode() not in c.output, "the token reached the output")
    for path in c.dir.rglob("*"):
        if path.is_file():
            require(TOKEN.encode() not in path.read_bytes(), f"the token is in {path}")


def cli_refusals(c):
    f = base.Fixture("matrix-cli-refusals", c.run.noko)
    good = json.loads(configuration())["matrix"]
    url = "Matrix homeserver must be an HTTPS URL"
    cases = [
        ({"matrix": good}, "Matrix access token is unavailable from accessTokenEnvironment"),
        ({"matrix": dict(good, fixtureAccessToken="canary-fixture", accessTokenEnvironment=None)},
         "Matrix fixtureAccessToken needs a mock scenario"),
        ({"matrix": dict(good, fixtureAccessToken="canary-fixture")},
         "Matrix fixtureAccessToken needs a mock scenario"),
        ({"matrix": dict(good, homeserver="http://canary.example.test")}, url),
        ({"matrix": dict(good, homeserver="https://127.0.0.1")}, url),
        ({"matrix": dict(good, homeserver=f"https://{HOST}:8443")}, url),
        ({"matrix": good, "wrike": {}}, "Wrike transport is not supported"),
    ]
    path = f.wd / "transport.json"
    arguments = ("serve", "--once", "--transport-config", "transport.json")
    for config, text in cases:
        path.write_text(json.dumps(config))
        equal(f.call(*arguments, code=1), f"specialist: {text}\n".encode(), "refusal")
    path.write_text(json.dumps({"matrix": good}))
    f.env["NOKO_MATRIX_TOKEN"] = "canary-environment"
    for extra in (("--workflow", "flow"), ("--variables", "{}")):
        equal(f.call(*arguments, *extra, code=1),
              b"specialist: serve routing requires --workflow and --specialist-config\n", "routing")
    equal(f.call(*arguments, "--cursor", "a\nb", code=1), b"specialist: invalid --cursor\n", "cursor")
    require(not f.database.exists(), "a refusal created the store")


def cli_message(c):
    f = base.Fixture("matrix-cli-message", c.run.noko)
    source = {"format": "noko-local-v1", "id": "echo", "entryStepId": "s",
              "nodes": [{"id": "n", "kind": "literal", "text": "{{message}}"}],
              "steps": [{"id": "s", "nodeId": "n"}], "transitions": []}
    path = f.project / "echo.json"
    path.write_text(json.dumps(source, separators=(",", ":")))
    os.chmod(path, 0o600)
    f.catalog("import", "echo", "echo.json", "--request", f"{2:032x}", "--reason", "gate")
    f.call("smoke")
    body = 'say "hi"\nand bye'
    task = task_of("$cli")
    f.sql("INSERT INTO specialist_intake_metadata VALUES(?,'acc','@ann:x',?,'','work','$cli')", task, ROOM)
    f.sql("INSERT INTO specialist_tasks(task_id,principal,request_hash,state,created_at,event_at) "
          "VALUES(?,'p',?,'queued','2026-01-01T00:00:00Z','2026-01-01T00:00:00Z')", task, bytes(32))
    f.sql("INSERT INTO specialist_continuations VALUES('$cli',?,?)", task,
          json.dumps({"body": body, "specialistConfig": "{}", "variables": {}, "workflow": "echo"}))
    equal(f.call("serve", "--once"), base.line(
        {"acceptedInbound": [], "continuations": [], "deliveries": [], "executed": [task],
         "mode": "durable_supervised_lanes"}), "reply")
    equal(f.sql("SELECT state FROM specialist_tasks WHERE task_id=?", task), [("completed",)], "state")
    equal(f.sql("SELECT json_extract(payload,'$.message'),room_id FROM specialist_outbox WHERE task_id=? "
                "ORDER BY seq DESC LIMIT 1", task), [(f"task {task} is completed\n\n{body}", ROOM)], "posted result")


CASES = (first_start, message_to_job, control, redeliver, malformed_page, oversized_position,
         unauthorized_send, sync_refused, outage, foreign_rows,
         stop_during_long_poll, secrets, cli_refusals, cli_message)


# ---- driver ownership, with recording doubles in place of the driver ------------

class Pipe:
    def __init__(self, broken=False):
        self.broken, self.written = broken, []

    def write(self, data):
        if self.broken:
            raise BrokenPipeError("injected")
        self.written.append(data)

    def close(self):
        pass


class Double:
    """A process that records how it is shut down. It dies of SIGTERM unless
    deaf, and of SIGKILL always. hangs makes communicate time out."""

    def __init__(self, broken=False, deaf=False, hangs=False):
        self.stdin, self.stdout = Pipe(broken), Pipe()
        self.deaf, self.hangs = deaf, hangs
        self.returncode = self.dying = None
        self.log = []
        self.code, self.out = 0, b'{"accepted":[],"continuations":[],"delivered":[]}'

    def poll(self):
        return self.returncode

    def send_signal(self, number):
        self.log.append("signal")

    def terminate(self):
        self.log.append("terminate")
        if not self.deaf:
            self.dying = -signal.SIGTERM

    def kill(self):
        self.log.append("kill")
        self.dying = -signal.SIGKILL

    def wait(self, timeout=None):
        self.log.append("wait")
        if self.dying is None:
            raise subprocess.TimeoutExpired("double", timeout)
        self.returncode = self.dying
        return self.returncode

    def communicate(self, timeout=None):
        self.log.append("communicate")
        if self.hangs:
            raise subprocess.TimeoutExpired("double", timeout)
        self.returncode = self.code
        return self.out, None


class NoServer:
    port = 1
    requests = [{"path": "?timeout=25000"}]


def doubled(run, name, double):
    c = Case(run, name)
    c.popen = lambda *args, **extra: double
    c.server = lambda *args: contextlib.nullcontext(NoServer())
    return c


def refused_wait(*args):
    raise AssertionError("injected")


def driver_ownership(run):
    """Every failing path reaps the driver before the failure is reported."""
    reaped = ["terminate", "wait"]
    forced = ["terminate", "wait", "kill", "wait"]
    number = 0
    for case in (redeliver, outage, stop_during_long_poll):
        for broken, deaf, hangs, want in (
                (True, False, False, reaped), (True, True, False, forced),
                (False, False, False, reaped), (False, True, False, forced),
                (False, False, True, ["signal", "communicate", *reaped]),
                (False, True, True, ["signal", "communicate", *forced])):
            number += 1
            double = Double(broken, deaf, hangs)
            c = doubled(run, f"own-{number}", double)
            c.drive = lambda *args, **extra: None
            c.until = (lambda *args: None) if hangs else refused_wait
            expected = BrokenPipeError if broken else subprocess.TimeoutExpired if hangs else AssertionError
            try:
                case(c)
            except expected:
                pass
            else:
                raise AssertionError(f"{case.__name__}: {expected.__name__} was swallowed")
            what = f"{case.__name__} broken={broken} deaf={deaf} hangs={hangs}"
            equal(double.log, want, what)
            require(double.returncode is not None, f"{what}: not reaped")
    double = Double()
    c = doubled(run, "own-clean", double)
    with c.running(NoServer(), "once-intake") as started:
        c.finish(started)
    equal(double.log, ["communicate"], "a finished driver is not shut down again")


@contextlib.contextmanager
def closes_then_raises(path, mode):
    with open(path, mode) as file:
        yield file
    raise OSError("injected close")


def refused_sink_ownership(run):
    """A driver whose parent handle cannot close is reaped and never gets the token."""
    for number, (deaf, want) in enumerate(((False, ["terminate", "wait"]),
                                           (True, ["terminate", "wait", "kill", "wait"]))):
        double = Double(deaf=deaf)
        c = doubled(run, f"own-sink-{number}", double)
        c.open = closes_then_raises
        try:
            c.start(NoServer(), "once-intake")
        except OSError as error:
            equal(str(error), "injected close", "the cause")
        else:
            raise AssertionError("the close failure was swallowed")
        equal(double.stdin.written, [], "no token was written")
        equal(double.log, want, f"sink deaf={deaf}")
        require(double.returncode is not None, f"sink deaf={deaf}: not reaped")


def safe_report(error):
    """The traceback of a failed case, or only its places when it holds the token."""
    report = "".join(traceback.format_exception(error))
    if TOKEN not in report:
        return report
    places = " > ".join(f"{frame.name}:{frame.lineno}" for frame in traceback.extract_tb(error.__traceback__))
    return f"{type(error).__name__} at {places}: the report held the token and is withheld\n"


def attempt(run, name, case):
    """None for a passing case, else its report."""
    try:
        case(Case(run, name))
    except Exception as error:  # every case is reported before the run fails
        return safe_report(error)
    return None


def finishes(out, stderr, code):
    def case(c):
        double = Double()
        double.out, double.code = out, code
        errors = c.dir / "stderr"
        errors.write_bytes(stderr)
        c.finish((double, errors))
    return case


def diagnostics_are_clean(run):
    """No failing case shows the token, whatever carried it."""
    good = b'{"accepted":[],"continuations":[],"delivered":[]}'
    leak = TOKEN.encode()
    failing = [lambda c: equal([["Bearer " + TOKEN]], [["Bearer other"]], "bearer"),
               lambda c: require(False, f"{SYNC}?since={TOKEN}")]
    for code in (0, 1):
        failing += [finishes(b'{"leaked":"' + leak + b'"}', b"", code), finishes(leak, b"", code),
                    finishes(good, leak, code)]
    for number, case in enumerate(failing):
        report = attempt(run, f"clean-report-{number}", case)
        require(report is not None, f"report row {number} passed")
        require(TOKEN not in report, f"report row {number} shows the token")
    require(attempt(run, "clean-report-delivery", finishes(good, b"", 0)) is None, "a clean delivery failed")


class Run:
    def __init__(self, driver, noko):
        self.driver, self.noko = driver, noko
        home = base.FIXTURES / "matrix-pki"
        home.mkdir(mode=0o700)
        self.pki = Pki.generate(home, domain=HOST)


def cases(driver, noko, directory):
    load(directory)
    run = Run(driver, noko)
    failed = []

    def one(case):
        report = attempt(run, case.__name__, case)
        if report is None:
            print(f"ok   {case.__name__}", flush=True)
        else:
            failed.append(case.__name__)
            print(f"FAIL {case.__name__}\n{report}", flush=True)

    driver_ownership(run)
    refused_sink_ownership(run)
    diagnostics_are_clean(run)
    with ThreadPoolExecutor(max_workers=WORKERS) as pool:
        list(pool.map(one, CASES))
    require(not failed, f"failed cases: {failed}")
    print("matrix lanes and CLI passed")


def main():
    if len(sys.argv) != 5 or sys.argv[1] not in ("model", "run"):
        sys.exit(__doc__)
    first, second = (Path(a).resolve(strict=True) for a in sys.argv[2:4])
    directory = Path(sys.argv[4]).resolve()
    if sys.argv[1] == "model":
        model(first, second, directory)
    else:
        cases(first, second, directory)


if __name__ == "__main__":
    main()
