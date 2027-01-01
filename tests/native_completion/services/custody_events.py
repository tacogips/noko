"""Independent grammar and prefix for the private custody event stream."""

from dataclasses import dataclass, field, replace
import errno
import fcntl
from functools import lru_cache
from hashlib import sha256
import os
import select
import stat
import struct
import sys

from custody_itf import InvalidEvidence, N, require, wire_label
from custody_types import Event, Result, Stimulus, Store


LANES = {1: ("D", "X", "Y", 61, 4808), 2: ("E", "L", "X", 60, 5869)}
LOCAL = "Local return-pipe effects only."
INIT = "Initialization is unobserved."
UNSUPPORTED = "No local endpoint observation for this input."
BLOCKED = "Local custody is open after an unsupported effect."
TOKENS = {name: index for index, name in enumerate(
    ("control", "R", "W", "T", "C", "A", "B", "sentinel", "stray"))}
SHAPES = ("one", "maximum")
STEPS = ("setupProbe", "allocate", "configure", "lift", "dropW", "spawn", "dropT", "adopt",
         "send", "dropC", "exit", "wait", "read", "eof", "decode", "dropR")
G, F, S, CLO = fcntl.F_GETFD, fcntl.F_GETFL, fcntl.F_SETFD, fcntl.FD_CLOEXEC
NB, WR = os.O_NONBLOCK, os.O_WRONLY
DARWIN = sys.platform == "darwin"
EMPTY = sha256(b"").digest()
ARM = hasattr(select, "kqueue") or hasattr(os, "pidfd_open")
WAITID = hasattr(os, "waitid") and hasattr(os, "WNOWAIT")


@dataclass(frozen=True, slots=True)
class History:
    next_op: str | None = "setupProbe"
    started: bool = False
    blocked: bool = False
    held: dict = field(default_factory=dict)
    configured: bool = False
    adopted: bool = False
    pid: int | None = None
    released: bool = False
    waited: bool = False
    shape: str = N
    wire: bytes = b""
    read: int = 0
    gated: bool = False
    decoded: bool = False
    refused: bool = False


@dataclass(frozen=True, slots=True)
class Prefix:
    serial: int = 0
    identity: int | None = None
    delivery: History = field(default_factory=History)
    export: History = field(default_factory=History)
    window: tuple[int, int] | None = None

    def lane(self, edge):
        return self.delivery if edge == 1 else self.export

    def update(self, edge, lane):
        return replace(self, **{"delivery" if edge == 1 else "export": lane})


def _label(op, edge, actor, *, handle=N, source=N, cause=N, shape=N, site=None,
           progress=N, target=N):
    return Stimulus(op, edge, actor, handle, source, cause, shape,
                    op if site is None else site, N, progress, target)


_PARKS = frozenset((
    _label("freezeX", 0, "X", source="A"),
    _label("measure", 0, "Y", source="A"),
    _label("finishY", 0, "Y", source="A"),
    _label("manifest", 0, "X", source="A"),
    _label("after", 0, "X", source="A"),
    _label("removeX", 0, "X"),
    _label("log", 0, "L", source="A"),
))


def _request(last, lane):
    edge, op = last.edge, last.op
    _, parent, child, slot, _ = LANES[edge]
    cause, shape, progress = N, N, N
    actor = child if op in ("adopt", "send", "dropC", "exit") else parent
    handle = {"lift": "T", "dropW": "W", "spawn": "T", "dropT": "T",
              "adopt": "C", "send": "C", "dropC": "C", "read": "R",
              "eof": "R", "decode": "R", "dropR": "R"}.get(op, N)
    source = "A" if op in ("spawn", "adopt", "send", "exit", "wait", "read") else N
    target = {"exit": "zero", "wait": "zero", "eof": "positiveRead"}.get(op, N)

    if op == "read" and not lane.read and last.shape == lane.shape and lane.shape in SHAPES:
        if lane.next_op == "exit" and last == _label(
            op, edge, parent, handle="R", source="A", shape=lane.shape, site="exit", progress="complete",
        ):
            return op, "live", lane.shape, "complete"
        if lane.next_op == "read" and last == _label(
            op, edge, parent, handle="R", source="B", cause="wrongObject",
            shape=lane.shape, progress="complete",
        ):
            return op, "wrongObject", lane.shape, "complete"
    if op != lane.next_op:
        return None
    if op == "setupProbe":
        target = f"slot{slot}"
        cause = last.cause
        if cause not in (N, f"occupied{slot}", "probeError"):
            return None
    if op in ("send", "read", "decode"):
        shape = last.shape
        if shape not in SHAPES or (op != "send" and shape != lane.shape):
            return None
    if op == "read":
        progress = last.progress
        if progress != "complete" and not (shape == "maximum" and progress == "partial" and not lane.read):
            return None
    if last != _label(op, edge, actor, handle=handle, source=source, cause=cause,
                      shape=shape, progress=progress, target=target):
        return None
    return op, "occupied" if cause.startswith("occupied") else cause, N if op == "decode" else shape, progress


def select_cut(last, prefix):
    """Select support from the validated label and prior cuts, before looking at actual."""
    wire_label(last)
    if last.op == "init":
        return INIT, prefix
    if last.edge == 0:
        if last not in _PARKS:
            for edge in LANES:
                lane = prefix.lane(edge)
                if lane.started and not lane.blocked:
                    prefix = prefix.update(edge, replace(lane, blocked=True))
        return UNSUPPORTED, prefix
    lane = prefix.lane(last.edge)
    if lane.blocked:
        return BLOCKED, prefix
    if _request(last, lane) is not None:
        return LOCAL, prefix
    _, parent, child, _, _ = LANES[last.edge]
    parked = (
        lane.next_op == "send" and last in (
            _label("execCheck", last.edge, child, handle="C"),
            _label("parentCheck", last.edge, child, handle="C", source="A"),
        ) or lane.next_op == "read" and last == _label(
            "group", last.edge, parent, source="A", target="zero/assured",
        )
    )
    if lane.started and not parked:
        prefix = prefix.update(last.edge, replace(lane, blocked=True))
    return UNSUPPORTED, prefix


@lru_cache(maxsize=4)
def _vector(edge, shape):
    """Pack synthetic frames from the reviewed wire layout, independently of the writer."""
    def path(raw):
        return struct.pack(">H", len(raw)) + raw

    def word(value):
        return value.to_bytes(16, "big", signed=True)

    def image(name, inode, pin):
        identity = (19, inode, 0o100700, os.geteuid(), 20, 1, 23, -1, 217, 0)
        return name + b"".join(map(word, identity)) + pin * 32

    if shape == "maximum":
        paths = [b"/" + b"/".join(bytes((letter,)) * n for n in (255, 255, 255, 254))
                 for letter in b"wtcs"]
        parent, extent = 2147483647, 16777216
    else:
        paths = (b"/w", b"/t/\xff", b"/c", b"/s")
        parent, extent = 900, 151
    workspace, tool, command, script = map(path, paths)
    tool_ids = word(101) + word(102)
    body = (workspace + word(100) + tool_ids + tool + b"M" * 32
            + image(command, 305, b"c") + image(script, 306, b"d")
            + struct.pack(">II", parent, parent)
            + b"".join(bytes((n,)) * 32 for n in range(17, 21))
            + struct.pack(">I", extent) + b"i" * 32 + b"a" * 32 + b"b" * 32)
    if edge == 2:
        body += tool_ids + tool + struct.pack(">I", parent)
    return struct.pack(">4sBBH", b"NKPR", 1, edge, len(body)) + body


def validate_event(event):
    require(type(event) is Event, "event type")
    try:
        Event.__post_init__(event)
    except (AttributeError, ValueError) as exc:
        raise InvalidEvidence("invalid event fields") from exc
    require(event.serial > 0, "nonpositive event serial")
    require(event.owner in ("parent", "child") and event.handle in TOKENS, "event identity")


class _Batch:
    """Consume one event at a time and bind every raw field."""

    def __init__(self, events, prefix):
        self.events = events
        self.index = 0
        self.serial = prefix.serial
        self.identity = prefix.identity
        self.window = prefix.window
        self.edge = 0

    def peek(self):
        require(self.index < len(self.events), "missing required raw evidence")
        event = self.events[self.index]
        validate_event(event)
        return event

    def take(self, op, handle="control", *, owner="parent", fd=None, q=None, r=None, error=None, digest=None):
        event = self.peek()
        require((event.operation, event.handle) == (op, handle),
                "missing, surplus or out-of-order raw operation " + op)
        require(event.serial == self.serial + 1, "missing, duplicate or reordered event serial")
        require(event.edge == self.edge, "cross-edge event")
        identity = event.generation >> 8
        token = (identity << 8) | (self.edge << 4) | TOKENS[handle]
        require(identity > 0 and event.generation == token and self.identity in (None, identity),
                "foreign event generation")
        require(event.owner == owner, "raw event owner")
        require((event.fd, event.requested, event.returned, event.error, event.digest)
                == (fd, q, r, error, digest), "unexpected raw effect " + op)
        self.identity = identity
        self.serial = event.serial
        self.index += 1

    def finish(self, prefix):
        require(self.index == len(self.events), "surplus raw evidence")
        return replace(prefix, serial=self.serial, identity=self.identity, window=None)

    def budget(self, owner="parent"):
        deadline = self.peek().requested
        require(deadline is not None and 0 < deadline < 2**63, "invalid endpoint deadline")
        if self.window is not None:
            before, after = self.window
            require(before + 999_999_000 <= deadline <= after + 1_000_001_000,
                    "endpoint deadline outside invocation")
        self.take("endpoint.deadlineNs", owner=owner, q=deadline)

    def check(self, owner="parent"):
        self.take("endpoint.cancelled", owner=owner, r=0)

    def wait(self, handle):
        budget = self.peek().requested
        require(budget is not None and 0 < budget <= 45_000_000_000, "invalid child wait budget")
        self.take("fixture.wait.enter", handle, q=budget)
        self.take("fixture.wait.exit", handle, r=0)


class _LaneCut:
    def __init__(self, batch, edge, history):
        self.b = batch
        self.b.edge = edge
        self.edge = edge
        self.name, _, _, self.slot, self.cap = LANES[edge]
        self.history = history
        self.held = dict(history.held)
        self.cells = {}
        self.take = batch.take

    def claim(self, handle=N, **atoms):
        for field, atom in atoms.items():
            self.cells[self.name, handle, field] = atom, N, N

    def fd(self, handle):
        require(handle in self.held, "missing descriptor prefix " + handle)
        return self.held[handle][0]

    def bind(self, handle, fd, digest):
        require(digest is not None, "missing descriptor identity " + handle)
        require(handle not in self.held, "repeated descriptor acquisition " + handle)
        if handle in ("R", "W"):
            require(fd is not None and fd > 2 and fd not in (60, 61), "invalid pipe descriptor")
            require(all(fd != stored_fd for stored_fd, _ in self.held.values()), "aliased pipe descriptor")
        else:
            require(fd == self.slot, "wrong descriptor slot")
        if handle in ("W", "T", "C") and "R" in self.held:
            require(digest != self.held["R"][1], "reader identity equals writer identity")
        predecessor = {"T": "W", "C": "T"}.get(handle)
        if predecessor is not None:
            require(predecessor in self.held and self.held[predecessor][1] == digest,
                    "writer identity drift " + handle)
        self.held[handle] = fd, digest

    def sample(self, handle, *, acquire=False, configured=True, cloexec=True, wrote=False):
        owner = "child" if handle == "C" else "parent"
        if acquire:
            identity = self.b.peek()
            self.bind(handle, identity.fd, identity.digest)
        fd, digest = self.fd(handle), self.held[handle][1]
        flags = (0 if handle == "R" else WR) | (NB if configured else 0)
        # Darwin adds this raw file status bit to the child end after its write.
        if DARWIN and wrote and handle == "C":
            flags |= 0x10000
        self.take("sample.identity", handle, owner=owner, fd=fd, digest=digest)
        self.take("sample.F_GETFL", handle, owner=owner, fd=fd, r=flags)
        self.take("sample.F_GETFD", handle, owner=owner, fd=fd, r=CLO if cloexec else 0)
        self.claim(handle, life="owned", number="original",
                   nonblocking="yes" if configured else N, cloexec="yes" if cloexec else N)

    def close(self, handle, *, phase="endpoint", configured=True, cloexec=True, wrote=False):
        fd = self.fd(handle)
        owner = "child" if handle == "C" else "parent"
        self.sample(handle, configured=configured, cloexec=cloexec, wrote=wrote)
        self.take(phase + ".close.attempt", handle, owner=owner, fd=fd)
        self.take(phase + ".close", handle, owner=owner, fd=fd, r=0)
        self.take("sample.afterClose", handle, owner=owner, fd=fd, error="EBADF")
        del self.held[handle]
        self.claim(handle, life="released", number="free", nonblocking=N, cloexec=N,
                   attempted="yes", closePhase="settled")

    def pid(self, handle):
        pid = self.b.peek().returned
        require(pid is not None and 0 < pid <= 2**31 - 1, "invalid child PID")
        self.take("fixture.spawn", handle, r=pid)
        return pid

    def probe(self, cause):
        if cause == "occupied":
            digest = self.b.peek().digest
            require(digest is not None, "missing collision identity")
            self.take("fixture.collision", "sentinel", fd=self.slot, digest=digest)
        self.take("endpoint.prepare.enter")
        if cause == "occupied":
            self.take("endpoint.setupProbe", fd=self.slot, q=G, r=CLO)
            self.take("endpoint.prepare.exit", error="RuntimeError")
            self.take("fixture.sentinelIntact", "sentinel", fd=self.slot, digest=digest)
            self.claim(setup="occupied")
        elif cause == "probeError":
            error = f"OSError:{errno.EIO}"
            self.take("fixture.probeError", fd=self.slot, q=G, error="EIO")
            self.take("endpoint.setupProbe", fd=self.slot, q=G, error=error)
            self.take("endpoint.prepare.exit", error=error)
            self.claim(setup="error")
        else:
            self.take("endpoint.setupProbe", fd=self.slot, q=G, error=f"OSError:{errno.EBADF}")
            self.claim(setup="free")
            return "absent"
        return "refused"

    def frame(self, size, digest):
        candidates = [(name, wire) for name in SHAPES if len(wire := _vector(self.edge, name)) == size
                      and sha256(wire).digest() == digest]
        require(len(candidates) == 1, "independent wire vector")
        return candidates[0]

    def send(self, shape):
        take = self.take
        take("endpoint.send.enter", "C", owner="child", fd=self.slot)
        self.b.budget("child")
        self.b.check("child")
        entry = self.b.peek()
        measured_shape, wire = self.frame(entry.requested, entry.digest)
        require(measured_shape == shape, "written shape differs from stimulus")
        digest = sha256(wire).digest()
        take("endpoint.send.decode.enter", "C", owner="child", q=len(wire), digest=digest)
        take("endpoint.send.decode.exit", "C", owner="child", r=0)
        self.b.check("child")
        take("endpoint.write.enter", "C", owner="child", fd=self.slot, q=len(wire), digest=digest)
        take("endpoint.write.exit", "C", owner="child", fd=self.slot, r=len(wire), digest=digest)
        self.b.check("child")
        self.claim(sendCount="1", fullWrite="yes", stream=measured_shape, streamSource="A")
        return wire

    def exit(self):
        take, pid = self.take, self.history.pid
        if ARM:
            fd = None
            if not hasattr(select, "kqueue"):
                fd = self.b.peek().fd
                require(fd is not None and fd > 2 and fd not in (60, 61)
                        and fd not in (number for number, _ in self.held.values()), "invalid pidfd")
            take("fixture.exit.arm", "A", fd=fd, r=pid)
        take("fixture.child.exitAck", "A", owner="child", r=0)
        take("fixture.child.controlEOF", "A")
        if not ARM:
            return None
        take("fixture.exit.observed", "A", r=pid)
        self.claim(childState="exited")
        if WAITID:
            take("fixture.exit.waitid", "A", q=os.CLD_EXITED, r=0)
            self.claim(kernelStatus="zero")
        return "ok"

    def challenge(self, cause):
        take, lane = self.take, self.history
        wrong = cause == "wrongObject"
        require(lane.pid is not None and lane.waited == wrong and lane.released == wrong,
                "refusal lacks child prerequisite")
        token, pid = "A", lane.pid
        if wrong:
            token, pid = "B", self.pid("B")
            require(pid != lane.pid, "wrong-object PID aliases A")
            self.b.wait("B")
        fd = self.fd("R")
        take("endpoint.receive.registeredStatus", "A", r=0 if wrong else None)
        take("endpoint.receive.enter", token, fd=fd, r=pid)
        take("fixture.readTrapArmed", "R", fd=fd)
        self.b.budget()
        take("endpoint.receive.exit", token, fd=fd, error="RuntimeError")
        take("endpoint.receive.invalidated", "A")
        take("fixture.readTrapUntouched", "R", fd=fd, r=0)
        self.sample("R")
        self.claim(receiveCount="0", receiveObject=N, ioObserved=N)

    def chunk(self, progress):
        take, lane = self.take, self.history
        fd, wire, offset = self.fd("R"), lane.wire, lane.read
        require(lane.waited and lane.pid is not None and 0 <= offset < len(wire),
                "read lacks waited writer or unread bytes")
        first = offset == 0
        if first:
            take("endpoint.receive.enter", "A", fd=fd, r=lane.pid)
            self.b.budget()
            self.b.check()
            self.claim(receiveObject="A", receiveCount="1", ioObserved="yes")
        requested = self.cap + 1 - offset
        take("endpoint.read.enter", "R", fd=fd, q=requested)
        split = self.b.peek().operation == "fixture.readLimit"
        if split:
            require(first and len(wire) == self.cap, "unexpected read limit")
            take("fixture.readLimit", "R", fd=fd, q=17)
        count = self.b.peek().returned
        limit = 17 if split else requested
        require(count is not None and 0 < count <= limit and offset + count <= len(wire),
                "invalid read extent")
        extent = offset + count
        require(count == 17 if split else extent == len(wire), "unexpected read extent")
        measured_progress = "complete" if extent == len(wire) else "partial"
        candidates = [name for name in SHAPES if _vector(self.edge, name).startswith(wire[:extent])]
        require(candidates == [lane.shape], "nonunique read shape")
        take("endpoint.read.exit", "R", fd=fd, q=limit, r=count,
             digest=sha256(wire[offset:extent]).digest())
        self.b.check()
        self.b.check()
        require(measured_progress == progress, "read progress differs from stimulus")
        self.claim(readShape=candidates[0], readProgress=measured_progress, receiveSource="A")
        return extent

    def eof(self):
        lane, take = self.history, self.take
        require(lane.wire and lane.read == len(lane.wire) and not lane.gated, "EOF lacks completed fresh read")
        fd, requested = self.fd("R"), self.cap + 1 - lane.read
        require(requested > 0, "nonpositive EOF request")
        take("endpoint.read.enter", "R", fd=fd, q=requested)
        take("endpoint.read.exit", "R", fd=fd, q=requested, r=0, digest=EMPTY)
        self.b.check()
        self.b.check()
        take("endpoint.frameGate", "R", fd=fd, r=lane.read, digest=sha256(lane.wire).digest())
        self.claim(eof="yes", frameGate="real", streamAccepted="yes")

    def decode(self):
        lane, fd = self.history, self.fd("R")
        require(lane.gated and not lane.decoded, "decode lacks continuous frame gate")
        self.take("endpoint.receive.decode.enter", "R", fd=fd, q=len(lane.wire))
        self.take("endpoint.receive.decode.exit", "R", fd=fd, r=0)
        self.b.check()
        self.claim(decoded="yes", decodedSource="A")


def measure(last: Stimulus, events: tuple[Event, ...], prefix: Prefix) -> tuple[Store, Result | None, Prefix]:
    """Validate a selected cut and return a candidate prefix without modifying its owner."""
    wire_label(last)
    require(last.edge in LANES, "local cut edge")
    require(type(events) is tuple and 0 < len(events) <= 256, "missing required raw evidence or event bound")
    lane = prefix.lane(last.edge)
    command = _request(last, lane)
    require(not lane.blocked and command is not None, "missing supported prefix")
    op, cause, shape, progress = command
    batch = _Batch(events, prefix)
    cut = _LaneCut(batch, last.edge, lane)
    take, slot = cut.take, cut.slot
    updates = {}
    next_op = STEPS[STEPS.index(op) + 1] if op != "dropR" else None
    result = "ok"

    match op:
        case "setupProbe":
            result = cut.probe(cause)
            updates["started"] = True
            if result == "refused":
                next_op = None
        case "allocate":
            for handle in ("R", "W"):
                fd = batch.peek().fd
                take("endpoint.allocate", handle, fd=fd, r=fd)
                cut.sample(handle, acquire=True, configured=False)
                require(cut.fd(handle) == fd, "allocation and sample descriptor differ")
        case "configure":
            for handle in ("R", "W"):
                fd = cut.fd(handle)
                take("endpoint.configure.setBlocking", handle, fd=fd, q=0, r=0)
                take("endpoint.configure.getBlocking", handle, fd=fd, r=0)
                take("endpoint.configure.fcntl", handle, fd=fd, q=G, r=CLO)
            cut.sample("R")
            cut.sample("W")
            updates["configured"] = True
        case "lift":
            take("endpoint.lift", "W", fd=cut.fd("W"), q=slot, r=slot)
            cut.sample("T", acquire=True)
        case "dropW":
            cut.close("W")
            cut.sample("R")
            cut.sample("T")
            take("endpoint.prepare.exit", r=0)
            take("endpoint.passFd", "T", fd=slot, r=1)
        case "spawn":
            cut.sample("T")
            take("fixture.spawn.passFd", "T", fd=slot, q=1)
            updates["pid"] = cut.pid("A")
            cut.sample("C", acquire=True, cloexec=False)
            cut.claim(spawnCount="1", spawnPass="sole")
            result = None
        case "dropT":
            take("endpoint.spawned.enter", "A")
            take("endpoint.spawned.binding", "A", r=lane.pid)
            take("endpoint.transferDebt", "T", fd=slot, r=1)
            cut.close("T")
            take("endpoint.spawned.exit", "A", r=0)
            take("endpoint.transferDebt", "T", fd=slot, r=0)
            cut.claim(transferDebt=N)
        case "adopt":
            owner = "child"
            take("endpoint.adopt.enter", "C", owner=owner, fd=slot)
            take("endpoint.adopt.fcntl", "C", owner=owner, fd=slot, q=G, r=0)
            mode = batch.peek().returned
            require(type(mode) is int and 0 <= mode <= 0xFFFF
                    and stat.S_ISFIFO(mode) and (not DARWIN or mode == 4528), "invalid adopted FIFO mode")
            take("endpoint.adopt.fstat", "C", owner=owner, fd=slot, r=mode)
            take("endpoint.adopt.fcntl", "C", owner=owner, fd=slot, q=F, r=WR | NB)
            take("endpoint.adopt.fcntl", "C", owner=owner, fd=slot, q=S, r=0)
            take("endpoint.adopt.setFlags", "C", owner=owner, fd=slot, q=CLO)
            take("endpoint.adopt.fcntl", "C", owner=owner, fd=slot, q=G, r=CLO)
            cut.sample("C")
            take("endpoint.adopt.exit", "C", owner=owner, fd=slot, r=0)
            cut.claim(adopted="yes", writerOrigin="A")
            updates["adopted"] = True
        case "send":
            updates.update(wire=cut.send(shape), shape=shape)
        case "dropC":
            cut.close("C", wrote=True)
            batch.check("child")
            take("endpoint.send.exit", "C", owner="child", fd=slot, r=0)
        case "exit":
            result = cut.exit()
            updates["released"] = True
        case "wait":
            require(lane.released and not lane.waited, "wait lacks fresh released child")
            batch.wait("A")
            cut.claim(reapCount="1", waited="A", status="zero", childState="reaped", kernelStatus="zero")
            updates["waited"] = True
        case "read" if cause != N:
            cut.challenge(cause)
            updates["refused"] = True
            next_op, result = None, "refused"
        case "read":
            updates["read"] = cut.chunk(progress)
            if progress == "partial":
                next_op = "read"
        case "eof":
            cut.eof()
            updates["gated"] = True
        case "decode":
            cut.decode()
            updates["decoded"] = True
        case "dropR":
            require(lane.decoded, "receive exit lacks continuous decode")
            fd = cut.fd("R")
            cut.close("R")
            batch.check()
            take("endpoint.receive.exit", "A", fd=fd, r=len(lane.wire), digest=sha256(lane.wire).digest())
            cut.claim(readerReleased="yes", pending="A")

    updated = replace(lane, next_op=next_op, held=cut.held, **updates)
    return tuple(sorted(cut.cells.items())), result, batch.finish(prefix.update(last.edge, updated))


def diagnostic(last, events):
    """Validate self-contained cuts without granting replay provenance."""
    wire_label(last)
    require(type(events) is tuple and len(events) <= 256, "event count/type")
    prefix = Prefix()
    if last.edge == 0 or last.op not in STEPS:
        return select_cut(last, prefix)[0], (), None

    lane = History(next_op=last.op, shape=last.shape)
    if last.op == "read" and last.site == "exit":
        lane = replace(lane, next_op="exit")
    if _request(last, lane) is None:
        return UNSUPPORTED, (), None
    require(bool(events), "missing required raw evidence")
    for event in events:
        validate_event(event)
    # These cuts supply enough local fields to check in isolation. They do
    # not bind the first event to a session or a descriptor acquired earlier.
    match last.op:
        case "setupProbe" | "allocate":
            pass
        case "dropT":
            require(len(events) >= 4, "missing required raw evidence")
            require(events[1].returned is not None and 0 < events[1].returned <= 2**31 - 1,
                    "invalid child PID")
            require(events[3].digest is not None, "missing descriptor identity T")
            lane = replace(lane, pid=events[1].returned,
                           held={"T": (LANES[last.edge][3], events[3].digest)})
        case "dropC":
            require(events[0].digest is not None, "missing descriptor identity C")
            lane = replace(lane, held={"C": (LANES[last.edge][3], events[0].digest)})
        case "read" if last.cause == N and last.site == "read":
            enter = events[0]
            require(enter.operation == "endpoint.receive.enter", "read continuation needs validated prefix")
            require(enter.fd is not None and enter.fd > 2 and enter.fd not in (60, 61),
                    "invalid pipe descriptor")
            require(enter.returned is not None and 0 < enter.returned <= 2**31 - 1, "invalid child PID")
            lane = replace(lane, pid=enter.returned, held={"R": (enter.fd, None)},
                           waited=True, wire=_vector(last.edge, last.shape))
        case _:
            raise InvalidEvidence("cut needs validated prefix: " + last.op)
    if last.op != "setupProbe":
        prefix = replace(prefix, serial=events[0].serial - 1)
    cells, result, _ = measure(last, events, prefix.update(last.edge, lane))
    return LOCAL, cells, result


def reconcile_cleanup(prefix, identity, consumed, delivery, export, cleanup):
    """Check the ordered cleanup grammar and the two complete ledger projections."""
    require(type(identity) is int and identity > 0 and prefix.identity in (None, identity), "audit identity")
    require(all(type(stream) is tuple for stream in (consumed, delivery, export, cleanup)), "audit event streams")
    require(prefix.serial == len(consumed), "audit cut extent")
    require(len(cleanup) <= 2 * 257, "cleanup event bound")
    batch = _Batch(cleanup, replace(prefix, identity=identity))
    for edge in LANES:
        lane = prefix.lane(edge)
        if not lane.started:
            continue
        cut = _LaneCut(batch, edge, lane)
        take = cut.take
        if lane.pid is not None and not lane.released:
            if "C" in cut.held:
                cut.close("C", phase="teardown", cloexec=lane.adopted, wrote=bool(lane.wire))
            take("fixture.child.controlEOF", "A")
        if lane.pid is not None and not lane.waited:
            take("teardown.wait", "A", r=0)
        if lane.refused:
            fd, offset = cut.fd("R"), 0
            while True:
                count = batch.peek().returned
                require(count is not None and 0 <= count <= len(lane.wire) - offset,
                        "refusal cleanup payload extent")
                requested = cut.cap + 1 - offset
                require(requested > 0, "nonpositive cleanup payload request")
                take("teardown.payloadRead", "R", fd=fd, q=requested, r=count,
                     digest=sha256(lane.wire[offset:offset + count]).digest())
                offset += count
                if count == 0:
                    require(offset == len(lane.wire), "incomplete refusal cleanup payload")
                    break
        for handle in ("W", "T", "R"):
            if handle in cut.held:
                cut.close(handle, phase="teardown", configured=lane.configured)
        require(not cut.held, "unreleased cleanup descriptor")
        take("teardown.supervisor.wait", r=0)
    batch.finish(prefix)
    streams = consumed + cleanup
    for serial, event in enumerate(streams, 1):
        validate_event(event)
        require(event.serial == serial and event.generation >> 8 == identity, "audit stream continuity")
    for edge, ledger in ((1, delivery), (2, export)):
        projection = tuple(event for event in streams if event.edge == edge)
        require(len(ledger) == len(projection), "audit ledger projection")
        for event in ledger:
            validate_event(event)
        require(ledger == projection, "audit ledger projection")
