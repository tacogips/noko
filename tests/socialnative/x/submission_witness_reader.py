"""Strict primitive-only reader for the frozen NXRAUD01 byte layout."""

from dataclasses import dataclass
import hashlib
import hmac
from graphlib import CycleError, TopologicalSorter

from race_oracle_events import CAPACITY, FILE_SIZE, HEADER, SLOT, AuditError, require

BASELINE = 0x01000306
EXCLUSIVE = 0x01000B06
LOOKUP = 0x01000106
PARENTS = {5: {0}, 6: {5}, 7: {5}, 8: {5}, 9: {6, 7},
           10: {6, 7}, 11: {6, 7}, 12: {6, 7}, 13: {5}, 18: {0, 5}}
COUNTS = {5: (1, 0), 6: (1, 0), 7: (2, 0), 8: (3, 0), 9: (1, 6),
          10: (3, 0), 11: (2, 0), 12: (0, 0), 13: (2, 0), 18: (1, 0)}


@dataclass(frozen=True)
class Binding:
    role: int
    nonce: bytes
    invocation: bytes
    digest: bytes
    pin: tuple
    directory: int
    capabilities: tuple
    grammar: int
    leaf: str
    uid: int


@dataclass(frozen=True)
class Slot:
    index: int
    ticket: int
    operation: int
    parent: int
    lifetime: int
    code: int
    stage: int
    result: int
    error: int
    args: tuple
    commitment: bytes


@dataclass
class Operation:
    begin: Slot
    end: Slot

    @property
    def code(self):
        return self.begin.code

    def raw(self):
        return {"code": self.code, "operation": self.begin.operation, "parent": self.begin.parent,
                "begin": self.begin.ticket, "end": self.end.ticket,
                "fd_id": self.end.lifetime, "args": self.begin.args,
                "result": self.end.result, "errno": self.end.error, "data": self.end.args}


def slots_and_operations(raw, binding):
    require(type(raw) is bytes and len(raw) == FILE_SIZE, "primitive area extent")
    header = HEADER.unpack_from(raw)
    require(binding.role in (1, 2) and binding.grammar in (1, 2) and
            all(len(value) == 32 and any(value) for value in
                (binding.nonce, binding.invocation, binding.digest)), "primitive expected binding")
    require(header[:8] == (b"NXRAUD01", 1, binding.role, binding.nonce,
                           binding.invocation, binding.digest, *binding.pin), "primitive foreign header")
    count, invalid, seal, padding = header[8:]
    require(0 < count <= 64 and invalid == 0 and seal == 1 and not any(padding),
            "primitive unsealed, invalid or over budget")
    require(not any(raw[HEADER.size + count * SLOT.size:]), "primitive nonzero unused slots")
    tickets, stack, operations = [], [], []
    for index in range(1, count + 1):
        fields = SLOT.unpack_from(raw, HEADER.size + (index - 1) * SLOT.size)
        slot = Slot(*fields[:9], fields[9:15], fields[15])
        require(slot.index == index and (tickets[-1] if tickets else 0) < slot.ticket <= 2 * CAPACITY + 64
                and not any(fields[16]), "primitive publication, ticket or reserved bytes")
        tickets.append(slot.ticket)
        require(slot.code in PARENTS and slot.stage in ((3,) if slot.code == 10 else (1, 2)),
                "primitive event code or stage")
        require(not any(slot.args[COUNTS[slot.code][slot.stage == 2]:]), "primitive reserved scalars")
        committed = slot.code in (5, 8) and slot.stage == 1
        require(any(slot.commitment) == committed, "primitive commitment encoding")
        if slot.stage == 2:
            require(stack and stack[-1].begin.operation == slot.operation
                    and stack[-1].code == slot.code, "primitive unmatched end")
            stack.pop().end = slot
        parent = stack[-1].begin if stack else None
        require(slot.parent == (parent.operation if parent else 0)
                and (parent.code if parent else 0) in PARENTS[slot.code], "primitive parent")
        if slot.stage == 2:
            continue
        require(slot.operation == index and (slot.stage == 3 or (slot.result, slot.error) == (0, 0)),
                "primitive operation or begin result")
        op = Operation(slot, slot)
        operations.append(op)
        if slot.stage == 1:
            stack.append(op)
    require(not stack, "primitive unfinished scopes")
    return operations, tickets


class Sequence:
    def __init__(self, operations):
        self.operations = iter(operations)
        self.next = next(self.operations, None)

    def take(self, code, parent=0, args=(), lifetime=0):
        op = self.next
        require(op is not None and op.code == code, f"primitive expected operation {code}")
        self.next = next(self.operations, None)
        begin, end = op.begin, op.end
        require(begin.parent == parent and begin.args[:COUNTS[code][0]] == args,
                f"primitive operands for {code}")
        require(begin.lifetime == lifetime and (code == 8 or end.lifetime == lifetime),
                f"primitive lifetime for {code}")
        return op

    def done(self):
        require(self.next is None, "primitive extra operations")


def syscall(op, *, open_result=False):
    result, error = op.end.result, op.end.error
    require((result == -1 and 1 <= error <= 106) or
            (error == 0 and (3 <= result <= 0x7FFFFFFF if open_result else result == 0)),
            f"primitive syscall result for {op.code}")
    return result == -1


def summary(op, result):
    require((op.end.result, op.end.error) == (result, 0), f"primitive summary for {op.code}")


def checked_scope(seq, code, parent, fd, life, binding, evidence, expected_metadata):
    directory = code == 6
    scope = seq.take(code, parent, (fd,) if directory else (fd, 0), life)
    inside = scope.begin.operation
    info = seq.take(9, inside, (fd,), life)
    failed = syscall(info)
    metadata = info.end.args
    if failed:
        require(not any(metadata), "primitive failed stat metadata")
        evidence.fail("directory-stat" if directory else "file-stat", info)
    else:
        expected = expected_metadata if directory else (expected_metadata,)
        require(metadata in expected, "primitive fstat differs from independent inventory")
        dev, ino, mode, uid, links, size = metadata
        checks = ((4, mode, 0o40700), (1, uid, binding.uid)) if directory else (
            (1, uid, binding.uid), (2, links, 1), (3, size, 0), (4, mode, 0o100600))
        for check in checks:
            op = seq.take(10, inside, check)
            passed = check[1] == check[2]
            summary(op, int(passed))
            if not passed:
                evidence.fail(("directory" if directory else "file") + f"-metadata-{check[0]}", op)
                failed = True
                break
        if not failed:
            acl = seq.take(11, inside, (fd, 256), life)
            present, error = acl.end.result, acl.end.error
            require((present == 1 and error == 0) or
                    (present == 0 and 1 <= error <= 106), "primitive ACL result")
            failed = (present, error) != (0, 2)
            if failed:
                evidence.fail("directory-acl" if directory else "file-acl", acl)
            if present:
                evidence.close("acl-free", seq.take(12, inside))
    summary(scope, int(not failed))
    return not failed


class Ledger:
    def __init__(self, binding, operations, tickets):
        self.binding = binding
        self.operations = operations
        self.tickets = tickets
        self.attempts = []
        self.first_failure = None
        self.cleanup = []
        self.cause = None
        self.flock = None
        self.release = None
        self.opened = None
        self.root = None

    def fail(self, cause, op):
        failure = {"role": self.binding.role, "site": cause, **op.raw()}
        if self.first_failure is None:
            self.first_failure = failure
        if self.cause is None:
            self.cause = cause

    def close(self, site, op):
        failed = syscall(op)
        self.cleanup.append({"site": site, **op.raw()})
        if failed:
            self.fail(site, op)
            self.cause = "cleanup-uncertain"

    def record(self):
        first_open_error = next((op.raw() for op in self.attempts if op.end.result == -1), None)
        return {"attempts": [op.raw() for op in self.attempts], "first_failure": self.first_failure,
                "first_open_error": first_open_error, "cleanup": self.cleanup, "cause": self.cause,
                "operations": [op.raw() for op in self.operations]}


def read(raw, binding, directory_metadata, file_metadata, outcome):
    operations, tickets = slots_and_operations(raw, binding)
    evidence = Ledger(binding, operations, tickets)
    seq = Sequence(operations)
    commitment = hmac.digest(binding.nonce, b"\x01" + binding.leaf.encode("ascii"), hashlib.sha256)
    root = evidence.root = seq.take(5, args=(1,))
    require(root.begin.commitment == commitment, "primitive lock leaf binding")
    parent = root.begin.operation
    held = -1
    if checked_scope(seq, 6, parent, binding.directory, 0, binding, evidence, directory_metadata):
        mask = EXCLUSIVE if binding.grammar == 2 else BASELINE
        op = consume_open(seq, evidence, parent, mask, 0o600, commitment)
        if binding.grammar == 2 and (op.end.result, op.end.error) == (-1, 17):
            op = consume_open(seq, evidence, parent, LOOKUP, 0, commitment)
        if op.end.result == -1:
            evidence.fail("lookup" if op.begin.args[1] == LOOKUP else "first-open", op)
        else:
            evidence.opened = op
            fd, life = op.end.result, op.end.lifetime
            if checked_scope(seq, 7, parent, fd, life, binding, evidence, file_metadata):
                flock = evidence.flock = seq.take(13, parent, (fd, 6), life)
                if syscall(flock):
                    evidence.fail("flock", flock)
                else:
                    held = fd
            if held < 0:
                evidence.close("refusal-close", seq.take(18, parent, (fd,), life))
            else:
                evidence.release = seq.take(18, 0, (fd,), life)
                evidence.close("release", evidence.release)
    summary(root, held)
    seq.done()
    require(outcome[0] == held and outcome[1] == 0 and
            tuple(outcome[2:]) == (tuple(file_metadata[:2]) if held >= 0 else (0, 0)),
            "primitive child outcome mismatch")
    return evidence


def consume_open(seq, evidence, parent, mask, mode, commitment):
    binding = evidence.binding
    op = seq.take(8, parent, (binding.directory, mask, mode))
    failed = syscall(op, open_result=True)
    require(op.begin.commitment == commitment, "primitive open leaf binding")
    require(op.end.lifetime == (0 if failed else op.begin.operation)
            and (failed or op.end.result not in binding.capabilities), "primitive open lifetime or live capability")
    evidence.attempts.append(op)
    return op


def diagnostic(raw, binding):
    """Retain structurally bound operations even when grammar validation fails."""
    try:
        operations, _ = slots_and_operations(raw, binding)
    except AuditError:
        return None
    attempts = [op.raw() for op in operations if op.code == 8]
    return {"role": binding.role, "operations": [op.raw() for op in operations],
            "attempts": attempts,
            "first_open_error": next((op for op in attempts if op["result"] == -1), None)}


REFUSAL_CAUSES = {"mode": "file-metadata-4", "nonempty": "file-metadata-3",
                  "hardlink": "file-metadata-2", "fifo": "file-metadata-4",
                  "directory": "directory-metadata-4"}


def prove_refusal(ledger, fixture, schedule):
    failure = ledger.first_failure
    require(ledger.opened is None or ledger.release is None, "primitive unexpected refusal holder")
    require(ledger.flock is None, "primitive flock reached on refusal fixture")
    if schedule == "disappear":
        require(ledger.cause == "lookup" and failure["errno"] == 2,
                "primitive disappearance missing lookup ENOENT")
    elif fixture == "symlink":
        expected = "lookup" if ledger.binding.grammar == 2 else "first-open"
        require(ledger.cause == expected and failure["errno"] == 62,
                "primitive symlink missing actual ELOOP")
    else:
        require(ledger.cause == REFUSAL_CAUSES[fixture],
                f"primitive {fixture} first refusal differs from required observation")
    if ledger.binding.grammar == 2 and fixture != "directory":
        require(len(ledger.attempts) == 2 and ledger.attempts[0].end.error == 17,
                "primitive preserved entry did not produce EEXIST")


def prove_pair(ledgers, protocol, parent_calls, total, fixture, schedule, actor):
    """Assign one point per syscall inside its observed interval."""
    parent_tickets = [entry["ticket"] for entry in protocol.values()]
    for call in parent_calls.values():
        parent_tickets.extend((call["begin"], call["end"]))
    tickets = parent_tickets + [ticket for ledger in ledgers.values() for ticket in ledger.tickets]
    require(total <= 2 * CAPACITY + 64 and sorted(tickets) == list(range(1, total + 1)),
            "primitive shared ticket accounting")
    graph = TopologicalSorter()

    def edge(before, after):
        require(before != after, "primitive strict causal edge")
        graph.add(after, before)

    for ticket in range(1, total):
        edge(ticket, ticket + 1)

    def point(role, op):
        node = (role, op.begin.operation)
        edge(op.begin.ticket, node)
        edge(node, op.end.ticket)
        return node

    def event(role, stage):
        return protocol[role, stage]["ticket"]

    for role, ledger in ledgers.items():
        for op in ledger.operations:
            if op.code in (8, 9, 11, 12, 13, 18):
                point(role, op)
        edge(event(role, "ready"), event(role, "start"))
        edge(event(role, "start"), ledger.root.begin.ticket)
        edge(ledger.root.end.ticket, event(role, "outcome"))
        edge(event(role, "outcome"), event(role, "finish"))
        if ledger.release is not None:
            edge(event(role, "finish"), ledger.release.begin.ticket)
            edge(ledger.release.end.ticket, event(role, "cleanup"))
        else:
            edge(event(role, "finish"), event(role, "cleanup"))
        require(ledger.cause != "cleanup-uncertain", "primitive cleanup uncertainty")

    if fixture in ("absent", "existing") and schedule != "disappear":
        holders = [role for role, ledger in ledgers.items() if ledger.release is not None]
        require(len(holders) == 1, "primitive expected single audited holder")
        holder = holders[0]
        loser = 3 - holder
        won, lost = ledgers[holder], ledgers[loser]
        require(lost.cause == "flock" and lost.flock.end.error == 35,
                "primitive contender did not prove Busy")
        edge(point(holder, won.flock), point(loser, lost.flock))
        edge(point(loser, lost.flock), point(holder, won.release))
        conflict = parent_calls["conflict"]
        again = parent_calls["reacquire"]
        require((conflict["result"], conflict["errno"], again["result"], again["errno"]) ==
                (-1, 35, 0, 0), "primitive parent flock observations")
        inspect_open, inspect_close = parent_calls["inspect-open"], parent_calls["inspect-close"]
        fd = inspect_open["result"]
        require(fd >= 3 and conflict["args"] == again["args"] == (fd, 6) and
                inspect_close["args"] == (fd,) and (inspect_close["result"], inspect_close["errno"]) ==
                (0, 0), "primitive parent descriptor lifetime")
        edge(inspect_open["end"], conflict["begin"])
        edge(again["end"], inspect_close["begin"])
        edge(point(holder, won.flock), conflict["begin"])
        edge(conflict["end"], point(holder, won.release))
        edge(point(holder, won.release), again["begin"])
        for role in ledgers:
            edge(event(role, "outcome"), conflict["begin"])
            edge(conflict["end"], event(role, "finish"))
            edge(event(role, "cleanup"), again["begin"])
        if won.binding.grammar == 2:
            creations = [(role, ledger.attempts[0]) for role, ledger in ledgers.items()
                         if ledger.attempts[0].end.result >= 0]
            require(len(creations) == (fixture == "absent"), "primitive exclusive creation count")
            if creations:
                creator, created = creations[0]
                follower = 3 - creator
                exists = ledgers[follower].attempts[0]
                require(exists.end.error == 17, "primitive follower missing EEXIST")
                edge(point(creator, created), point(follower, exists))
                if schedule == "reverse":
                    require(creator == actor and holder == follower, "primitive reversed creator and holder")
        if schedule == "forced":
            require(holder == actor, "primitive forced holder orientation")
            edge(event(actor, "outcome"), event(loser, "start"))
    else:
        for ledger in ledgers.values():
            prove_refusal(ledger, fixture, schedule)

    if schedule in ("reverse", "disappear"):
        for role in ((actor,) if schedule == "reverse" else (1, 2)):
            gap = protocol[role, "gap"]
            first = ledgers[role].attempts[0]
            require(tuple(gap["values"]) == (first.end.result, first.end.error, 0, 0),
                    "primitive checkpoint did not report the native open")
            edge(point(role, first), gap["ticket"])
            edge(gap["ticket"], event(role, "resume"))
            edge(event(role, "resume"), first.end.ticket)
            if schedule == "disappear":
                unlink = parent_calls["unlink"]
                require((unlink["result"], unlink["errno"]) == (0, 0), "primitive disappearance unlink")
                edge(gap["ticket"], unlink["begin"])
                edge(unlink["end"], event(role, "resume"))
        if schedule == "reverse":
            edge(event(actor, "gap"), event(3 - actor, "start"))
            edge(event(3 - actor, "outcome"), event(actor, "resume"))
        else:
            edge(event(actor, "gap"), event(3 - actor, "start"))
            for name in ("unheld", "inspect-close"):
                require((parent_calls[name]["result"], parent_calls[name]["errno"]) ==
                        (0, 0), "primitive unheld fixture inspection")
            edge(parent_calls["unheld"]["end"], parent_calls["inspect-close"]["begin"])
            edge(parent_calls["inspect-close"]["end"], unlink["begin"])

    try:
        tuple(graph.static_order())
    except CycleError as error:
        raise AuditError("primitive inconsistent causal edges") from error
