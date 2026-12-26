"""Controls of the loopback harness itself, run by cli.py before any host.

Children and peers are scripted. Real pipes and loopback sockets are used where
a wait or a wake is what is judged; no process is started. Importing this module
starts nothing.
"""
import itertools
import json
import os
from pathlib import Path
import select
import socket
import subprocess
import time

from owner import ANNOUNCEMENT_BYTES, BEARER, CONFLICT, CONFLICT_MESSAGE, HTTP, announced_port


def raised(call):
    try:
        call()
    except BaseException as error:
        return error
    return None


# -- the announcement line ------------------------------------------------------

def announcement(chunks, suffix=b"", clock=time.monotonic):
    """announced_port over scripted reads. None is a peer that sends nothing more."""
    pending = list(chunks)

    def ready(read, _write, _error, _left):
        return (read if pending and pending[0] is not None else [], [], [])

    def read(_fd, size):
        chunk = pending.pop(0)
        if len(chunk) > size:
            pending.insert(0, chunk[size:])
        return chunk[:size]

    return announced_port(7, suffix, seconds=30, ready=ready, read=read, clock=clock)


def announcements(check):
    check(announcement([b"http://127.0.0.1:4", b"100\n"]) == 4100, "control: a split line")
    check(announcement([b"http://127.0.0.1:65535/graphql\n"], b"/graphql") == 65535, "control: the last port")
    check(announcement([b"http://127.0.0.1:1\n"]) == 1, "control: the first port")
    ticks = itertools.count(0, 10)
    refused = {
        "stalled prefix": ([b"http://127.0.0.1:41", None], b""),
        "early end": ([b"http://127.0.0.1:41", b""], b""),
        "overlong": ([b"h" * (ANNOUNCEMENT_BYTES + 1)], b""),
        "port zero": ([b"http://127.0.0.1:0\n"], b""),
        "port too large": ([b"http://127.0.0.1:65536\n"], b""),
        "leading zero": ([b"http://127.0.0.1:080\n"], b""),
        "extra bytes": ([b"http://127.0.0.1:80\nx"], b""),
        "other host": ([b"http://localhost:80\n"], b""),
        "graphql line as a plain one": ([b"http://127.0.0.1:80/graphql\n"], b""),
        "plain line as a graphql one": ([b"http://127.0.0.1:80\n"], b"/graphql"),
    }
    for name, (chunks, suffix) in refused.items():
        check(isinstance(raised(lambda: announcement(chunks, suffix)), AssertionError), f"control: {name}")
    dripped = [b"h"] * 8
    error = raised(lambda: announcement(dripped, clock=lambda: next(ticks)))
    check(isinstance(error, AssertionError) and str(error) == "no readiness line", "control: a dripping line")


# -- scripted children ----------------------------------------------------------

class Stream:
    def __init__(self, fd=None, write_error=None, close_error=None):
        self.fd, self.write_error, self.close_error = fd, write_error, close_error
        self.closed, self.closes, self.releases = False, 0, 0

    def fileno(self):
        return self.fd

    def write(self, _data):
        if self.write_error is not None:
            raise self.write_error

    def close(self):
        """Releases first, so an injected failure leaves nothing open."""
        self.closes += 1
        if self.fd is not None:
            fd, self.fd = self.fd, None
            os.close(fd)
            self.releases += 1
        self.closed = True
        if self.close_error is not None:
            error, self.close_error = self.close_error, None
            raise error


class Child:
    """A process that runs nothing. Its stdout is a real pipe that already holds
    `line`. `code` is set for a child that has stopped; otherwise it ends with
    `exit` when it is drained, or with the next of `waits`. Without `piped` its
    input is DEVNULL and it has no stdin stream. `close_error` fails the close of
    stdout."""

    def __init__(self, line, code=None, exit=0, waits=(-9,), rest=b"", errors=b"", poll_error=None,
                 drain_error=None, write_error=None, close_error=None, piped=True):
        read, write = os.pipe()
        try:
            os.write(write, line)
        finally:
            os.close(write)
        self.stdin = Stream(write_error=write_error) if piped else None
        self.stdout, self.stderr = Stream(read, close_error=close_error), Stream()
        # What was acquired; an owner may drop stdin after it closed it.
        self.streams = tuple(s for s in (self.stdin, self.stdout, self.stderr) if s is not None)
        self.returncode, self.exit, self.waits = code, exit, list(waits)
        self.rest, self.errors = rest, errors
        self.poll_error, self.drain_error = poll_error, drain_error
        self.signals = []

    def poll(self):
        if self.poll_error is not None:
            error, self.poll_error = self.poll_error, None
            raise error
        return self.returncode

    def kill(self):
        self.signals.append("kill")

    def send_signal(self, number):
        self.signals.append(number)

    def communicate(self, timeout=None):
        if self.drain_error is not None:
            raise self.drain_error
        if self.returncode is None:
            self.returncode = self.exit
        return self.rest, self.errors

    def wait(self, timeout=None):
        if self.returncode is None:
            status = self.waits.pop(0)
            if isinstance(status, BaseException):
                raise status
            self.returncode = status
        return self.returncode


def ended(check, child, what):
    """A terminal status and every acquired pipe closed."""
    check(child.returncode is not None, f"control: {what} left no status")
    for stream in child.streams:
        check(stream.closed, f"control: {what} left a pipe open")


# -- both direct servers --------------------------------------------------------

PLAIN = b"http://127.0.0.1:4100\n"


def web_servers(cli):
    check = cli.check

    def scripted(child):
        class Scripted(cli.Server):
            popen = staticmethod(lambda *_args, **_options: child)

        class Nowhere:
            binary, env, root = "noko", {}, "."

        return lambda: Scripted(Nowhere)

    child = Child(b"", exit=-9, piped=False)
    check(isinstance(raised(scripted(child)), AssertionError) and child.signals == ["kill"],
          "control: a failed start")
    ended(check, child, "a failed start")

    child = Child(PLAIN, code=0, piped=False)
    server = scripted(child)()
    check(server.port == 4100, "control: the announced port")
    server.kill()
    server.kill()
    server.__exit__(None, None, None)
    check(child.signals == [] and server.owned.records == [0], "control: a stopped child was signalled")
    ended(check, child, "a stopped child")

    faults = (
        ("poll failure", {"poll_error": OSError("poll")}, OSError),
        ("interrupted wait", {"drain_error": OSError("drain"), "waits": (KeyboardInterrupt(), -9)}, OSError),
        ("failed drain", {"drain_error": OSError("drain")}, OSError),
    )
    for what, options, kind in faults:
        child = Child(PLAIN, piped=False, **options)
        server = scripted(child)()
        check(isinstance(raised(server.kill), kind), f"control: {what} was silent")
        ended(check, child, what)
        if what == "interrupted wait":
            check(child.waits == [], "control: the wait after an interrupted one was skipped")
        check(len(server.owned.records) == 1, f"control: {what} records {server.owned.records}")
        check(raised(server.kill) is None, f"control: {what} released twice")

    injected = OSError("close")
    child = Child(PLAIN, exit=-9, close_error=injected, piped=False)
    server = scripted(child)()

    def state():
        return ([(s.closes, s.releases, s.closed) for s in child.streams], list(child.signals),
                list(server.owned.records))

    check(raised(server.kill) is injected, "control: a failed first close was silent")
    ended(check, child, "a failed first close")
    after = state()
    # stdout is the real pipe; stderr has no descriptor to release.
    check(after == ([(1, 1, True), (1, 0, True)], ["kill"], [child.returncode]), f"control: first close {after}")
    check(raised(server.kill) is None and raised(lambda: server.__exit__(None, None, None)) is None,
          "control: a failed close was retried")
    check(state() == after, "control: a second release changed the child")

    child = Child(PLAIN, drain_error=OSError("drain"), piped=False)

    def fail():
        with scripted(child)():
            raise ValueError("primary")

    check(isinstance(raised(fail), ValueError), "control: cleanup replaced the primary error")
    ended(check, child, "a primary error")


# -- the configuration server ---------------------------------------------------

def configuration(cli, work):
    check = cli.check
    field = HTTP[0]
    saved = {"data": {field: {"revision": 2}}}
    refusal = {"message": CONFLICT_MESSAGE, "extensions": {"code": CONFLICT}}
    conflict = {"data": None, "errors": [refusal]}

    def owner(child, status, reply, sent):
        class Response:
            def __init__(self):
                self.status = status

            def read(self):
                return json.dumps(reply).encode()

        class Connection:
            def __init__(self, *_args, **_options):
                pass

            def request(self, *_args):
                sent.append(1)

            def getresponse(self):
                return Response()

            def close(self):
                pass

        made = object.__new__(cli.Owner)
        made.binary, made.env, made.root, made.revision, made.active = "noko", {}, Path(work), 1, "default"
        made.popen = lambda *_args, **_options: child
        made.connection = Connection
        return made

    graphql = b"http://127.0.0.1:4100/graphql\n"
    spoiled = {"status": (500, {}), "exit": (200, {"exit": 1}), "signal": (200, {"exit": -9}),
               "stdout": (200, {"rest": b"more"}), "stderr": (200, {"errors": BEARER.encode()})}
    for name, (status, options) in spoiled.items():
        for reply, act in ((saved, lambda o: o.http(isEnabled=True)), (conflict, lambda o: o.stale_http())):
            child, sent = Child(graphql, **options), []
            made = owner(child, status, reply, sent)
            error = raised(lambda: act(made))
            check(isinstance(error, AssertionError) and BEARER not in str(error), f"control: {name} was accepted")
            check(made.revision == 1 and len(sent) == 1, f"control: {name} advanced or retried")
            ended(check, child, name)

    child, sent = Child(graphql), []
    made = owner(child, 200, saved, sent)
    made.http(isEnabled=True)
    check(made.revision == 2 and len(sent) == 1 and child.signals == [], "control: a clean commit")
    ended(check, child, "a clean commit")
    for reply in (conflict, {"data": None, "errors": [{**refusal, "path": [field]}]}):
        child, sent = Child(graphql), []
        made = owner(child, 200, reply, sent)
        made.stale_http(isEnabled=True)
        check(made.revision == 1 and len(sent) == 1, "control: a clean conflict")
        ended(check, child, "a clean conflict")

    # A clean process whose body alone is wrong. Only the fixed diagnostic of the
    # expected outcome earns credit, so no reply value reaches it.
    def wrong_body(what, reply, stale, revision=1):
        child, sent = Child(graphql), []
        made = owner(child, 200, reply, sent)
        made.revision = revision
        act = made.stale_http if stale else made.http
        error = raised(lambda: act(isEnabled=True))
        wanted = "stale update was not refused" if stale else "commit reply is not the next revision"
        check(isinstance(error, AssertionError) and str(error) == wanted, f"control: {what} was accepted")
        check(BEARER not in str(error), f"control: {what} quoted the credential")
        check(made.revision == revision and len(sent) == 1 and child.signals == [], f"control: {what} advanced or retried")
        ended(check, child, what)

    def refusing(**changed):
        return {"data": None, "errors": [{**refusal, **changed}]}

    def revised(value):
        return {"data": {field: {"revision": value}}}

    stale_bodies = {
        "conflict beside a saved revision": {"data": saved["data"], "errors": [refusal]},
        "conflict without data": {"errors": [refusal]},
        "conflict without errors": {"data": None},
        "two conflicts": {"data": None, "errors": [refusal, refusal]},
        "errors that are no list": {"data": None, "errors": refusal},
        "an error that is no object": {"data": None, "errors": [CONFLICT]},
        "extensions that are no object": refusing(extensions=[CONFLICT]),
        "no extensions": {"data": None, "errors": [{"message": CONFLICT_MESSAGE}]},
        "another code": refusing(extensions={"code": "FORBIDDEN"}),
        "the credential as code": refusing(extensions={"code": BEARER}),
        "another message": refusing(message="configuration action forbidden"),
        "another path": refusing(path=["updateAppearanceConfiguration"]),
        "a null path": refusing(path=None),
        "a reply that is no object": [conflict],
    }
    for what, reply in stale_bodies.items():
        wrong_body(what, reply, True)
    commit_bodies = {
        "a float revision": revised(2.0),
        "a text revision": revised("2"),
        "the old revision": revised(1),
        "the credential as revision": revised(BEARER),
        "a revision beside an error": {**saved, "errors": [refusal]},
        "another field": {"data": {"other": {"revision": 2}}},
        "a commit that is no object": [saved],
    }
    for what, reply in commit_bodies.items():
        wrong_body(what, reply, False)
    wrong_body("a boolean revision", revised(True), False, revision=0)

    child, sent = Child(graphql, write_error=BrokenPipeError("token")), []
    made = owner(child, 200, saved, sent)
    check(isinstance(raised(lambda: made.http(isEnabled=True)), BrokenPipeError), "control: a failed token write")
    check(made.revision == 1 and not sent and child.signals == ["kill"], "control: after a failed token write")
    ended(check, child, "a failed token write")


# -- sockets ---------------------------------------------------------------------

def closed_by_peer(sock):
    try:
        while sock.recv(65536):
            pass
    except ConnectionResetError:
        pass
    return True


class Peer:
    """A scripted socket that sends `chunk` for ever, or `chunks` and then ends."""

    def __init__(self, chunk=None, chunks=(), send_error=None, read_error=None, close_error=None):
        self.chunk, self.chunks, self.closed, self.sent = chunk, list(chunks), False, b""
        self.send_error, self.read_error, self.close_error, self.closes = send_error, read_error, close_error, 0

    def gettimeout(self):
        return 30.0

    def settimeout(self, _seconds):
        pass

    def sendall(self, data):
        if self.send_error is not None:
            raise self.send_error
        self.sent += data

    def recv(self, size):
        if self.read_error is not None:
            raise self.read_error
        if self.chunk is not None:
            return self.chunk[:size]
        return self.chunks.pop(0) if self.chunks else b""

    def close(self):
        self.closes += 1
        self.closed = True
        if self.close_error is not None:
            raise self.close_error


def bounded_reads(cli):
    check = cli.check
    check(cli.read_all(Peer(chunks=[b"abcd", b"ef"]), limit=6) == b"abcdef", "control: the exact reply limit")
    check(isinstance(raised(lambda: cli.read_all(Peer(chunk=b"a"), limit=6)), AssertionError),
          "control: an endless reply")
    ticks = itertools.count(0, 10)
    error = raised(lambda: cli.read_all(Peer(chunk=b"a"), seconds=30, clock=lambda: next(ticks)))
    check(isinstance(error, AssertionError) and str(error) == "reply deadline", "control: a dripping reply")

    first = Peer()
    made = iter([first])

    def connect(*_args, **_options):
        for sock in made:
            return sock
        raise ConnectionRefusedError("second")

    check(isinstance(raised(lambda: cli.queued(1, b"x", 3, connect)), ConnectionRefusedError) and first.closed,
          "control: a failed second connection")

    def three(**faults):
        """queued over three answering peers; `faults` name the peer they fail."""
        peers = [Peer(chunks=[b"HTTP/1.1 200 OK\r\n\r\nok"], **faults.get(name, {}))
                 for name in ("first", "second", "third")]
        made = iter(peers)
        got = []
        error = raised(lambda: got.extend(cli.queued(1, b"x", 3, lambda *_args, **_options: next(made))))
        check([peer.closes for peer in peers] == [1, 1, 1], "control: a queued socket was not closed once")
        return got, error

    check(three() == ([(200, [], b"ok")] * 3, None), "control: three clean replies")
    broken, later = OSError("first close"), OSError("third close")
    _, error = three(first={"close_error": broken}, third={"close_error": later})
    check(error is broken, "control: the first failed close was lost")
    for what, fault in (("send", "send_error"), ("read", "read_error")):
        primary = OSError(what)
        _, error = three(first={"close_error": broken}, second={fault: primary})
        check(error is primary, f"control: a close replaced the failed {what}")


def responders(cli):
    check = cli.check
    head, tail = b"GET / HTTP/1.1\r\nX: ", b"\r\n\r\n"

    def exchange(size):
        responder = cli.Responder(b"reply")
        try:
            with socket.create_connection(("127.0.0.1", responder.port), timeout=30) as sock:
                got = b""
                try:
                    sock.sendall(head + b"a" * (size - len(head) - len(tail)) + tail)
                    got = cli.read_all(sock)
                except TimeoutError:
                    raise
                except OSError:
                    pass  # dropped with bytes of ours unread
        finally:
            responder.close()
        return got, [len(request) for request in responder.requests], responder.thread.is_alive()

    check(exchange(cli.REQUEST_BYTES) == (b"reply", [cli.REQUEST_BYTES], False), "control: the exact request limit")
    check(exchange(cli.REQUEST_BYTES + 1) == (b"", [], False), "control: a request past the limit")

    responder = cli.Responder(b"reply")
    replies = []
    try:
        for _ in range(cli.REQUESTS_KEPT + 1):
            with socket.create_connection(("127.0.0.1", responder.port), timeout=30) as sock:
                try:
                    sock.sendall(head + tail)
                    replies.append(cli.read_all(sock))
                except TimeoutError:
                    raise
                except OSError:
                    replies.append(b"")
    finally:
        responder.close()
    check(replies == [b"reply"] * cli.REQUESTS_KEPT + [b""] and len(responder.requests) == cli.REQUESTS_KEPT,
          "control: more requests were kept than the limit")

    responder = cli.Responder(b"reply", seconds=0.2)
    try:
        with socket.create_connection(("127.0.0.1", responder.port), timeout=30) as sock:
            dropped = False
            # Far longer than the deadline, one byte at a time.
            for _ in range(3000):
                if select.select([sock], [], [], 0.01)[0]:
                    dropped = closed_by_peer(sock)
                    break
                try:
                    sock.sendall(b"a")
                except OSError:  # a send that races the close
                    dropped = True
                    break
            check(dropped, "control: a dripping request was kept open")
    finally:
        responder.close()
    check(not responder.requests and not responder.thread.is_alive(), "control: after a dripping request")

    # Without the wake, the join gives up long before this deadline.
    responder = cli.Responder(b"reply", seconds=600)
    try:
        with socket.create_connection(("127.0.0.1", responder.port), timeout=30) as sock:
            sock.sendall(b"GET /heal")
            until = time.monotonic() + 30
            while responder.client is None and time.monotonic() < until:
                time.sleep(0.01)
            check(responder.client is not None, "control: the request was not accepted")
            responder.close()
            check(closed_by_peer(sock), "control: the stopped connection stayed open")
    finally:
        responder.close()
    check(not responder.requests and not responder.thread.is_alive(), "control: a stop inside a head")


# -- probe verdicts --------------------------------------------------------------

def verdicts(cli):
    check = cli.check

    def result(code=0, stdout=b"ok\n", stderr=b""):
        return subprocess.CompletedProcess(["probe"], code, stdout, stderr)

    check(cli.answered(result()), "control: a clean answer")
    for wrong in (result(code=1), result(code=-9), result(stderr=b"x"), result(stdout=b"ok\nok\n")):
        check(not cli.answered(wrong), f"control: accepted {wrong}")
    late = b"noko serve: error: timed out\n"
    check(cli.timed_out(result(1, b"", late)), "control: a clean timeout")
    for wrong in (result(1, b"ok\n", late), result(0, b"", late), result(-9, b"", late), result(1, b"", b"")):
        check(not cli.timed_out(wrong), f"control: accepted {wrong}")


def check_harness(cli, work):
    announcements(cli.check)
    web_servers(cli)
    configuration(cli, work)
    bounded_reads(cli)
    responders(cli)
    verdicts(cli)
