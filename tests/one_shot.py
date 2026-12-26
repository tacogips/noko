"""One-shot GraphQL hosts of the acceptance checks.

Each child is owned from its launch: the announcement has a deadline, both of
its pipes are drained while the request is exchanged, every wait has a bound and
it is reaped once. A child that was launched and never sent to is reaped when
the harness ends. A child that writes a bearer it was given is reported as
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
        if not host.collected:
            host.collected = True
            owned.reap([host.proc], grace=0.0)


atexit.register(close_all)


def exchange(port, request, seconds):
    """Sends one request and reads to the end of the reply under one deadline.
    Returns (reply, failure). A reset after the request ends the reply."""
    deadline = time.monotonic() + seconds
    reply = bytearray()
    try:
        connection = socket.create_connection(("127.0.0.1", port), timeout=seconds)
    except OSError as error:
        return b"", f"no connection: {error!r}"
    with connection:
        try:
            connection.sendall(request)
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
    return bytes(reply), None


def holds(secrets, *written):
    """Whether any of the raw byte strings that a child wrote has a secret."""
    return any(secret.encode() in data for secret in secrets for data in written)


class Host:
    def __init__(self, argv, env, cwd, seconds=20.0, popen=subprocess.Popen):
        self.token = hashlib.sha256(os.urandom(32)).hexdigest()
        self.proc = popen(argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                          env=env, cwd=cwd)
        self.collected = False
        self.echoed = False
        HOSTS.append(self)
        try:
            announced = owned.announce(self.proc, self.token.encode() + b"\n", seconds=seconds)
        except Exception as error:
            # The notes of the failure quote the child, which was reaped.
            self.collected = True
            left = getattr(error, "left", None)
            if left is not None and holds([self.token], left.out, left.err):
                raise RuntimeError(ECHOED) from None
            raise
        self.line, self.port, self.failure, self.left = announced
        if self.port is None:
            self.collected = True
            # The failure quotes the start of the line, perhaps only a part of
            # the bearer, so all of it goes.
            if holds([self.token], self.line.encode() + self.left.out, self.left.err):
                self.echoed, self.line, self.failure, self.left = True, "", ECHOED, None

    def send(self, body, token=None, host=None, seconds=70.0):
        """One request to /graphql. Reaps the child on every path."""
        if self.echoed:
            return Answer(None, "", "", ECHOED, True)
        if self.port is None:
            output = self.line + (self.left.out + self.left.err).decode("utf-8", "replace")
            return Answer(None, "", output, f"no announced URL: {self.failure}", False)
        raw = body.encode()
        head = ["POST /graphql HTTP/1.1", f"Host: {host or '127.0.0.1:%d' % self.port}",
                "Content-Type: application/json", f"Content-Length: {len(raw)}",
                f"Authorization: Bearer {token or self.token}"]
        request = "\r\n".join(head).encode() + b"\r\n\r\n" + raw

        def talk():
            reply, failure = exchange(self.port, request, seconds)
            if failure is not None:
                # Ends the drain, which would otherwise wait for the child.
                self.proc.kill()
            return reply, failure

        self.collected = True
        try:
            (reply, failure), ended = owned.race_threads(
                [talk, lambda: owned.settle(self.proc, seconds)], limit=2 * seconds + 30, unblock=[self.proc.kill])
        except BaseException:
            owned.reap([self.proc], grace=0.0)
            raise
        if failure is None and ended.timed_out:
            failure = "the one-shot host never exited"
        if failure is None and ended.errors:
            failure = f"cleanup failed: {ended.errors}"
        head, _, payload = reply.partition(b"\r\n\r\n")
        status = re.match(rb"HTTP/1\.[01] (\d{3}) ", head)
        code = int(status.group(1)) if status else None
        # Judged on the bytes, before any of them becomes printable text.
        if holds({self.token, token or self.token}, reply, self.line.encode() + ended.out, ended.err):
            return Answer(code, "", "", ECHOED, True)
        output = self.line + (ended.out + ended.err).decode("utf-8", "replace")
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
