"""One-shot GraphQL hosts of the acceptance checks.

Each child is owned from its launch: the announcement has a deadline, both of
its pipes are drained while the request is exchanged, every wait has a bound and
it is reaped once. A child that was launched and never sent to is reaped by
close(), close_all() or when the harness ends. A harness that builds its own
request bytes subclasses Host. A child that writes a bearer it was given is reported as
echoed, and nothing that it wrote is returned or kept, so that no diagnostic of
a caller can hold the bearer. tests/one_shot_test.py is its control. Stdlib and
owned only.
"""
import atexit
import collections
import hashlib
import os
import re
import selectors
import socket
import subprocess
import threading
import time

import owned

# The deadline of an announcement.
ANNOUNCE_SECONDS = 20.0
# The longest reply that is kept.
REPLY_LIMIT = 16 * 1024 * 1024
# status is None without a reply. failure is None when the announcement, the
# exchange and the exit all finished in time. output is everything the child
# wrote besides the reply. echoed means that it wrote a bearer: text and output
# are then empty.
Trip = collections.namedtuple("Trip", "status body reply failure code out err")
Answer = collections.namedtuple("Answer", "status text output failure echoed")
ECHOED = "the child echoed a bearer, its output is withheld"
HOSTS = []


def close_all():
    """Reaps every host that was launched and not collected."""
    for host in HOSTS:
        host.close()


atexit.register(close_all)


CUT = "the reply was cut"
SURPLUS = "the reply is longer than it says"
UNFRAMED = "the reply does not state one length"
SLOW = "the reply did not end in time"
LONG = "the reply is too long"


def framing(reply):
    """Why a reply that was started is not one whole message, or None. Its head
    has exactly one decimal Content-Length, equal to the number of body bytes,
    and no transfer coding. No reply at all is not judged here."""
    if not reply:
        return None
    head, found, body = reply.partition(b"\r\n\r\n")
    if not found:
        return CUT
    lengths = []
    for line in head.split(b"\r\n")[1:]:
        name, _, value = line.partition(b":")
        field = name.strip().lower()
        if field == b"transfer-encoding":
            return UNFRAMED
        if field == b"content-length":
            lengths.append(value.strip(b" \t") if name == name.strip() else b"")
    if len(lengths) != 1 or not re.fullmatch(rb"[0-9]{1,9}", lengths[0]):
        return UNFRAMED
    missing = int(lengths[0]) - len(body)
    return CUT if missing > 0 else SURPLUS if missing < 0 else None


def dispatch(port, request, seconds):
    """Connects and sends one request. Returns (the open connection, None) or
    (None, failure). A host may refuse and close before it has taken the whole
    request, so a send that fails that way keeps the connection."""
    try:
        connection = socket.create_connection(("127.0.0.1", port), timeout=seconds)
    except OSError as error:
        return None, f"no connection: {error!r}"
    try:
        connection.sendall(request)
    except TimeoutError:
        connection.close()
        return None, "the request was not taken in time"
    except OSError:
        pass
    except BaseException:
        connection.close()
        raise
    return connection, None


def gather(connections, deadline):
    """Reads every connection to the end of its reply with one selector under
    one deadline. Returns (reply, failure) of each; a None connection has
    neither. The connections stay open."""
    got = [bytearray() for _ in connections]
    failures = [None] * len(connections)
    with selectors.DefaultSelector() as ready:
        for index, connection in enumerate(connections):
            if connection is not None:
                ready.register(connection, selectors.EVENT_READ, index)
        while ready.get_map():
            left = deadline - time.monotonic()
            if left <= 0:
                break
            for key, _ in ready.select(left):
                index = key.data
                try:
                    chunk = key.fileobj.recv(65536)
                except OSError:
                    chunk = b""
                got[index] += chunk
                if len(got[index]) > REPLY_LIMIT:
                    failures[index] = LONG
                if not chunk or failures[index]:
                    ready.unregister(key.fileobj)
        for key in ready.get_map().values():
            failures[key.data] = SLOW
    for index, reply in enumerate(got):
        if connections[index] is not None and failures[index] is None:
            failures[index] = framing(bytes(reply))
    return [(bytes(reply), failure) for reply, failure in zip(got, failures)]


def exchange(port, request, seconds, read=True, pause=0.0):
    """Sends one request and reads to the end of the reply under one deadline.
    Returns (reply, failure). A host may refuse and close before it has taken
    the whole request; its reply is still read. A reset after the request ends
    the reply. With read false the client leaves after the request. pause is
    the time a slow reader waits before its first read, within seconds."""
    deadline = time.monotonic() + seconds
    reply = bytearray()
    connection, failure = dispatch(port, request, seconds)
    if connection is None:
        return b"", failure
    with connection:
        if not read:
            return b"", None
        time.sleep(pause)
        try:
            while True:
                left = deadline - time.monotonic()
                if left <= 0:
                    return bytes(reply), SLOW
                connection.settimeout(left)
                chunk = connection.recv(65536)
                if not chunk:
                    break
                reply += chunk
                if len(reply) > REPLY_LIMIT:
                    return bytes(reply), LONG
        except TimeoutError:
            return bytes(reply), SLOW
        except OSError:
            pass
    return bytes(reply), framing(bytes(reply))


def request_bytes(port, body, token=None, host=None, extra=(), path="/graphql"):
    """One POST in the framing the hosts read. Without a token there is no
    Authorization header. extra headers come before it."""
    raw = body.encode() if isinstance(body, str) else body
    lines = [f"POST {path} HTTP/1.1", f"Host: {host or '127.0.0.1:%d' % port}", "Content-Type: application/json",
             f"Content-Length: {len(raw)}", *extra]
    if token is not None:
        lines.append(f"Authorization: Bearer {token}")
    return "\r\n".join(lines).encode() + b"\r\n\r\n" + raw


def parse(reply):
    """(HTTP status or None, body text) of a raw reply."""
    head, _, body = (reply or b"").partition(b"\r\n\r\n")
    status = re.match(rb"HTTP/1\.[01] (\d{3}) ", head)
    return (int(status.group(1)) if status else None), body.decode("utf-8", "replace")


def holds(secrets, *written):
    """Whether any of the raw byte strings that a child wrote has a secret."""
    return any((secret.encode() if isinstance(secret, str) else secret) in data
               for secret in secrets for data in written)


def bearers(request):
    """Every nonempty bearer that the head of a raw request carries."""
    head = request.partition(b"\r\n\r\n")[0]
    return set(re.findall(rb"(?im)^Authorization:[ \t]*Bearer[ \t]+([^\r\n]*[^ \t\r\n])[ \t]*\r?$", head))


class Host:
    def __init__(self, argv, env, cwd, seconds=None, popen=subprocess.Popen, token=None, refusable=False):
        """With refusable, a child that ends without a byte of output is left to
        finish(), which then tells its own exit status."""
        seconds = ANNOUNCE_SECONDS if seconds is None else seconds
        self.token = token or hashlib.sha256(os.urandom(32)).hexdigest()
        self.proc = popen(argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                          env=env, cwd=cwd)
        self.collected = False
        self.echoed = False
        self.ended = None
        # Owned before anything is fed to it.
        HOSTS.append(self)
        try:
            announced = owned.announce(self.proc, self.token.encode() + b"\n", refusable=refusable, seconds=seconds)
        except BaseException as error:
            # The notes of the failure quote the child, which was reaped.
            self.collected = True
            left = getattr(error, "left", None)
            if left is not None and holds([self.token], left.out, left.err):
                owned.withhold(self.proc)
                raise RuntimeError(ECHOED) from None
            raise
        self.line, self.port, self.failure, self.left = announced
        if self.failure is not None:
            self.collected = True
            self.ended = self.left
            # The failure quotes the start of the line, perhaps only a part of
            # the bearer, so all of it goes.
            self._screen()
            if self.echoed:
                self.line, self.failure, self.left = "", ECHOED, None

    def _screen(self, secrets=(), replies=()):
        """Withholds what the reaped child left, here and in what owned keeps of
        it, if it or one of replies has a bearer."""
        ended = self.ended
        if ended is None or not holds({self.token, *secrets}, *replies, self.line.encode() + ended.out, ended.err):
            return
        self.echoed = True
        self.ended = ended._replace(out=b"", err=b"")
        owned.withhold(self.proc)

    def __enter__(self):
        return self

    def __exit__(self, *_):
        self.close()

    def close(self):
        """Ends and reaps a host that was not collected. Safe to repeat."""
        if not self.collected:
            self.collected = True
            [self.ended] = owned.reap([self.proc], grace=0.0)
            self._screen()

    def _drive(self, talk, seconds, drain, secrets):
        """Runs talk(port), which returns (the replies it read, failure), while
        both pipes of the child are drained, then reaps the child. Returns what
        talk did; with an echoed bearer the failure is ECHOED."""
        if self.echoed:
            return (), ECHOED
        if self.port is None:
            return (), f"no announced URL: {self.failure}"
        if self.collected:
            return (), "the host was already collected"

        def go():
            try:
                return talk(self.port)
            except BaseException:
                # The drain must not wait out its deadline for a lost client.
                self.proc.kill()
                raise

        self.collected = True
        try:
            (replies, failure), ended = owned.race_threads(
                [go, lambda: owned.settle(self.proc, drain)], limit=seconds + drain + 30,
                unblock=[self.proc.kill])
        except BaseException:
            [self.ended] = owned.reap([self.proc], grace=0.0)
            self._screen(secrets)
            raise
        self.ended = ended
        if failure is None and ended.timed_out:
            failure = "the one-shot host never exited"
        if failure is None and ended.errors:
            failure = f"cleanup failed: {ended.errors}"
        # Judged on the bytes, before any of them becomes printable text.
        self._screen(secrets, replies)
        return replies, ECHOED if self.echoed else failure

    def _exchange(self, raw, seconds, read, drain, kill_on_failure, secrets, pause=0.0):
        """The one exchange of this host. Returns (reply, failure)."""
        def talk(port):
            reply, failure = exchange(port, raw, seconds, read, *((pause,) if pause else ()))
            if failure is not None and (kill_on_failure or failure.startswith("no connection")):
                # Ends the drain, which would otherwise wait for the child.
                self.proc.kill()
            return (reply,), failure

        replies, failure = self._drive(talk, seconds, drain, secrets)
        return (replies[0] if replies else b""), failure

    def request(self, raw, seconds=70.0, read=True, pause=0.0):
        """One request of the caller's own bytes. Returns (reply, failure). An
        echoed bearer, the launch bearer or one that the request carries,
        withholds the reply and the output."""
        reply, failure = self._exchange(raw, seconds, read, seconds + 30, False, bearers(raw), pause)
        return (b"" if self.echoed else reply), failure

    def converse(self, talk, seconds=70.0, secrets=()):
        """For a client that needs more than one request and reply: talk(port)
        returns the replies it read, while the pipes are drained. Returns
        (replies, failure); an echoed bearer withholds the replies."""
        replies, failure = self._drive(lambda port: (talk(port), None), seconds, seconds + 30, secrets)
        return (() if self.echoed else replies), failure

    def each(self, raws, seconds=20.0):
        """Sends every request on its own connection, also after a refused one.
        Returns (the (reply, failure) of each connection that was tried,
        failure of the host)."""
        made = []

        def talk(port):
            for raw in raws:
                made.append(exchange(port, raw, seconds))
            return [reply for reply, _ in made]

        secrets = set().union(*map(bearers, raws))
        _, failure = self.converse(talk, seconds * len(raws), secrets)
        return ([] if self.echoed else made), failure

    def round_trip(self, body, bearer=None, auth=True, seconds=15.0):
        """One request to /graphql with the launch bearer, or bearer, and the
        end of the child. Returns a Trip; a result counts only if failure is
        None and the caller accepts status and code."""
        if self.port is None:
            code, out, err = self.finish(seconds)
            return Trip(None, "", "", f"no announced URL: {self.failure}", code, out, err)
        raw = request_bytes(self.port, body, (bearer or self.token) if auth else None)
        reply, failure = Host.request(self, raw, seconds)
        status, text = parse(reply)
        code, out, err = self.finish()
        return Trip(status, text, reply.decode("utf-8", "replace"), failure, code, out, err)

    def finish(self, seconds=30.0):
        """Reaps the child once. Returns (exit status, or None for a child that
        did not end in time, stdout after the announcement, stderr)."""
        if not self.collected:
            self.collected = True
            self.ended = owned.settle(self.proc, seconds)
            self._screen()
        ended = self.ended
        code = None if ended.timed_out else ended.code
        return code, ended.out.decode("utf-8", "replace"), ended.err.decode("utf-8", "replace")

    def send(self, body, token=None, host=None, seconds=70.0, auth=True):
        """One request to /graphql. Reaps the child on every path."""
        if self.echoed:
            return Answer(None, "", "", ECHOED, True)
        if self.port is None:
            left = (self.left.out + self.left.err).decode("utf-8", "replace") if self.left else ""
            return Answer(None, "", self.line + left, f"no announced URL: {self.failure}", False)
        request = request_bytes(self.port, body, (token or self.token) if auth else None, host)
        reply, failure = self._exchange(request, seconds, True, seconds, True, [token or self.token])
        code, payload = parse(reply)
        if self.echoed:
            return Answer(code, "", "", ECHOED, True)
        output = self.line + (self.ended.out + self.ended.err).decode("utf-8", "replace")
        return Answer(code, payload, output, failure, False)


def race(hosts, body, seconds=15.0, thread_factory=threading.Thread):
    """round_trip() of one body to every host at once: every request is sent
    before any reply is waited for. Two workers in all, one that drains the
    pipes of every child and one that owns every connection. Returns a Trip per
    host and leaves every child collected. An error or a failed start of a
    worker is raised after both ended; the hosts are then the caller's to
    close."""
    raws = [None if host.port is None else request_bytes(host.port, body, host.token) for host in hosts]
    procs = [host.proc for host in hosts]

    def kill_all():
        for proc in procs:
            proc.kill()

    def send():
        connections = [None] * len(hosts)
        refused = [None] * len(hosts)
        try:
            for index, host in enumerate(hosts):
                if raws[index] is None:
                    refused[index] = f"no announced URL: {host.failure}"
                else:
                    connections[index], refused[index] = dispatch(host.port, raws[index], seconds)
            read = gather(connections, time.monotonic() + seconds)
            made = [(reply, refused[index] or failure) for index, (reply, failure) in enumerate(read)]
            for proc, (_, failure) in zip(procs, made):
                # Ends the drain, which would otherwise wait for this child.
                # A wrongly framed reply was read to its end: the child may exit.
                if failure not in (None, CUT, SURPLUS, UNFRAMED):
                    proc.kill()
            return made
        except BaseException:
            kill_all()
            raise
        finally:
            for connection in connections:
                if connection is not None:
                    connection.close()

    def drain():
        try:
            return owned.settle_all(procs, seconds + 30)
        except BaseException:
            kill_all()
            raise

    made, ended = owned.race_threads([send, drain], limit=seconds * 2 + 90,
                                     unblock=[proc.kill for proc in procs], thread_factory=thread_factory)
    trips = []
    for host, raw, (reply, failure), left in zip(hosts, raws, made, ended):
        if not host.collected:
            host.collected = True
            host.ended = left
            host._screen(bearers(raw), [reply])
        code, out, err = host.finish()
        if failure is None and host.ended.timed_out:
            failure = "the one-shot host never exited"
        if failure is None and host.ended.errors:
            failure = f"cleanup failed: {host.ended.errors}"
        if host.echoed:
            reply, failure = b"", ECHOED
        status, text = parse(reply)
        trips.append(Trip(status, text, reply.decode("utf-8", "replace"), failure, code, out, err))
    return trips


def misuse(argv, env, cwd, seconds=10.0, popen=subprocess.Popen):
    """Runs a command that must refuse its operands without reading stdin, which
    stays open and unwritten. Returns (exit status or None for a command that did
    not end in time, stdout, stderr)."""
    process = popen(argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env, cwd=cwd)
    stdin, process.stdin = process.stdin, None
    try:
        ended = owned.settle(process, seconds)
    finally:
        stdin.close()
    return None if ended.timed_out else ended.code, ended.out, ended.err
