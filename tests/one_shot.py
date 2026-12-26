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
import socket
import subprocess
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
Answer = collections.namedtuple("Answer", "status text output failure echoed")
ECHOED = "the child echoed a bearer, its output is withheld"
HOSTS = []


def close_all():
    """Reaps every host that was launched and not collected."""
    for host in HOSTS:
        host.close()


atexit.register(close_all)


def cut(reply):
    """Whether a reply that was started is shorter than it says."""
    if not reply:
        return False
    head, found, body = reply.partition(b"\r\n\r\n")
    if not found:
        return True
    length = re.search(rb"(?i)\r\nContent-Length:[ \t]*([0-9]{1,9})[ \t]*(?=\r\n|$)", head)
    return length is not None and len(body) < int(length.group(1))


def exchange(port, request, seconds, read=True):
    """Sends one request and reads to the end of the reply under one deadline.
    Returns (reply, failure). A host may refuse and close before it has taken
    the whole request; its reply is still read. A reset after the request ends
    the reply. With read false the client leaves after the request."""
    deadline = time.monotonic() + seconds
    reply = bytearray()
    try:
        connection = socket.create_connection(("127.0.0.1", port), timeout=seconds)
    except OSError as error:
        return b"", f"no connection: {error!r}"
    with connection:
        try:
            connection.sendall(request)
        except TimeoutError:
            return b"", "the request was not taken in time"
        except OSError:
            pass
        if not read:
            return b"", None
        try:
            while True:
                left = deadline - time.monotonic()
                if left <= 0:
                    return bytes(reply), "the reply did not end in time"
                connection.settimeout(left)
                chunk = connection.recv(65536)
                if not chunk:
                    break
                reply += chunk
                if len(reply) > REPLY_LIMIT:
                    return bytes(reply), "the reply is too long"
        except TimeoutError:
            return bytes(reply), "the reply did not end in time"
        except OSError:
            pass
    return bytes(reply), "the reply was cut" if cut(bytes(reply)) else None


def holds(secrets, *written):
    """Whether any of the raw byte strings that a child wrote has a secret."""
    return any((secret.encode() if isinstance(secret, str) else secret) in data
               for secret in secrets for data in written)


def bearers(request):
    """Every nonempty bearer that the head of a raw request carries."""
    head = request.partition(b"\r\n\r\n")[0]
    return set(re.findall(rb"(?im)^Authorization:[ \t]*Bearer[ \t]+([^\r\n]*[^ \t\r\n])[ \t]*\r?$", head))


class Host:
    def __init__(self, argv, env, cwd, seconds=None, popen=subprocess.Popen, token=None):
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
            announced = owned.announce(self.proc, self.token.encode() + b"\n", seconds=seconds)
        except BaseException as error:
            # The notes of the failure quote the child, which was reaped.
            self.collected = True
            left = getattr(error, "left", None)
            if left is not None and holds([self.token], left.out, left.err):
                raise RuntimeError(ECHOED) from None
            raise
        self.line, self.port, self.failure, self.left = announced
        if self.port is None:
            self.collected = True
            self.ended = self.left
            # The failure quotes the start of the line, perhaps only a part of
            # the bearer, so all of it goes.
            if holds([self.token], self.line.encode() + self.left.out, self.left.err):
                self.echoed, self.line, self.failure, self.left = True, "", ECHOED, None
                self.ended = self.ended._replace(out=b"", err=b"")

    def close(self):
        """Ends and reaps a host that was not collected. Safe to repeat."""
        if not self.collected:
            self.collected = True
            [self.ended] = owned.reap([self.proc], grace=0.0)

    def _exchange(self, raw, seconds, read, drain, kill_on_failure, secrets):
        """The one exchange of this host: the request and the drain of both
        pipes run together, and the child is reaped. Returns (reply, failure)."""
        if self.echoed:
            return b"", ECHOED
        if self.port is None:
            return b"", f"no announced URL: {self.failure}"
        if self.collected:
            return b"", "the host was already collected"

        def talk():
            try:
                reply, failure = exchange(self.port, raw, seconds, read)
            except BaseException:
                # The drain must not wait out its deadline for a lost client.
                self.proc.kill()
                raise
            if failure is not None and (kill_on_failure or failure.startswith("no connection")):
                # Ends the drain, which would otherwise wait for the child.
                self.proc.kill()
            return reply, failure

        self.collected = True
        try:
            (reply, failure), ended = owned.race_threads(
                [talk, lambda: owned.settle(self.proc, drain)], limit=seconds + drain + 30,
                unblock=[self.proc.kill])
        except BaseException:
            [self.ended] = owned.reap([self.proc], grace=0.0)
            raise
        self.ended = ended
        if failure is None and ended.timed_out:
            failure = "the one-shot host never exited"
        if failure is None and ended.errors:
            failure = f"cleanup failed: {ended.errors}"
        # Judged on the bytes, before any of them becomes printable text.
        if holds({self.token, *secrets}, reply, self.line.encode() + ended.out, ended.err):
            self.echoed = True
            self.ended = ended._replace(out=b"", err=b"")
            return reply, ECHOED
        return reply, failure

    def request(self, raw, seconds=70.0, read=True):
        """One request of the caller's own bytes. Returns (reply, failure). An
        echoed bearer, the launch bearer or one that the request carries,
        withholds the reply and the output."""
        reply, failure = self._exchange(raw, seconds, read, seconds + 30, False, bearers(raw))
        return (b"" if self.echoed else reply), failure

    def finish(self, seconds=30.0):
        """Reaps the child once. Returns (exit status, or None for a child that
        did not end in time, stdout after the announcement, stderr)."""
        if not self.collected:
            self.collected = True
            self.ended = owned.settle(self.proc, seconds)
            if holds([self.token], self.line.encode() + self.ended.out, self.ended.err):
                self.echoed = True
                self.ended = self.ended._replace(out=b"", err=b"")
        ended = self.ended
        code = None if ended.timed_out else ended.code
        return code, ended.out.decode("utf-8", "replace"), ended.err.decode("utf-8", "replace")

    def send(self, body, token=None, host=None, seconds=70.0, auth=True):
        """One request to /graphql. Reaps the child on every path."""
        if self.echoed:
            return Answer(None, "", "", ECHOED, True)
        if self.port is None:
            output = self.line + (self.left.out + self.left.err).decode("utf-8", "replace")
            return Answer(None, "", output, f"no announced URL: {self.failure}", False)
        raw = body.encode()
        head = ["POST /graphql HTTP/1.1", f"Host: {host or '127.0.0.1:%d' % self.port}",
                "Content-Type: application/json", f"Content-Length: {len(raw)}"]
        if auth:
            head.append(f"Authorization: Bearer {token or self.token}")
        request = "\r\n".join(head).encode() + b"\r\n\r\n" + raw
        reply, failure = self._exchange(request, seconds, True, seconds, True, [token or self.token])
        head, _, payload = reply.partition(b"\r\n\r\n")
        status = re.match(rb"HTTP/1\.[01] (\d{3}) ", head)
        code = int(status.group(1)) if status else None
        if self.echoed:
            return Answer(code, "", "", ECHOED, True)
        output = self.line + (self.ended.out + self.ended.err).decode("utf-8", "replace")
        return Answer(code, payload.decode("utf-8", "replace"), output, failure, False)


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
