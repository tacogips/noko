"""Strict decoder for race_events.md on Darwin arm64."""

from __future__ import annotations

from collections import Counter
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
POINT_ONLY = {10, 20, 21, 30, 33, 34, 35, 37, 38, 39, 44}
ERRNO_CODES = {8, 9, 11, 12, 13, 14, 15, 16, 17, 18, 19}
TRACKED = {7, 9, 11, 13, 14, 15, 16, 17, 18}
OPEN_PARENTS = {1, 3, 4, 5}
PARENTS = {
    1: {40, 41, 42}, 2: {40}, 3: {0, 24}, 4: {2}, 5: {40},
    6: {0, 5, 43}, 7: OPEN_PARENTS, 8: OPEN_PARENTS,
    9: {6, 7}, 10: {6, 7}, 11: {6, 7}, 12: {6, 7},
    13: {5}, 14: {4}, 15: {0, 4}, 16: {1, 3},
    17: {1, 4}, 18: OPEN_PARENTS | {40}, 19: {1, 3, 4}, 20: {1},
    37: {1, 2}, 38: {40}, 39: {0}, 40: {0}, 41: {0, 40}, 42: {41},
    43: {1, 2, 40}, 44: {4}, 45: {40},
}
LIMITS = {1: 8, 2: 4, 4: 4, 5: 2, 24: 1, 32: 1, 44: 24}


@dataclass(frozen=True)
class Binding:
    role: int
    nonce: bytes
    invocation: bytes
    binary_sha256: bytes
    device: int
    inode: int
    # Parent-selected semantics for binary_sha256. Both grammars use the
    # frozen v1 byte layout. The producer's events cannot select a grammar.
    lock_grammar: int = 1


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
    directory_fd: int | None = None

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
    require(type(binding.lock_grammar) is int and binding.lock_grammar in (1, 2),
            "unsupported submission lock grammar")
    require(type(raw) is bytes and len(raw) == FILE_SIZE, "event file extent")
    (magic, version, role, nonce, invocation, digest, device, inode,
     count, invalid, seal, padding) = HEADER.unpack_from(raw)
    require((magic, version) == (b"NXRAUD01", 1), "event ABI")
    require(Binding(role, nonce, invocation, digest, device, inode, binding.lock_grammar) == binding,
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
        require(slot.index == index and 0 < slot.ticket <= 2 * CAPACITY + 64 and slot.ticket not in tickets
                and not any(fields[16]), "slot publication or duplicate ticket")
        code, stage = slot.code, slot.stage
        require(0 < code < len(ARGS) and stage in ((3,) if code in POINT_ONLY else (1, 2)),
                "unknown event or stage")
        require(not any(slot.args[ARGS[code][int(stage == 2)]:]), "reserved event values")
        committed = (code in {1, 2, 3, 4, 5, 8} and stage == 1) or code == 21
        require((slot.commitment != ZERO) == committed, "unexpected or missing commitment")
        require((stage != 1 or (slot.result, slot.errno) == (0, 0))
                and (slot.errno == 0 or code in ERRNO_CODES and 0 < slot.errno <= 106),
                "raw result or errno encoding")
        require(code != 21 or (1 <= slot.args[0] <= 14 and slot.result == 0),
                "commitment domain")
        require(code != 44 or (1 <= slot.args[0] <= 6 and slot.result in (-1, 0, 1)),
                "create step encoding")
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
        parent_code = heads[head.scope].code if head.scope else 0
        require(head.code not in PARENTS or parent_code in PARENTS[head.code], "event under wrong parent")
        operations[key] = Operation(head, tail)
    ordered = tuple(sorted(operations.values(), key=lambda op: op.begin.ticket))
    counts = Counter(op.code for op in ordered)
    require(all(counts[code] <= bound for code, bound in LIMITS.items()), "event count exceeds fixture bound")
    for parent in (0, 24):
        require(sum(op.code == 3 and (heads[op.begin.scope].code if op.begin.scope else 0) == parent
                    for op in ordered) <= 1, "extra private read")
    _synchronous_scopes(slots)
    stream = Stream(binding, tuple(slots), ordered)
    stream.directory_fd = _descriptors(stream, operations)
    return stream


def _synchronous_scopes(slots):
    stack = []
    previous_index = 0
    for slot in sorted(slots, key=lambda item: item.ticket):
        # Transport callbacks can be published from outside the invocation thread.
        if slot.code in (34, 35) and slot.scope == 0:
            continue
        require(slot.index > previous_index, "synchronous reservation order")
        previous_index = slot.index
        if slot.stage == 2:
            require(stack and stack.pop() == slot.op, "overlapping synchronous scopes")
        require(slot.scope == (stack[-1] if stack else 0), "not the nearest enclosing scope")
        if slot.stage == 1:
            stack.append(slot.op)


def _descriptors(stream, operations):
    directories = stream.all(6)
    descriptors = {op.args[0] for op in directories}
    require(len(descriptors) <= 1 and all(3 <= fd <= 0x7fffffff for fd in descriptors),
            "inconsistent pinned directory descriptor")
    directory_fd = next(iter(descriptors), None)
    for directory in directories:
        stats = stream.within(directory, code=9)
        require(len(stats) == 1 and stats[0].result == 0
                and stats[0].data[:2] == (stream.binding.device, stream.binding.inode),
                "fstat on unpinned directory")
    opens = {}
    for op in stream.all(8):
        fd_id = op.begin.op if op.result >= 0 else 0
        owner = operations[op.begin.scope]
        require(op.end.fd_id == fd_id and op.begin.fd_id == 0 and op.args[0] == directory_fd
                and op.begin.commitment == owner.begin.commitment,
                "open descriptor lifetime")
        require((3 <= op.result <= 0x7fffffff and op.result != directory_fd and op.errno == 0)
                or (op.result == -1 and op.errno > 0),
                "open return and errno")
        if fd_id:
            opens[fd_id] = op
    by_lifetime = {fd_id: [] for fd_id in opens}
    for op in stream.operations:
        if op.code == 8:
            continue
        fd_id = op.begin.fd_id
        parent = operations.get(op.begin.scope)
        borrowed_dir = op.code in (9, 11) and parent.code == 6
        stdout = op.code == 15 and parent is None
        if op.code in {9, 12, 13, 14, 17, 18, 19}:
            require((op.result == 0 and op.errno == 0) or (op.result == -1 and op.errno > 0),
                    "invalid syscall result or errno")
        if op.code in {15, 16}:
            require((0 <= op.result <= op.args[1] and op.errno == 0)
                    or (op.result == -1 and op.errno > 0), "invalid payload result or errno")
        if op.code == 9 and op.result < 0:
            require(not any(op.data), "failed fstat reported metadata")
        require(fd_id == op.end.fd_id, "descriptor lifetime changed")
        if op.code == 19 or borrowed_dir:
            require(fd_id == 0 and op.args[0] == directory_fd, "operation on wrong pinned directory")
        elif stdout:
            require(fd_id == 0 and op.args[0] == 1, "untracked write is not driver stdout")
        else:
            require(bool(fd_id) == (op.code in TRACKED), "unexpected or missing tracked descriptor")
        if fd_id:
            require(fd_id in opens, "foreign descriptor lifetime")
            opened = opens[fd_id]
            owner = operations[opened.begin.scope]
            # A successful lock's close is the sole use outside its open scope.
            expected_parent = (owner.begin.scope if op.code == 18 and owner.code == 5 and owner.result >= 0
                               else owner.begin.op)
            if op.code in (9, 11):
                require(parent.begin.fd_id == fd_id, "metadata lifetime differs from regular check")
                actual_parent = parent.begin.scope
            else:
                actual_parent = op.begin.scope
            require(opened.end.ticket < op.begin.ticket and op.args[0] == opened.result
                    and actual_parent == expected_parent,
                    "operation on wrong descriptor")
            by_lifetime[fd_id].append(op)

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
            require(previous_close.end.ticket < opened.begin.ticket, "overlapping fd reuse")
    return directory_fd
