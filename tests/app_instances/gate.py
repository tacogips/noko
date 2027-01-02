"""Gate for the Instances and Settings screens of the Noko app
(docs/migration/noko-app-instances.md, section 10).

usage: gate.py source
       gate.py model <ask-replay> <dir>
       gate.py run <driver> <noko-app> <noko> <dir>

Expected values are written by hand from the design. Every HOME is new and lies
below <dir>. No window is shown, noko-app is only asked for its help, the plan
makes no agent call and every server listens on loopback.
"""
import contextlib
import http.client
import io
import json
import os
from pathlib import Path
import re
import select
import signal
import socket
import stat
import subprocess
import sys
import time

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "app_shell"))
import check  # noqa: E402
import harness  # noqa: E402

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402
from check import Box, equal, number, private, require, run_parts  # noqa: E402
from held import strict_object, strict_value  # noqa: E402

check.MODELS["ask"] = ("odin/appscreens/fence/ask.qnt",
                       ["detail_run", "answered_waits_run", "stale_run", "back_and_forth_run", "full_hub_run"])

check.MODELS["create"] = ("odin/appscreens/settings/create.qnt", [
    "busy_then_read_run", "uncertain_first_read_run", "stale_run", "refused_run", "coalesced_run",
])

# The value of the instance's variable. It may never reach the app's data.
MARKER = "synthetic-private-value-7c1e"
UPDATE = "mutation($i: JSON!) { updateWorkflowInstance(input: $i) }"
READY_LIMIT = 60
# The longest readiness record.
READY_BYTES = 256
# One whole HTTP exchange, headers and body: at most this many bytes received and
# this many seconds, however the server splits them.
REPLY_BYTES = 1 << 20
REPLY_LIMIT = 60


# The screen and the command that cancel a run of a plan they selected. The
# Instances fixture has no engine journal, so no run of it reaches the cancel.
CANCEL_CALLERS = ("odin/appscreens/instances/store_darwin.odin", "odin/cmd/noko/instance_execution_darwin.odin")
CANCEL_PINS = "c.target.selected.revision, c.target.selected.instance"


def cancels_checked(text):
    """Whether text cancels once, through the checked call with both pins, and
    never through the unchecked one."""
    code = re.sub(r"//[^\n]*", "", text)
    calls = re.findall(r"\bpinned_cancel_checked\(([^\n]*)", code)
    return (len(calls) == 1 and CANCEL_PINS in calls[0]
            and re.search(r"\bpinned_cancel\(", code) is None)


def source():
    for name in CANCEL_CALLERS:
        text = (check.ROOT / name).read_text()
        require(cancels_checked(text), name + ": a cancel does not name the selected plan")
        # The rule refuses one pin less and the old call.
        one_pin = text.replace(CANCEL_PINS, "c.target.selected.revision")
        old_call = re.sub(r"pinned_cancel_checked\(([^\n]*?), " + re.escape(CANCEL_PINS),
                          r"pinned_cancel(\1", text)
        for mutant in (one_pin, old_call):
            require(mutant != text and not cancels_checked(mutant), name + ": the cancel rule accepts a defect")
    print(f"source: {len(CANCEL_CALLERS)} cancel callers", flush=True)


def quiet_before(before, last):
    """ask.qnt need changes only the event, the post decision and `posting`, and
    is disabled while a post is on its way. So the state before it posts
    nothing and has every other value, read as integers, the same."""
    if not before or before["post"] is not False or before["posting"] is not False:
        return False

    def kept(state):
        return ([number(state["a"][name]) for name in ("ticket", "asked")]
                + [number(state["seen"][name]) for name in ("stamp", "detail")]
                + [number(state[name]) for name in
                   ("selected", "list", "want", "read", "nextTicket", "posts", "refusals", "moves")]
                + [state["flight"] == {"#set": []}])

    return kept(before) == kept(last)


def reposts_answered_key(states):
    """ask.qnt: with no request open, a detail that is not on screen is asked for
    again under the key of the last one. The key is stamp * 10 + selection of the
    screen, whatever list the reader has by now. That list is never older than
    the screen's: change only raises it, take and answer copy it to the screen.

    The last key stays only after a success (answer): the reader then wants the
    selection, no request is in flight and not every post was refused. Each post
    took one ticket and, until this one, followed a move or a refusal
    (ask.qnt safe: posts <= moves + refusals). The state before it (quiet_before) had that key and no
    request open already.

    A request is refused when the list moved past its stamp, and answer then
    shows the newer list, so every refusal is its own advance of seen.stamp from
    1: there are at most seen.stamp - 1. A newer stamp than 1 needs at least one
    advance, which can jump. Each distinct nonzero identity selected, shown or
    loaded also needs its own choose move. Only choose (while moves < 6) and a
    strict advance of seen.stamp count, so moves <= 6 + seen.stamp - 1.

    The reader loads only the identity it was asked for, and only a success
    changes that. With a single success it has asked for the selection alone, so
    it has published no detail or that one, and the screen, which does not show
    the selection, shows none."""
    before, last = states[-2] if len(states) > 1 else {}, states[-1]
    event, seen = last["ev"], last["seen"]
    key = number(event["key"])
    selected, stamp, shown = number(last["selected"]), number(seen["stamp"]), number(seen["detail"])
    listed = number(last["list"])
    want, posts, refusals = number(last["want"]), number(last["posts"]), number(last["refusals"])
    moves = number(last["moves"])
    read = number(last["read"])
    loaded = read in (0, 1, 2) and (posts - refusals != 1 or (read in (0, selected) and shown == 0))
    choices = len({selected, shown, read} - {0})
    answered = (want == selected and last["flight"] == {"#set": []} and 0 <= refusals < posts
                and refusals <= stamp - 1 and posts <= moves + refusals
                and choices + max(refusals, int(stamp > 1)) <= moves <= 6 + stamp - 1
                and number(last["nextTicket"]) == posts + 1)
    return (quiet_before(before, last) and answered and loaded and selected in (1, 2)
            and stamp in (1, 2, 3) and stamp <= listed <= 3 and key == stamp * 10 + selected
            # Some other detail or none is on screen.
            and shown in (0, 1, 2) and shown != selected
            and number(last["a"]["asked"]) == key and number(last["a"]["ticket"]) == 0
            and event["kind"] == "need" and event["shown"] is False and number(event["ticket"]) == 0
            and event["done"] is False and last["post"] is True and last["posting"] is True)


def require_removed(result, revision):
    """The one answer about an instance that was removed: its tombstone's
    revision, which no key that was never made has."""
    equal((result.returncode, result.stdout, result.stderr),
          (1, b"", f"noko: instance: NotFound revision={revision}\n".encode()), "a removed instance")


def model(replay, directory):
    rule = "not(e.shown) and x.asked != e.key }"
    faults = fault_controls.wanted("verify:app-instances", [("model rule", check.ROOT / check.MODELS["ask"][0], rule)])
    directory = Path(directory).resolve()
    directory.mkdir(parents=True, mode=0o700)
    traces = check.traces_of("ask", directory / "ask")
    check.replay(replay, traces, ignored="none")

    # A screen that asks again for the key it has asked for must be caught.
    if faults:
        text = (check.ROOT / check.MODELS["ask"][0]).read_text()
        equal(text.count(rule), 1, "the rule to replace")
        mutant = directory / "ask.qnt"
        mutant.write_text(text.replace(rule, "not(e.shown) }"))
        check.seeded(directory, mutant, reposts_answered_key)
        print("model: traces replayed and the repeated request violates safe", flush=True)
    create_model(directory)


def create_model(directory):
    directory = Path(directory).resolve()
    proof = check.ROOT / "odin/appscreens/settings/proofs/Create.lean"
    require(not re.search(r"\b(sorry|admit|native_decide|unsafe|partial|axiom)\b", proof.read_text()),
            "creation proof contains a hole or a new axiom")
    raven = check.ROOT / ".raven/raven"
    subprocess.run([raven, "lean", "prove", proof], check=True, cwd=check.ROOT)
    source = check.ROOT / check.MODELS["create"][0]
    subprocess.run([raven, "quint", "check", source], check=True, cwd=check.ROOT)
    binary = directory / "create-replay"
    subprocess.run(["odin", "build", "tests/app_instances/create_replay", "-vet", check_modes.tool(),
                    f"-out:{binary}"], check=True, cwd=check.ROOT)
    traces = check.traces_of("create", directory / "create")
    replay_home = Box(directory, "create-replay-home")
    result = replay_home.run(binary, *traces)
    check.require_replayed(result, traces)


def drive(box, driver, mode):
    """The driver's lines and everything it wrote."""
    done = box.run(driver, mode, str(box.base))
    return harness.read_objects(done.stdout), done.stdout + done.stderr


def write_private(path, data):
    path.write_bytes(data)
    os.chmod(path, 0o600)
    return path


def app_root(box):
    return private(private(box.home / ".noko") / "nokoapp")


def store_args(store, scope):
    return ["--store", str(store), "--profile", "default", "--scope", scope]


def instance(box, noko, verb, store, scope, *rest, code=0):
    return box.run(noko, "instance", verb, *store_args(store, scope), *rest, code=code)


def make_instance(box, noko, store, scope, identity, name, definition):
    instance(box, noko, "create", store, scope, "--identity", identity, "--workflow", "daily",
             "--definition", str(definition), "--display-name", name, "--if-revision", "0")


def instances_box(directory, name, noko):
    """A box with nightly, which has run once."""
    box = Box(directory, name)
    store = private(app_root(box) / "instances")
    definition = write_private(box.base / "daily.json", json.dumps(check.DAILY).encode())
    make_instance(box, noko, store, "user", "nightly", "Nightly", definition)
    instance(box, noko, "reload", store, "user", "--identity", "nightly", "--if-revision", "1",
             "--definition", str(definition))
    instance(box, noko, "run", store, "user", "--identity", "nightly", "--if-revision", "1")
    return box, store, definition


class TimedReader(io.RawIOBase):
    """The bytes of one socket against one deadline and one byte budget. A socket
    timeout alone starts again at every fragment."""

    def __init__(self, sock, deadline, clock):
        super().__init__()
        self.sock, self.deadline, self.clock, self.total = sock, deadline, clock, 0
        self.raw = sock.makefile("rb", buffering=0)

    def readable(self):
        return True

    def left(self):
        left = self.deadline - self.clock()
        require(left > 0, "the reply took too long")
        return left

    def readinto(self, buffer):
        self.sock.settimeout(self.left())
        count = self.raw.readinto(buffer)
        require(count is not None, "the reply stalled")
        self.total += count
        require(self.total <= REPLY_BYTES, "the reply is too long")
        self.left()
        return count

    def close(self):
        self.raw.close()
        super().close()


class TimedSocket:
    """Stands for the socket of one connection of http.client."""

    def __init__(self, sock, deadline, clock):
        self.sock, self.deadline, self.clock = sock, deadline, clock

    def sendall(self, data):
        left = self.deadline - self.clock()
        require(left > 0, "the request took too long")
        self.sock.settimeout(left)
        self.sock.sendall(data)

    def makefile(self, *_):
        return io.BufferedReader(TimedReader(self.sock, self.deadline, self.clock))

    def close(self):
        self.sock.close()


def exchange(connect, port, method, path, body=None, headers=None, clock=time.monotonic):
    """One request to a loopback server: (status, the whole reply body), bounded
    by REPLY_BYTES and REPLY_LIMIT. The response and the connection are closed on
    every path."""
    deadline = clock() + REPLY_LIMIT
    with contextlib.closing(connect("127.0.0.1", port, timeout=REPLY_LIMIT)) as connection:
        connection.connect()
        connection.sock = TimedSocket(connection.sock, deadline, clock)
        connection.request(method, path, body, headers or {})
        with contextlib.closing(connection.getresponse()) as response:
            # length: what Content-Length still promises, None without one.
            require(response.length is None or response.length <= REPLY_BYTES,
                    f"the reply announces {response.length} bytes")
            reply = bytearray()
            while part := response.read1(65536):
                reply += part
                require(len(reply) <= REPLY_BYTES, "the reply is too long")
                require(clock() < deadline, "the reply took too long")
            require(not response.length, f"the reply was cut {response.length} bytes short")
            return response.status, bytes(reply)


def holds_marker(value):
    """Whether MARKER is in some key or text of one JSON value, however the reply
    wrote it."""
    pending = [value]
    while pending:
        item = pending.pop()
        if type(item) is str:
            if MARKER in item:
                return True
        elif type(item) is dict:
            pending.extend(item)
            pending.extend(item.values())
        elif type(item) is list:
            pending.extend(item)
    return False


def require_updated(status, raw):
    """The one reply to the update: nightly of the user scope at revision 2 with
    the one variable it now names, and the fields the update left alone: its
    workflow, the workflow scope user that the CLI's create gave it
    (odin/instances/service_darwin.odin, no selector) and its display name.
    errors is absent or an empty list. The body never goes into a message: it may
    hold the value that must not be shown."""
    require(status == 200, f"update: status {status}")
    require(MARKER.encode() not in raw, "update: the reply shows the value of the variable")
    try:
        reply = strict_object(raw)
    except ValueError:
        reply = None
    # Outside the handler: its error keeps the whole reply.
    require(reply is not None, "update: the reply is not one strict JSON object")
    require(not holds_marker(reply), "update: the reply shows the value of the variable")
    require(harness.same(reply.get("errors", []), []), "update: the reply has errors")
    row = reply.get("data")
    row = row.get("updateWorkflowInstance") if type(row) is dict else None
    require(type(row) is dict, "update: no data.updateWorkflowInstance")
    config = row.get("configuration")
    got = [row.get("identity"), row.get("scope"), row.get("workflowId"), row.get("workflowScope"),
           row.get("displayName"), row.get("revision"),
           config.get("environmentVariables") if type(config) is dict else None]
    require(harness.same(got, ["nightly", "user", "daily", "user", "Nightly", "2", ["GATE_NAME"]]),
            "update: the reply is not the updated instance")


def set_environment(box, noko, store, popen=subprocess.Popen, connect=http.client.HTTPConnection, ready=None):
    """One update through the loopback server of the instance commands."""
    ready = ready or ready_port
    secret = os.urandom(32).hex()
    server = popen(
        [str(noko), "instance", "serve", *store_args(store, "user"), "--once", "--allow", "write", "--historical"],
        env=box.env(), cwd=box.base, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    with harness.owned_child(server, "the instance server"):
        server.stdin.write(secret.encode() + b"\n")
        server.stdin.close()
        server.stdin = None
        port = ready(server, b"/graphql")
        body = {"query": UPDATE, "variables": {"i": {
            "identity": "nightly", "ifRevision": "1",
            "configuration": {"environmentVariables": {"GATE_NAME": MARKER}}}}}
        status, raw = exchange(connect, port, "POST", "/graphql", json.dumps(body),
                               {"Content-Type": "application/json", "Authorization": "Bearer " + secret})
        require_updated(status, raw)
        server.communicate(timeout=READY_LIMIT)
        equal(server.returncode, 0, "the instance server")


def ready_port(process, path, limit=READY_LIMIT, wait=select.select, read=os.read, clock=time.monotonic):
    """The port of the one readiness record http://127.0.0.1:PORT<path>, read
    through its LF against one deadline and at most READY_BYTES long."""
    deadline = clock() + limit
    fd = process.stdout.fileno()
    line = b""
    while b"\n" not in line:
        left = deadline - clock()
        require(left > 0 and wait([fd], [], [], left)[0], f"no readiness line: {line!r}")
        part = read(fd, READY_BYTES + 1 - len(line))
        require(part, f"the server ended in its readiness line: {line!r}")
        line += part
        require(len(line) <= READY_BYTES, f"the readiness line is too long: {line!r}")
    found = re.fullmatch(rb"http://127\.0\.0\.1:([1-9][0-9]{0,4})" + re.escape(path) + rb"\n", line)
    require(found is not None and int(found[1]) <= 65535, f"readiness line {line!r}")
    return int(found[1])


def row(scope, identity, name, revision):
    return {"scope": scope, "identity": identity, "name": name, "workflow": "daily", "revision": revision}


def detail(environment, runs, total):
    return {"identity": "nightly", "environment": environment, "variables": "", "nodes": "",
            "runs": [{"session": session, "phase": phase} for session, phase in runs], "total": total}


def instances_part(directory, driver, noko):
    box, store, definition = instances_box(directory, "instances", noko)
    make_instance(box, noko, store, "project", "team", "Team", definition)
    set_environment(box, noko, store)
    before = instance(box, noko, "show", store, "user", "--identity", "nightly").stdout
    lines, raw = drive(box, driver, "instances")
    nightly, team = row("user", "nightly", "Nightly", 2), row("project", "team", "Team", 1)
    equal(lines, [
        {"profile": "default", "folder": "Ready", "rows": [nightly, team]},
        {"action": "show", "code": "Done"},
        detail("GATE_NAME", [(1, "completed")], 1),
        {"action": "remove", "code": "Done"},
        {"profile": "default", "folder": "Ready", "rows": [nightly]},
    ], "instances")
    require(b"GATE_NAME" in raw and MARKER.encode() not in raw, "a value of the environment was shown")
    gone = instance(box, noko, "show", store, "project", "--identity", "team", code=None)
    require_removed(gone, 2)  # made at revision 1
    after = instance(box, noko, "show", store, "user", "--identity", "nightly").stdout
    equal(after, before, "nightly")
    print("instances: listed, shown and removed", flush=True)


def stop_part(directory, driver, noko):
    box, store, _ = instances_box(directory, "stop", noko)
    lines, _ = drive(box, driver, "stop")
    equal(lines, [
        {"action": "show", "code": "Done"},
        detail("", [(2, "running"), (1, "completed")], 2),
        {"action": "stop", "code": "Settled"},
        detail("", [(2, "completed"), (1, "completed")], 2),
    ], "stop")
    out = instance(box, noko, "executions", store, "user", "--identity", "nightly").stdout
    equal([(r["sessionId"], r["status"]) for r in strict_value(out, list)], [("2", "completed"), ("1", "completed")],
          "executions")
    print("stop: a run that had ended was settled", flush=True)


def profiles_part(directory, driver, noko):
    box = Box(directory, "profiles")
    profiles = private(app_root(box) / "profiles")
    box.run(noko, "config", "init", "--profile-dir", str(profiles), "--profile", "default")
    lines, _ = drive(box, driver, "profiles")

    def step(name, active, names, color):
        return {"step": name, "state": "Ready", "active": active, "names": names, "has_settings": True,
                "color": color}

    def done(action):
        return {"action": action, "code": "Done"}

    both = ["default", "work"]
    equal(lines, [
        step("first", "default", ["default"], "Unset"),
        step("created", "default", both, "Unset"),
        done("use"), step("used", "work", both, "Unset"),
        done("color"), step("dark", "work", both, "Dark"),
        done("use"), step("back", "default", both, "Unset"),
        done("remove"), step("removed", "default", ["default"], "Unset"),
    ], "profiles")
    print("profiles: made, used, colored and removed", flush=True)


def workers(fault="None", writable=False, enabled=False, count=1, phase="Stopped", live=0, result=0):
    return {"fault": fault, "writable": writable, "enabled": enabled, "count": count, "phase": phase,
            "live": live, "result": result}


def answer(action, code):
    return {"action": action, "code": code}


def serving(box, noko, driver, write, popen=subprocess.Popen, connect=http.client.HTTPConnection, ready=None):
    """The workers mode against a `noko serve` of this box."""
    env = box.env()
    env["NOKO_WORKERS_PROFILE"] = "default"
    if write:
        env["NOKO_WORKERS_WRITE_PROFILE"] = "default"
    ready = ready or ready_port
    server = popen([str(noko), "serve", "--port", "0"], env=env, cwd=box.base,
                   stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    with harness.owned_child(server, "noko serve"):
        port = ready(server, b"")
        status, raw = exchange(connect, port, "GET", "/api/v1/bootstrap")
        require(status == 200, f"bootstrap: status {status}")
        token = strict_object(raw)["csrfToken"]
        probe = strict_object((box.home / ".noko/serve-web.json").read_bytes())["probe_token"]
        lines, raw = drive(box, driver, "workers")
        for secret in (token, probe):
            require(secret.encode() not in raw, "a token was shown")
        server.send_signal(signal.SIGINT)
        server.communicate(timeout=READY_LIMIT)
        equal(server.returncode, 0, "noko serve")
    return lines


def workers_part(directory, driver, noko):
    stopped = {"shutdown": True}
    lines = serving(Box(directory, "workers"), noko, driver, True)
    equal(lines, [
        workers(writable=True),
        answer("write", "Done"), workers(writable=True, enabled=True, count=3),
        answer("start", "Done"), workers(writable=True, enabled=True, count=3, phase="Running", live=3, result=6),
        answer("stop", "Done"), workers(writable=True, enabled=True, count=3, result=6),
        stopped,
    ], "workers")
    lines = serving(Box(directory, "read-only"), noko, driver, False)
    equal(lines, [workers(), answer("write", "Not_Allowed"), stopped], "workers without the write grant")

    lines, _ = drive(Box(directory, "no-server"), driver, "workers")
    equal(lines, [workers("Not_Running", count=0), answer("write", "Not_Running"), stopped],
          "workers without a server")

    # Accepted by the system and never answered.
    box = Box(directory, "silent")
    state = private(box.home / ".noko")
    with socket.socket() as listener:
        listener.bind(("127.0.0.1", 0))
        listener.listen(64)
        record = json.dumps({"host": "127.0.0.1", "port": listener.getsockname()[1]}).encode()
        write_private(state / "serve-web.json", record)
        lines, _ = drive(box, driver, "workers")
    # The timeout happened during the read, before the driver had a host
    # observation. The bound write refuses an absent observation as stale.
    equal(lines, [workers("Timeout", count=0), answer("write", "Stale"), stopped],
          "workers of a silent server")
    print("workers: changed, started and stopped; read only, absent and silent servers", flush=True)


# What the driver's records mode prints: each builder's refused requests for
# memory, then its whole record.
RECORDS = [
    {"builder": "rows", "refused": 1},
    {"profile": "default", "folder": "Ready", "rows": [row("user", "nightly", "Nightly", 2)]},
    {"builder": "detail", "refused": 1},
    detail("GATE_NAME", [(1, "completed")], 1),
    {"builder": "profiles", "refused": 1},
    {"step": "used", "state": "Ready", "active": "work", "names": ["default", "work"], "has_settings": True,
     "color": "Dark"},
    {"builder": "store path", "refused": 1},
    {"builder": "run folder", "refused": 2},
    {"folder": "/synthetic/store/run-12"},
    {"builder": "serialization", "refused": 1},
]


# Then the steps with a dependent request on a session with fake effects: show
# after the rows, remove after the details and use after the profiles. A refused
# place writes no byte of its line and makes no request that depends on it.
def steps_expected():
    rows, shown, used = RECORDS[1], RECORDS[3], RECORDS[5]
    show, remove, use = ("show", 1), ("remove", 2), ("use", 3)

    def ended(name, code, *asked):
        return harness.trace(name, code, asked, 10_000, True)

    return [ended("rows array", 1), ended("rows line", 1),
            rows, ended("runs array", 1, show), rows, ended("detail line", 1, show),
            rows, shown, ended("names array", 1, show, remove), rows, shown, ended("profiles line", 1, show, remove),
            rows, shown, used, ended("nothing refused", 0, show, remove, use),
            # A line that is not written whole stops the steps before the request.
            ended("rows cut", 1), ended("rows unended", 1),
            rows, ended("detail cut", 1, show), rows, ended("detail unended", 1, show),
            rows, shown, ended("profiles cut", 1, show, remove),
            rows, shown, ended("profiles unended", 1, show, remove),
            rows, shown, used, ended("short writes", 0, show, remove, use)]


def records_part(directory, driver):
    lines, _ = drive(Box(directory, "records"), driver, "records")
    equal(lines, RECORDS + steps_expected(), "records and steps under refused memory")


def profile_image(home):
    """Record the private files and directory entries without writing anything."""
    paths = sorted(home.rglob("*"))
    result = {}
    for path in paths:
        info = path.lstat()
        permissions = stat.S_IMODE(info.st_mode)
        if stat.S_ISDIR(info.st_mode):
            equal(permissions, 0o700, f"{path.name} directory permissions")
            content = None
        else:
            require(stat.S_ISREG(info.st_mode), f"unexpected entry {path}")
            equal(permissions, 0o600, f"{path.name} file permissions")
            content = path.read_bytes()
        result[str(path.relative_to(home))] = (info.st_ino, permissions, info.st_mtime_ns, content)
    return result


def profile_line(step, catalog, active, name, generation, settings=0, color="Unset"):
    return dict(step=step, catalog=catalog, active=active, name=name, generation=generation,
                settings=settings, color=color, runs="runs" if settings else "",
                artifacts="artifacts" if settings else "")


def profile_bootstrap_part(directory, driver, fault_driver=None):
    box = Box(Path(directory), "profile-bootstrap")
    screen, _ = drive(box, driver, "profile_bootstrap_reopen")
    require(len(screen) == 6, f"wrong number of Settings records {screen}")
    generation = number(screen[1]["generation"])
    require(generation != 0, "work used the original store")
    equal(screen, [
        profile_line("created", 1, "default", "default", 0, 1),
        profile_line("created", 1, "default", "work", generation),
        profile_line("selected", 2, "work", "default", 0),
        profile_line("selected", 2, "work", "work", generation, 1),
        profile_line("dark", 2, "work", "default", 0),
        profile_line("dark", 2, "work", "work", generation, 2, "Dark"),
    ], "Settings bootstrap, selection and appearance")

    before = profile_image(box.home)
    independent, _ = drive(box, driver, "profile_read")
    equal(independent, [
        profile_line("read", 2, "work", "default", 0, 1),
        profile_line("read", 2, "work", "work", generation, 2, "Dark"),
    ], "independent catalog and settings after bootstrap")
    reopened, _ = drive(box, driver, "profile_reopen")
    equal(reopened, [dict(line, step="reopened") for line in screen[-2:]], "Settings after process relaunch")
    equal(profile_image(box.home), before, "profile storage during read-only relaunch")

    ready, _ = drive(box, driver, "profile_ready_create")
    require(len(ready) == 3, f"wrong number of Ready creation records {ready}")
    new_generation = number(ready[1]["generation"])
    require(new_generation not in (0, generation), "Ready creation reused a generation")
    equal(ready, [
        profile_line("ready-create", 3, "work", "default", 0),
        profile_line("ready-create", 3, "work", "next", new_generation),
        profile_line("ready-create", 3, "work", "work", generation, 2, "Dark"),
    ], "creation with an active edited profile")
    independent, _ = drive(box, driver, "profile_read")
    equal(independent, [
        profile_line("read", 3, "work", "default", 0, 1),
        profile_line("read", 3, "work", "next", new_generation, 1),
        profile_line("read", 3, "work", "work", generation, 2, "Dark"),
    ], "independent catalog and settings after Ready creation")
    if fault_driver:
        failed, _ = drive(box, fault_driver, "profile_rename")
        equal(failed, [{"action": "create", "code": "Failed"}], "failure before rename")
        unchanged, _ = drive(box, driver, "profile_read")
        equal(unchanged, independent, "catalog after pre-rename failure")
        uncertain, _ = drive(box, fault_driver, "profile_sync")
        equal(uncertain, [{"action": "create", "code": "Uncertain"}], "uncertain directory sync")
        visible, _ = drive(box, driver, "profile_read")
        require(len(visible) == 4, f"wrong uncertain publication {visible}")
        generation_fault = number(visible[1]["generation"])
        require(generation_fault not in (0, generation, new_generation), "uncertain publication reused a generation")
        equal(visible, [
            dict(independent[0], catalog=4),
            profile_line("read", 4, "work", "fault", generation_fault, 1),
            dict(independent[1], catalog=4),
            dict(independent[2], catalog=4),
        ], "readback after uncertain publication")
    print("profile bootstrap: cancelled, created, selected, edited, reopened and created on Ready", flush=True)


def profile_bootstrap_with_faults(directory, driver):
    records, _ = drive(Box(directory, "profile-records"), driver, "profile_records")
    equal(records, [profile_line("created", 1, "default", "work", 9, 1)], "creation record allocation sweep")
    fault_driver = directory / "profile-fault-driver"
    subprocess.run(["odin", "build", "tests/app_instances/driver", "-vet", check_modes.tool(),
                    "-define:LOCALCONFIG_FAULTS=true", f"-out:{fault_driver}"], cwd=check.ROOT, check=True)
    profile_bootstrap_part(directory, driver, fault_driver)


def entry_part(directory, noko_app):
    box = Box(directory, "entry")
    out = box.run(noko_app, "--help").stdout
    require(out.startswith(b"usage: noko-app"), f"help {out!r}")
    equal(sorted(box.home.rglob("*")), [], "the home after --help")
    print("entry: help changes nothing", flush=True)


def run(driver, noko_app, noko, directory):
    directory = Path(directory).resolve()
    directory.mkdir(parents=True, mode=0o700)
    driver, noko_app, noko = (Path(p).resolve() for p in (driver, noko_app, noko))
    parts = {
        "instances": lambda: instances_part(directory, driver, noko),
        "stop": lambda: stop_part(directory, driver, noko),
        "profiles": lambda: profiles_part(directory, driver, noko),
        "profile-bootstrap": lambda: profile_bootstrap_with_faults(directory, driver),
        "workers": lambda: workers_part(directory, driver, noko),
        "entry": lambda: entry_part(directory, noko_app),
        "records": lambda: records_part(directory, driver),
        "session": lambda: harness.require_sessions(
            harness.require_contained(driver, "instances", directory), [(10_000, True), (3000, True)]),
    }
    run_parts("app instances", parts)


if __name__ == "__main__":
    command, *arguments = sys.argv[1:]
    {"source": source, "model": model, "run": run, "profile-bootstrap": profile_bootstrap_part,
     "profile-create-model": create_model}[command](*arguments)
