"""Private capabilities and bounded loopback observations for the X race."""
from contextlib import contextmanager
import ctypes
import hashlib
import mmap
import os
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
    def __init__(self, stack, work, session, driver, count=2, *, parent=None):
        work.mkdir(mode=0o700)
        self.path = session
        self.directory = os.open(session, os.O_RDONLY | os.O_DIRECTORY | OPEN_FLAGS)
        stack.callback(os.close, self.directory)
        self.identity = private_directory(self.directory)
        require(count in (1, 2), "unsupported native actor count")
        self.driver = driver
        if parent is None:
            self.image = os.open(driver, os.O_RDONLY | OPEN_FLAGS)
            stack.callback(os.close, self.image)
            info = os.fstat(self.image)
            require(stat.S_ISREG(info.st_mode), "driver is not a regular file")
            self.binary = self.binary_identity(info)
            with os.fdopen(os.dup(self.image), "rb") as source:
                digest = hashlib.file_digest(source, "sha256").digest()
            nonce = secrets.token_bytes(32)
        else:
            require(self.identity == parent.identity and driver == parent.driver, "reader uses a different pin")
            self.image, self.binary = parent.image, parent.binary
            digest, nonce = parent.bindings[0].binary_sha256, parent.bindings[0].nonce
        self.check_driver()
        invocation_ids = [secrets.token_bytes(32) for _ in range(count)]
        require(len(set(invocation_ids)) == count and all(any(value) for value in (*invocation_ids, nonce)),
                "invalid invocation bindings")
        self.bindings = tuple(Binding(role, nonce, invocation_ids[role - 1], digest, *self.identity)
                              for role in range(1, count + 1))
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
            header = HEADER.pack(b"NXRAUD01", 1, binding.role, binding.nonce, binding.invocation,
                                 binding.binary_sha256, binding.device, binding.inode, 0, 0, 0, bytes(40))
            require(os.pwrite(fd, header, 0) == len(header), "short race header initialization")

    @staticmethod
    def binary_identity(info):
        return info.st_dev, info.st_ino, info.st_mode, info.st_size, info.st_mtime_ns, info.st_ctime_ns

    def check_driver(self):
        require(self.binary_identity(os.fstat(self.image)) ==
                self.binary_identity(os.stat(self.driver, follow_symlinks=False)) == self.binary,
                "executed driver path changed")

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
        env, fds = self.pin()
        event = self.events[role - 1]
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
        self.check_driver()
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
