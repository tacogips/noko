"""Scripted peers and children for the controls of the editor and draft
journeys. Importing this module starts nothing.
"""
from harness_controls import Child, Peer
from owner import announced_port

# The one line `owned_server.check_release` prints when it passes.
RELEASE_DIAGNOSTIC = "cleanup of control also failed: OSError: drain\n"


def budgeted(seconds):
    """A process operation of a gate is given at least 1800 s."""
    return seconds is not None and seconds >= 1800


class Socket(Peer):
    """A `Peer` used as a context manager. It keeps what each read asked for and
    holds back what a read could not take."""

    def __init__(self, chunk=None, chunks=()):
        super().__init__(chunk=chunk, chunks=chunks)
        self.asked, self.given, self.half_closed = [], 0, False

    def __enter__(self):
        return self

    def __exit__(self, *_error):
        self.close()

    def shutdown(self, _how):
        self.half_closed = True

    def recv(self, size):
        self.asked.append(size)
        if self.chunk is not None:
            taken = self.chunk[:size]
        elif self.chunks:
            head = self.chunks.pop(0)
            if len(head) > size:
                self.chunks.insert(0, head[size:])
            taken = head[:size]
        else:
            taken = b""
        self.given += len(taken)
        return taken


def announcer(chunks, limits):
    """An `announce` over scripted reads of a server's stdout, which keeps the
    limit it was given. None is a server that writes nothing more."""
    pending = list(chunks)

    def ready(read, _write, _error, _left):
        return (read if pending and pending[0] is not None else [], [], [])

    def read(_fd, size):
        chunk = pending.pop(0)
        if len(chunk) > size:
            pending.insert(0, chunk[size:])
        return chunk[:size]

    def announce(fd, seconds):
        limits.append(seconds)
        return announced_port(fd, seconds=seconds, ready=ready, read=read)

    return announce


class Waited(Child):
    """A server child without stdin that keeps the limit of each drain."""

    def __init__(self):
        super().__init__(b"", piped=False)
        self.limits = []

    def communicate(self, timeout=None):
        self.limits.append(timeout)
        return super().communicate(timeout)


# A reply value that no failure may repeat.
SENTINEL = "SENTINEL-reply-value-7f3c"


def silent(error, message):
    """The intended failure, word for word, without the sentinel."""
    return isinstance(error, AssertionError) and str(error) == message and SENTINEL not in str(error)


# A URL split inside its port, and the announcements that no client may follow.
SPLIT_LINE = [b"http://127.0.0.1:4", b"100\n"]
REFUSED_LINES = {
    "a stalled prefix": [b"http://127.0.0.1:41", None],
    "an early end": [b"http://127.0.0.1:41", b""],
    "bytes after the line": [b"http://127.0.0.1:80\nx"],
    "port zero": [b"http://127.0.0.1:0\n"],
    "port 65536": [b"http://127.0.0.1:65536\n"],
}
# A later field contradicts an earlier one, plainly, nested and escaped.
REPEATED_FIELDS = (b'{"state":"failed","state":"ready"}',
                   b'{"draft":{"revision":"r1","revision":"r2"}}',
                   b'{"error":"conflict","\\u0065rror":"gone"}')
CLEAN_DOCUMENT = b'{"state":"ready","draft":{"revision":"r1"},"error":"conflict"}'
CLEAN_VALUE = {"state": "ready", "draft": {"revision": "r1"}, "error": "conflict"}
