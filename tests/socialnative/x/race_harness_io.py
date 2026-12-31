"""Private capabilities and bounded loopback observations for the X race."""
from contextlib import ExitStack, contextmanager
import hashlib
import json
import os
import secrets
import select
import stat
import struct
from threading import Event
from time import monotonic_ns

from race_oracle import Binding


EVENT_BYTES = 192 + 2048 * 160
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
    def __init__(self, stack, name):
        self.name = name
        self.ready, self.child_ready = os.pipe()
        stack.callback(os.close, self.ready)
        stack.callback(os.close, self.child_ready)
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

    def unblock(self):
        if self.released is None:
            self.released = monotonic_ns()
            require(os.write(self.release, b"G") == 1, "checkpoint release failed")

    def check(self):
        require(self.arrived is not None and self.released is not None,
                "incomplete checkpoint handoff")
        readable, _, _ = select.select((self.ready,), (), (), 0)
        require(not readable, "duplicate checkpoint acknowledgement")

    def observation(self):
        return {"name": self.name, "ready_ns": self.arrived, "release_ns": self.released}


class RaceFiles:
    def __init__(self, stack, work, session, driver, count=2):
        work.mkdir(mode=0o700)
        self.path = session
        self.directory = os.open(session, os.O_RDONLY | os.O_DIRECTORY | OPEN_FLAGS)
        stack.callback(os.close, self.directory)
        self.identity = private_directory(self.directory)
        with open(driver, "rb") as image:
            digest = hashlib.file_digest(image, "sha256").digest()
        nonce = secrets.token_bytes(32)
        invocation_ids = [secrets.token_bytes(32) for _ in range(count)]
        require(len(set(invocation_ids)) == count, "duplicate invocation bindings")
        self.bindings = tuple(Binding(role, nonce, invocation_ids[role - 1], digest, *self.identity)
                              for role in range(1, count + 1))
        self.ticket = self.new_file(stack, work / "ticket", 8)
        self.events = tuple(self.new_file(stack, work / f"event-{binding.role}", EVENT_BYTES)
                            for binding in self.bindings)
        for fd, binding in zip(self.events, self.bindings, strict=True):
            header = struct.pack("<8sII32s32s32sQQ", b"NXRAUD01", 1, binding.role,
                                 binding.nonce, binding.invocation, binding.binary_sha256,
                                 binding.device, binding.inode)
            require(os.pwrite(fd, header, 0) == len(header), "short race header initialization")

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
        self.check_file(self.ticket, 8)
        for fd in self.events:
            self.check_file(fd, EVENT_BYTES)
        data = tuple(self.read_exact(fd, EVENT_BYTES) for fd in self.events)
        ticket, = struct.unpack("<Q", self.read_exact(self.ticket, 8))
        require(ticket <= 2048 * len(data), "shared ticket exceeds event capacity")
        return data, ticket


class PeerObservation:
    def __init__(self, server, *, hold=False, response=None):
        self.server = server
        self.hold = hold
        self.response = response
        self.ready = Event()
        self.release = Event()
        self.accepts = []
        self.requests = []
        self.errors = []
        self.release_ns = None

    def append(self, values, value):
        if len(values) < MAX_PEER_EVENTS:
            values.append(value)
        elif len(values) == MAX_PEER_EVENTS:
            values.append("overflow")

    def accept(self):
        with self.server.lock:
            self.append(self.accepts, monotonic_ns())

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
                    "requests": tuple(dict(item) for item in self.requests if isinstance(item, dict)),
                    "overflow": len(self.requests) > MAX_PEER_EVENTS,
                    "errors": tuple(self.errors), "pending": len(self.server.script or ()),
                    "unexpected": self.server.unexpected, "hold": self.hold,
                    "release_ns": self.release_ns}


@contextmanager
def observe_peer(peer, *, hold=False, response=None):
    observation = PeerObservation(peer, hold=hold, response=response)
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


def peer_exchange(handler, observation, length, body, authorization, reply):
    server = handler.server
    payload = json.dumps(reply).encode() if isinstance(reply, dict) else b""
    item = {
        "method": handler.command, "authority": handler.headers["Host"], "path": handler.path,
        "content_type": handler.headers.get("Content-Type", ""), "body": body,
        "authorized": authorization == "Bearer synthetic-x", "received_ns": monotonic_ns(),
        "reply_started_ns": None, "reply_finished_ns": None, "reply_status": 200,
        "reply_body": payload,
    }
    with server.lock:
        observation.append(observation.requests, item)
    header_names = ("Host", "Authorization", "Content-Type", "Content-Length")
    try:
        request_fields = json.loads(body, object_pairs_hook=list)
    except (ValueError, UnicodeError):
        request_fields = None
    if (len(body) != length or reply != observation.response or not isinstance(reply, dict)
            or item["method"] != "POST" or item["authority"] != "api.x.com"
            or item["path"] != "/2/tweets" or item["content_type"] != "application/json"
            or not item["authorized"] or request_fields != [("text", "Hi")]
            or any(len(handler.headers.get_all(name, ())) != 1 for name in header_names)
            or handler.headers.get("Transfer-Encoding") is not None):
        observation.fail("unexpected request or scripted response")
        handler.send_error(500)
        return
    observation.ready.set()
    if observation.hold and not observation.release.wait(WAIT_SECONDS):
        observation.fail("held peer reply timed out")
        return
    with server.lock:
        item["reply_started_ns"] = monotonic_ns()
    handler.send_response(200)
    handler.send_header("Content-Type", "application/json")
    handler.send_header("Content-Length", str(len(payload)))
    handler.end_headers()
    handler.wfile.write(payload)
    with server.lock:
        item["reply_finished_ns"] = monotonic_ns()
