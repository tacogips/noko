"""Strict decoder for race_events.md on Darwin arm64."""

from dataclasses import dataclass
from struct import Struct


class AuditError(ValueError):
    """Evidence did not establish an execution of the reviewed fixture."""


def require(check, reason):
    if not check:
        raise AuditError(reason)


HEADER = Struct("<8sII32s32s32sQQQQQ40s")
SLOT = Struct("<5QII8q32s16s")
CAPACITY = 2048
FILE_SIZE = HEADER.size + CAPACITY * SLOT.size
ZERO = bytes(32)

# Argument counts at the begin/point and end, respectively.
ARGS = (
    None, (2, 0), (3, 0), (1, 0), (1, 0), (1, 0), (1, 0), (2, 0),
    (3, 0), (1, 6), (3, 0), (2, 0), (0, 0), (2, 0), (2, 0), (3, 0),
    (3, 0), (2, 0), (1, 0), (1, 0), (2, 0), (1, 0), (2, 0), (4, 0),
    (0, 2), (6, 0), (6, 0), (1, 0), (0, 6), (3, 0), (2, 0), (2, 0),
    (1, 2), (4, 0), (1, 0), (0, 0), (1, 0),
    # Record fields, apply operands, plan, apply/status/reopen, readiness,
    # publication step and account lease. See race_events.md (37–45).
    (6, 0), (2, 0), (0, 0), (0, 0), (0, 0), (0, 0), (0, 0), (1, 0), (1, 0),
)
POINT_ONLY = {10, 20, 21, 33, 34, 35, 37, 38, 39, 44}
SPAN_ONLY = set(range(1, 10)) | set(range(11, 20)) | {22, 23, 24, 32, 36, 40, 41, 42, 43, 45}
ERRNO_CODES = {8, 9, 11, 12, 13, 14, 15, 16, 17, 18, 19}
FD_CODES = {7, 9, 11, 13, 14, 15, 16, 17, 18}


@dataclass(frozen=True)
class Binding:
    role: int
    nonce: bytes
    invocation: bytes
    binary_sha256: bytes
    device: int
    inode: int


@dataclass(frozen=True)
class Slot:
    index: int
    ticket: int
    op: int
    scope: int
    fd_id: int
    code: int
    stage: int
    result: int
    errno: int
    args: tuple
    commitment: bytes


@dataclass(frozen=True)
class Operation:
    begin: Slot
    end: Slot

    @property
    def code(self):
        return self.begin.code

    @property
    def args(self):
        return self.begin.args[:ARGS[self.code][0]]

    @property
    def data(self):
        return self.end.args[:ARGS[self.code][1]]

    @property
    def result(self):
        return self.end.result

    @property
    def errno(self):
        return self.end.errno


@dataclass
class Stream:
    binding: Binding
    slots: tuple
    operations: tuple

    def all(self, code):
        return tuple(op for op in self.operations if op.code == code)

    def within(self, scope, *, code=None, recursive=False):
        parents = {scope.begin.op}
        result = []
        for op in self.operations:
            if op.begin.scope in parents:
                if recursive:
                    parents.add(op.begin.op)
                if code is None or op.code == code:
                    result.append(op)
        return tuple(result)


def decode_events(raw, binding):
    """Decode one reaped event area against its independent parent Binding."""
    require(type(raw) is bytes and len(raw) == FILE_SIZE, "event file extent")
    (magic, version, role, nonce, invocation, digest, device, inode,
     count, invalid, seal, padding) = HEADER.unpack_from(raw)
    require((magic, version) == (b"NXRAUD01", 1), "event ABI")
    require(Binding(role, nonce, invocation, digest, device, inode) == binding,
            "foreign event binding")
    require(role in (1, 2) and ZERO not in (nonce, invocation, digest)
            and 0 <= device <= 0xffffffff and inode > 0, "invalid binding")
    require(0 < count < CAPACITY and invalid == 0 and seal == 1 and not any(padding),
            "incomplete, exhausted or unsealed stream")
    require(not any(raw[HEADER.size + count * SLOT.size:]), "nonzero unused slots")
    slots, tickets, heads, tails = [], set(), {}, {}
    for index in range(1, count + 1):
        fields = SLOT.unpack_from(raw, HEADER.size + (index - 1) * SLOT.size)
        slot = Slot(*fields[:9], fields[9:15], fields[15])
        require(slot.index == index and slot.ticket > 0 and slot.ticket not in tickets
                and not any(fields[16]), "slot publication or duplicate ticket")
        code, stage = slot.code, slot.stage
        require(0 < code < len(ARGS) and stage in (1, 2, 3)
                and (stage == 3 or code not in POINT_ONLY)
                and (stage != 3 or code not in SPAN_ONLY), "unknown event or stage")
        require(not any(slot.args[ARGS[code][int(stage == 2)]:]), "reserved event values")
        committed = (code in {1, 2, 3, 4, 5, 8} and stage == 1) or code == 21
        require((slot.commitment != ZERO) == committed, "unexpected or missing commitment")
        require((stage != 1 or (slot.result, slot.errno) == (0, 0))
                and (slot.errno == 0 or code in ERRNO_CODES and 0 < slot.errno <= 106),
                "raw result or errno encoding")
        require(code != 21 or (1 <= slot.args[0] <= 14 and slot.result == 0),
                "commitment domain")
        table = tails if stage == 2 else heads
        require(slot.op not in table and (slot.op == index if stage != 2 else slot.op < index),
                "duplicate or misplaced operation")
        table[slot.op] = slot
        slots.append(slot)
        tickets.add(slot.ticket)

    require(set(tails) == {key for key, slot in heads.items() if slot.stage == 1},
            "unpaired operation")
    operations = {}
    for key, head in heads.items():
        tail = tails.get(key, head)
        require(head.stage == 3 or
                (head.code, head.scope) == (tail.code, tail.scope)
                and head.ticket < tail.ticket, "invalid operation interval")
        if head.scope:
            outer, outer_end = heads.get(head.scope), tails.get(head.scope)
            require(outer is not None and outer_end is not None
                    and outer.ticket < head.ticket <= tail.ticket < outer_end.ticket,
                    "operation outside enclosing scope")
        operations[key] = Operation(head, tail)
    ordered = tuple(sorted(operations.values(), key=lambda op: op.begin.ticket))
    stream = Stream(binding, tuple(slots), ordered)
    _descriptors(stream)
    return stream


def _descriptors(stream):
    opens = {}
    for op in stream.all(8):
        fd_id = op.begin.op if op.result >= 0 else 0
        require(op.end.fd_id == fd_id and op.begin.fd_id in (0, fd_id),
                "open descriptor lifetime")
        require((op.result >= 0 and op.errno == 0) or (op.result == -1 and op.errno > 0),
                "open return and errno")
        if fd_id:
            opens[fd_id] = op
    by_lifetime = {fd_id: [] for fd_id in opens}
    for op in stream.operations:
        if op.code == 8:
            continue
        fd_id = op.begin.fd_id
        require(fd_id == op.end.fd_id, "descriptor lifetime changed")
        if fd_id:
            require(fd_id in opens, "foreign descriptor lifetime")
            opened = opens[fd_id]
            require(opened.end.ticket < op.begin.ticket and
                    (op.code not in FD_CODES or op.args[0] == opened.result),
                    "operation on wrong descriptor")
            by_lifetime[fd_id].append(op)
        if op.code in {7, 13, 14, 15, 16, 17, 18}:
            require(fd_id != 0, "file operation lacks descriptor lifetime")

    lifetimes_by_fd = {}
    for fd_id, opened in opens.items():
        uses = by_lifetime[fd_id]
        closes = [op for op in uses if op.code == 18]
        require(len(closes) == 1 and closes[0].result == 0 and closes[0].errno == 0,
                "missing, duplicated or failed close")
        close = closes[0]
        require(all(op is close or op.end.ticket < close.begin.ticket for op in uses),
                "operation after close began")
        lifetimes_by_fd.setdefault(opened.result, []).append((opened, close))
    for lifetimes in lifetimes_by_fd.values():
        for (_, previous_close), (opened, _) in zip(lifetimes, lifetimes[1:]):
            require(previous_close.begin.ticket < opened.end.ticket, "overlapping fd reuse")
