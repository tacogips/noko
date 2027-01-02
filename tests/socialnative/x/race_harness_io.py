"""Private capabilities and bounded loopback observations for the X race."""
from contextlib import contextmanager
import ctypes
import hashlib
import json
import mmap
import os
from pathlib import Path
import secrets
import select
import stat
import struct
from threading import Event
from time import monotonic_ns

from race_oracle import Binding, Peer, Request
from race_oracle_events import CAPACITY, FILE_SIZE, HEADER


WAIT_SECONDS = 6
MAX_PEER_EVENTS = 16
FORBIDDEN = (b"synthetic-x", b"synthetic-consumer-secret", b"synthetic-user-token",
             b"synthetic-user-secret", b"provider-only-canary", b"fixture.invalid")
OPEN_FLAGS = os.O_NOFOLLOW | os.O_CLOEXEC
SAFE4_DRIVER = "f711cc553a7101ec4dc7d1301bfa0e791c6fe97169eb99e7dda81332fd7bd9c2"
ATTACH1_DRIVER = "354d042bfe80d83e262da4cbfb545c50c3a9bdf3c3e3d7f58285a4cce5dde876"


class RaceError(RuntimeError):
    """A fixture check failed, with a diagnostic safe for the report."""


def require(condition, detail):
    if not condition:
        raise RaceError(detail)


def private_directory(fd):
    info = os.fstat(fd)
    require(info.st_mode == stat.S_IFDIR | 0o700 and info.st_uid == os.geteuid(),
            "invalid private effects directory")
    return info.st_dev & 0xffffffff, info.st_ino


def journey_build(driver, supplied):
    """Select the trusted candidate build record, outside child fixture storage."""
    receipt = os.environ.get("NOKO_X_DRIVER_BUILD_PLAN")
    require((receipt is None) != (supplied is None), "need exactly one candidate journey build digest source")
    identity = None
    if receipt is not None:
        try:
            plan_path = Path(receipt)
            plan = json.loads(plan_path.read_text())
            build = plan["builds"][plan["labels"]["x-driver"]]
            recipe = build["recipe"]
            *identity, supplied = build["output"]
            require("inputs" in plan and "invalid" not in plan and build["status"] == 0
                    and build["producer"] == "x-driver"
                    and len(identity) == 6 and all(type(value) is int for value in identity)
                    and Path(driver).absolute() == plan_path.absolute().parent / "bin" / "x-driver"
                    and recipe[:2] == ["build", "tests/socialnative/x/driver"]
                    and [arg for arg in recipe if arg.startswith("-define:")] ==
                    ["-define:NOKO_X_RACE_AUDIT=true", "-define:NOKO_X_ATTACHED_JOURNAL_FIXTURE=true"]
                    and sum(other.get("output", [None])[-1] == supplied
                            for other in plan["builds"].values()) == 1,
                    "invalid or ambiguous candidate journey build record")
        except (OSError, ValueError, KeyError, IndexError, TypeError, AttributeError):
            raise RaceError("invalid candidate journey build record") from None
    require(type(supplied) is str and len(supplied) == 64
            and all(digit in "0123456789abcdef" for digit in supplied)
            and supplied not in (SAFE4_DRIVER, ATTACH1_DRIVER, "0" * 64),
            "unknown or historical candidate journey digest")
    return bytes.fromhex(supplied), None if identity is None else tuple(identity)


class JourneyImage:
    """The current audited journey entry always uses acquisition grammar 2."""

    lock_grammar = 2

    def __init__(self, stack, driver, supplied=None):
        self.digest, expected = journey_build(driver, supplied)
        self.path = os.path.abspath(driver)
        self.fd = os.open(self.path, os.O_RDONLY | os.O_NONBLOCK | OPEN_FLAGS)
        stack.callback(os.close, self.fd)
        info = os.fstat(self.fd)
        require(stat.S_ISREG(info.st_mode), "driver is not a regular file")
        self.identity = self.file_identity(info)
        require(expected is None or self.identity == expected, "driver differs from candidate journey build identity")
        self.check(driver)

    @staticmethod
    def file_identity(info):
        return info.st_dev, info.st_ino, info.st_mode, info.st_size, info.st_mtime_ns, info.st_ctime_ns

    def check(self, driver):
        def current():
            return self.file_identity(os.fstat(self.fd)) == self.file_identity(
                os.stat(driver, follow_symlinks=False)) == self.identity

        require(os.path.abspath(driver) == self.path and current(), "executed driver path changed")
        # Each exec and reap can be checked independently by concurrent actors.
        digest = hashlib.sha256()
        offset = 0
        while offset < self.identity[3]:
            chunk = os.pread(self.fd, min(1 << 20, self.identity[3] - offset), offset)
            require(chunk, "short read of pinned driver")
            digest.update(chunk)
            offset += len(chunk)
        require(current() and digest.digest() == self.digest, "driver differs from candidate journey build digest")


def check_binding(binding, expected):
    require(type(binding) is Binding and type(binding.lock_grammar) is int
            and type(binding.role) is int and type(binding.device) is int and type(binding.inode) is int
            and all(type(value) is bytes for value in (binding.nonce, binding.invocation, binding.binary_sha256))
            and binding == expected, "event binding differs from the parent-issued journey binding")


class Hold:
    def __init__(self, stack, name, ticket):
        self.name = name
        self.ticket = ticket
        self.ack_ticket = None
        self.release_ticket = None
        self.ready, self.child_ready = os.pipe()
        stack.callback(os.close, self.ready)
        stack.callback(self.close_child_ready)
        self.child_release, self.release = os.pipe()
        stack.callback(os.close, self.child_release)
        stack.callback(os.close, self.release)
        self.arrived = None
        self.released = None

    def capability(self):
        return {
            "NOKO_X_RACE_HOLD": self.name,
            "NOKO_X_RACE_READY_FD": str(self.child_ready),
            "NOKO_X_RACE_RELEASE_FD": str(self.child_release),
        }, (self.child_ready, self.child_release)

    def wait(self):
        readable, _, _ = select.select((self.ready,), (), (), WAIT_SECONDS)
        require(readable and os.read(self.ready, 2) == b"R", "missing checkpoint acknowledgement")
        self.arrived = monotonic_ns()
        self.ack_ticket = self.ticket()

    def unblock(self):
        if self.released is None:
            self.released = monotonic_ns()
            self.release_ticket = self.ticket()
            require(os.write(self.release, b"G") == 1, "checkpoint release failed")

    def close_child_ready(self):
        if self.child_ready is not None:
            fd, self.child_ready = self.child_ready, None
            os.close(fd)

    def check(self):
        require(self.arrived is not None and self.released is not None,
                "incomplete checkpoint handoff")
        self.close_child_ready()
        readable, _, _ = select.select((self.ready,), (), (), 0)
        require(readable and os.read(self.ready, 1) == b"",
                "duplicate checkpoint acknowledgement or unclosed checkpoint writer")

    def observation(self):
        return {"name": self.name, "ready_ns": self.arrived, "release_ns": self.released,
                "ack_ticket": self.ack_ticket, "release_ticket": self.release_ticket}


class RaceFiles:
    def __init__(self, stack, work, session, image, count=2, *, parent=None):
        work.mkdir(mode=0o700)
        self.path = session
        require(count in (1, 2), "unsupported native actor count")
        self.image = image
        if parent is None:
            self.directory = os.open(session, os.O_RDONLY | os.O_DIRECTORY | OPEN_FLAGS)
            stack.callback(os.close, self.directory)
            self.identity = private_directory(self.directory)
            nonce = secrets.token_bytes(32)
            previous = set()
        else:
            require(count == 1 and session == parent.path and image is parent.image, "reader uses a different pin")
            parent.pin()
            self.directory, self.identity = parent.directory, parent.identity
            nonce = parent.bindings[0].nonce
            previous = {binding.invocation for binding in parent.bindings}
        image.check(image.path)
        invocation_ids = [secrets.token_bytes(32) for _ in range(count)]
        require(len(set(invocation_ids)) == count and not previous.intersection(invocation_ids)
                and all(any(value) for value in (*invocation_ids, nonce)),
                "invalid invocation bindings")
        self._bindings = tuple(Binding(role, nonce, invocation_ids[role - 1], image.digest, *self.identity,
                                       lock_grammar=image.lock_grammar) for role in range(1, count + 1))
        self.ticket = self.new_file(stack, work / "ticket", 8)
        self.counter = mmap.mmap(self.ticket, 8, access=mmap.ACCESS_WRITE)
        stack.callback(self.counter.close)
        # Darwin's native atomic RMW shares the same aligned mmap word as Odin.
        self.increment = ctypes.CDLL(None).OSAtomicIncrement64Barrier
        self.increment.argtypes = (ctypes.POINTER(ctypes.c_int64),)
        self.increment.restype = ctypes.c_int64
        self.events = tuple(self.new_file(stack, work / f"event-{binding.role}", FILE_SIZE)
                            for binding in self.bindings)
        for fd, binding in zip(self.events, self.bindings, strict=True):
            header = self.initial_header(binding)
            require(os.pwrite(fd, header, 0) == len(header), "short race header initialization")

    @staticmethod
    def initial_header(binding):
        return HEADER.pack(b"NXRAUD01", 1, binding.role, binding.nonce, binding.invocation,
                           binding.binary_sha256, binding.device, binding.inode, 0, 0, 0, bytes(40))

    @property
    def bindings(self):
        return self._bindings

    @property
    def directory_fds(self):
        return (self.directory,) * len(self._bindings)

    def check_bindings(self, bindings):
        require(type(bindings) is tuple and len(bindings) == len(self._bindings), "missing journey bindings")
        for binding, expected in zip(bindings, self._bindings, strict=True):
            require(expected.binary_sha256 == self.image.digest and expected.lock_grammar == self.image.lock_grammar
                    and (expected.device, expected.inode) == self.identity, "journey pin selection changed")
            check_binding(binding, expected)

    def next_ticket(self):
        word = ctypes.c_int64.from_buffer(self.counter)
        value = self.increment(ctypes.byref(word))
        require(value > 0, "invalid shared evidence ticket")
        return value

    @staticmethod
    def new_file(stack, path, size):
        fd = os.open(path, os.O_RDWR | os.O_CREAT | os.O_EXCL | OPEN_FLAGS, 0o600)
        stack.callback(os.close, fd)
        os.fchmod(fd, 0o600)
        os.ftruncate(fd, size)
        RaceFiles.check_file(fd, size)
        return fd

    @staticmethod
    def check_file(fd, size):
        info = os.fstat(fd)
        require(info.st_mode == stat.S_IFREG | 0o600 and info.st_uid == os.geteuid()
                and info.st_nlink == 1 and info.st_size == size, "invalid private evidence file")

    def pin(self):
        require(private_directory(self.directory) == self.identity, "effects pin changed")
        fd = os.open(self.path, os.O_RDONLY | os.O_DIRECTORY | OPEN_FLAGS)
        try:
            require(private_directory(fd) == self.identity, "effects path no longer names its pin")
        finally:
            os.close(fd)
        return {"NOKO_X_RACE_DIR_FD": str(self.directory)}, (self.directory,)

    def capability(self, role, hold=None):
        require(type(role) is int and 1 <= role <= len(self._bindings), "invalid journey dispatch role")
        self.check_bindings(self.bindings)
        env, fds = self.pin()
        event = self.events[role - 1]
        self.check_file(event, FILE_SIZE)
        self.check_file(self.ticket, 8)
        require(self.read_exact(event, HEADER.size) == self.initial_header(self._bindings[role - 1]),
                "event header differs from the parent-issued journey binding at dispatch")
        env.update(NOKO_X_RACE_EVENT_FD=str(event), NOKO_X_RACE_TICKET_FD=str(self.ticket))
        fds += (event, self.ticket)
        if hold is not None:
            hold_env, hold_fds = hold.capability()
            env.update(hold_env)
            fds += hold_fds
        require(len(set(fds)) == len(fds) and all(fd >= 3 for fd in fds),
                "invalid inherited descriptors")
        return env, fds

    @staticmethod
    def read_exact(fd, size):
        data = bytearray()
        while len(data) < size:
            chunk = os.pread(fd, size - len(data), len(data))
            require(chunk, "short evidence file")
            data.extend(chunk)
        return bytes(data)

    def read(self):
        self.pin()
        self.image.check(self.image.path)
        self.check_bindings(self.bindings)
        self.check_file(self.ticket, 8)
        for fd in self.events:
            self.check_file(fd, FILE_SIZE)
        data = tuple(self.read_exact(fd, FILE_SIZE) for fd in self.events)
        ticket, = struct.unpack("<Q", self.read_exact(self.ticket, 8))
        require(ticket <= CAPACITY * len(data) + 64, "shared ticket exceeds event capacity")
        return data, ticket


class PeerObservation:
    def __init__(self, server, *, hold=False, ticket=None):
        self.server = server
        self.hold = hold
        self.ticket = ticket
        self.ready = Event()
        self.release = Event()
        self.accepts = []
        self.requests = []
        self.errors = []
        self.release_ns = None
        self.overflow = False

    def append(self, values, value):
        if len(values) < MAX_PEER_EVENTS:
            values.append(value)
        else:
            self.overflow = True

    def accept(self):
        with self.server.lock:
            connection = len(self.accepts) + 1
            ticket = self.ticket() if self.ticket is not None else None
            self.append(self.accepts, (connection, ticket, monotonic_ns()))
            return connection

    def fail(self, detail):
        with self.server.lock:
            self.append(self.errors, detail)

    def unblock(self):
        if self.release_ns is None:
            self.release_ns = monotonic_ns()
            self.release.set()

    def snapshot(self):
        with self.server.lock:
            return {"port": self.server.server_port, "accepts": tuple(self.accepts),
                    "requests": tuple(dict(item) for item in self.requests),
                    "overflow": self.overflow, "errors": tuple(self.errors),
                    "pending": len(self.server.script or ()), "unexpected": self.server.unexpected,
                    "hold": self.hold, "release_ns": self.release_ns}

    def receive(self):
        # The oracle's head_ticket marks the complete request, including its body.
        return self.ticket() if self.ticket is not None else None

    def response(self, handler, connection, head_ns, received_ns, received_ticket, length, body,
                 authorization, status, payload):
        if len(body) > 32768 or len(payload) > 32768:
            self.fail("race request or response exceeds fixture extent")
            return None
        fields = ("Host", "Authorization", "Content-Type", "Content-Length")
        item = {
            "connection": connection, "method": handler.command, "authority": handler.headers["Host"],
            "path": handler.path, "content_type": handler.headers.get("Content-Type", ""), "body": body,
            "authorized": authorization == "Bearer synthetic-x" and len(body) == length
            and handler.headers.get("Content-Length") == str(length)
            and all(len(handler.headers.get_all(name, ())) == 1 for name in fields)
            and handler.headers.get("Transfer-Encoding") is None,
            "head_ns": head_ns, "received_ns": received_ns, "head_ticket": received_ticket,
            "reply_started_ns": None, "reply_finished_ns": None, "reply_ticket": None,
            "reply_status": status, "reply_body": payload,
        }
        with self.server.lock:
            self.append(self.requests, item)
        self.ready.set()
        if self.hold and not self.release.wait(WAIT_SECONDS):
            self.fail("held peer reply timed out")
            return None
        with self.server.lock:
            item["reply_ticket"] = self.ticket() if self.ticket is not None else None
            item["reply_started_ns"] = monotonic_ns()
        return item

    def finished(self, item):
        with self.server.lock:
            item["reply_finished_ns"] = monotonic_ns()


def oracle_peer(peer):
    require(not peer["errors"] and not peer["overflow"], "failed or excessive peer observations")
    accepts = tuple((connection, ticket) for connection, ticket, _ in peer["accepts"])
    requests = tuple(Request(item["connection"], item["head_ticket"], item["reply_ticket"],
                             item["method"], item["authority"], item["path"], item["content_type"],
                             item["body"], item["authorized"], item["reply_status"], item["reply_body"])
                     for item in peer["requests"])
    return Peer(peer["port"], accepts, requests, peer["pending"], peer["unexpected"])


def quiet_interval(before, after):
    require(before == after and not any(after[key] for key in ("errors", "overflow", "unexpected")),
            "peer changed during the zero-send interval")
    return Peer(after["port"], after["accepts"][len(before["accepts"]):],
                after["requests"][len(before["requests"]):], after["pending"] - before["pending"],
                after["unexpected"] - before["unexpected"])


@contextmanager
def observe_peer(peer, *, hold=False, ticket=None):
    observation = PeerObservation(peer, hold=hold, ticket=ticket)
    with peer.connections:
        require(peer.connections.wait_for(lambda: peer.active == 0, timeout=10),
                "prior X peer connection did not drain")
        require(peer.race is None, "overlapping X peer observation")
        peer.race = observation
    try:
        yield observation
    finally:
        observation.unblock()
        with peer.connections:
            idle = peer.connections.wait_for(lambda: peer.active == 0, timeout=10)
            peer.race = None
        require(idle, "race peer workers did not drain")
