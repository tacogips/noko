"""Private, bounded process drivers for the existing return-pipe endpoints."""

from contextlib import ExitStack, closing, contextmanager
import errno
import fcntl
from hashlib import sha256
import json
import os
from pathlib import Path
import re
import select
import signal
import stat
import struct
from subprocess import DEVNULL, PIPE, Popen
import sys
import time
from types import SimpleNamespace
from unittest.mock import patch

_HERE = Path(__file__).resolve()
if __name__ == "__main__":
    # The second path is the existing codec's launcher dependency. The
    # endpoint still imports its codec lazily, as in a normal caller.
    sys.path[:0] = [str(_HERE.parent), str(_HERE.parents[3] / "odin/cmd/noko-desktop-delivery")]

import delivery_pipe


_PIPE, _READ, _WRITE, _CLOSE = os.pipe, os.read, os.write, os.close
_FCNTL = fcntl.fcntl
_CONTROL_CAP = 65536
_WATCHDOG = 45
_TEARDOWN = 3
_SLOTS = {1: 61, 2: 60}
_CAPS = {1: 4808, 2: 5869}
_TOKENS = {"R": 1, "W": 2, "T": 3, "C": 4, "A": 5, "B": 6, "control": 0,
           "sentinel": 7, "stray": 8}
_NONE = "none"
_HEX = re.compile("[0-9a-f]{64}")
_FD_CLAIMS = {
    "life": ("owned", "released", "close-uncertain"),
    "number": ("original", "free"),
    "nonblocking": (_NONE, "yes"), "cloexec": (_NONE, "yes"),
    "attempted": ("yes",), "closePhase": ("settled", "uncertain"),
}
_CHILD_CLAIMS = {
    "adopted": ("yes",), "writerOrigin": ("A",), "sendCount": ("1",),
    "fullWrite": ("yes",), "stream": ("one", "maximum"), "streamSource": ("A",),
}
_EDGE_CLAIMS = {
    "setup": ("free", "occupied", "error"), "spawnCount": ("1",), "spawnPass": ("sole",),
    "transferDebt": (_NONE,), "childState": ("exited", "reaped"),
    "kernelStatus": ("zero", "signal", "nonzero"), "reapCount": ("1",), "waited": ("A",),
    "status": ("zero", "signal", "nonzero"), "receiveCount": ("0", "1"),
    "receiveObject": (_NONE, "A"), "ioObserved": (_NONE, "yes"), "eof": ("yes",),
    "readShape": ("one", "maximum"), "readProgress": ("partial", "complete"),
    "receiveSource": ("A",), "frameGate": ("real",), "streamAccepted": ("yes",),
    "decoded": ("yes",), "decodedSource": ("A",), "readerReleased": ("yes",),
    "pending": ("A",), **_CHILD_CLAIMS,
}


class FixtureError(RuntimeError):
    """An observed endpoint, control barrier or fixture audit failed."""


class _Stop(Exception):
    pass


def _atom(value):
    return (type(value) is str and bool(value)
            and not any(0xD800 <= ord(c) <= 0xDFFF for c in value))


def _digest(value):
    return type(value) is str and _HEX.fullmatch(value) is not None


def validate_events(rows, *, emitter=None):
    if type(rows) is not list or len(rows) > 256:
        raise FixtureError("Invalid fixture event batch.")
    for row in rows:
        if type(row) is not list or len(row) != 9:
            raise FixtureError("Invalid fixture event record.")
        owner, token, op, handle, fd, requested, returned, error, digest = row
        child_emission = (handle == "C" or (handle == "A" and op == "fixture.child.exitAck")
                          or (handle == "control" and op in ("endpoint.deadlineNs", "endpoint.cancelled")))
        if (type(owner) is not str or owner not in ("parent", "child")
                or (emitter is not None and owner != emitter)
                or not _atom(op) or type(handle) is not str or handle not in _TOKENS
                or type(token) is not int or token != _TOKENS[handle]
                or (owner == "parent" and (handle == "C" or op == "fixture.child.exitAck"))
                or (owner == "child" and not child_emission)
                or (fd is not None and (type(fd) is not int or fd < 0))
                or any(n is not None and type(n) is not int for n in (requested, returned))
                or (error is not None and not _atom(error))
                or (digest is not None and not _digest(digest))):
            raise FixtureError("Invalid fixture event fields or emitter.")


def validate_claims(rows, *, emitter=None):
    if type(rows) is not list or len(rows) > 197:
        raise FixtureError("Invalid fixture claim batch.")
    previous = ()
    for row in rows:
        if type(row) is not list or len(row) != 3 or any(type(v) is not str for v in row):
            raise FixtureError("Invalid fixture claim record.")
        handle, field, value = row
        tag = handle, field
        if handle == _NONE:
            domain = (_CHILD_CLAIMS if emitter == "child" else _EDGE_CLAIMS).get(field, ())
        elif handle in (("C",) if emitter == "child" else ("R", "W", "T", "C")):
            domain = _FD_CLAIMS.get(field, ())
        else:
            domain = ()
        if tag <= previous or value not in domain:
            raise FixtureError("Unsorted, duplicate or out-of-domain fixture claim.")
        previous = tag


def _cut(reply, expected, *, emitter=None, proof=None):
    if type(reply) is not list or len(reply) != 6 or reply[0] != "cut":
        raise FixtureError("Invalid fixture cut reply.")
    _, step, result, claims, events, observed_proof = reply
    if ((step is not None and type(step) is not str)
            or (result is not None and type(result) is not str)
            or (step, result) not in expected or observed_proof != proof
            or (observed_proof is not None and not _digest(observed_proof))):
        raise FixtureError("Unexpected fixture barrier, result or inheritance proof.")
    validate_claims(claims, emitter=emitter)
    validate_events(events, emitter=emitter)
    return step, result, claims, events


def _cleanup_claims(claims, events):
    closed = {}
    for index, row in enumerate(events):
        owner, token, op, handle, fd, _, _, _, _ = row
        if op != "teardown.close.attempt":
            continue
        roles = ("sample.identity", "sample.F_GETFL", "sample.F_GETFD", op,
                 "teardown.close", "sample.afterClose")
        samples = events[index - 3:index + 3] if index >= 3 else []
        if (handle not in ("R", "W", "T", "C") or handle in closed or fd is None
                or tuple(sample[2] for sample in samples) != roles
                or any((sample[0], sample[1], sample[3], sample[4]) != (owner, token, handle, fd)
                       for sample in samples)
                or samples[0][8] is None or samples[1][6] is None or samples[2][6] is None
                or samples[4][6:] != [0, None, None]
                or samples[5][6:] != [None, "EBADF", None]):
            raise FixtureError("Final close claims lack checked cleanup samples.")
        closed[handle] = dict(life="released", number="free", nonblocking=_NONE, cloexec=_NONE,
                              attempted="yes", closePhase="settled")
    if (sum(row[2] in ("teardown.close", "sample.afterClose") for row in events) != 2 * len(closed)
            or {(h, field): value for h, field, value in claims}
            != {(h, field): value for h, fields in closed.items() for field, value in fields.items()}):
        raise FixtureError("Final fixture claims disagree with checked cleanup.")


def _after(command):
    op, cause, _, progress = command
    if op == "setupProbe":
        return (("allocate", "absent"),) if cause == _NONE else ((None, "refused"),)
    if op == "adopt":
        return (("exit", "refused"),) if cause == "missingCloexec" else (("send", "ok"),)
    if op == "send":
        if cause in ("shortWrite", "zeroWrite", "cancel", "expired"):
            return (("exit", "refused"),)
        return (("dropC", "ok"),) if cause == _NONE else (("exit", "ok"),)
    if op == "read":
        if cause in ("wrongObject", "live"):
            return ((None, "refused"),)
        if cause != _NONE:
            return (("duplicate", "refused"),)
        return (("read" if progress == "partial" else "eof", "ok"),)
    if op == "exit":
        return (("wait", "ok"), ("wait", None))
    return ({
        "allocate": ("configure", "ok"), "configure": ("lift", "ok"),
        "lift": ("dropW", "ok"), "dropW": ("spawn", "ok"),
        "spawn": ("dropT", None), "dropT": ("adopt", "ok"), "dropC": ("exit", "ok"),
        "wait": ("read", "ok"), "eof": ("decode", "ok"), "decode": ("dropR", "ok"),
        "dropR": ("duplicate", "ok"), "duplicate": (None, "refused"),
    }[op],)


def _collect(errors, action, *args, **kwargs):
    try:
        action(*args, **kwargs)
    except BaseException as error:
        errors.append(error)


def _failures(error):
    if error is None:
        return []
    if isinstance(error, BaseExceptionGroup):
        return [detail for item in error.exceptions for detail in _failures(item)]
    context = error.__context__
    return [*_failures(context), _error(error)] if not isinstance(context, _Stop) else [_error(error)]


def _failed_reply(reply, *, child=False):
    if type(reply) is not list or len(reply) != 6 or reply[0] != "failed":
        raise FixtureError("Invalid fixture failure reply.")
    _, primary, cleanup, _, _, rejected_count = reply
    if (any(type(items) is not list or not all(_atom(item) for item in items)
            for items in (primary, cleanup)) or not (primary or cleanup)
            or type(rejected_count) is not int or not 0 <= rejected_count <= 2
            or (child and rejected_count != 0)):
        raise FixtureError("Invalid fixture failure details.")
    return FixtureError(f"Endpoint fault ({primary}); cleanup fault ({cleanup}).")


def _io_deadline(deadline, fd, *, write=False):
    left = deadline - time.monotonic()
    if left <= 0:
        raise FixtureError("Fixture barrier expired.")
    readers, writers, _ = select.select([] if write else [fd], [fd] if write else [], [], left)
    if not readers and not writers:
        raise FixtureError("Fixture barrier expired.")


class Channel:
    """One sized JSON record in either direction per barrier."""

    def __init__(self, read, write, deadline):
        self.read = read
        self.write = write
        self.deadline = deadline
        self.received = bytearray()
        os.set_blocking(read, False)
        os.set_blocking(write, False)

    def _take(self, count):
        data = bytearray()
        while len(data) < count:
            _io_deadline(self.deadline, self.read)
            try:
                chunk = _READ(self.read, count - len(data))
            except (BlockingIOError, InterruptedError):
                continue
            if not chunk:
                raise FixtureError("Fixture closed its control stream.")
            data.extend(chunk)
            self.received.extend(chunk)
        return bytes(data)

    def receive_bytes(self):
        self.received.clear()
        size = int.from_bytes(self._take(4), "big")
        if not 0 < size <= _CONTROL_CAP:
            raise FixtureError("Invalid control record length.")
        self.received.clear()
        return self._take(size)

    def receive(self):
        return json.loads(self.receive_bytes())

    def send_bytes(self, data):
        if not 0 < len(data) <= _CONTROL_CAP:
            raise FixtureError("Control record exceeded its bound.")
        wire = memoryview(len(data).to_bytes(4, "big") + data)
        while wire:
            _io_deadline(self.deadline, self.write, write=True)
            try:
                written = _WRITE(self.write, wire[:512])
            except (BlockingIOError, InterruptedError):
                continue
            if written <= 0:
                raise FixtureError("Control write made no progress.")
            wire = wire[written:]

    def send(self, value):
        self.send_bytes(json.dumps(value, separators=(",", ":"), allow_nan=False).encode("ascii"))


def _checked_io():
    for fd in (0, 1):
        if not stat.S_ISFIFO(os.fstat(fd).st_mode):
            raise FixtureError("Fixture control stream is not a pipe.")
    if not stat.S_ISCHR(os.fstat(2).st_mode):
        raise FixtureError("Fixture stderr is not a null stream.")


def _spawn(mode, edge, deadline, passed=()):
    return Popen(
        [sys.executable, "-IB", str(_HERE), mode, str(edge), deadline.hex()],
        stdin=PIPE, stdout=PIPE, stderr=DEVNULL, close_fds=True, pass_fds=passed,
        env={}, cwd=_HERE.parent,
        # A process group gives the owner a bounded emergency cleanup target.
        process_group=0 if mode == "parent" else None,
    )


def _channel(child, deadline):
    return Channel(child.stdout.fileno(), child.stdin.fileno(), deadline)


def _identity(fd):
    info = os.fstat(fd)
    mode = _FCNTL(fd, fcntl.F_GETFL) & os.O_ACCMODE
    return sha256(repr((info.st_dev, info.st_ino, info.st_mode, mode)).encode("ascii")).hexdigest()


def _slot_flags(fd):
    try:
        return _FCNTL(fd, fcntl.F_GETFD)
    except OSError as error:
        if error.errno != errno.EBADF:
            raise
        return None


def _error(error):
    if type(error) is FixtureError:
        return str(error)
    if isinstance(error, OSError):
        return f"{type(error).__name__}:{error.errno}"
    return type(error).__name__


def frame_for(edge, shape):
    """Independently assemble synthetic wires without codec or reader helpers."""
    if shape not in ("one", "maximum"):
        raise FixtureError("Unknown private fixture vector.")

    def path(letter):
        part = letter * 255
        return b"/" + b"/".join((part, part, part, letter * 254))

    workspace, tool, command, script = (
        tuple(path(bytes((letter,))) for letter in b"wtcs")
        if shape == "maximum" else (b"/w", b"/t/\xff", b"/c", b"/s")
    )

    def packed_path(value):
        return struct.pack(">H", len(value)) + value

    def image(value, inode, pin):
        words = (19, inode, 0o100700, os.geteuid(), 20, 1, 23, -1, 217, 0)
        return packed_path(value) + b"".join(word.to_bytes(16, "big", signed=True)
                                             for word in words) + pin * 32

    source_tool = bytes.fromhex("00" * 15 + "65" + "00" * 15 + "66")
    parent = (2**31 - 1) if shape == "maximum" else 900
    body = (
        packed_path(workspace) + bytes.fromhex("00" * 15 + "64") + source_tool
        + packed_path(tool) + b"M" * 32 + image(command, 305, b"c") + image(script, 306, b"d")
        + struct.pack(">II", parent, parent) + b"".join(bytes((i,)) * 32 for i in range(17, 21))
        + struct.pack(">I", 16777216 if shape == "maximum" else 151)
        + b"i" * 32 + b"a" * 32 + b"b" * 32
    )
    if edge == 2:
        body += source_tool + packed_path(tool) + struct.pack(">I", parent)
    return b"NKPR" + bytes((1, edge)) + struct.pack(">H", len(body)) + body


class Rig:
    def __init__(self, edge, channel, owner):
        self.edge = edge
        self.slot = _SLOTS[edge]
        self.cap = _CAPS[edge]
        self.channel = channel
        self.owner = owner
        self.events = []
        self.cells = {}
        self.handles = {}
        self.closing = False
        self.close_fault = None
        self.replacement = None
        self.parked = None

    def log(self, operation, handle="control", fd=None, requested=None, returned=None,
            error=None, digest=None):
        if len(self.events) >= 256:
            raise FixtureError("Fixture event bound exceeded.")
        self.events.append([self.owner, _TOKENS[handle], operation, handle, fd,
                            requested, returned, error, digest])

    def edge_cells(self, **values):
        for name, value in values.items():
            self.cells[(_NONE, name)] = value

    def fd_cells(self, handle, **values):
        for name, value in values.items():
            self.cells[(handle, name)] = value

    def stat_handle(self, handle, fd, *, acquire=False):
        if acquire:
            if handle in self.handles:
                raise FixtureError("Fixture handle was already acquired.")
            self.handles[handle] = fd, None
        identity = _identity(fd)
        if acquire:
            self.handles[handle] = fd, identity
        elif self.handles.get(handle) != (fd, identity):
            raise FixtureError("Fixture handle identity drifted.")
        file_flags = _FCNTL(fd, fcntl.F_GETFL)
        fd_flags = _FCNTL(fd, fcntl.F_GETFD)
        self.log("sample.identity", handle, fd, digest=identity)
        self.log("sample.F_GETFL", handle, fd, returned=file_flags)
        self.log("sample.F_GETFD", handle, fd, returned=fd_flags)
        self.fd_cells(handle, life="owned", number="original",
                      nonblocking="yes" if file_flags & os.O_NONBLOCK else _NONE,
                      cloexec="yes" if fd_flags & fcntl.FD_CLOEXEC else _NONE)
        return identity, file_flags, fd_flags

    def reply(self, next_op, result, *, proof=None):
        self.channel.send(["cut", next_op, result, self.claims(), self.events, proof])
        self.cells.clear()
        self.events.clear()

    def claims(self):
        return [[*tag, value] for tag, value in sorted(self.cells.items())]

    def request(self, expected=None):
        command = self.channel.receive()
        if command == ["close"]:
            self.closing = True
            raise _Stop()
        if (type(command) is not list or len(command) != 4
                or any(type(atom) is not str for atom in command)
                or (expected is not None and command[0] != expected)):
            raise FixtureError("Unexpected fixture barrier command.")
        return command

    def pause(self, next_op, result):
        self.reply(next_op, result)
        return self.request(next_op)

    def close_fd(self, handle, fd):
        if self.handles.get(handle, (None,))[0] != fd:
            raise FixtureError("Close on an unowned fixture handle.")
        self.stat_handle(handle, fd)
        phase = "teardown" if self.closing else "endpoint"
        self.log(phase + ".close.attempt", handle, fd)
        del self.handles[handle]
        try:
            _CLOSE(fd)
            if self.close_fault == handle:
                self.replacement = _FCNTL(self.sentinel[0], fcntl.F_DUPFD_CLOEXEC, fd)
                self.replaced_fd = fd
                self.log("fixture.reuse", "sentinel", self.replacement,
                         requested=fd, digest=_identity(self.replacement))
                raise OSError(errno.EINTR, "Injected checked-close failure.")
        except OSError as error:
            self.log(phase + ".close", handle, fd, error=_error(error))
            self.fd_cells(handle, life="close-uncertain", number="original", nonblocking=_NONE,
                          cloexec=_NONE, attempted="yes", closePhase="uncertain")
            raise
        self.log(phase + ".close", handle, fd, returned=0)
        flags = _slot_flags(fd)
        self.log("sample.afterClose", handle, fd, returned=flags,
                 error="EBADF" if flags is None else None)
        if flags is not None:
            raise FixtureError("Closed descriptor number is still occupied.")
        self.fd_cells(handle, life="released", number="free", nonblocking=_NONE,
                      cloexec=_NONE, attempted="yes", closePhase="settled")

    @contextmanager
    def intercept(self, *, file_ops=None, fd_ops=None, codec=None):
        # Replace only delivery_pipe's module bindings, inside this process.
        os_calls = {name: getattr(os, name) for name in
                    ("pipe", "read", "write", "close", "fstat", "set_blocking", "get_blocking",
                     "O_ACCMODE", "O_WRONLY", "O_NONBLOCK")}
        fd_calls = {name: getattr(fcntl, name) for name in
                    ("fcntl", "F_GETFD", "FD_CLOEXEC", "F_DUPFD_CLOEXEC", "F_GETFL", "F_SETFD")}
        os_calls.update(file_ops or {})
        fd_calls.update(fd_ops or {})
        with ExitStack() as stack:
            stack.enter_context(patch.object(delivery_pipe, "os", SimpleNamespace(**os_calls)))
            stack.enter_context(patch.object(delivery_pipe, "fcntl", SimpleNamespace(**fd_calls)))
            if codec is not None:
                # Prepare/adopt never need the codec.
                import delivery_return
                name = "decode_delivery" if self.edge == 1 else "decode_export"
                decode = getattr(delivery_return, name)
                stack.enter_context(patch.object(delivery_return, name, lambda data: codec(decode, data)))
            yield

    def options(self, cause):
        deadline = time.monotonic() + (-1 if cause == "expired" else 1)
        self.log("endpoint.deadlineNs", requested=int(deadline * 1_000_000_000))

        def cancelled():
            cancel = cause == "cancel"
            self.log("endpoint.cancelled", returned=int(cancel))
            return cancel

        return {"deadline": deadline, "cancelled": cancelled}

    def audit_handles(self):
        if self.handles:
            raise FixtureError("Fixture retained an owned descriptor after teardown.")

    def close_remaining(self, errors, roles):
        for role in roles:
            if role not in self.handles:
                continue
            fd, identity = self.handles[role]
            if identity is not None:
                _collect(errors, self.close_fd, role, fd)
            if role in self.handles:
                # The checked close could not begin. Never touch a number
                # whose sampled identity has changed.
                try:
                    if identity is not None and _identity(fd) != identity:
                        raise FixtureError("Unwound descriptor identity drifted.")
                    del self.handles[role]
                    _CLOSE(fd)
                except BaseException as error:
                    errors.append(error)


class Child(Rig):
    def __init__(self, edge, channel):
        super().__init__(edge, channel, "child")
        self.writer = None

    def run(self):
        identity, flags, fd_flags = self.stat_handle("C", self.slot, acquire=True)
        if (not stat.S_ISFIFO(os.fstat(self.slot).st_mode)
                or flags & os.O_ACCMODE != os.O_WRONLY or not flags & os.O_NONBLOCK or fd_flags):
            raise FixtureError("Inherited writer has unexpected identity flags.")
        self.reply("adopt", None, proof=identity)
        _, cause, _, _ = self.request("adopt")

        def sample(fd, command, *args):
            if fd != self.slot:
                raise FixtureError("Adopt touched an unrelated descriptor.")
            value = _FCNTL(fd, command, *args)
            self.log("endpoint.adopt.fcntl", "C", fd, requested=command, returned=value)
            if command == fcntl.F_SETFD:
                self.log("endpoint.adopt.setFlags", "C", fd, requested=args[0])
                if cause == "missingCloexec":
                    _FCNTL(fd, fcntl.F_SETFD, 0)
                    self.log("fixture.clearCloexec", "C", fd, returned=0)
            return value

        def adopted_stat(fd):
            if fd != self.slot:
                raise FixtureError("Adopt sampled an unrelated descriptor.")
            info = os.fstat(fd)
            self.log("endpoint.adopt.fstat", "C", fd, returned=info.st_mode)
            return info

        self.log("endpoint.adopt.enter", "C", self.slot)
        try:
            with self.intercept(file_ops={"close": lambda fd: self.close_fd("C", fd),
                                          "fstat": adopted_stat}, fd_ops={"fcntl": sample}):
                self.writer = delivery_pipe.adopt(self.edge)
        except RuntimeError as error:
            self.log("endpoint.adopt.exit", "C", self.slot, error=_error(error))
            if cause == "missingCloexec" and "C" not in self.handles:
                self.reply("exit", "refused")
                self.exit_barrier()
                return
            raise
        if self.writer is None or self.writer._fd != self.slot:
            raise FixtureError("Adopt failed to publish the inherited writer.")
        _, flags, fd_flags = self.stat_handle("C", self.slot)
        if not fd_flags & fcntl.FD_CLOEXEC or not flags & os.O_NONBLOCK:
            raise FixtureError("Adopt returned without required flags.")
        self.log("endpoint.adopt.exit", "C", self.slot, returned=0)
        self.edge_cells(adopted="yes", writerOrigin="A")
        _, cause, shape, _ = self.pause("send", "ok")
        self.send(cause, shape)
        self.exit_barrier()

    def exit_barrier(self):
        self.request("exit")
        self.log("fixture.child.exitAck", "A", returned=0)
        self.reply("exiting", None)

    def send(self, cause, shape):
        frame = frame_for(self.edge, shape)
        if cause in ("malformed", "otherKind"):
            # Private negative controls only. Introduce bytes at the I/O
            # boundary even though the real send codec accepted its input.
            corrupt = {
                "malformed": b"BAD!" + frame[4:],
                "otherKind": frame[:5] + bytes((3 - self.edge,)) + frame[6:],
            }[cause]
        else:
            corrupt = frame
        attempted = False

        def decode(call, data):
            self.log("endpoint.send.decode.enter", "C", requested=len(data),
                     digest=sha256(data).hexdigest())
            value = call(data)
            self.log("endpoint.send.decode.exit", "C", returned=0)
            return value

        def write(fd, data):
            nonlocal attempted
            if fd != self.slot or attempted or data != frame:
                raise FixtureError("Writer made an unexpected write.")
            attempted = True
            sampled = corrupt
            if cause == "shortWrite":
                sampled = data[:17]
            elif cause == "zeroWrite":
                sampled = data[:0]
            self.log("endpoint.write.enter", "C", fd, requested=len(data),
                     digest=sha256(data).hexdigest())
            if sampled != data:
                self.log("fixture.writeLimit", "C", fd, requested=len(sampled),
                         digest=sha256(sampled).hexdigest())
            try:
                written = _WRITE(fd, sampled)
            except OSError as error:
                self.log("endpoint.write.exit", "C", fd, error=_error(error))
                raise
            self.log("endpoint.write.exit", "C", fd, returned=written,
                     digest=sha256(sampled[:written]).hexdigest())
            if cause == "overflow" and written == len(frame):
                # An environmental byte is a second fixture write, never
                # attributed to Writer.send or substituted for its return.
                extra = _WRITE(fd, b"x")
                self.log("fixture.appendByte", "C", fd, requested=1, returned=extra,
                         digest=sha256(b"x").hexdigest())
                if extra != 1:
                    raise FixtureError("Overflow fixture did not append its one byte.")
            self.edge_cells(sendCount="1")
            if written == len(frame) and sampled == frame:
                measured = next(name for name in ("one", "maximum")
                                if frame_for(self.edge, name) == sampled)
                self.edge_cells(fullWrite="yes", stream=measured, streamSource="A")
            return written

        def close(fd):
            try:
                if attempted and cause == _NONE and sys.exception() is None:
                    self.pause("dropC", "ok")
            finally:
                self.close_fd("C", fd)

        self.log("endpoint.send.enter", "C", self.slot)
        try:
            with self.intercept(file_ops={"write": write, "close": close}, codec=decode):
                self.writer.send(frame, **self.options(cause))
        except (RuntimeError, TimeoutError) as error:
            self.log("endpoint.send.exit", "C", self.slot, error=_error(error))
            expected_error = {
                "shortWrite": RuntimeError, "zeroWrite": RuntimeError,
                "cancel": RuntimeError, "expired": TimeoutError,
            }.get(cause)
            if type(error) is not expected_error or "C" in self.handles:
                raise
            self.reply("exit", "refused")
        else:
            if not attempted or "C" in self.handles:
                raise FixtureError("Writer exited without the required effects.")
            self.log("endpoint.send.exit", "C", self.slot, returned=0)
            self.reply("exit", "ok")

    def cleanup(self):
        self.closing = True
        errors = []
        if self.writer is not None:
            with self.intercept(file_ops={"close": lambda fd: self.close_fd("C", fd)}):
                _collect(errors, self.writer.close)
        self.close_remaining(errors, ("C",))
        _collect(errors, self.audit_handles)
        if errors:
            raise BaseExceptionGroup("Child teardown failed.", errors)


class Parent(Rig):
    def __init__(self, edge, channel):
        super().__init__(edge, channel, "parent")
        self.pipe = None
        self.child = None
        self.other = None
        self.child_channel = None
        self.frame = None
        self.refused = False
        self.sentinel = None
        self.stray = None
        self.child_released = False
        self.child_eof = False
        self.child_eof_attempted = False
        self.rejected_child_replies = []
        self.unregistered = []

    def _role(self, fd):
        for role, (number, _) in self.handles.items():
            if number == fd:
                return role
        raise FixtureError("Endpoint used an unowned descriptor.")

    def _close(self, fd):
        self.close_fd(self._role(fd), fd)

    def prepare(self, cause):
        sentinel_identity = None
        if cause == "occupied":
            self.sentinel = _PIPE()
            os.set_blocking(self.sentinel[0], False)
            if _slot_flags(self.slot) is not None:
                raise FixtureError("Fixture slot occupied before collision stimulus.")
            collision = _FCNTL(self.sentinel[0], fcntl.F_DUPFD_CLOEXEC, self.slot)
            if collision != self.slot:
                _CLOSE(collision)
                raise FixtureError("Fixture could not acquire its collision sentinel.")
            self.sentinel += (collision,)
            if _WRITE(self.sentinel[1], b"s") != 1:
                raise FixtureError("Collision sentinel write did not complete.")
            sentinel_identity = _identity(collision)
            self.log("fixture.collision", "sentinel", collision, digest=sentinel_identity)

        def filectl(fd, command, *args):
            if command == fcntl.F_GETFD and fd == self.slot and not self.handles:
                try:
                    if cause == "probeError":
                        self.log("fixture.probeError", fd=fd, requested=command, error="EIO")
                        raise OSError(errno.EIO, "Injected setup probe error.")
                    value = _FCNTL(fd, command)
                except OSError as error:
                    self.log("endpoint.setupProbe", fd=fd, requested=command, error=_error(error))
                    self.edge_cells(setup="free" if error.errno == errno.EBADF else "error")
                    raise
                self.log("endpoint.setupProbe", fd=fd, requested=command, returned=value)
                self.edge_cells(setup="occupied")
                return value
            if command == fcntl.F_DUPFD_CLOEXEC:
                if self._role(fd) != "W" or args != (self.slot,):
                    raise FixtureError("Lift used an unexpected source or target.")
                self.stat_handle("R", self.handles["R"][0])
                self.stat_handle("W", fd)
                if configured != ["R", "W"] or verified != ["R", "W"]:
                    raise FixtureError("Configure did not verify R then W.")
                self.pause("lift", "ok")
                lifted = _FCNTL(fd, command, *args)
                self.unregistered.append(lifted)
                self.log("endpoint.lift", "W", fd, requested=args[0], returned=lifted)
                self.unregistered.remove(lifted)
                self.stat_handle("T", lifted, acquire=True)
                return lifted
            role = self._role(fd)
            result = _FCNTL(fd, command, *args)
            self.log("endpoint.configure.fcntl", role, fd, requested=command, returned=result)
            if command == fcntl.F_GETFD and result & fcntl.FD_CLOEXEC:
                verified.append(role)
            return result

        allocated = False
        configured = []
        verified = []

        def allocate():
            nonlocal allocated
            if cause != _NONE or allocated:
                raise FixtureError("Unexpected allocation after setup probe.")
            if self.cells.get((_NONE, "setup")) != "free":
                raise FixtureError("Allocation started without an observed free setup probe.")
            self.pause("allocate", "absent")
            r, w = _PIPE()
            self.unregistered.extend((r, w))
            allocated = True
            for role, fd in (("R", r), ("W", w)):
                self.log("endpoint.allocate", role, fd, returned=fd)
                self.unregistered.remove(fd)
                self.stat_handle(role, fd, acquire=True)
            return r, w

        def set_blocking(fd, blocking):
            role = self._role(fd)
            if role == "R":
                self.pause("configure", "ok")
            os.set_blocking(fd, blocking)
            configured.append(role)
            self.log("endpoint.configure.setBlocking", role, fd, requested=int(blocking), returned=0)

        def get_blocking(fd):
            result = os.get_blocking(fd)
            self.log("endpoint.configure.getBlocking", self._role(fd), fd, returned=int(result))
            return result

        def close(fd):
            role = self._role(fd)
            try:
                if role == "W" and "T" in self.handles and not self.closing:
                    self.pause("dropW", "ok")
            finally:
                self.close_fd(role, fd)

        self.log("endpoint.prepare.enter")
        try:
            with self.intercept(
                file_ops={"pipe": allocate, "set_blocking": set_blocking,
                          "get_blocking": get_blocking, "close": close},
                fd_ops={"fcntl": filectl},
            ):
                self.pipe = delivery_pipe.prepare(self.edge)
        except (OSError, RuntimeError) as error:
            self.log("endpoint.prepare.exit", error=_error(error))
            valid_refusal = (
                (cause == "occupied" and type(error) is RuntimeError
                 and self.cells.get((_NONE, "setup")) == "occupied")
                or (cause == "probeError" and type(error) is OSError and error.errno == errno.EIO)
            )
            if not valid_refusal or allocated:
                raise
            if sentinel_identity is not None:
                if _identity(self.slot) != sentinel_identity or _READ(self.slot, 1) != b"s":
                    raise FixtureError("Collision sentinel changed.")
                self.log("fixture.sentinelIntact", "sentinel", self.slot, digest=sentinel_identity)
            self.reply(None, "refused")
            return
        passed = self.pipe.pass_fds()
        if type(passed) is not tuple or passed != (self.slot,) or "W" in self.handles:
            raise FixtureError("Prepare published an invalid pass set.")
        self.stat_handle("R", self.handles["R"][0])
        self.stat_handle("T", passed[0])
        self.log("endpoint.prepare.exit", returned=0)
        self.log("endpoint.passFd", "T", passed[0], returned=len(passed))
        self.reply("spawn", "ok")

    def spawn(self):
        passed = self.pipe.pass_fds()
        if passed != (self.slot,) or self.child is not None:
            raise FixtureError("Invalid writer spawn pass set.")
        identity = self.stat_handle("T", self.slot)[0]
        self.log("fixture.spawn.passFd", "T", passed[0], requested=len(passed))
        self.child = _spawn("child", self.edge, self.channel.deadline, passed)
        self.log("fixture.spawn", "A", returned=self.child.pid)
        self.child_channel = _channel(self.child, self.channel.deadline)
        self.relay((("adopt", None),), proof=identity)
        self.edge_cells(spawnCount="1", spawnPass="sole")
        self.reply("dropT", None)

    def relay(self, expected, *, proof=None, final=False):
        try:
            reply = self.child_channel.receive()
        except BaseException:
            self._retain_child_reply()
            raise
        try:
            if type(reply) is list and reply[:1] == ["failed"]:
                self.child_released = True
                errors = [_failed_reply(reply, child=True)]
                _collect(errors, validate_events, reply[3], emitter="child")
                if len(errors) == 1:
                    _collect(errors, self._relay_events, reply[3])
                _collect(errors, validate_claims, reply[4], emitter="child")
                if len(errors) == 1:
                    raise errors[0]
                raise BaseExceptionGroup("Child failure and invalid evidence.", errors)
            next_op, result, cells, events = _cut(reply, expected, emitter="child", proof=proof)
            if final:
                _cleanup_claims(cells, events)
            if next_op == "exiting" and (cells or events != [
                    ["child", _TOKENS["A"], "fixture.child.exitAck", "A", None, None, 0, None, None]]):
                raise FixtureError("Invalid child exit acknowledgement effects.")
            if (any((handle, name) in self.cells for handle, name, _ in cells)
                    or len(cells) + len(self.cells) > 197):
                raise FixtureError("Parent and child fixture claims overlap or exceed their bound.")
            self._relay_events(events)
        except BaseException:
            # The supervisor's failure reply keeps the rejected child record
            # even if none of its fields can become ledger events.
            self._retain_child_reply()
            raise
        for handle, name, value in cells:
            self.cells[(handle, name)] = value
        return next_op, result

    def _retain_child_reply(self):
        if self.child_channel.received:
            self.rejected_child_replies.append(bytes(self.child_channel.received))

    def _relay_events(self, events):
        if len(events) + len(self.events) > 256:
            raise FixtureError("Parent and child exceeded the event bound.")
        self.events.extend(events)

    def drop_transfer(self, cause):
        if self.child is None or self.pipe._child is not None:
            raise FixtureError("Unexpected transfer registration.")

        def close(fd):
            if self.pipe._child is not self.child or self.pipe._transfer is not None:
                raise FixtureError("Transfer close was not preceded by checked binding.")
            self.log("endpoint.spawned.binding", "A", returned=self.child.pid)
            self.log("endpoint.transferDebt", "T", fd, returned=1)
            if cause == "stray":
                self.stray = _FCNTL(fd, fcntl.F_DUPFD_CLOEXEC, 3)
                self.log("fixture.retainedWriter", "stray", self.stray, digest=_identity(self.stray))
            self.close_fd("T", fd)

        self.log("endpoint.spawned.enter", "A")
        with self.intercept(file_ops={"close": close}):
            self.pipe.spawned(self.child)
        if "T" in self.handles or self.pipe._child is not self.child:
            raise FixtureError("Transfer registration did not settle.")
        self.log("endpoint.spawned.exit", "A", returned=0)
        self.log("endpoint.transferDebt", "T", self.slot, returned=0)
        self.edge_cells(transferDebt=_NONE)
        self.reply("adopt", "ok")

    def child_step(self, command):
        op, cause, shape, _ = command
        if op == "send":
            self.frame = frame_for(self.edge, shape)
        if op == "exit":
            self.exit_child(command)
            return
        self.child_channel.send(command)
        step, result = self.relay(_after(command))
        self.reply(step, result)

    def _release_child(self, command):
        self.child_released = True
        self.child_channel.send(command)
        self.relay((("exiting", None),))
        self._child_finished()

    def _child_finished(self):
        self.relay(((None, None),), final=True)
        self._child_stream_end()

    def _child_stream_end(self):
        self.child_eof_attempted = True
        fd = self.child_channel.read
        _io_deadline(self.child_channel.deadline, fd)
        if _READ(fd, 1):
            raise FixtureError("Surplus child control data.")
        self.child_eof = True
        self.log("fixture.child.controlEOF", "A")

    def exit_child(self, command):
        pid = self.child.pid
        exited = False
        if hasattr(select, "kqueue"):
            # Register before releasing the blocked child. NOTE_EXIT observes
            # this process without collecting its wait status.
            with closing(select.kqueue()) as observer:
                arm = select.kevent(pid, filter=select.KQ_FILTER_PROC,
                                    flags=select.KQ_EV_ADD | select.KQ_EV_ONESHOT,
                                    fflags=select.KQ_NOTE_EXIT)
                observer.control([arm], 0)
                self.log("fixture.exit.arm", "A", returned=pid)
                self._release_child(command)
                left = self.channel.deadline - time.monotonic()
                events = observer.control(None, 1, max(0, left))
            if (len(events) != 1 or events[0].ident != pid
                    or events[0].flags & select.KQ_EV_ERROR
                    or not events[0].fflags & select.KQ_NOTE_EXIT):
                raise FixtureError("Missing bounded kernel exit observation.")
            exited = True
        elif hasattr(os, "pidfd_open"):
            fd = os.pidfd_open(pid)
            try:
                self.log("fixture.exit.arm", "A", fd, returned=pid)
                self._release_child(command)
                _io_deadline(self.channel.deadline, fd)
                exited = True
            finally:
                _CLOSE(fd)
        else:
            self._release_child(command)
        if exited:
            self.log("fixture.exit.observed", "A", returned=pid)
            self.edge_cells(childState="exited")
            if hasattr(os, "waitid") and hasattr(os, "WNOWAIT"):
                sample = os.waitid(os.P_PID, pid, os.WEXITED | os.WNOWAIT | os.WNOHANG)
                if sample is not None:
                    if sample.si_pid != pid:
                        raise FixtureError("Kernel exit observation had the wrong child.")
                    self.log("fixture.exit.waitid", "A", requested=sample.si_code,
                             returned=sample.si_status)
                    status = "signal"
                    if sample.si_code == os.CLD_EXITED:
                        status = "zero" if sample.si_status == 0 else "nonzero"
                    self.edge_cells(kernelStatus=status)
                else:
                    raise FixtureError("Missing waitid sample after observed exit.")
        self.reply("wait", "ok" if exited else None)

    def wait(self):
        child = self.child
        if child is None or child.returncode is not None:
            raise FixtureError("Wait on an absent or already waited child.")
        left = self.channel.deadline - time.monotonic()
        if left <= 0:
            raise FixtureError("No budget remained for the child wait.")
        self.log("fixture.wait.enter", "A", requested=int(left * 1000000000))
        code = child.wait(timeout=left)
        if type(code) is not int or code != child.returncode:
            raise FixtureError("Invalid actual wait result.")
        self.log("fixture.wait.exit", "A", returned=code)
        status = "zero" if code == 0 else "signal" if code < 0 else "nonzero"
        self.edge_cells(reapCount="1", waited="A", status=status, childState="reaped",
                        kernelStatus=status)
        if code != 0:
            raise FixtureError("Fixture child did not exit zero.")
        self.reply("read", "ok")

    def _wrong_subject(self):
        if self.other is not None:
            raise FixtureError("Duplicate wrong-object child.")
        self.other = _spawn("zero", self.edge, self.channel.deadline)
        self.log("fixture.spawn", "B", returned=self.other.pid)
        left = self.channel.deadline - time.monotonic()
        if left <= 0:
            raise FixtureError("No budget remained for the wrong-object wait.")
        self.log("fixture.wait.enter", "B", requested=int(left * 1000000000))
        code = self.other.wait(timeout=left)
        self.log("fixture.wait.exit", "B", returned=code)
        if (type(code) is not int or code != self.other.returncode or code != 0
                or self.other is self.child or self.other.pid == self.child.pid):
            raise FixtureError("Invalid wrong-object stimulus.")
        return self.other

    @contextmanager
    def _no_wait(self, *children):
        def trap(*args, **kwargs):
            raise FixtureError("Endpoint attempted to obtain child status.")
        with ExitStack() as stack:
            for child in children:
                for name in ("wait", "poll", "communicate"):
                    stack.enter_context(patch.object(child, name, trap))
            yield

    def challenge(self, cause):
        child = self.child
        wrong = cause == "wrongObject"
        subject = self._wrong_subject() if wrong else child
        token = "B" if wrong else "A"
        if (self.pipe._child is not child or child.returncode != (0 if wrong else None)
                or self.pipe._reader is None):
            raise FixtureError("Missing real prerequisite for receive refusal.")
        reader = self.pipe._reader
        self.log("endpoint.receive.registeredStatus", "A", returned=child.returncode)
        self.log("endpoint.receive.enter", token, fd=reader, returned=subject.pid)

        def trap(fd, size):
            self.log("endpoint.receive.unexpectedRead", "R", fd, requested=size)
            raise FixtureError("Refused endpoint tried to consume the stream.")

        try:
            children = (child, subject) if wrong else (child,)
            with self._no_wait(*children):
                with self.intercept(file_ops={"read": trap, "close": self._close}):
                    self.log("fixture.readTrapArmed", "R", reader)
                    self.pipe.receive(subject, **self.options(_NONE))
        except RuntimeError as error:
            if type(error) is not RuntimeError:
                raise
            self.log("endpoint.receive.exit", token, fd=reader, error=_error(error))
        else:
            raise FixtureError("Endpoint accepted an invalid child.")
        if self.pipe._child is not None or not self.pipe._failed or self.pipe._reader != reader:
            raise FixtureError("Receive refusal did not invalidate registration and retain R.")
        self.log("endpoint.receive.invalidated", "A")
        self.log("fixture.readTrapUntouched", "R", reader, returned=0)
        self.stat_handle("R", reader)
        self.edge_cells(receiveCount="0", receiveObject=_NONE, ioObserved=_NONE)
        self.refused = True
        self.reply(None, "refused")

    def receive(self, cause, shape, progress):
        child = self.child
        reader = self.pipe._reader
        if child is None or child.returncode != 0 or self.pipe._child is not child:
            raise FixtureError("Missing checked receive prerequisite.")
        data = bytearray()
        reads = 0
        eof_seen = False
        decoded = False
        gate = "read"
        fault = cause != _NONE

        def read(fd, count):
            nonlocal reads, eof_seen, gate
            if fd != reader or count != self.cap + 1 - len(data) or count <= 0 or eof_seen:
                raise FixtureError("Endpoint read outside its bounded positive request.")
            if reads and not fault:
                command = self.pause(gate, "ok")
                expected = (["read", _NONE, shape, "complete"] if gate == "read"
                            else ["eof", _NONE, _NONE, _NONE])
                if command != expected:
                    raise FixtureError("Unexpected command for the paused read.")
            effective = min(count, 17) if reads == 0 and progress == "partial" else count
            self.log("endpoint.read.enter", "R", fd, requested=count)
            if effective != count:
                self.log("fixture.readLimit", "R", fd, requested=effective)
            if reads == 0:
                self.edge_cells(receiveObject="A", receiveCount="1", ioObserved="yes")
            reads += 1
            try:
                chunk = _READ(fd, effective)
            except OSError as error:
                self.log("endpoint.read.exit", "R", fd, error=_error(error))
                raise
            self.log("endpoint.read.exit", "R", fd, requested=effective, returned=len(chunk),
                     digest=sha256(chunk).hexdigest())
            if not chunk:
                eof_seen = True
                self.edge_cells(eof="yes")
            else:
                data.extend(chunk)
                if not fault:
                    if self.frame is None or not self.frame.startswith(data):
                        raise FixtureError("Observed read did not match the fixture writer.")
                    candidates = [label for label in ("one", "maximum")
                                  if frame_for(self.edge, label).startswith(data)]
                    if len(candidates) != 1:
                        raise FixtureError("Read prefix did not identify a unique fixture vector.")
                    actual_shape, = candidates
                    actual_progress = "complete" if data == self.frame else "partial"
                    wanted = progress if reads == 1 else "complete"
                    if actual_shape != shape or actual_progress != wanted:
                        raise FixtureError("Measured read did not reach the requested barrier.")
                    self.edge_cells(readShape=actual_shape, readProgress=actual_progress, receiveSource="A")
                    gate = "eof" if actual_progress == "complete" else "read"
            return chunk

        def decode(call, frame):
            nonlocal decoded
            if not eof_seen or frame != data:
                raise FixtureError("Endpoint entered decoding without the real positive EOF.")
            self.log("endpoint.frameGate", "R", reader, returned=len(frame),
                     digest=sha256(frame).hexdigest())
            self.edge_cells(frameGate="real", streamAccepted="yes")
            if not fault:
                self.pause("decode", "ok")
            self.log("endpoint.receive.decode.enter", "R", reader, requested=len(frame))
            try:
                value = call(frame)
            except ValueError as error:
                self.log("endpoint.receive.decode.exit", "R", reader, error=_error(error))
                raise
            decoded = True
            self.log("endpoint.receive.decode.exit", "R", reader, returned=0)
            if not fault:
                self.edge_cells(decoded="yes", decodedSource="A")
            return value

        def close(fd):
            try:
                if decoded and not fault and not self.closing and sys.exception() is None:
                    self.pause("dropR", "ok")
            finally:
                self.close_fd("R", fd)

        self.log("endpoint.receive.enter", "A", fd=reader, returned=child.pid)
        if cause == "closeFault":
            self.sentinel = _PIPE()
            os.set_blocking(self.sentinel[0], False)
            if _WRITE(self.sentinel[1], b"s") != 1:
                raise FixtureError("Close fault sentinel write did not complete.")
            self.close_fault = "R"
        try:
            with self._no_wait(child):
                with self.intercept(file_ops={"read": read, "close": close}, codec=decode):
                    wire = self.pipe.receive(child, **self.options(cause))
        except (OSError, RuntimeError, ValueError) as error:
            self.log("endpoint.receive.exit", "A", fd=reader, error=_error(error))
            expected = {
                "overflow": "ValueError", "malformed": "ReturnRefused", "otherKind": "ReturnRefused",
                "wouldBlock": f"BlockingIOError:{errno.EAGAIN}", "cancel": "RuntimeError",
                "expired": "TimeoutError:None", "closeFault": f"InterruptedError:{errno.EINTR}",
            }.get(cause)
            if (not fault or isinstance(error, FixtureError) or _error(error) != expected
                    or "R" in self.handles):
                raise
            self.reply("duplicate", "refused")
        else:
            if not decoded or not eof_seen or wire != self.frame or "R" in self.handles:
                raise FixtureError("Endpoint published without certified matching bytes.")
            if fault:
                raise FixtureError("Endpoint accepted a designated receive fault.")
            self.log("endpoint.receive.exit", "A", fd=reader, returned=len(wire),
                     digest=sha256(wire).hexdigest())
            self.edge_cells(readerReleased="yes", pending="A")
            self.reply("duplicate", "ok")

    def duplicate(self):
        def trap(*args):
            raise FixtureError("Duplicate receive touched a descriptor.")

        try:
            with self.intercept(file_ops={"read": trap, "close": trap}):
                self.pipe.receive(self.child, **self.options(_NONE))
        except RuntimeError as error:
            if type(error) is not RuntimeError:
                raise
            self.log("endpoint.receive.duplicate", "A", error=_error(error))
        else:
            raise FixtureError("Duplicate receive succeeded.")
        self.reply(None, "refused")

    def run(self):
        next_op = "setupProbe"
        while True:
            command = self.request()
            op, cause, shape, progress = command
            match op:
                case "setupProbe" if next_op == "setupProbe":
                    self.prepare(cause)
                case "spawn":
                    self.spawn()
                case "dropT":
                    self.drop_transfer(cause)
                case "adopt" | "send" | "dropC" | "exit":
                    self.child_step(command)
                case "wait":
                    self.wait()
                case "read" if cause in ("wrongObject", "live"):
                    self.challenge(cause)
                case "read":
                    self.receive(cause, shape, progress)
                case "duplicate":
                    self.duplicate()
                case _:
                    raise FixtureError("Unsupported supervisor command.")
            next_op = None

    def _reap(self, child, token):
        if child is None:
            return
        errors = []
        if child is self.child and self.child_channel is not None and not self.child_eof:
            self.child_channel.deadline = time.monotonic() + _TEARDOWN / 2
            if not self.child_released:
                self.child_released = True
                try:
                    self.child_channel.send(["close"])
                    self._child_finished()
                except BaseException as error:
                    errors.append(error)
            if not self.child_eof_attempted:
                _collect(errors, self._child_stream_end)
        elif child is self.child and self.child_channel is None:
            _collect(errors, child.stdin.close)
        if child.returncode is None:
            def wait():
                code = child.wait(timeout=_TEARDOWN)
                self.log("teardown.wait", token, returned=code)
                if type(code) is not int or code != child.returncode or code != 0:
                    raise FixtureError("Child failed cleanup.")

            _collect(errors, wait)
            if child.returncode is None:
                def kill():
                    os.kill(child.pid, signal.SIGKILL)
                    self.log("teardown.kill", token)

                _collect(errors, kill)
                _collect(errors, wait)
        if child is self.other:
            def other_eof():
                fd = child.stdout.fileno()
                _io_deadline(time.monotonic() + _TEARDOWN / 2, fd)
                if _READ(fd, 1):
                    raise FixtureError("Surplus wrong-object control data.")

            _collect(errors, other_eof)
        elif not self.child_eof:
            errors.append(FixtureError("Child control EOF was not checked."))
        if not child.stdin.closed:
            _collect(errors, child.stdin.close)
        _collect(errors, child.stdout.close)
        if errors:
            raise BaseExceptionGroup("Fixture child teardown failed.", errors)

    def _payload_after_refusal(self):
        if not self.refused:
            return
        reader = self.handles["R"][0]
        samples = bytearray()
        eof = False
        while len(samples) <= self.cap:
            count = self.cap + 1 - len(samples)
            try:
                data = _READ(reader, count)
            except OSError as error:
                self.log("teardown.payloadRead", "R", reader, requested=count, error=_error(error))
                raise
            self.log("teardown.payloadRead", "R", reader, requested=count, returned=len(data),
                     digest=sha256(data).hexdigest())
            if not data:
                eof = True
                break
            samples.extend(data)
        if not eof or self.frame is None or samples != self.frame:
            raise FixtureError("Refused call consumed or corrupted the fixture payload.")

    def _close_sentinel(self):
        if self.sentinel is None:
            return
        errors = []
        if self.replacement is not None:
            def check():
                identity = _identity(self.replacement)
                if (self.replacement != self.replaced_fd
                        or identity != _identity(self.sentinel[0])
                        or _READ(self.replacement, 1) != b"s"):
                    raise FixtureError("Reused descriptor sentinel was damaged.")
                self.log("teardown.sentinelIntact", "sentinel", self.replacement,
                         digest=identity)

            _collect(errors, check)
            _collect(errors, _CLOSE, self.replacement)
        for fd in reversed(self.sentinel):
            _collect(errors, _CLOSE, fd)
        if errors:
            raise BaseExceptionGroup("Fixture sentinel teardown failed.", errors)

    def cleanup(self):
        self.closing = True
        errors = []
        _collect(errors, self._reap, self.child, "A")
        _collect(errors, self._reap, self.other, "B")
        _collect(errors, self._payload_after_refusal)
        if self.pipe is not None:
            with self.intercept(file_ops={"close": self._close}):
                _collect(errors, self.pipe.close)
        self.close_remaining(errors, ("W", "T", "R"))
        for fd in reversed(self.unregistered):
            _collect(errors, _CLOSE, fd)
        if self.stray is not None:
            _collect(errors, _CLOSE, self.stray)
        _collect(errors, self._close_sentinel)
        _collect(errors, self.audit_handles)
        if errors:
            raise BaseExceptionGroup("Parent teardown failed.", errors)


def _main():
    mode, raw_edge, raw_deadline = sys.argv[1:]
    edge, deadline = int(raw_edge), float.fromhex(raw_deadline)
    _checked_io()
    for slot in _SLOTS.values():
        inherited = mode == "child" and slot == _SLOTS[edge]
        if not inherited and _slot_flags(slot) is not None:
            raise FixtureError("Unexpected reserved descriptor at fixture entry.")
    if mode == "zero":
        return 0
    channel = Channel(0, 1, deadline)
    rig = Parent(edge, channel) if mode == "parent" else Child(edge, channel)
    primary = []
    cleanup_errors = []
    try:
        rig.run()
    except _Stop:
        pass
    except BaseException as error:
        primary = _failures(error)
    try:
        rig.cleanup()
    except BaseException as error:
        cleanup_errors = _failures(error)
    channel.deadline = time.monotonic() + _TEARDOWN
    if primary or cleanup_errors:
        rejected = rig.rejected_child_replies if mode == "parent" else []
        channel.send(["failed", primary, cleanup_errors, rig.events, rig.claims(), len(rejected)])
        # A rejected child payload may already occupy an entire frame.
        # Keep it opaque and bounded independently of the failure record.
        for payload in rejected:
            channel.send_bytes(payload)
        return 1
    rig.reply(None, None)
    return 0


if __name__ == "__main__":
    sys.exit(_main())


class Worker:
    """Own the isolated edge supervisor until its checked exit and EOF."""

    def __init__(self, edge):
        self.deadline = time.monotonic() + _WATCHDOG
        self.child = _spawn("parent", edge, self.deadline)
        self.closed = False
        self.failed = None
        self.remote_failed = False
        self.rejected = []
        self.close_events = []
        self.termination_events = []
        self.killed = False
        self.final_status = None
        self.next_op = "setupProbe"
        self.read_paused = False
        self.shape = _NONE
        self.faulted = False
        self.write_failed = False
        try:
            self.channel = _channel(self.child, self.deadline)
        except BaseException as primary:
            errors = []
            _collect(errors, self._terminate)
            self._close_streams(errors)
            if errors:
                raise BaseExceptionGroup("Supervisor startup and cleanup failed.", [primary, *errors]) from None
            raise

    def _receive(self, expected, *, final=False):
        try:
            reply = self.channel.receive()
        except BaseException:
            self.rejected.append(bytes(self.channel.received))
            raise
        record_index = len(self.rejected)
        self.rejected.append(reply)
        try:
            if type(reply) is list and reply[:1] == ["failed"]:
                errors = [_failed_reply(reply)]
                self.remote_failed = True
                self.failed = reply[3]
                if final:
                    self.close_events = self.failed
                _collect(errors, validate_events, reply[3])
                _collect(errors, validate_claims, reply[4])
                for _ in range(reply[5]):
                    try:
                        self.rejected.append(self.channel.receive_bytes())
                    except BaseException as error:
                        self.rejected.append(bytes(self.channel.received))
                        errors.append(error)
                        break
                if len(errors) == 1:
                    raise errors[0]
                raise BaseExceptionGroup("Supervisor failure and invalid evidence.", errors)
            step, result, claims, events = _cut(reply, expected)
            if final:
                self.close_events = events
                _cleanup_claims(claims, events)
            del self.rejected[record_index]
            return step, result, claims, events
        except BaseException:
            if final and type(reply) is list and len(reply) == 6 and reply[0] in ("cut", "failed"):
                self.close_events = reply[4 if reply[0] == "cut" else 3]
            raise

    def exchange(self, command):
        if self.closed or self.faulted:
            raise FixtureError("Fixture supervisor is spent.")
        try:
            if (type(command) is not list or len(command) != 4
                    or any(type(atom) is not str for atom in command)):
                raise FixtureError("Invalid fixture command.")
            op, cause, shape, progress = command
            live_challenge = (self.next_op == "exit"
                              and command == ["read", "live", self.shape, "complete"])
            if ((op != self.next_op and not live_challenge)
                    or (self.read_paused and command != ["read", _NONE, self.shape, "complete"])):
                raise FixtureError("Unexpected command for supervisor barrier.")
            expected = _after(command)
            try:
                self.channel.send(command)
            except BaseException:
                self.write_failed = True
                raise
            cut = self._receive(expected)
            step, result, claims, _ = cut
            if op == "read" and cause == _NONE:
                if result != "ok" or [_NONE, "readProgress", progress] not in claims:
                    self.rejected.append(cut)
                    raise FixtureError("Supervisor read did not report its measured progress.")
            self.read_paused = op == "read" and [_NONE, "readProgress", "partial"] in claims
            self.next_op = step
            if op == "send":
                self.shape = shape
            return cut
        except BaseException:
            self.faulted = True
            raise

    def _terminate(self):
        errors = []
        try:
            os.killpg(self.child.pid, signal.SIGKILL)
            self.killed = True
            self.termination_events.append(["parent", 0, "teardown.kill", "control",
                                            None, None, None, None, None])
        except ProcessLookupError:
            pass
        except BaseException as error:
            errors.append(error)
        if self.child.returncode is None:
            _collect(errors, self._wait, _TEARDOWN)
        if errors:
            raise BaseExceptionGroup("Emergency supervisor teardown failed.", errors)

    def _wait(self, timeout):
        code = self.child.wait(timeout=timeout)
        if type(code) is int:
            self.final_status = code
            self.termination_events.append(["parent", 0, "teardown.supervisor.wait", "control",
                                            None, None, code, None, None])
        if type(code) is not int or code != self.child.returncode:
            raise FixtureError("Invalid actual supervisor wait result.")

    def _eof(self):
        _io_deadline(self.channel.deadline, self.channel.read)
        if _READ(self.channel.read, 1):
            raise FixtureError("Surplus supervisor control data.")

    def _close_streams(self, errors):
        _collect(errors, self.child.stdin.close)
        _collect(errors, self.child.stdout.close)

    def close(self):
        if self.closed:
            return []
        self.closed = True
        errors = []
        self.channel.deadline = time.monotonic() + 2 * _TEARDOWN
        if not self.remote_failed:
            if not self.write_failed:
                try:
                    self.channel.send(["close"])
                except BaseException as error:
                    self.write_failed = True
                    errors.append(error)
            if self.write_failed:
                _collect(errors, self.child.stdin.close)
            try:
                self._receive(((None, None),), final=True)
            except BaseException as error:
                errors.append(error)
        else:
            self.close_events = self.failed
        # Closing stdin wakes a supervisor that did not receive the close.
        if not self.child.stdin.closed:
            _collect(errors, self.child.stdin.close)
        remaining = self.channel.deadline - time.monotonic()
        _collect(errors, self._wait, max(0, remaining))
        expected_status = 1 if self.remote_failed else 0
        if self.final_status != expected_status:
            errors.append(FixtureError("Supervisor exited with an unexpected status."))
            _collect(errors, self._terminate)
        _collect(errors, self._eof)
        _collect(errors, self.child.stdout.close)
        if errors:
            raise BaseExceptionGroup("Fixture supervisor teardown failed.", errors)
        return self.close_events
