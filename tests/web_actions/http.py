#!/usr/bin/env python3
"""Acceptance of the loopback instance writes with real executables.

Usage: http.py WORK ORACLE NOKO... Every HOME, store, definition and run root is
synthetic and lives below WORK. Only loopback is used. Durable outcomes are read
by the ORACLE program from the run directory, never from HTTP responses. One
finished run is named in WORK/oracle-run.json for the oracle controls of
check.py. Child streams go whole into private files and only a bounded part is
read back.
"""
import contextlib
import errno
import hashlib
import http.client
import json
import os
from pathlib import Path
import re
import select
import signal
import socket
import subprocess
import sys
import sysconfig
import tempfile
import time
import types

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "local_web"))
from owner import Owner  # noqa: E402

CANARY = "CANARY-actions-51c9"
API_404 = b'{"error":{"code":"not_found","message":"Unknown API route"},"revision":2}'
CAP = 2 * 1024 * 1024
ROOT_PATH = "/api/v1/instances"
# The host renders each reply of this journey, head and body, into 1536 bytes
# (odin/webhost/serve_darwin.odin, respond). Bootstrap is the largest of them.
REPLY_MAX = 1536
# The most of one child stream that is read back and accepted.
STREAM_MAX = 64 * 1024
# The all-zero digest of the sink that a cancelled or failed run keeps.
EMPTY_SINK = "0" * 64
# A literal whose characters and UTF-8 bytes differ. Counted by hand: ten ASCII
# characters, one of two bytes and one of three.
MULTIBYTE = "synthetic-\u00e9\u6f22"
MULTIBYTE_CHARACTERS, MULTIBYTE_BYTES = 12, 15
EXCHANGE_SECONDS = 30
HELD = b"held\n"
# The five lines of an ended run, as tests/web_actions/oracle/main.odin prints them.
TERMINAL = re.compile(rb"cause=([A-Za-z_]+)\nsink_size=(0|[1-9][0-9]*)\nsink=([0-9a-f]{64})\n"
                      rb"definition_matches=(true|false)\npolicy_matches=(true|false)\n")
FIELDS = ("cause", "sink_size", "sink", "definition_matches", "policy_matches")


def check(condition, what):
    if not condition:
        raise AssertionError(what)


def parse_report(data):
    """One whole oracle report: {"missing": ""} or {"running": ""} for a run that
    has not ended, else exactly the five terminal fields. Anything else, a cut or
    repeated line included, is refused."""
    if data in (b"missing\n", b"running\n"):
        return {data[:-1].decode(): ""}
    match = TERMINAL.fullmatch(data)
    check(match, f"oracle report of {len(data)} bytes is malformed")
    return dict(zip(FIELDS, (value.decode() for value in match.groups())))


def successful(text):
    """The report of a run that kept the literal text: the size and digest of its
    UTF-8 bytes."""
    data = text.encode("utf-8")
    return {"cause": "Succeeded", "sink_size": str(len(data)), "sink": hashlib.sha256(data).hexdigest(),
            "definition_matches": "true", "policy_matches": "true"}


def terminal(report, cause):
    """An ended run of this cause, of the definition and policy that were given."""
    got = parse_report(report) if isinstance(report, bytes) else report
    check(got.get("cause") == cause and got.get("definition_matches") == "true" and
          got.get("policy_matches") == "true", f"durable report is not a {cause} run of the given definition and policy")
    # odin/runstate/transition.odin keeps a sink only for a success.
    if cause in ("Cancelled", "Failed"):
        check(got.get("sink_size") == "0" and got.get("sink") == EMPTY_SINK, f"durable {cause} kept a sink")
    return got


def strict_json(data):
    """One JSON object in strict UTF-8 whose decoded keys are unique. No message
    quotes the document, which may hold a token."""
    def unique(pairs):
        found = {}
        for key, value in pairs:
            check(key not in found, "repeated JSON key")
            found[key] = value
        return found

    def constant(_):
        raise AssertionError("JSON constant")

    try:
        value = json.loads(data.decode("utf-8"), object_pairs_hook=unique, parse_constant=constant)
    except (UnicodeDecodeError, json.JSONDecodeError, RecursionError) as error:
        raise AssertionError(f"not strict JSON: {type(error).__name__}") from None
    check(type(value) is dict, "not a JSON object")
    return value


def session_id(value):
    """A canonical positive u64 in decimal."""
    check(type(value) is str and re.fullmatch(r"[1-9][0-9]{0,19}", value) and int(value) < 2 ** 64, "session shape")
    return value


def bootstrap(reply, profile, port):
    """The bootstrap document of the host that serves profile on port."""
    status, body = reply
    check(status == 200, f"bootstrap status {status}")
    got = strict_json(body)
    check(got.get("profile") == profile, "bootstrap profile")
    server = got.get("server")
    check(type(server) is dict and type(server.get("boundPort")) is int and server["boundPort"] == port,
          "bootstrap port")
    token = got.get("csrfToken")
    check(type(token) is str and re.fullmatch(r"[0-9a-f]{64}", token), "bootstrap token shape")
    return got


class Spool:
    """One private file that takes a whole child stream."""

    def __init__(self, folder, label, opener=os.fdopen):
        self.label = label
        number, self.path = tempfile.mkstemp(prefix=label + ".", suffix=".log", dir=folder)
        # The descriptor is ours until opener returns a file; the log stays as evidence.
        try:
            self.file = opener(number, "wb")
        except BaseException:
            with contextlib.suppress(OSError):
                os.close(number)
            raise

    def close(self):
        self.file.close()


def bounded(path, opener=open):
    """The whole of a stream of at most STREAM_MAX bytes. A longer one is refused
    after one byte more, and stays in its file."""
    with opener(path, "rb") as source:
        data = source.read(STREAM_MAX + 1)
    check(len(data) <= STREAM_MAX, f"child stream over {STREAM_MAX} bytes, log {path}")
    return data


def finished(process, spools, graceful=0):
    """Ends process, if any, and closes every spool, each step attempted once.
    Returns (exit confirmed, errors)."""
    exited, errors = (True, []) if process is None else reap(process, graceful=graceful)
    for spool in spools:
        try:
            spool.close()
        except BaseException as error:
            errors.append(error)
    return exited, errors


def evidence(process, spools):
    """How a child ended, and the private files of its streams."""
    ended = ("not started" if process is None else "exit unconfirmed" if process.returncode is None
             else f"exit {process.returncode}")
    return ended + ", " + " ".join(f"{spool.label}={spool.path}" for spool in spools)


def captured(argv, label, folder, env, cwd, timeout=30, spawn=subprocess.Popen, opener=open, make=Spool):
    """(status, stdout, stderr, log paths) of one short command."""
    spools, process, result, primary = [], None, None, None
    try:
        for stream in ("out", "err"):
            spools.append(make(folder, f"{label}-{stream}"))
        process = spawn(argv, env=env, cwd=cwd, stdin=subprocess.DEVNULL, stdout=spools[0].file,
                        stderr=spools[1].file)
        status = process.wait(timeout=timeout)
        result = (status, *(bounded(spool.path, opener) for spool in spools), [spool.path for spool in spools])
    except BaseException as error:
        primary = error
    # A child whose status is known has been reaped.
    live = process if process is not None and process.returncode is None else None
    exited, errors = finished(live, spools)
    conclude(exited, errors, primary, evidence(process, spools))
    if primary is not None:
        raise primary
    return result


def await_line(path, process, limit=30, clock=time.monotonic, sleep=time.sleep):
    """The first line that process wrote into path, with whatever came with it.
    Nothing when there is none, or when it is first seen at or after limit or once
    the process has ended."""
    deadline = clock() + limit
    while True:
        with open(path, "rb") as source:
            data = source.read(257)
        ended = process.poll() is not None
        left = deadline - clock()
        if ended or left <= 0:
            return b""
        if b"\n" in data:
            return data
        if len(data) > 256:
            return b""
        sleep(min(0.01, left))


def plan(text="synthetic-first", workflow="report", kind="literal"):
    node = {"id": "n", "kind": kind}
    if kind == "literal":
        node["text"] = text
    return json.dumps({"format": "noko-plan-1", "id": workflow, "entryStepId": "s", "nodes": [node],
                       "steps": [{"id": "s", "nodeId": "n"}], "transitions": []}, ensure_ascii=False)


class World:
    def __init__(self, work, binary, oracle, name):
        self.binary, self.oracle = str(binary), str(oracle)
        self.base = Path(tempfile.mkdtemp(prefix=name + ".", dir=work))
        self.home, self.store, self.runs, self.defs, self.logs = (
            self.base / n for n in ("home", "store", "runs", "defs", "logs"))
        for path in (self.home, self.store, self.runs, self.defs, self.logs):
            path.mkdir(mode=0o700)
            path.chmod(0o700)
        self.definition = self.defs / "plan.json"
        self.define(plan())
        self.sentinel = self.base / "sentinel"
        self.sentinel.write_text(CANARY)
        self.env = {"HOME": str(self.home), "PATH": "/usr/bin:/bin", "TMPDIR": str(self.base),
                    "TMP": str(self.base), "TEMP": str(self.base), "XDG_CONFIG_HOME": str(self.base / "config"),
                    "XDG_DATA_HOME": str(self.base / "data"), "XDG_STATE_HOME": str(self.base / "state"),
                    "XDG_CACHE_HOME": str(self.base / "cache")}
        self.record = self.home / ".noko" / "serve-web.json"

    def write_env(self):
        return {**self.env, "NOKO_WEB_INSTANCE_WRITES": "1",
                "NOKO_WEB_INSTANCE_DEFINITION": str(self.definition), "NOKO_WEB_INSTANCE_RUNS": str(self.runs)}

    def define(self, text):
        self.definition.write_text(text, encoding="utf-8")
        self.definition.chmod(0o600)

    def command(self, argv, label, env=None):
        return captured(argv, label, self.logs, env or self.env, self.base)

    def instance(self, verb, identity, *rest, profile="default"):
        status, out, _, paths = self.command(
            [self.binary, "instance", verb, "--store", str(self.store), "--profile", profile, "--scope", "user",
             "--identity", identity, *map(str, rest)], "instance")
        check(status == 0, f"instance {verb}: status {status}, logs {paths}")
        return out

    def image(self):
        path = self.store / "instances.img"
        return path.read_bytes() if path.exists() else None

    def child(self, identity, profile="default"):
        digest = hashlib.sha256()
        for part in ("user", profile, identity):
            digest.update(len(part).to_bytes(4, "big") + part.encode())
        return self.runs / ("i-" + digest.hexdigest())

    def run_count(self, identity):
        path = self.child(identity)
        return len([p for p in path.iterdir() if p.is_dir()]) if path.exists() else 0

    def outcome(self, identity, session):
        status, out, _, paths = self.command(
            [self.oracle, "read", str(self.child(identity)), session, str(self.definition)], "oracle")
        check(status == 0, f"oracle: status {status}, logs {paths}")
        try:
            return parse_report(out)
        except AssertionError as error:
            error.add_note(f"oracle: status {status}, out={paths[0]} err={paths[1]}")
            raise

    def succeeded(self, identity, session, text):
        got = self.outcome(identity, session)
        check(got == successful(text), "durable outcome differs")


class Unconfirmed(BaseException):
    """A child may still run. Not an Exception: no later case may continue."""


def running(process, errors):
    """True while the child runs, False once it has ended, and None when the
    probe failed, with that failure added to errors."""
    try:
        return process.poll() is None
    except BaseException as error:
        errors.append(error)
        return None


def reap(process, graceful=0, limit=10):
    """Ends an owned child and closes its pipes, every step attempted once.

    With graceful, closing input asks the child to leave and it gets that long.
    Only a child seen running is signalled. Returns (exit confirmed, errors)."""
    errors = []

    def attempt(action):
        try:
            action()
            return True
        except BaseException as error:
            errors.append(error)
            return False

    if process.stdin is not None:
        attempt(process.stdin.close)
    exited = bool(graceful) and attempt(lambda: process.wait(timeout=graceful))
    if not exited:
        if running(process, errors):
            attempt(process.kill)
        exited = attempt(lambda: process.wait(timeout=limit))
    for stream in (process.stdout, process.stderr):
        if stream is not None:
            attempt(stream.close)
    return exited, errors


def conclude(exited, errors, primary=None, child=""):
    """Reports a cleanup. The primary failure, which the caller raises, stays, and
    it or else the first cleanup failure also tells how the child ended."""
    if not exited:
        failure = Unconfirmed(f"child exit not confirmed: {[type(error).__name__ for error in errors]}, {child}")
        raise failure from (primary or (errors[0] if errors else None))
    kept = primary if primary is not None else errors[0] if errors else None
    if kept is None:
        return
    for error in errors if primary is not None else errors[1:]:
        kept.add_note(f"cleanup: {type(error).__name__}: {error}")
    kept.add_note(f"child: {child}")
    if primary is None:
        raise kept


class Hold:
    """The test owns the run directory's runstore lock, from spawn to reap."""

    def __init__(self, world, identity, spawn=subprocess.Popen, ready=select.select, read=os.read,
                 clock=time.monotonic, make=Spool):
        path = world.child(identity)
        path.mkdir(mode=0o700, exist_ok=True)
        path.chmod(0o700)
        self.released = False
        self.process = None
        self.spools = [make(world.logs, "hold-err")]
        try:
            self.process = spawn([world.oracle, "hold", str(path)], env=world.env, cwd=world.base,
                                 stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=self.spools[0].file)
            line, deadline = b"", clock() + 20
            while line != HELD:
                left = deadline - clock()
                check(left > 0 and ready([self.process.stdout], [], [], left)[0], "the lock was not held")
                chunk = read(self.process.stdout.fileno(), len(HELD) - len(line))
                line += chunk
                check(chunk and HELD.startswith(line), "the lock was not held")
            check(clock() < deadline, "the lock was not held")
            check(self.process.poll() is None, "the holder ended early")
        except BaseException as error:
            self.released = True
            ended = finished(self.process, self.spools)
            conclude(*ended, primary=error, child=evidence(self.process, self.spools))
            raise

    def release(self, primary=None):
        if self.released:
            return
        self.released = True
        errors = []
        alive = running(self.process, errors)
        exited, cleanup = finished(self.process, self.spools, graceful=10)
        errors += cleanup
        if alive is False:
            errors.append(AssertionError("the lock holder ended before its release"))
        elif exited and not errors and self.process.returncode != 0:
            errors.append(AssertionError(f"lock holder status {self.process.returncode}"))
        conclude(exited, errors, primary, evidence(self.process, self.spools))

    def __enter__(self):
        return self

    def __exit__(self, kind, value, trace):
        self.release(primary=value)


def read_all(sock, deadline, clock=time.monotonic):
    """The bytes until end of stream or reset, at most REPLY_MAX, by deadline."""
    data = bytearray()
    while True:
        left = deadline - clock()
        check(left > 0, "response deadline")
        sock.settimeout(left)
        try:
            chunk = sock.recv(REPLY_MAX + 1 - len(data))
        except ConnectionResetError:
            chunk = b""
        if not chunk:
            # An end or a reset that arrives at or after the deadline is late.
            check(clock() < deadline, "response deadline")
            return bytes(data)
        data += chunk
        check(len(data) <= REPLY_MAX, "response too large")


def parse_reply(reply):
    """(status, body) of one reply: whole header fields, one Content-Length that is
    the body, no transfer coding, and no-store on every status."""
    head, separator, body = reply.partition(b"\r\n\r\n")
    check(separator, "incomplete response")
    lines = head.split(b"\r\n")
    status = re.fullmatch(rb"HTTP/1\.1 ([0-9]{3}) [^\r\n]*", lines[0])
    check(status, "status line")
    fields = {}
    for line in lines[1:]:
        name, colon, value = line.partition(b":")
        check(colon and re.fullmatch(rb"[!#$%&'*+.^_`|~0-9A-Za-z-]+", name), "header field")
        fields.setdefault(name.lower(), []).append(value.strip(b" \t"))
    lengths = fields.get(b"content-length", [])
    check(len(lengths) == 1 and re.fullmatch(rb"[0-9]+", lengths[0]) and int(lengths[0]) == len(body),
          "truncated response")
    check(b"transfer-encoding" not in fields, "conflicting transfer coding")
    code = int(status.group(1))
    values = fields.get(b"cache-control", [])
    # A comma inside a quoted string separates nothing. The host quotes none,
    # so a quoted value is refused instead of being scanned.
    check(not any(b'"' in value for value in values), "cacheable response")
    directives = [part.strip(b" \t").lower() for value in values for part in value.split(b",")]
    check(b"no-store" in directives, "cacheable response")
    return code, body


class Server:
    clock = staticmethod(time.monotonic)

    def __init__(self, world, profile="default", env=None, extra=(), spawn=subprocess.Popen, ready=await_line,
                 connect=socket.create_connection, make=Spool):
        argv = [world.binary, "serve", "--port", "0", "--profile", profile, "--store", str(world.store),
                "--scope", "user", *extra]
        self.profile, self.connect = profile, connect
        self.process, self.spools = None, []
        try:
            for stream in ("out", "err"):
                self.spools.append(make(world.logs, "host-" + stream))
            self.process = spawn(argv, env=env or world.write_env(), cwd=world.base, stdin=subprocess.DEVNULL,
                                 stdout=self.spools[0].file, stderr=self.spools[1].file)
            self.line = ready(self.spools[0].path, self.process)
            check(self.line, "no readiness line")
            match = re.fullmatch(rb"http://127\.0\.0\.1:([1-9][0-9]*)\n", self.line)
            check(match, "readiness line shape")
            self.port = int(match.group(1))
            self.token = bootstrap(self.raw("GET", "/api/v1/bootstrap"), profile, self.port)["csrfToken"]
        except BaseException as error:
            self.kill(primary=error)
            raise

    def __enter__(self):
        return self

    def __exit__(self, kind, value, trace):
        self.kill(primary=value)

    def kill(self, primary=None):
        ended = finished(self.process, self.spools)
        conclude(*ended, primary=primary, child=evidence(self.process, self.spools))

    def finish(self):
        """A clean shutdown: exit zero, no output after the readiness line."""
        status = self.process.wait(timeout=30)
        out, err = (bounded(spool.path) for spool in self.spools)
        check(status == 0 and out == self.line and err == b"",
              f"host exit {status}, {len(err)} bytes of errors, {evidence(self.process, self.spools)}")

    def stop(self, signum=signal.SIGINT):
        self.process.send_signal(signum)
        self.finish()

    def exchange(self, data, finish=False, deadline=None):
        """One request and its whole reply before the earlier of deadline and the
        limit of one exchange: connect, send and receive share it."""
        limit = self.clock() + EXCHANGE_SECONDS
        deadline = limit if deadline is None else min(deadline, limit)

        def left():
            rest = deadline - self.clock()
            check(rest > 0, "response deadline")
            return rest

        with self.connect(("127.0.0.1", self.port), timeout=left()) as sock:
            try:
                sock.settimeout(left())
                sock.sendall(data)
                if finish:
                    sock.shutdown(socket.SHUT_WR)
            except (BrokenPipeError, ConnectionResetError):
                pass
            return parse_reply(read_all(sock, deadline, self.clock))

    def raw(self, method, path, headers=(), body=b"", deadline=None):
        lines = [f"{method} {path} HTTP/1.1", f"Host: 127.0.0.1:{self.port}", *headers]
        if method == "POST":
            lines.append(f"Content-Length: {len(body)}")
        return self.exchange(("\r\n".join(lines) + "\r\n\r\n").encode() + body, deadline=deadline)

    def headers(self, **changed):
        values = {"Origin": f"http://127.0.0.1:{self.port}", "X-Noko-CSRF": self.token,
                  "X-Noko-Profile": self.profile, "Content-Type": "application/json"}
        for key, value in changed.items():
            values[key.replace("_", "-")] = value
        return [f"{key}: {value}" for key, value in values.items() if value is not None]

    def post(self, suffix, body, chunked=False, deadline=None, **changed):
        data = body if isinstance(body, bytes) else json.dumps(body).encode()
        if not chunked:
            return self.raw("POST", ROOT_PATH + suffix, self.headers(**changed), data, deadline=deadline)
        lines = [f"POST {ROOT_PATH + suffix} HTTP/1.1", f"Host: 127.0.0.1:{self.port}", *self.headers(**changed),
                 "Transfer-Encoding: chunked"]
        parts = b"".join(b"%x\r\n%s\r\n" % (len(data[i:i + 7]), data[i:i + 7]) for i in range(0, len(data), 7))
        return self.exchange(("\r\n".join(lines) + "\r\n\r\n").encode() + parts + b"0\r\n\r\n", deadline=deadline)

    def create(self, identity, workflow="report", **kw):
        return self.post("", {"identity": identity, "workflow": workflow}, **kw)

    def act(self, identity, operation, generation, **kw):
        if operation in ("start", "stop"):
            return self.post(f"/{identity}/actions", {"generation": str(generation), "action": operation}, **kw)
        return self.post(f"/{identity}/{operation}", {"generation": str(generation)}, **kw)

    def cancel_session(self, identity, session, generation, **kw):
        return self.post(f"/{identity}/executions/{session}/cancel", {"generation": str(generation)}, **kw)

    def settle(self, identity, generation, session, phase, limit=25, sleep=time.sleep):
        """Polls until the launched session has ended. Every reply before that
        names this session in phase, which is running, or cancelling once a
        cancellation was accepted. Nothing is asked, and nothing counts as
        success, at or after the limit."""
        deadline = self.clock() + limit
        while True:
            status, body = self.create(identity, deadline=deadline)
            check(status == 200, f"poll: status {status}, wanted 200, {len(body)} bytes")
            got = strict_json(body)
            check(self.clock() < deadline, "session never settled")
            if got.get("state") == "open":
                check(got == state(identity, generation, "open"),
                      f"settled: status {status}, not the open state, {len(body)} bytes")
                return
            check(got == state(identity, generation, phase, session),
                  f"poll: status {status}, not the {phase} state, {len(body)} bytes")
            sleep(max(0.0, min(0.05, deadline - self.clock())))
            check(self.clock() < deadline, "session never settled")


def succeeded_all(world, identity, sessions, text):
    """Each of the distinct runs of identity has its exact successful report."""
    check(len(set(sessions)) == len(sessions), "session identity repeated")
    for session in sessions:
        world.succeeded(identity, session, text)


def cancelled_both(world, identity, sessions):
    """Both cancellations of identity are distinct runs, each with its own run
    directory and a cancelled terminal that survived the other."""
    check(len(set(sessions)) == len(sessions) == 2, "session identity repeated")
    count = world.run_count(identity)
    check(count == 2, f"{count} run directories for two cancellations")
    for session in sessions:
        terminal(world.outcome(identity, session), "Cancelled")


def reloaded_both(world, identity, sessions, text):
    """The runs before and after the rejected reloads are distinct, each with its
    own run directory and its exact successful report."""
    check(len(set(sessions)) == len(sessions) == 2, "session identity repeated")
    count = world.run_count(identity)
    check(count == 2, f"{count} run directories for two runs")
    succeeded_all(world, identity, sessions, text)


def state(identity, generation, name, session=None):
    value = {"identity": identity, "generation": str(generation), "state": name}
    if session is not None:
        value["sessionId"] = session
    return value


def ok(response, status, identity, generation, name, session=None):
    got_status, body = response
    check(got_status == status, f"state: status {got_status}, wanted {status}, {len(body)} bytes")
    check(strict_json(body) == state(identity, generation, name, session),
          f"state: status {got_status}, not the {name} state, {len(body)} bytes")


def refused(response, status, code):
    check(response == (status, b'{"error":"' + code.encode() + b'"}'),
          f"refusal: status {response[0]}, wanted {status} {code}, {len(response[1])} bytes")


def launched(response, identity, generation):
    status, body = response
    check(status == 202, f"launch: status {status}, wanted 202, {len(body)} bytes")
    got = strict_json(body)
    session = session_id(got.get("sessionId"))
    check(got == state(identity, generation, "running", session),
          f"launch: status {status}, not the running receipt, {len(body)} bytes")
    return session


def opened(server, identity):
    ok(server.create(identity), 201, identity, 1, "stopped")
    ok(server.act(identity, "start", 1), 200, identity, 2, "open")


def startup(work, binary, oracle):
    w = World(work, binary, oracle, "startup")
    good = w.write_env()
    inside = w.store / "runs"
    inside.mkdir(mode=0o700)
    loose = w.base / "loose"
    loose.mkdir()
    loose.chmod(0o755)
    link = w.base / "link"
    link.symlink_to(w.runs)
    in_runs = w.runs / "plan.json"
    in_runs.write_text(plan())
    in_runs.chmod(0o600)
    public = w.defs / "public.json"
    public.write_text(plan())
    public.chmod(0o644)
    cases = [{"NOKO_WEB_INSTANCE_WRITES": "yes"}, {"NOKO_WEB_INSTANCE_RUNS": ""},
             {"NOKO_WEB_INSTANCE_DEFINITION": ""}, {"NOKO_WEB_INSTANCE_RUNS": str(inside)},
             {"NOKO_WEB_INSTANCE_RUNS": str(w.base)}, {"NOKO_WEB_INSTANCE_RUNS": str(loose)},
             {"NOKO_WEB_INSTANCE_RUNS": str(link)}, {"NOKO_WEB_INSTANCE_DEFINITION": str(in_runs)},
             {"NOKO_WEB_INSTANCE_DEFINITION": str(public)},
             {"NOKO_WEB_INSTANCE_DEFINITION": str(w.defs / "absent")}]
    for change in cases:
        status, out, err, paths = w.command(
            [w.binary, "serve", "--port", "0", "--store", str(w.store), "--scope", "user"], "startup",
            env={**good, **change})
        check(status == 1 and not out, f"unsafe startup accepted {change}: status {status}, logs {paths}")
        check(err == b"noko serve: error: instance write authority is unavailable or ambiguous\n",
              f"diagnostic differs: status {status}, {len(err)} bytes, logs {paths}")
        check(not w.record.exists(), "refused startup published")


def disabled(work, binary, oracle):
    w = World(work, binary, oracle, "disabled")
    with Server(w, env=w.env) as s:
        refused(s.create("a"), 403, "writes_disabled")
        refused(s.act("a", "runs", 1), 403, "writes_disabled")
        refused(s.create("a", Origin=None), 403, "invalid_origin")
        check(s.raw("GET", ROOT_PATH) == (404, API_404), "read dispatch changed")
        check(s.raw("POST", "/api/v1/other", s.headers(), b"{}") == (404, API_404), "other dispatch changed")
        s.stop()
    check(w.image() is None and not list(w.runs.iterdir()), "disabled writes had effects")


def capabilities(server):
    return bootstrap(server.raw("GET", "/api/v1/bootstrap"), server.profile, server.port)["capabilities"]


def granted(work, binary, oracle):
    """A configuration grant keeps the instance action authority of each mode."""
    w = World(work, binary, oracle, "granted")
    owner = Owner(w.binary, w.base, w.env)
    owner.adopt()
    grant = ("--profile-dir", str(owner.root))
    with Server(w, env=w.env, extra=grant) as s:
        check(capabilities(s) == ["workflows"], "disabled writes advertised")
        refused(s.create("a"), 403, "writes_disabled")
        s.stop()
    check(w.image() is None and not list(w.runs.iterdir()), "disabled writes had effects")
    with Server(w, extra=grant) as s:
        check(capabilities(s) == ["workflows", "instance-actions"], "instance actions not advertised")
        opened(s, "a")
        s.stop()


def chunk(data):
    """One whole chunk of a chunked request body."""
    return b"%x\r\n%s\r\n" % (len(data), data)


def gates(work, binary, oracle):
    w = World(work, binary, oracle, "gates")
    body = {"identity": "a", "workflow": "report"}
    with Server(w) as s:
        refused(s.post("", body, Origin=None), 403, "invalid_origin")
        refused(s.post("", body, Origin="http://example.test"), 403, "invalid_origin")
        refused(s.post("", body, X_Noko_CSRF=None), 403, "invalid_csrf")
        refused(s.post("", body, X_Noko_CSRF="0" * 64), 403, "invalid_csrf")
        refused(s.post("", body, X_Noko_Profile=None), 403, "invalid_profile")
        refused(s.post("", body, X_Noko_Profile="other"), 403, "invalid_profile")
        refused(s.post("", body, X_Riela_Profile="default"), 403, "invalid_profile")
        refused(s.post("", body, X_Riela_CSRF=s.token), 403, "invalid_csrf")
        refused(s.post("", body, Content_Type="text/plain"), 415, "json_content_type_required")
        refused(s.post("", body, Content_Type=None), 415, "json_content_type_required")
        bearer = s.post("", body, X_Noko_CSRF=None, Authorization="Bearer " + CANARY)
        refused(bearer, 403, "invalid_csrf")
        refused(s.post("?x=1", body), 400, "invalid_path")
        refused(s.post("/%61/runs", {"generation": "1"}), 400, "invalid_path")
        check(s.raw("GET", ROOT_PATH + "/a/runs") == (404, API_404), "wrong method changed")
        check(s.raw("PUT", ROOT_PATH, s.headers()) == (404, API_404), "wrong method changed")
        for bad in (b"", b"[]", b"{", b'{"identity":"a","identity":"a","workflow":"report"}',
                    b'{"identity":"a","workflow":"report","x":"' + CANARY.encode() + b'"}',
                    b'{"identity":"a","workflow":"report"}{}', b'{"identity":"a","workflow":7}',
                    b'{"identity":"\xff","workflow":"report"}'):
            refused(s.post("", bad), 400, "invalid_request_body")
            refused(s.post("", bad, chunked=True), 400, "invalid_request_body")
        refused(s.create(".."), 400, "invalid_id")
        refused(s.create("f" * 64), 400, "invalid_id")
        refused(s.act("a", "runs", "01"), 400, "invalid_id")
        refused(s.cancel_session("a", "0", 1), 400, "invalid_id")
        refused(s.act("a", "runs", 1), 404, "unknown_instance")
        head = "\r\n".join([f"POST {ROOT_PATH} HTTP/1.1", f"Host: 127.0.0.1:{s.port}", *s.headers()]) + "\r\n"
        check(s.exchange((head + "Content-Length: 64\r\n\r\n{").encode(), finish=True) ==
              (400, b'{"error":"invalid_request_body"}'), "short body")
        chunked = head + "Transfer-Encoding: chunked\r\n\r\n"
        check(s.exchange((chunked + "5\r\n{\"ide").encode(), finish=True) ==
              (400, b'{"error":"invalid_request_body"}'), "short chunked body")
        check(s.exchange((chunked + "zz\r\n").encode()) == (400, b'{"error":"invalid_request_body"}'), "bad chunk")
        check(s.exchange((chunked + "200001\r\n").encode()) == (413, b'{"error":"body_too_large"}'), "chunk cap")
        # Each of the two sizes is within the cap and only their sum is over it.
        # The reply comes on the second size, before any of its payload.
        half = CAP // 2
        over = chunked.encode() + chunk(b" " * half) + b"%x\r\n" % (half + 1)
        check(s.exchange(over) == (413, b'{"error":"body_too_large"}'), "cumulative chunk cap")
        check(s.exchange((head + f"Content-Length: {CAP + 1}\r\n\r\n").encode()) ==
              (413, b'{"error":"body_too_large"}'), "announced cap")
        check(w.image() is None and not list(w.runs.iterdir()), "a refused request had effects")
        exact = json.dumps(body).encode()
        ok(s.post("", exact + b" " * (CAP - len(exact))), 201, "a", 1, "stopped")
        ok(s.create("b", chunked=True), 201, "b", 1, "stopped")
        # Two chunks that reach the cap exactly are one whole body.
        padded = json.dumps({"identity": "c", "workflow": "report"}).encode()
        padded += b" " * (CAP - len(padded))
        whole = chunked.encode() + chunk(padded[:CAP // 2]) + chunk(padded[CAP // 2:]) + b"0\r\n\r\n"
        status, reply = s.exchange(whole)
        ok((status, reply), 201, "c", 1, "stopped")
        s.stop()


def lifecycle(work, binary, oracle):
    w = World(work, binary, oracle, "lifecycle")
    with Server(w) as s:
        ok(s.create("a"), 201, "a", 1, "stopped")
        row = w.instance("show", "a")
        image = w.image()
        ok(s.create("a"), 200, "a", 1, "stopped")
        refused(s.create("a", "other"), 409, "workflow_conflict")
        refused(s.create("z", "other"), 422, "workflow_mismatch")
        refused(s.act("a", "runs", 1), 409, "instance_stopped")
        ok(s.act("a", "stop", 1), 200, "a", 1, "stopped")
        check(not list(w.runs.iterdir()), "create or stop launched work")
        ok(s.act("a", "start", 1), 200, "a", 2, "open")
        ok(s.act("a", "start", 1), 200, "a", 2, "open")
        ok(s.act("a", "start", 2), 200, "a", 2, "open")
        refused(s.act("a", "cancel", 2), 409, "not_running")
        ok(s.act("a", "stop", 2), 200, "a", 3, "stopped")
        refused(s.act("a", "stop", 2 + 7), 409, "stale_generation")
        ok(s.act("a", "start", 3, chunked=True), 200, "a", 4, "open")
        first = s.act("a", "runs", 4)
        session = launched(first, "a", 5)
        s.settle("a", 5, session, "running")
        w.succeeded("a", session, "synthetic-first")
        # A finished run for the oracle controls of check.py.
        (Path(work) / "oracle-run.json").write_text(json.dumps(
            {"directory": str(w.child("a")), "id": session, "definition": str(w.definition)}))
        check(s.act("a", "runs", 4) == first and w.run_count("a") == 1, "a repeat dispatched again")
        refused(s.act("a", "runs", 3), 409, "stale_generation")
        second = launched(s.act("a", "runs", 5, chunked=True), "a", 6)
        check(second != session, "session identity repeated")
        s.settle("a", 6, second, "running")
        w.succeeded("a", second, "synthetic-first")
        check(w.run_count("a") == 2 and w.image() == image and w.instance("show", "a") == row,
              "execution rewrote the birth record")

        # Deterministic active state: the test owns the run directory.
        opened(s, "b")
        with Hold(w, "b") as hold:
            first = s.act("b", "runs", 2)
            active = launched(first, "b", 3)
            check(s.act("b", "runs", 2) == first, "repeat while active")
            refused(s.act("b", "runs", 1), 409, "stale_generation")
            refused(s.act("b", "runs", 3), 409, "instance_busy")
            refused(s.act("b", "stop", 3), 409, "instance_busy")
            refused(s.act("b", "reload", 3), 409, "instance_busy")
            ok(s.create("b"), 200, "b", 3, "running", active)
            refused(s.cancel_session("b", session, 3), 404, "unknown_execution")
            refused(s.cancel_session("a", active, 6), 404, "unknown_execution")
            # An unrelated instance runs while this one is held.
            other = launched(s.act("a", "runs", 6), "a", 7)
            s.settle("a", 7, other, "running")
            w.succeeded("a", other, "synthetic-first")
            first_cancelled = active
            latched = s.act("b", "cancel", 3, chunked=True)
            ok(latched, 202, "b", 3, "cancelling", active)
            check(s.act("b", "cancel", 3) == latched, "repeat cancel")
            ok(s.cancel_session("b", active, 3), 200, "b", 3, "cancelling", active)
            hold.release()
            s.settle("b", 3, active, "cancelling")
        terminal(w.outcome("b", active), "Cancelled")
        check(w.run_count("b") == 1, "durable cancellation")
        check(s.act("b", "cancel", 3) == latched, "receipt after settlement")
        refused(s.cancel_session("b", active, 3), 409, "not_running")

        with Hold(w, "b") as hold:
            active = launched(s.act("b", "runs", 3), "b", 4)
            ok(s.cancel_session("b", active, 4, chunked=True), 202, "b", 4, "cancelling", active)
            hold.release()
            s.settle("b", 4, active, "cancelling")
        cancelled_both(w, "b", (first_cancelled, active))

        # Held past the wait limit: the session ends without a durable run.
        opened(s, "c")
        with Hold(w, "c"):
            held = launched(s.act("c", "runs", 2), "c", 3)
            # A second later the session still waits for the owner; one that
            # gave up at once would show the open state.
            time.sleep(1)
            ok(s.create("c"), 200, "c", 3, "running", held)
            s.settle("c", 3, held, "running")
            check(w.run_count("c") == 0, "a run appeared without ownership")

        # A concurrent cancel and run never leaves a signal on a later session.
        refused(s.act("c", "cancel", 3), 409, "not_running")
        after = launched(s.act("c", "runs", 3), "c", 4)
        s.settle("c", 4, after, "running")
        w.succeeded("c", after, "synthetic-first")
        s.stop(signal.SIGTERM)
    check(not w.record.exists(), "record left after SIGTERM")
    check(w.sentinel.read_text() == CANARY, "unrelated file changed")

    with Server(w) as s:
        refused(s.act("a", "runs", 7), 404, "unknown_instance")
        ok(s.create("a"), 200, "a", 1, "stopped")
        check(w.instance("show", "a") == row and w.run_count("a") == 3, "restart changed durable state")
        succeeded_all(w, "a", (session, second, other), "synthetic-first")
        s.stop()


def shutdown(work, binary, oracle):
    w = World(work, binary, oracle, "shutdown")
    with Server(w) as s:
        opened(s, "a")
        with Hold(w, "a") as hold:
            active = launched(s.act("a", "runs", 2), "a", 3)
            s.process.send_signal(signal.SIGTERM)
            time.sleep(0.5)
            check(s.process.poll() is None, "the host left an owned session behind")
            hold.release()
            s.finish()
    check(not w.record.exists(), "record left after shutdown")
    terminal(w.outcome("a", active), "Cancelled")


def reload(work, binary, oracle):
    w = World(work, binary, oracle, "reload")
    with Server(w) as s:
        ok(s.create("a"), 201, "a", 1, "stopped")
        row = w.instance("show", "a")
        ok(s.act("a", "reload", 1), 200, "a", 1, "stopped")
        w.define(plan(MULTIBYTE))
        changed = s.act("a", "reload", 1, chunked=True)
        ok(changed, 200, "a", 2, "stopped")
        check(s.act("a", "reload", 1) == changed, "repeat reload")
        ok(s.act("a", "start", 2), 200, "a", 3, "open")
        first = launched(s.act("a", "runs", 3), "a", 4)
        s.settle("a", 4, first, "running")
        w.succeeded("a", first, MULTIBYTE)
        check(w.instance("show", "a") == row, "reload rewrote the row")
        agent = json.dumps({"format": "noko-plan-1", "id": "report", "entryStepId": "s",
                            "nodes": [{"id": "n", "kind": "agent"}], "steps": [{"id": "s", "nodeId": "n"}],
                            "transitions": []})
        for bad, status, code in (("{", 422, "plan_rejected"), (agent, 422, "plan_rejected"),
                                  (plan(workflow="other"), 409, "row_conflict")):
            w.define(bad)
            refused(s.act("a", "reload", 4), status, code)
        w.definition.unlink()
        refused(s.act("a", "reload", 4), 500, "definition_unavailable")
        # The old plan still runs after every failed reload.
        second = launched(s.act("a", "runs", 4), "a", 5)
        s.settle("a", 5, second, "running")
        w.define(plan(MULTIBYTE))
        reloaded_both(w, "a", (first, second), MULTIBYTE)

        w.define(agent)
        refused(s.create("z"), 422, "plan_rejected")
        w.define(plan(kind="fail"))
        opened(s, "f")
        session = launched(s.act("f", "runs", 2), "f", 3)
        s.settle("f", 3, session, "running")
        terminal(w.outcome("f", session), "Failed")
        s.stop()


def faults(work, binary, oracle):
    w = World(work, binary, oracle, "faults")
    with Server(w) as s:
        # Another private directory under the store's name is not the store that
        # was selected at startup.
        selected, other = w.base / "store-selected", w.base / "store-other"
        w.store.rename(selected)
        w.store.mkdir(mode=0o700)
        w.store.chmod(0o700)
        refused(s.create("a"), 500, "storage")
        check(not list(w.store.iterdir()) and not (selected / "instances.img").exists() and
              not list(w.runs.iterdir()), "a create in another store had effects")
        w.store.rename(other)
        selected.rename(w.store)
        w.store.chmod(0o500)
        refused(s.create("a"), 500, "storage")
        w.store.chmod(0o700)
        check(w.image() is None, "a failed create wrote")
        opened(s, "a")
        w.runs.chmod(0o500)
        refused(s.act("a", "runs", 2), 500, "storage")
        w.runs.chmod(0o700)
        check(not list(w.runs.iterdir()), "a refused run created a directory")
        ok(s.create("a"), 200, "a", 2, "open")
        session = launched(s.act("a", "runs", 2), "a", 3)
        s.settle("a", 3, session, "running")
        w.succeeded("a", session, "synthetic-first")
        w.child("a").chmod(0o500)
        refused(s.act("a", "runs", 3), 500, "storage")
        w.child("a").chmod(0o700)
        check(w.run_count("a") == 1, "a refused run left a run")

        w.instance("remove", "a", "--if-revision", 1)
        refused(s.act("a", "runs", 3), 409, "row_removed")
        refused(s.create("a"), 409, "row_removed")
        w.instance("create", "a", "--workflow", "report", "--definition", w.definition, "--display-name",
                   "Synthetic", "--if-revision", 2)
        refused(s.act("a", "runs", 3), 409, "row_conflict")
        check(w.run_count("a") == 1, "a conflicting row ran")

        for at in range(31):
            ok(s.create(f"n{at}"), 201, f"n{at}", 1, "stopped")
        refused(s.create("over"), 503, "capacity")

        record = w.record.read_bytes()
        w.record.write_bytes(record.replace(b'"port"', b'"prot"'))
        refused(s.act("n0", "start", 1), 503, "unavailable")
        w.record.write_bytes(record)
        ok(s.act("n0", "start", 1), 200, "n0", 2, "open")
        s.stop()

    with Server(w, profile="team") as s:
        refused(s.act("n0", "runs", 2), 404, "unknown_instance")
        refused(s.post("", {"identity": "n0", "workflow": "report"}, X_Noko_Profile="default"), 403,
                "invalid_profile")
        ok(s.create("n0"), 201, "n0", 1, "stopped")
        s.stop()


# ---- controls of the owners above, over recording doubles ------------------------

class Stream:
    def __init__(self, log, name, refuses):
        self.log, self.name, self.refuses = log, name, refuses

    def fileno(self):
        return -1

    def close(self):
        self.log.append("close " + self.name)
        if self.name in self.refuses:
            raise OSError(self.name + " close refused")


class Child:
    """Each wait takes the next of waits: a status, or an exception to raise. Each
    poll takes the next of polls the same way, then answers the known status."""

    def __init__(self, waits, status=None, kill_error=None, refuses=(), piped=True, polls=(), streams=True):
        self.log, self.waits, self.returncode, self.kill_error = [], list(waits), status, kill_error
        self.polls, self.timeouts = list(polls), []
        self.stdin = Stream(self.log, "stdin", refuses) if piped else None
        self.stdout = Stream(self.log, "stdout", refuses) if streams else None
        self.stderr = Stream(self.log, "stderr", refuses) if streams else None

    def poll(self):
        outcome = self.polls.pop(0) if self.polls else self.returncode
        if isinstance(outcome, BaseException):
            raise outcome
        return outcome

    def kill(self):
        self.log.append("kill")
        if self.kill_error:
            raise self.kill_error

    def wait(self, timeout):
        self.log.append("wait")
        self.timeouts.append(timeout)
        outcome = self.waits.pop(0)
        if isinstance(outcome, BaseException):
            raise outcome
        self.returncode = outcome
        return outcome


def raised(action):
    try:
        action()
    except BaseException as error:
        return error
    return None


def late():
    return subprocess.TimeoutExpired("child", 1)


CLEAN = ["close stdin", "wait", "close stdout", "close stderr"]
KILLED = ["close stdin", "kill", "wait", "close stdout", "close stderr"]
UNSIGNALLED = ["close stdin", "wait", "wait", "close stdout", "close stderr"]


def noted(error, kind):
    return any(kind.__name__ in note for note in getattr(error, "__notes__", ()))


def told(error):
    """Everything an exception shows: its message and notes, and those of what it
    was raised from or during."""
    parts, pending, seen = [], [error], set()
    while pending:
        current = pending.pop()
        if current is not None and id(current) not in seen:
            seen.add(id(current))
            parts += [str(current), *getattr(current, "__notes__", ())]
            pending += [current.__cause__, current.__context__]
    return "\n".join(parts)


def recording_spools(kind=Spool):
    """The spools that the owner under control makes, in order."""
    made = []

    def make(folder, label):
        made.append(kind(folder, label))
        return made[-1]

    return made, make


def spool_controls(base):
    """A file that cannot be opened leaks no descriptor and the same error arrives."""
    fault, numbers = OSError("no file"), []

    def refuse(number, mode):
        numbers.append(number)
        raise fault

    check(raised(lambda: Spool(base, "control", opener=refuse)) is fault, "control spool: another error")
    check(len(numbers) == 1, "control spool: the opener was not asked once")
    try:
        os.fstat(numbers[0])
    except OSError as error:
        check(error.errno == errno.EBADF, f"control spool: {error}")
    else:
        check(False, "control spool: the descriptor stayed open")


def hold_controls(base):
    world = types.SimpleNamespace(oracle="oracle", env={}, base=base, logs=base, child=lambda name: base / name)
    made, make = recording_spools()

    def held(child, chunks=(HELD,), readable=True, clock=lambda: 0.0):
        pending = list(chunks)

        def read(_, count):
            chunk = pending.pop(0)
            if isinstance(chunk, BaseException):
                raise chunk
            check(len(chunk) <= count, f"control: read past the line {chunk!r}")
            return chunk

        return Hold(world, "control", spawn=lambda *_, **__: child,
                    ready=lambda watched, *_: (watched if readable and pending else [], [], []),
                    read=read, clock=clock, make=make)

    # A split line, then an explicit release followed by the context exit.
    child = Child([0])
    with held(child, (b"he", b"ld", b"\n")) as hold:
        hold.release()
    check(child.log == CLEAN, f"control split line: {child.log}")

    for name, chunks, readable, wanted in (("stalled", (b"he",), True, AssertionError),
                                           ("silent", (), False, AssertionError),
                                           ("early death", (b"",), True, AssertionError),
                                           ("other line", (b"gone\n",), True, AssertionError),
                                           ("interrupted", (KeyboardInterrupt(),), True, KeyboardInterrupt)):
        child = Child([-9])
        error = raised(lambda: held(child, chunks, readable))
        check(type(error) is wanted and child.log == KILLED, f"control {name}: {error!r} {child.log}")

    # The held line counts only before the limit.
    for at, accepted in ((19.99, True), (20, False), (21, False)):
        child, ticks = Child([0] if accepted else [-9]), iter([0, 1, at])
        got = []
        error = raised(lambda: got.append(held(child, clock=lambda: next(ticks))))
        if accepted:
            check(error is None, f"control held before the limit: {error!r}")
            got[0].release()
        check(accepted or (type(error) is AssertionError and not got and child.log == KILLED),
              f"control held at {at}: {error!r} {child.log}")

    child = Child([], status=1)
    child.waits = [1]
    error = raised(lambda: held(child))
    check(type(error) is AssertionError and "kill" not in child.log, f"control dead at ready: {error!r}")

    child = Child([late()], kill_error=PermissionError("kill refused"))
    error = raised(lambda: held(child, (b"",)))
    check(type(error) is Unconfirmed and type(error.__cause__) is AssertionError and child.log == KILLED,
          f"control refused kill: {error!r} {child.log}")

    for name, waits, status, wanted, ended in (
            ("ignored end of input", [late(), -9], None, subprocess.TimeoutExpired, "exit -9"),
            ("exhausted waits", [late(), late()], None, Unconfirmed, "exit unconfirmed"),
            ("bad status", [3], None, AssertionError, "exit 3"),
            ("ended early", [0], 0, AssertionError, "exit 0")):
        child = Child(waits)
        hold = held(child)
        child.returncode = status
        error = raised(hold.release)
        check(type(error) is wanted and child.log[-2:] == ["close stdout", "close stderr"],
              f"control {name}: {error!r} {child.log}")
        check(f"{ended}, hold-err={made[-1].path}" in told(error), f"control {name}: evidence {told(error)}")
        check(raised(hold.release) is None, f"control {name}: released twice")

    # The failure of the body stays; the cleanup adds to it.
    child = Child([3])
    body = KeyError("body")

    def use():
        with held(child):
            raise body

    check(raised(use) is body and "lock holder status 3" in told(body) and
          f"exit 3, hold-err={made[-1].path}" in told(body), "control: the body failure was replaced")

    # An interrupted probe at an explicit release: the cleanup still runs, once.
    probe = KeyboardInterrupt()
    child = Child([0], polls=(None, probe))

    def release():
        with held(child) as hold:
            hold.release()

    error = raised(release)
    check(error is probe and child.log == CLEAN and child.timeouts == [10] and not child.polls,
          f"control interrupted release: {error!r} {child.log} {child.timeouts}")

    child, body = Child([0], polls=(None, KeyboardInterrupt())), KeyError("body")
    error = raised(use)
    check(error is body and noted(body, KeyboardInterrupt) and child.log == CLEAN,
          f"control interrupted exit: {error!r} {child.log}")

    # The probe before the escalation fails: no signal, but the second wait runs.
    child = Child([late(), -9], polls=(None, None, KeyboardInterrupt()))
    hold = held(child)
    error = raised(hold.release)
    check(type(error) is subprocess.TimeoutExpired and noted(error, KeyboardInterrupt) and not child.polls and
          child.log == UNSIGNALLED and child.timeouts == [10, 10],
          f"control failed escalation probe: {error!r} {child.log} {child.timeouts}")
    check(raised(hold.release) is None and child.log == UNSIGNALLED, "control: released twice after a failed probe")

    child = Child([late(), late()], polls=(None, None, KeyboardInterrupt()))
    error = raised(held(child).release)
    check(type(error) is Unconfirmed and type(error.__cause__) is subprocess.TimeoutExpired and
          "KeyboardInterrupt" in str(error) and child.log == UNSIGNALLED and child.timeouts == [10, 10],
          f"control failed probe, no exit: {error!r} {child.log}")

    child, body = Child([late(), late()], polls=(None, None, KeyboardInterrupt())), KeyError("body")
    error = raised(use)
    check(type(error) is Unconfirmed and error.__cause__ is body and child.log == UNSIGNALLED,
          f"control failed probe in a body, no exit: {error!r} {child.log}")


def server_controls(base):
    world = types.SimpleNamespace(binary="noko", store=base, base=base, logs=base, write_env=dict)

    made, make = recording_spools()

    def start(child):
        del made[:]
        return raised(lambda: Server(world, spawn=lambda *_, **__: child, ready=lambda *_: b"", make=make))

    def shows(error, ended):
        return (len(made) == 2 and f"{ended}, host-out={made[0].path} host-err={made[1].path}" in told(error)
                and all(spool.file.closed for spool in made))

    tail = ["kill", "wait", "close stdout", "close stderr"]
    for name, child, wanted, log, ended in (
            ("kill refused", Child([late()], kill_error=PermissionError("kill"), piped=False), Unconfirmed, tail,
             "exit unconfirmed"),
            ("wait timeout", Child([late()], piped=False), Unconfirmed, tail, "exit unconfirmed"),
            ("close refused", Child([-9], refuses=("stdout",), piped=False), AssertionError, tail, "exit -9"),
            ("exited", Child([1], status=1, piped=False), AssertionError, tail[1:], "exit 1")):
        error = start(child)
        check(type(error) is wanted and child.log == log, f"control host {name}: {error!r} {child.log}")
        check(shows(error, ended), f"control host {name}: evidence {told(error)}")
        primary = error.__cause__ if wanted is Unconfirmed else error
        check(str(primary) == "no readiness line", f"control host {name}: primary {primary!r}")

    # The probe of the cleanup fails: no signal, and every other step still runs.
    steps = ["wait", "close stdout", "close stderr"]
    for name, waits, wanted in (("exit", -9, AssertionError), ("no exit", late(), Unconfirmed)):
        child = Child([waits], piped=False, polls=(KeyboardInterrupt(),))
        error = start(child)
        check(type(error) is wanted and child.log == steps and child.timeouts == [10] and not child.polls,
              f"control host probe, {name}: {error!r} {child.log} {child.timeouts}")
        primary = error.__cause__ if wanted is Unconfirmed else error
        check(str(primary) == "no readiness line", f"control host probe, {name}: primary {primary!r}")
        if wanted is Unconfirmed:
            check("KeyboardInterrupt" in str(error) and "TimeoutExpired" in str(error),
                  f"control host probe, {name}: evidence {error}")
        else:
            check(noted(error, KeyboardInterrupt), f"control host probe, {name}: the probe failure was lost")
        check(shows(error, "exit -9" if wanted is AssertionError else "exit unconfirmed"),
              f"control host probe, {name}: evidence {told(error)}")

    # A finish that fails inside the context: the exit and both files follow the
    # primary failure, and a child that already ended is not signalled.
    for name, waits, wanted, log, ended in (
            ("finish timeout", [late(), -9], subprocess.TimeoutExpired, ["wait", "kill", "wait"], "exit -9"),
            ("shutdown status", [7, 7], AssertionError, ["wait", "wait"], "exit 7")):
        del made[:]
        child = Child(waits, piped=False, streams=False)
        server = Server.__new__(Server)
        server.spools = [make(base, "host-out"), make(base, "host-err")]
        server.process, server.line = child, b"http://127.0.0.1:4242\n"

        def finish():
            with server:
                server.finish()

        error = raised(finish)
        check(type(error) is wanted and child.log == log, f"control host {name}: {error!r} {child.log}")
        check(shows(error, ended), f"control host {name}: evidence {told(error)}")


class Wire:
    """A socket that answers recv from chunks; an exception is raised."""

    def __init__(self, chunks):
        self.chunks, self.asked, self.sent, self.limits = iter(chunks), [], b"", []

    def __enter__(self):
        return self

    def __exit__(self, *_):
        pass

    def sendall(self, data):
        self.sent += data

    def settimeout(self, value):
        check(value > 0, "control: a socket without a limit")
        self.limits.append(value)

    def recv(self, count):
        self.asked.append(count)
        chunk = next(self.chunks, b"")
        if isinstance(chunk, BaseException):
            raise chunk
        check(len(chunk) <= count or count <= 0, "control: the double exceeds the request")
        return chunk


def read_controls():
    def read(chunks, step=0):
        wire, now = Wire(chunks), [0.0]

        def clock():
            now[0] += step
            return now[0]

        value, error = None, None
        try:
            value = read_all(wire, 30.0, clock)
        except AssertionError as failure:
            error = str(failure)
        return wire, value, error

    head = b"HTTP/1.1 200 OK\r\nContent-Length: 4\r\nCache-Control: no-store\r\n\r\n"
    wire, value, error = read([head[:7], head[7:] + b"ab", b"cd"])
    check(value == head + b"abcd" and parse_reply(value) == (200, b"abcd"), f"control split reply: {error}")
    check(wire.asked[0] == REPLY_MAX + 1, f"control: first read asks {wire.asked[0]}")
    _, value, error = read([b"x" * REPLY_MAX])
    check(value == b"x" * REPLY_MAX, f"control exact cap: {error}")
    wire, value, error = read([b"x" * REPLY_MAX, b"y"])
    check(error == "response too large" and wire.asked == [REPLY_MAX + 1, 1], f"control extra byte: {wire.asked}")
    _, value, error = read([head + b"ab", ConnectionResetError()])
    check(value == head + b"ab", f"control partial reset: {error}")
    check(str(raised(lambda: parse_reply(value))) == "truncated response", "control: a truncated body passed")
    _, value, _ = read([head + b"abcd", ConnectionResetError()])
    check(parse_reply(value) == (200, b"abcd"), "control: a whole reply before a reset was lost")
    wire, value, error = read((b"x" for _ in iter(int, 1)), step=1)
    check(error == "response deadline" and len(wire.asked) < 30, f"control trickle: {error} {len(wire.asked)}")

    # The clock is read before each receive and once more at the end of input.
    def timed(chunks, times):
        wire, ticks = Wire(chunks), iter(times)
        got = []
        error = raised(lambda: got.append(read_all(wire, 30.0, lambda: next(ticks))))
        return wire, got, error

    whole = head + b"abcd"
    wire, got, error = timed([whole], [0, 29, 29.5])
    check(error is None and got == [whole], f"control reply just before the deadline: {error!r}")
    for name, end in (("end", b""), ("reset", ConnectionResetError())):
        for at in (30, 31):
            wire, got, error = timed([whole, end], [0, 29, at])
            check(str(error) == "response deadline" and not got and len(wire.asked) == 2,
                  f"control late {name} at {at}: {error!r}")
    wire, got, error = timed([whole, b"more"], [0, 30])
    check(str(error) == "response deadline" and len(wire.asked) == 1, f"control open past the deadline: {wire.asked}")

    # Connect, send and receive take what is left of one deadline, and nothing
    # is connected once it has passed.
    def exchange(times, deadline):
        server, connects = Server.__new__(Server), []
        wire, ticks = Wire([whole]), iter(times)
        server.port, server.clock = 4242, lambda: next(ticks)
        server.connect = lambda address, timeout: (connects.append(timeout), wire)[1]
        return wire, connects, raised(lambda: server.exchange(b"request", deadline=deadline))

    wire, connects, error = exchange([0, 1, 3, 4, 5, 6], 10)
    check(error is None and connects == [9] and wire.limits == [7, 6, 5] and wire.sent == b"request",
          f"control shared deadline: {error!r} {connects} {wire.limits}")
    wire, connects, error = exchange([10, 10], 10)
    check(str(error) == "response deadline" and not connects and not wire.sent,
          f"control expired before connect: {error!r} {connects}")
    wire, connects, error = exchange([0, 1, 10], 10)
    check(str(error) == "response deadline" and not wire.sent, f"control expired before send: {error!r}")
    wire, connects, error = exchange([0, 0, 0, 0, 0, 0], None)
    check(error is None and connects == [EXCHANGE_SECONDS], f"control default limit: {error!r} {connects}")

    # Whole fields only: no substring stands for a header, in any spelling.
    ok_line, cached = b"HTTP/1.1 200 OK\r\n", b"Cache-Control: no-store\r\n"
    length = b"Content-Length: 4\r\n"

    def reply(*lines):
        return b"".join(lines) + b"\r\nabcd"

    check(parse_reply(reply(ok_line, length, cached)) == (200, b"abcd"), "control: an honest reply was refused")
    check(parse_reply(reply(ok_line, b"content-length: 4\r\n", b"cache-control: private, No-Store\r\n")) ==
          (200, b"abcd"), "control: a field in another spelling was refused")
    missing = b"HTTP/1.1 404 Not Found\r\n"
    check(parse_reply(reply(missing, length, b"cache-control: No-Store\r\n")) == (404, b"abcd"),
          "control: a genuine 404 was refused")
    for body in (b'{"error":"unknown_instance"}', API_404):
        sized = missing + b"Content-Length: %d\r\n" % len(body)
        check(parse_reply(sized + cached + b"\r\n" + body) == (404, body), "control: a genuine 404 was refused")
        for name, field in (("omitted", b""), ("quoted", b'Cache-Control: "no-store"\r\n')):
            check(str(raised(lambda: parse_reply(sized + field + b"\r\n" + body))) == "cacheable response",
                  f"control {name} directive on a 404: the reply passed")
    for name, damaged, wanted in (
            ("other field", reply(ok_line, length, b"X-Cache-Control: no-store\r\n"), "cacheable response"),
            ("other directive", reply(ok_line, length, b"Cache-Control: no-storex\r\n"), "cacheable response"),
            ("quoted directive", reply(ok_line, length, b'Cache-Control: ext="x,no-store,y"\r\n'),
             "cacheable response"),
            ("second length", reply(ok_line, length, b"content-length: 4\r\n", cached), "truncated response"),
            ("transfer coding", reply(ok_line, length, cached, b"Transfer-Encoding: chunked\r\n"),
             "conflicting transfer coding"),
            ("404 in the reason", reply(b"HTTP/1.1 200 404 \r\n", length), "cacheable response")):
        check(str(raised(lambda: parse_reply(damaged))) == wanted, f"control {name}: the reply passed")


def report_controls():
    # A zero exit with a short malformed report: its length and both files are
    # told, none of its bytes.
    malformed = b"cause=" + CANARY.encode() + b"\n"
    double = types.SimpleNamespace(oracle="oracle", definition="plan", child=lambda _: "run",
                                   command=lambda *_: (0, malformed, b"", ["/logs/out", "/logs/err"]))
    error = raised(lambda: World.outcome(double, "a", "1"))
    check(type(error) is AssertionError and f"of {len(malformed)} bytes" in str(error) and
          "status 0, out=/logs/out err=/logs/err" in told(error) and CANARY not in told(error),
          f"control malformed report: {type(error).__name__}")

    identity = b"definition_matches=true\npolicy_matches=true\n"

    def report(cause, size=b"0", digit=b"0"):
        return b"cause=" + cause + b"\nsink_size=" + size + b"\nsink=" + digit * 64 + b"\n" + identity

    got = terminal(report(b"Succeeded", b"3", b"a"), "Succeeded")
    check(tuple(got) == FIELDS and got["sink_size"] == "3" and got["sink"] == "a" * 64, f"control success: {got}")
    for cause in ("Cancelled", "Failed"):
        got = terminal(report(cause.encode()), cause)
        check(tuple(got) == FIELDS and got["sink_size"] == "0" and got["sink"] == EMPTY_SINK,
              f"control empty {cause}: {got}")
        for name, damaged in (("size", report(cause.encode(), size=b"3")),
                              ("digest", report(cause.encode(), digit=b"a"))):
            check(isinstance(raised(lambda: terminal(damaged, cause)), AssertionError),
                  f"control {cause} {name}: the report passed")
    check(parse_report(b"missing\n") == {"missing": ""} and parse_report(b"running\n") == {"running": ""},
          "control: a run that has not ended")
    for name, damaged in (
            ("conflicting cause", b"cause=Succeeded\n" + report(b"Cancelled")),
            ("cause only", b"cause=Cancelled\n"),
            ("cut", report(b"Cancelled")[:-1]),
            ("extra field", report(b"Cancelled") + b"extra=1\n"),
            ("definition", report(b"Cancelled").replace(b"definition_matches=true", b"definition_matches=false")),
            ("policy", report(b"Cancelled").replace(b"policy_matches=true", b"policy_matches=false")),
            ("running", b"running\n"), ("missing", b"missing\n"), ("silence", b"")):
        check(isinstance(raised(lambda: terminal(damaged, "Cancelled")), AssertionError),
              f"control {name}: the report passed")


def cancelled_controls():
    """A repeated identity, one journal and a lost first terminal are each
    refused; two distinct cancelled runs pass."""
    empty = {"cause": "Cancelled", "sink_size": "0", "sink": EMPTY_SINK, "definition_matches": "true",
             "policy_matches": "true"}

    def run(sessions, count, reports):
        double = types.SimpleNamespace(run_count=lambda _: count, outcome=lambda _, session: reports[session])
        return raised(lambda: cancelled_both(double, "b", sessions))

    both = {"1": empty, "2": empty}
    check(run(("1", "2"), 2, both) is None, "control: two cancellations were refused")
    for name, sessions, count, reports in (("repeated identity", ("2", "2"), 2, both),
                                           ("one journal", ("1", "2"), 1, both),
                                           ("third journal", ("1", "2"), 3, both),
                                           ("lost first", ("1", "2"), 2, {**both, "1": {"missing": ""}})):
        check(isinstance(run(sessions, count, reports), AssertionError), f"control {name}: passed")


def reloaded_controls():
    """A repeated identity, a missing second run, a lost first terminal and an
    extra directory are each refused; two intact successes pass."""
    text = "synthetic-first"
    good = {"cause": "Succeeded", "sink_size": str(len(text)), "sink": hashlib.sha256(text.encode()).hexdigest(),
            "definition_matches": "true", "policy_matches": "true"}

    def run(sessions, count, reports):
        double = types.SimpleNamespace(run_count=lambda _: count, outcome=lambda _, session: reports[session])
        double.succeeded = lambda identity, session, wanted: World.succeeded(double, identity, session, wanted)
        return raised(lambda: reloaded_both(double, "a", sessions, text))

    both = {"1": good, "2": good}
    check(run(("1", "2"), 2, both) is None, "control: two successes were refused")
    for name, sessions, count, reports in (("repeated identity", ("1", "1"), 2, both),
                                           ("missing second", ("1", "2"), 1, both),
                                           ("extra directory", ("1", "2"), 3, both),
                                           ("lost first", ("1", "2"), 2, {**both, "1": {"missing": ""}})):
        check(isinstance(run(sessions, count, reports), AssertionError), f"control {name}: passed")


def multibyte_controls():
    """The size and digest of a success count UTF-8 bytes, not characters."""
    check((len(MULTIBYTE), len(MULTIBYTE.encode("utf-8"))) == (MULTIBYTE_CHARACTERS, MULTIBYTE_BYTES),
          "control: the multibyte literal")
    good = {"cause": "Succeeded", "sink_size": "15", "sink": hashlib.sha256(MULTIBYTE.encode("utf-8")).hexdigest(),
            "definition_matches": "true", "policy_matches": "true"}
    wrong = ("0" if good["sink"][0] != "0" else "1") + good["sink"][1:]

    def run(report):
        double = types.SimpleNamespace(outcome=lambda *_: report)
        return raised(lambda: World.succeeded(double, "a", "1", MULTIBYTE))

    check(run(good) is None, "control: the byte size was refused")
    for name, damaged in (("character count", {**good, "sink_size": "12"}), ("other size", {**good, "sink_size": "16"}),
                          ("digit", {**good, "sink": wrong})):
        check(isinstance(run(damaged), AssertionError), f"control multibyte {name}: passed")


def outcome_controls():
    """A lost or damaged report of the second of three runs, at its completion and
    only after a restart."""
    text = "synthetic-first"
    good = {"cause": "Succeeded", "sink_size": str(len(text)), "sink": hashlib.sha256(text.encode()).hexdigest(),
            "definition_matches": "true", "policy_matches": "true"}
    sessions = ("1", "2", "3")
    outcomes = {session: good for session in sessions}
    double = types.SimpleNamespace(outcome=lambda _, session: outcomes[session])
    double.succeeded = lambda identity, session, wanted: World.succeeded(double, identity, session, wanted)
    check(raised(lambda: succeeded_all(double, "a", sessions, text)) is None, "control: three successes")
    for name, damaged in (("lost", {"missing": ""}), ("size", {**good, "sink_size": "0"}),
                          ("digest", {**good, "sink": EMPTY_SINK}),
                          ("definition", {**good, "definition_matches": "false"}),
                          ("policy", {**good, "policy_matches": "false"})):
        outcomes["2"] = damaged
        for label, action in (("completion", lambda: double.succeeded("a", "2", text)),
                              ("restart", lambda: succeeded_all(double, "a", sessions, text))):
            check(isinstance(raised(action), AssertionError), f"control {name} second run at {label}: passed")
    outcomes["2"] = good
    check(isinstance(raised(lambda: succeeded_all(double, "a", ("1", "2", "2"), text)), AssertionError),
          "control: a repeated session passed")


def bootstrap_controls(base):
    world = types.SimpleNamespace(binary="noko", store=base, base=base, logs=base, write_env=dict)
    token = "c0ffee11" * 8
    line = b"http://127.0.0.1:4242\n"

    def document(profile="default", port="4242", secret=token, capabilities='["workflows"]', extra=""):
        return (f'{{"capabilities":{capabilities},"csrfToken":"{secret}","profile":"{profile}",'
                f'"server":{{"boundPort":{port}}}{extra}}}').encode()

    def start(body, status=200):
        child = Child([-9], piped=False, streams=False)
        head = (f"HTTP/1.1 {status} S\r\nContent-Length: {len(body)}\r\n"
                "Cache-Control: no-store\r\n\r\n").encode()
        wire, got = Wire([head + body]), []
        error = raised(lambda: got.append(Server(world, spawn=lambda *_, **__: child, ready=lambda *_: line,
                                                 connect=lambda *_, **__: wire)))
        return child, wire, got, error

    for listed in ('["workflows"]', '["workflows","instance-actions"]'):
        child, wire, got, error = start(document(capabilities=listed))
        check(error is None and got[0].token == token and got[0].port == 4242, f"control bootstrap: {error!r}")
        got[0].kill()
        check(child.log == ["kill", "wait"], f"control bootstrap cleanup: {child.log}")
    for name, body, status in (("status", document(), 500), ("profile", document(profile="other"), 200),
                               ("port", document(port="4243"), 200), ("port type", document(port='"4242"'), 200),
                               ("token case", document(secret=token.upper()), 200),
                               ("token length", document(secret=token[:-1]), 200),
                               ("repeated key", document(extra=',"profile":"default"'), 200),
                               ("escaped repeat", document(extra=',"csrf\\u0054oken":"' + token + '"'), 200)):
        child, wire, got, error = start(body, status)
        check(type(error) is AssertionError and not got and child.log == ["kill", "wait"],
              f"control bootstrap {name}: {error!r} {child.log}")
        check(wire.sent.startswith(b"GET ") and b"POST" not in wire.sent, f"control bootstrap {name}: a write")
        check("c0ffee11" not in told(error).lower(), f"control bootstrap {name}: the token was told")

    # The readiness line counts only before the limit and from a running host.
    def ready_at(at, child):
        ticks, connects, slept = iter([0, at]), [], []
        head = f"HTTP/1.1 200 S\r\nContent-Length: {len(document())}\r\nCache-Control: no-store\r\n\r\n"
        wire = Wire([head.encode() + document()])

        def spawn(*_, stdout, **__):
            stdout.write(line)
            stdout.flush()
            return child

        def connect(*_, **__):
            connects.append(True)
            return wire

        got = []
        error = raised(lambda: got.append(Server(
            world, spawn=spawn, connect=connect,
            ready=lambda path, process: await_line(path, process, clock=lambda: next(ticks), sleep=slept.append))))
        return connects, got, error

    child = Child([-9], piped=False, streams=False)
    connects, got, error = ready_at(29.999, child)
    check(error is None and len(connects) == 1, f"control ready just before the limit: {error!r}")
    got[0].kill()
    for name, at, child, log in (("at the limit", 30, Child([-9], piped=False, streams=False), ["kill", "wait"]),
                                 ("after the limit", 31, Child([-9], piped=False, streams=False), ["kill", "wait"]),
                                 ("exited", 1, Child([1], status=1, piped=False, streams=False), ["wait"])):
        connects, got, error = ready_at(at, child)
        check(str(error) == "no readiness line" and not connects and not got and child.log == log,
              f"control ready {name}: {error!r} {child.log}")

    # An empty stream is asked again, after no more than what is left.
    silent, ticks, slept = base / "silent", iter([0, 29.995, 30]), []
    silent.write_bytes(b"")
    check(await_line(silent, Child([]), clock=lambda: next(ticks), sleep=slept.append) == b"" and
          len(slept) == 1 and 0 < slept[0] < 0.006, f"control bounded readiness sleep: {slept}")


def reply_controls():
    """Duplicate keys, session bounds, polling and what a mismatch tells, over
    literal replies."""
    top = "18446744073709551615"

    def running(session=top, extra="", name="running"):
        return f'{{"identity":"a","generation":"5","state":"{name}","sessionId":"{session}"{extra}}}'.encode()

    opened = b'{"identity":"a","generation":"5","state":"open"}'
    ok((200, opened), 200, "a", 5, "open")
    check(launched((202, running()), "a", 5) == top, "control: the largest session was refused")
    for name, extra in (("conflicting", ',"state":"open"'), ("escaped", ',"st\\u0061te":"running"')):
        damaged = running(extra=extra)
        for label, action in (("ordinary", lambda: ok((200, damaged), 200, "a", 5, "open", top)),
                              ("launch", lambda: launched((202, damaged), "a", 5))):
            error = raised(action)
            check(str(error) == "repeated JSON key", f"control {name} {label}: {error!r}")
    for session in ("18446744073709551616", "0", "07"):
        check(str(raised(lambda: launched((202, running(session)), "a", 5))) == "session shape",
              f"control session {session} passed")

    def poll(bodies, times, status=200, phase="running"):
        asked, slept, ticks, pending = [], [], iter(times), list(bodies)

        def create(identity, deadline):
            asked.append(deadline)
            return status, pending.pop(0)

        server = types.SimpleNamespace(create=create, clock=lambda: next(ticks))
        error = raised(lambda: Server.settle(server, "a", 5, top, phase, sleep=slept.append))
        return asked, slept, error

    for phase in ("running", "cancelling"):
        asked, slept, error = poll([running(name=phase), running(name=phase), opened], [0, 1, 1, 2, 3, 3, 4, 5],
                                   phase=phase)
        check(error is None and asked == [25, 25, 25] and slept == [0.05, 0.05],
              f"control poll {phase}: {error!r} {slept}")
    # The other phase is refused at the first reply that shows it: running after
    # either cancel route, and a cancellation that nobody asked for.
    for phase, other in (("cancelling", "running"), ("running", "cancelling")):
        for bodies, polls in (([running(name=other), opened], 1), ([running(name=phase), running(name=other), opened], 2)):
            asked, slept, error = poll(bodies, [0, 1, 1, 2, 3, 3, 4, 5], phase=phase)
            check(type(error) is AssertionError and f"not the {phase} state" in str(error) and len(asked) == polls,
                  f"control poll {other} while {phase}: {error!r} {len(asked)}")
    for name, body in (("conflicting", running(extra=',"state":"open"')),
                       ("escaped", opened[:-1] + b',"identit\\u0079":"a"}')):
        asked, slept, error = poll([body], [0, 1])
        check(str(error) == "repeated JSON key" and len(asked) == 1, f"control poll {name}: {error!r}")
    for name, bodies, times in (("open at expiry", [opened], [0, 25]),
                                ("open after expiry", [opened], [0, 26]),
                                ("expired after the sleep", [running(), opened], [0, 1, 24, 25])):
        asked, slept, error = poll(bodies, times)
        check(str(error) == "session never settled" and len(asked) == 1, f"control {name}: {error!r} {asked}")
    asked, slept, error = poll([running(), opened], [0, 1, 24.99, 25])
    check(len(slept) == 1 and 0 < slept[0] < 0.011 and len(asked) == 1, f"control bounded sleep: {slept}")

    # An active reply names the accepted session, on the first poll and on every
    # later one; a refusal comes before another poll.
    for name, bodies, polls in (("wrong first", [running("8"), opened], 1),
                                ("switched", [running(), running("8"), opened], 2)):
        asked, slept, error = poll(bodies, [0, 1, 1, 2, 3, 3, 4, 5])
        check(type(error) is AssertionError and "not the running state" in str(error) and len(asked) == polls,
              f"control poll {name}: {error!r} {len(asked)}")
    asked, slept, error = poll([opened], [0, 1])
    check(error is None and len(asked) == 1 and not slept, f"control immediate open: {error!r}")

    # A mismatched reply is told by its status and size, never by its content.
    extra = opened[:-1] + b',"x":"' + CANARY.encode() + b'"}'
    receipt = running(extra=f',"x":"{CANARY}"')
    for name, body, action in (
            ("state status", extra, lambda: ok((500, extra), 200, "a", 5, "open")),
            ("state body", extra, lambda: ok((200, extra), 200, "a", 5, "open")),
            ("refusal", extra, lambda: refused((403, extra), 403, "writes_disabled")),
            ("launch status", extra, lambda: launched((500, extra), "a", 5)),
            ("receipt", receipt, lambda: launched((202, receipt), "a", 5))):
        error = raised(action)
        check(type(error) is AssertionError and f"{len(body)} bytes" in str(error) and CANARY not in told(error),
              f"control {name}: the reply was told or passed")
    for name, body, status in (("poll status", extra, 500), ("settled", extra, 200), ("poll state", receipt, 200)):
        _, _, error = poll([body], [0, 1], status)
        check(type(error) is AssertionError and f"{len(body)} bytes" in str(error) and CANARY not in told(error),
              f"control {name}: the reply was told or passed")


def capture_controls(base):
    """captured over recording children, readers and spools."""
    sizes = []

    class Reader:
        def __init__(self, path, mode):
            self.source = open(path, mode)

        def __enter__(self):
            return self

        def __exit__(self, *_):
            self.source.close()

        def read(self, count):
            sizes.append(count)
            return self.source.read(count)

    closes = []

    class Recorded(Spool):
        def close(self):
            super().close()
            closes.append(self.path)

    class Refusing(Recorded):
        def close(self):
            super().close()
            raise OSError("close refused")

    def shows(error, ended):
        return f"{ended}, control-out={closes[0]} control-err={closes[1]}" in told(error)

    def run(waits, out=0, err=0, make=Recorded, unstarted=None):
        child, got = Child(waits, piped=False, streams=False), []

        def spawn(_, stdout, stderr, **__):
            if unstarted is not None:
                raise unstarted
            stdout.write(b"o" * out)
            stderr.write(b"e" * err)
            stdout.flush()
            stderr.flush()
            return child

        del sizes[:], closes[:]
        error = raised(lambda: got.append(captured(["child"], "control", base, {}, base, spawn=spawn,
                                                   opener=Reader, make=make)))
        check(len(closes) == 2 == len(set(closes)) and all(count == STREAM_MAX + 1 for count in sizes),
              f"control capture: closes {closes}, reads {sizes}")
        return child, got, error

    child, got, error = run([0], out=STREAM_MAX, err=3)
    check(error is None and got[0][:3] == (0, b"o" * STREAM_MAX, b"eee") and child.log == ["wait"],
          f"control capture at the cap: {error!r} {child.log}")
    for name, status, out, err in (("over the cap", 0, STREAM_MAX + 1, 0), ("verbose errors", 0, 0, 10 * STREAM_MAX),
                                   ("failed and over the cap", 3, STREAM_MAX + 1, 0)):
        child, got, error = run([status], out=out, err=err)
        check(type(error) is AssertionError and not got and "log " + str(base) in str(error) and
              shows(error, f"exit {status}"), f"control capture {name}: {told(error)}")
        check(all(Path(path).stat().st_size == size for path, size in zip(closes, (out, err))),
              f"control capture {name}: the evidence is not whole")
    child, got, error = run([late(), -9])
    check(type(error) is subprocess.TimeoutExpired and child.log == ["wait", "kill", "wait"] and
          child.returncode == -9 and shows(error, "exit -9"), f"control capture stall: {told(error)} {child.log}")
    child, got, error = run([late(), late(), late()])
    # Unconfirmed is no Exception, so no later case runs after it.
    check(type(error) is Unconfirmed and not isinstance(error, Exception) and not got and
          shows(error, "exit unconfirmed") and type(error.__cause__) is subprocess.TimeoutExpired and
          "kill" in child.log, f"control capture unconfirmed: {told(error)} {child.log}")
    child, got, error = run([0], make=Refusing)
    check(type(error) is OSError and not got and noted(error, OSError) and shows(error, "exit 0"),
          f"control capture close: {told(error)}")
    child, got, error = run([], unstarted=OSError("no such program"))
    check(type(error) is OSError and not got and not child.log and shows(error, "not started"),
          f"control capture launch: {told(error)}")


def self_test(work):
    base = Path(tempfile.mkdtemp(prefix="controls.", dir=work))
    spool_controls(base)
    hold_controls(base)
    server_controls(base)
    bootstrap_controls(base)
    outcome_controls()
    cancelled_controls()
    reloaded_controls()
    multibyte_controls()
    capture_controls(base)
    reply_controls()
    read_controls()
    report_controls()


def main(argv):
    if len(argv) < 4:
        sys.exit("usage: http.py WORK ORACLE NOKO...")
    standard = Path(sysconfig.get_path("stdlib"), "http", "client.py").resolve()
    check(Path(http.client.__file__).resolve() == standard, f"http.client is {http.client.__file__}")
    work = Path(argv[1]).resolve(strict=True)
    self_test(work)
    oracle = Path(argv[2]).resolve(strict=True)
    for binary in argv[3:]:
        binary = Path(binary).resolve(strict=True)
        for case in (startup, disabled, granted, gates, lifecycle, shutdown, reload, faults):
            case(work, binary, oracle)
            print(f"ok {binary.parent.name} {case.__name__}", flush=True)


if __name__ == "__main__":
    main(sys.argv)
