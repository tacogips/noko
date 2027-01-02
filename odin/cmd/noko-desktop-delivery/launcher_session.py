"""Owner side of the private managed launch channel and physical join."""

from contextlib import ExitStack
import hashlib
import os
import re
import secrets
import select
import socket
import stat
import struct
import time

import launcher_darwin as darwin
from launcher_receipt import MAX_RECORD, pin_bytes

MAGIC = b"NOKOLCH1"
HEADER = struct.Struct(">8sBH")
LAUNCH, CHALLENGE, ACK, STOP, JOINED, ATTACHED = range(1, 7)
START_NS = 5_000_000_000
STOP_NS = 3_000_000_000
POLL_NS = 100_000_000
MAX_PAYLOAD = 593
DIRECTORY = stat.S_IFDIR | 0o755
IMAGE = stat.S_IFREG | 0o755
NODES = ("Noko.app", "Contents", "MacOS", "noko-app", "noko")
# Wire contract of desktopdelivery/local/records_darwin.odin.
BUNDLE_FORMAT = b"noko-desktop-bundle/v1"
TREE_FORMAT = b"noko-desktop-tree/v1"
TREE_PREFIX = struct.pack(">I", len(TREE_FORMAT)) + TREE_FORMAT
MEMBER_FACTS = struct.Struct(">IIIQ32s")
MAX_VERSION = 128
MEMBER_LIMITS = {2: darwin.MAX_IMAGE, 3: MAX_RECORD, 4: 16 * 1024 * 1024}
VERSION_NUMBER = rb"(?:0|[1-9][0-9]{0,8})"
VERSION_IDENTIFIERS = rb"[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*"
VERSION = re.compile(
    rb"\.".join((VERSION_NUMBER,) * 3) +
    rb"(?:-(" + VERSION_IDENTIFIERS + rb"))?(?:\+" + VERSION_IDENTIFIERS + rb")?"
)
LAYOUT = (
    (b"Contents", 1, 0, 0o755),
    (b"Contents/Info.plist", 3, 0, 0o644),
    (b"Contents/MacOS", 1, 0, 0o755),
    (b"Contents/MacOS/noko", 2, 1, 0o755),
    (b"Contents/MacOS/noko-app", 2, 0, 0o755),
    (b"Contents/MacOS/noko-storage", 2, 2, 0o755),
    (b"Contents/Resources", 1, 0, 0o755),
    (b"Contents/Resources/NokoAppIcon.icns", 4, 0, 0o644),
)


def random_nonzero(size):
    while True:
        value = secrets.token_bytes(size)
        if any(value):
            return value


def pack(kind, payload):
    if len(payload) > MAX_PAYLOAD:
        raise ValueError("oversized launch frame")
    return HEADER.pack(MAGIC, kind, len(payload)) + payload


class Clock:
    def __init__(self, sample):
        self.sample = sample
        self.prior = 0

    def now(self):
        now = self.sample()
        if not 0 < now <= 2**64 - 1 - START_NS or now < self.prior:
            raise ValueError("invalid launch clock")
        self.prior = now
        return now


class Channel:
    def __init__(self, sock, clock, cut):
        self.sock, self.clock, self.cut = sock, clock, cut
        self.sock.setsockopt(socket.SOL_SOCKET, 0x1022, 1)  # SO_NOSIGPIPE
        self.sock.setblocking(False)

    def _ready(self, events, deadline):
        remaining = deadline - self.clock.now()
        if remaining <= 0:
            return False
        poll = select.poll()
        poll.register(self.sock, events)
        try:
            ready = poll.poll((min(POLL_NS, remaining) + 999_999) // 1_000_000)
        except InterruptedError:
            return False
        if ready and ready[0][1] & (select.POLLERR | select.POLLNVAL):
            raise ValueError("launch channel failed")
        return bool(ready)

    def more(self, deadline):
        return self._ready(select.POLLIN, deadline)

    def transfer(self, data, deadline, writing=False):
        at = 0
        while at < len(data):
            self.cut()
            if self.clock.now() >= deadline:
                raise ValueError("launch transfer timed out")
            if not self._ready(select.POLLOUT if writing else select.POLLIN, deadline):
                continue
            if self.clock.now() >= deadline:
                raise ValueError("launch transfer timed out")
            self.cut()
            try:
                if writing:
                    count = self.sock.send(memoryview(data)[at:])
                else:
                    count = self.sock.recv_into(memoryview(data)[at:])
            except (InterruptedError, BlockingIOError):
                continue
            if count <= 0:
                raise ValueError("launch channel closed mid-frame")
            at += count
        if self.clock.now() >= deadline:
            raise ValueError("launch transfer timed out")

    def send(self, kind, payload, deadline):
        self.transfer(pack(kind, payload), deadline, writing=True)

    def read(self, kinds, size, deadline):
        header = bytearray(HEADER.size)
        self.transfer(header, deadline)
        magic, kind, actual = HEADER.unpack(header)
        if magic != MAGIC or kind not in kinds or actual != size:
            raise ValueError("invalid launch frame")
        payload = bytearray(size)
        self.transfer(payload, deadline)
        return kind, bytes(payload)

    def reject_pending(self):
        try:
            self.sock.recv(1, socket.MSG_PEEK)
        except BlockingIOError:
            return
        raise ValueError("expected a live channel at the frame boundary")


def bundle_roles(record, pin):
    """Extract the exact ordered role evidence from a native-validated sidecar."""
    selected = pin_bytes(pin)
    if not 0 < len(record) <= MAX_RECORD:
        raise ValueError("invalid bundle record size")
    if hashlib.sha256(record).digest() != selected[16:]:
        raise ValueError("bundle record digest changed")
    at = 0

    def take(size):
        nonlocal at
        if size < 0 or at + size > len(record):
            raise ValueError("truncated bundle record")
        value = record[at:at + size]
        at += size
        return value

    def field(limit):
        size = int.from_bytes(take(4), "big")
        if not 0 < size <= limit:
            raise ValueError("invalid bundle record field size")
        return take(size)

    if field(32) != BUNDLE_FORMAT:
        raise ValueError("invalid bundle format")
    if take(16) != selected[:16]:
        raise ValueError("bundle generation differs from selected pin")
    if not any(take(32)):
        raise ValueError("invalid bundle build digest")
    version = VERSION.fullmatch(field(MAX_VERSION))
    if version is None:
        raise ValueError("invalid bundle version")
    prerelease = version.group(1) or b""
    if any(len(part) > 1 and part.startswith(b"0") and part.isdigit()
           for part in prerelease.split(b".")):
        raise ValueError("invalid bundle prerelease")
    if not any(take(8)):
        raise ValueError("invalid bundle build number")
    tree_start = at
    if int.from_bytes(take(4), "big") != len(LAYOUT):
        raise ValueError("invalid bundle inventory")
    roles = {}
    for leaf, kind, role, mode in LAYOUT:
        name = field(255)
        actual_kind, actual_role, actual_mode, length, digest = MEMBER_FACTS.unpack(take(MEMBER_FACTS.size))
        if (name, actual_kind, actual_role, actual_mode) != (leaf, kind, role, mode):
            raise ValueError("invalid bundle member")
        if kind == 1:
            if length or any(digest):
                raise ValueError("invalid bundle directory facts")
        elif not 0 < length <= MEMBER_LIMITS[kind] or not any(digest):
            raise ValueError("invalid bundle file facts")
        if kind == 2:
            roles[role] = (length, digest)
    expected_tree = hashlib.sha256(TREE_PREFIX + record[tree_start:at]).digest()
    tree_digest = take(32)
    if not any(tree_digest) or tree_digest != expected_tree or at != len(record):
        raise ValueError("invalid bundle tail")
    return roles


class Product:
    def __init__(self, run, receipt, sample, stop):
        self.run, self.receipt = run, receipt
        self.clock = Clock(sample)
        self.stop = stop
        self.pins = ExitStack()
        self.nodes = []
        self.digests = []
        self.pid = 0
        self.wait = None
        self.fenced = False
        self.joined = False
        self.attached = False
        self.birth = 0
        self.parent = os.getpid()
        self.parent_birth = 0
        self.deadline = 0
        self.stop_deadline = None

    def pin(self):
        run = self.run
        device = darwin.sample(run.install_fd).device
        modes = (DIRECTORY, DIRECTORY, DIRECTORY, IMAGE, IMAGE)
        parent = run.install_fd
        for leaf, mode in zip(NODES, modes):
            fd, held = darwin.open_node(self.pins, parent, leaf, mode, device)
            self.nodes.append((parent, leaf, fd, mode, held))
            if mode == DIRECTORY:
                parent = fd
        deadline = self.clock.now() + START_NS

        def tick():
            if self.stop() or self.clock.now() >= deadline:
                raise ValueError("launch image observation stopped")

        generation = self.receipt.state.current[:32]
        with ExitStack() as stack:
            box, _ = darwin.open_node(stack, run.workspace_fd, "stage-" + generation,
                                      stat.S_IFDIR | 0o700, device)
            fd, before = darwin.open_node(stack, box, "bundle.record", stat.S_IFREG | 0o600, device)
            if not 0 < before.size <= MAX_RECORD:
                raise ValueError("bundle record exceeds size limit")
            record = b"".join(darwin.read_file(fd, before.size, tick))
            darwin.checked_node(box, "bundle.record", fd, stat.S_IFREG | 0o600,
                                device, before.stable())
        roles = bundle_roles(record, self.receipt.state.current)
        for role, (_, _, fd, _, held) in enumerate(self.nodes[3:]):
            digest = darwin.image_digest(fd, held.size, tick)
            if (held.size, digest) != roles[role]:
                raise ValueError("installed image differs from approved role")
            self.digests.append(digest)
        tick()
        self.current()

    @property
    def path(self):
        return os.fsencode(self.run.path / "install/Noko.app/Contents/MacOS/noko-app")

    def current(self):
        self.run._roots_current()
        device = darwin.sample(self.run.install_fd).device
        for parent, leaf, fd, mode, pin in self.nodes:
            darwin.checked_node(parent, leaf, fd, mode, device, pin.stable())
        if len(self.path) >= darwin.PATH_CAP or darwin.fd_path(self.nodes[3][2]) != self.path:
            raise ValueError("installed app path changed")

    def _frame(self, nonce):
        state = self.receipt.state.wire()
        run = self.run
        return (run.caller + run.run + nonce + bytes.fromhex(self.receipt.transaction) +
                b"".join(run._root_ids[name] for name in ("run", "workspace", "install", "home")) +
                struct.pack(">IIIQQQH", os.geteuid(), self.parent, self.pid, self.parent_birth,
                            self.birth, self.deadline, len(state)) + state +
                b"".join(node[4].identity() for node in self.nodes[:3]) +
                b"".join(node[4].stable() + digest
                         for node, digest in zip(self.nodes[3:], self.digests)))

    def _live_child(self):
        self.current()
        if (self.stop() or self.clock.now() >= self.deadline or
                darwin.process(self.parent)[2] != self.parent_birth or
                darwin.process(self.pid) != (self.parent, self.pid, self.birth) or
                darwin.process_path(self.pid) != self.path):
            raise ValueError("managed child identity or startup time changed")

    def execute(self):
        run = self.run
        with ExitStack() as io:
            owner, peer = socket.socketpair()
            io.enter_context(owner)
            io.enter_context(peer)
            null = os.open(os.devnull, os.O_RDWR | os.O_CLOEXEC)
            io.callback(os.close, null)
            channel = Channel(owner, self.clock, self._live_child)
            nonce = random_nonzero(16)
            self.parent_birth = darwin.process(self.parent)[2]
            self.current()
            self.deadline = self.clock.now() + START_NS
            if self.stop():
                raise ValueError("managed start cancelled")
            darwin.spawn_product(self, self.path, run._product_env, [
                (null, 0), (null, 1), (null, 2), (run.workspace_fd, 3), (run.install_fd, 4),
                (peer.fileno(), 5), (run.run_fd, 6),
            ], run._dir_fds["scratch"])
            peer.close()
            _, _, self.birth = darwin.process(self.pid)
            self._live_child()
            payload = self._frame(nonce)
            binding = nonce + hashlib.sha256(pack(LAUNCH, payload)).digest()
            channel.send(LAUNCH, payload, self.deadline)
            _, response = channel.read((CHALLENGE,), 80, self.deadline)
            if not secrets.compare_digest(response[:48], binding) or not any(response[48:]):
                raise ValueError("invalid launch challenge")
            channel.reject_pending()
            proof = random_nonzero(32)
            channel.send(ACK, response + proof, self.deadline)
            self.current()
            channel.cut = self.current
            self._supervise(channel, binding + proof)

    def _supervise(self, channel, binding):
        while True:
            self.current()
            now = self.clock.now()
            if self.stop_deadline is not None and now >= self.stop_deadline:
                raise ValueError("clean drain grace expired")
            if self.stop() and self.stop_deadline is None:
                self.stop_deadline = now + STOP_NS
                channel.send(STOP, binding, self.stop_deadline)
            if not channel.more(min(now + POLL_NS, self.stop_deadline or now + POLL_NS)):
                if self.reaped():
                    raise ValueError("managed child exited without acknowledgement")
                continue
            deadline = min(now + STOP_NS, self.stop_deadline or now + STOP_NS)
            kind, reply = channel.read((JOINED, ATTACHED), len(binding), deadline)
            if not secrets.compare_digest(reply, binding):
                raise ValueError("invalid drain acknowledgement")
            self.attached = kind == ATTACHED
            self.stop_deadline = deadline
            while self.clock.now() < deadline:
                if not channel.more(deadline):
                    continue
                try:
                    if channel.sock.recv(1) != b"":
                        raise ValueError("trailing launch data")
                except (BlockingIOError, InterruptedError):
                    continue
                self.joined = kind == JOINED
                return
            raise ValueError("channel did not close after final frame")

    def reaped(self):
        if self.wait is None and self.pid:
            found, status = os.waitpid(self.pid, os.WNOHANG)
            if found == self.pid:
                self.wait = status
        return self.wait is not None

    def physical_join(self):
        return self.reaped() and darwin.group_gone(self.pid)
