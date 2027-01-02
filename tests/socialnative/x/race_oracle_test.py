"""Deterministic offline wire fixtures. No driver or provider is invoked."""

from contextlib import contextmanager
from dataclasses import replace
from hashlib import sha256
import hmac
from pathlib import Path
from struct import Struct
import unittest

from race_oracle import (
    AuditError, Binding, D, U, Fixture, Hold, Peer, Request, Row, Settlement, Terminal,
    audit_fault, audit_pair, audit_status, historical_extract, historical_pair, historical_predicates,
    verify_control, verify_hold, verify_pair, verify_terminal,
)
from race_oracle_business import NativeEvidence
from race_oracle_events import decode_events
from race_oracle_files import (
    ACTION, CLAIM, CONSUMED, PREVIEW, RECEIPT, RESOLUTION,
    Entry, FileAudit, Metadata, fingerprint, record_evidence,
)


# intentstore.Race_Header and Race_Slot, followed by 2048 slots.
HEADER = Struct("<8sII32s32s32sQQQQQ40s")
SLOT = Struct("<5QII8q32s16s")
FILE_SIZE = 327872
ZERO = bytes(32)

# Darwin intentstore opens, with no platform syscalls from this fixture.
READ_CLOCK = 0x1000104
READ_RECORD = READ_CLOCK | 2
OPEN_LOCK = READ_RECORD | 0x200
OPEN_LOCK_EXCLUSIVE = 0x01000B06
CREATE = 0x1000B01
_INHERITED_FDS, _OTHER_FDS = (3, 4), (13, 14)
_DIRECTORY_ID = (9, 12)
_FILE_FD = 7

# Packed soceffects.Record, split before the authentication tag.
_RECORD_PREFIX = Struct("<8sBBH16s16s" + "32s" * 10 + "qqqIIQBH512s")
_RECORD_FIELDS = Struct("<qqqIIQB")
_RECORD_SIZE = _RECORD_PREFIX.size + 32

_BODY = b'{"text":"Hi"}'
_RESPONSE = b'{"data": {"id": "81", "text": "Hi"}}'
_NONCE = bytes(range(32))
_KEY = bytes(range(1, 33))
_NOW = 1767441600
_EXPIRES = _NOW + 300
_TICK = 5700
_CLOCK = Struct("<qq").pack(_NOW, _EXPIRES)
_INTENT = b"i" * 16
_PREVIOUS = bytes(16)
_WRONG_CONFIRM = b"z" * 32
_OWNER, _RIGHTS, _GENERATION = (octet * 32 for octet in (b"o", b"r", b"g"))


def framed_digest(*fields):
    digest = sha256()
    for field in fields:
        value = field.to_bytes(8, "little") if isinstance(field, int) else field
        digest.update(len(value).to_bytes(8, "little"))
        digest.update(value)
    return digest.digest()


def wire_commitment(domain, value):
    return hmac.digest(_NONCE, bytes((domain,)) + value, "sha256")


# Standalone X create_post, with synthetic account identity operands.
_SECOND = 1_000_000_000
_WIRE_DIGEST = framed_digest(
    b"noko.social.wire.v1", 3, b"api.x.com", b"/2/tweets", 0, b"",
    1, b"Content-Type", b"application/json", 1, b"Authorization", b"Bearer ",
    0, 0, 0, 16 * 1024 * 1024, 64 * 1024, 10 * _SECOND, 30 * _SECOND,
    30 * _SECOND, 120 * _SECOND, 0, _BODY,
)
_RESOURCE = framed_digest(b"noko.x.resource.v1", b"", 18)
_ACTION = framed_digest(b"noko.x.action.v1", _RESOURCE, b"concurrent")
_PLAN = framed_digest(
    b"noko.social.plan.v1", 1, 18, _OWNER, _RIGHTS, _GENERATION, _RESOURCE, _ACTION,
    framed_digest(b"noko.x.operands.v1", _WIRE_DIGEST, 30000, b"id"),
    ZERO, _PREVIOUS, 1, 1, 1, 0, _WIRE_DIGEST, framed_digest(b"noko.x.reply.v1", 18), 0,
)


def names_for_intent():
    # soceffects record_leaf, action_leaf and resource_leaf, plus X's clock/key.
    intent = _INTENT.hex().encode("ascii")
    base = b"social-v1-" + intent + b"-"
    names = {kind: base + str(kind).encode("ascii") + (b"00000001" if kind >= CLAIM else b"")
             for kind in (PREVIEW, CONSUMED, CLAIM, RECEIPT, RESOLUTION)}
    resource = framed_digest(b"noko.social.resource.v1", 1, _OWNER, _RESOURCE)
    action = framed_digest(b"noko.social.action.v1", 1, _OWNER, _RESOURCE, _ACTION)
    names["resource"] = b"social-lock-v1-" + resource.hex().encode("ascii")
    names[ACTION] = b"social-action-v1-" + action.hex().encode("ascii") + _PREVIOUS.hex().encode("ascii")
    names["submission"] = base + b"7"
    names["clock"] = b"x-time-" + intent
    names["key"] = b"x-journal-key"
    return names


def pack_record(kind, parent):
    ordinal = int(kind in (CLAIM, RECEIPT))
    correlation = b"81" if kind == RECEIPT else b""
    prefix = _RECORD_PREFIX.pack(
        b"NOKOSOC\x01", kind, 1, 18, _INTENT, _PREVIOUS,
        _OWNER, _RIGHTS, _GENERATION, _RESOURCE, _ACTION, _PLAN, ZERO, parent,
        _WIRE_DIGEST if ordinal else ZERO, sha256(_RESPONSE).digest() if correlation else ZERO,
        _NOW, _EXPIRES, _TICK, 1, ordinal, 0, 5 if correlation else 0, len(correlation), correlation,
    )
    return prefix + hmac.digest(_KEY, prefix, "sha256")


_APPLY = (2, 0, 0, 1, 18, 0)
_STATUS = (7, 0, 0, 1, 18, 0)
_PHASE = (2, 0, 1, 1, 18, 0)
_WIRE = (2, 0, 1, 1, 18, 3)
_SEND = (5, 2, 1, 1, 18, 3)
_PUBLISH = (6, 2, 1, 1, 18, 3)
_PROJECT = (6, 2, 0, 1, 18, 0)
_IN_WRITE = {
    "verified-consumed-in-write": "missing-action",
    "verified-action-in-write": "missing-claim",
    "verified-claim-in-write": "outstanding",
    "verified-receipt-in-write": "verified-receipt",
}
_DIRECT_OBSERVATIONS = {
    "wrong-confirmation", "busy", "stale-missing", "unused-expiry", "lock-unsafe-mode", "lock-symlink",
    "short-consumed", "truncated-consumed", "bad-consumed-mac",
}


def status_outcome(branch):
    if branch == "unused":
        return 2, 0
    return (5 if branch == "verified-receipt" else 7), int(not branch.endswith("-action"))


def run_to_completion(steps):
    for _ in steps:
        raise AssertionError("unexpected observer checkpoint")


class Trace:
    def __init__(self, sample, role):
        self.sample = sample
        self.role = role
        self.slots = []
        self.stack = []
        self.binding = sample.bindings[role - 1]
        self.directory_fd = _INHERITED_FDS[role - 1]
        self.now = _NOW

    def slot(self, code, stage, *, result=0, errno=0, args=(), tag=ZERO, fd=0, op=None):
        idx = len(self.slots) + 1
        scope = self.stack[-1] if self.stack else 0
        self.slots.append((idx, self.sample.ticket(), op or idx, scope, fd, code,
                           stage, result, errno, *args, *(0,) * (6 - len(args)), tag, bytes(16)))
        return idx

    @contextmanager
    def span(self, code, *, result=0, errno=0, args=(), data=(), tag=ZERO, fd=0, opens=False):
        idx = self.slot(code, 1, args=args, tag=tag, fd=fd)
        self.stack.append(idx)
        try:
            yield idx
        finally:
            self.stack.pop()
        self.slot(code, 2, result=result, errno=errno, args=data,
                  fd=idx if opens else fd, op=idx)

    def call(self, code, **kw):
        with self.span(code, **kw) as op:
            return op

    def point(self, code, *, args=(), result=1, tag=ZERO):
        return self.slot(code, 3, args=args, result=result, tag=tag)

    def data(self):
        b = self.binding
        header = HEADER.pack(b"NXRAUD01", 1, b.role, b.nonce, b.invocation, b.binary_sha256,
                             b.device, b.inode, len(self.slots), 0, 1, bytes(40))
        return (header + b"".join(SLOT.pack(*slot) for slot in self.slots)).ljust(FILE_SIZE, b"\0")

    def operand(self, domain, raw):
        self.point(21, args=(domain,), result=0, tag=wire_commitment(domain, raw))

    def predicate(self, site, ordinal=0, value=1):
        self.point(30, args=(site, ordinal), result=value)

    def enter(self, *, missing_grant=False, verb=3):
        self.directory()
        self.private_read("key", len(_KEY))
        if verb == 3:
            self.predicate(1)
        with self.span(22, args=(verb, 18), result=1 if missing_grant else 5):
            self.call(23, args=(18, 18, 1, 1), result=10 if missing_grant else 0)
        if missing_grant or verb == 4:
            return
        self.point(39, result=5)
        with self.span(24, result=1, data=(_NOW, _EXPIRES)):
            self.operand(2, _INTENT)
            self.private_read("clock", len(_CLOCK))
            self.predicate(28)

    def live(self):
        with self.span(27, args=(1,), result=1):
            self.call(27, args=(2,), result=1)

    def auth(self, args, *, direct=False):
        with self.span(26 if direct else 25, args=args, result=1):
            self.operand(2, _INTENT)
            self.operand(9, ZERO)  # Standalone launch
            self.operand(7, _WIRE_DIGEST if args[-1] == 3 else ZERO)
            self.operand(6, _GENERATION)
            self.operand(10, _OWNER)
            self.operand(11, _RIGHTS)
            if direct:
                self.call(36, args=(1,))
            else:
                self.live()
                self.auth(args, direct=True)

    def directory(self):
        fd = self.directory_fd
        with self.span(6, result=1, args=(fd,)):
            self.call(9, args=(fd,), data=(*_DIRECTORY_ID, 0o40700, 501, 2, 512))
            self.point(10, args=(4, 0o40700, 0o40700))
            self.point(10, args=(1, 501, 501))
            self.call(11, args=(fd, 0x100), errno=2)

    def ready(self):
        with self.span(43, result=1):
            self.directory()

    def open(self, leaf, flags, mode=0, *, number=_FILE_FD, error=0):
        return self.call(8, args=(self.directory_fd, flags, mode), tag=leaf, result=-1 if error else number,
                         errno=error, opens=not error)

    def regular(self, fd, leaf, size, *, number=_FILE_FD, measured=None, mode=0o100600):
        actual = size if measured is None else measured
        with self.span(7, fd=fd, args=(number, size), result=int(actual == size and mode == 0o100600)):
            inode = self.sample.inodes[leaf]
            self.call(9, fd=fd, args=(number,), data=(9, inode, mode, 501, 1, actual))
            self.point(10, args=(1, 501, 501))
            self.point(10, args=(2, 1, 1))
            self.point(10, args=(3, actual, size), result=int(actual == size))
            if actual != size:
                return
            self.point(10, args=(4, mode, 0o100600), result=int(mode == 0o100600))
            if mode == 0o100600:
                self.call(11, fd=fd, args=(number, 0x100), errno=2)

    def close(self, fd, number=_FILE_FD):
        self.call(18, fd=fd, args=(number,))

    def private_read(self, name, size):
        leaf = self.sample.leaves[name]
        with self.span(3, args=(size,), result=1, tag=leaf):
            fd = self.open(leaf, READ_CLOCK)
            self.regular(fd, leaf, size)
            self.call(16, fd=fd, args=(_FILE_FD, size, 0), result=size)
            self.close(fd)
            self.call(19, args=(self.directory_fd,))

    def record_fields(self, kind):
        # soceffects.race_record emits fields in this order, including the
        # exact correlation bytes without the padding in the packed record.
        raw = self.sample.record_bytes[kind]
        for domain, value in (
            (2, raw[12:28]), (12, raw[28:44]), (3, raw[204:236]), (4, raw[-32:]),
            (5, raw[268:300]), (6, raw[108:140]), (7, raw[300:332]), (8, raw[332:364]),
            (9, raw[236:268]), (10, raw[44:76]), (11, raw[76:108]),
            (13, raw[407:407 + int.from_bytes(raw[405:407], "little")]),
        ):
            self.operand(domain, value)
        issued, expires, _, phases, ordinal, acknowledged, category = _RECORD_FIELDS.unpack_from(raw, 364)
        self.point(37, args=(raw[8], ordinal, phases, issued, expires, acknowledged), result=category)

    def read(self, kind, state="verified", *, measured=0):
        leaf = self.sample.leaves[kind]
        status = {"missing": 0, "io": 1, "short": 1, "bad-mac": 1, "verified": 2}[state]
        with self.span(1, result=status, args=(kind, _RECORD_SIZE), tag=leaf):
            self.ready()
            fd = self.open(leaf, READ_RECORD, error={"missing": 2, "io": 5}.get(state, 0))
            if state in ("missing", "io"):
                return
            self.regular(fd, leaf, _RECORD_SIZE, measured=measured if state == "short" else None)
            if state != "short":
                self.call(16, fd=fd, args=(_FILE_FD, _RECORD_SIZE, 0), result=_RECORD_SIZE)
            self.point(20, args=(8, kind), result=int(state != "short"))
            for i in range(1, 8):
                result = -1 if state == "short" else int(state != "bad-mac" or i != 7)
                self.point(20, args=(i, kind), result=result)
            if state == "verified":
                self.call(17, fd=fd, args=(_FILE_FD, 51))
            self.point(20, args=(9, kind), result=1 if state == "verified" else -1)
            self.close(fd)
            self.point(20, args=(10, kind))
            if state == "verified":
                self.call(19, args=(self.directory_fd,))
            self.point(20, args=(11, kind), result=1 if state == "verified" else -1)
            if state == "verified":
                self.record_fields(kind)

    def lock(self, kind, result="held", *, open_errno=0, open_first=False, creates=None):
        leaf = self.sample.leaves["submission" if kind == 1 else "resource"]
        # Each locked descriptor stays live across later journal operations.
        number = 8 if kind == 1 else 9
        with self.span(5, result=number if result == "held" else -1, args=(kind,), tag=leaf):
            if not open_first:
                self.directory()
            if kind == 1 and self.binding.lock_grammar == 2:
                existing = self.role != self.sample.creator if creates is None else not creates
                fd = self.open(leaf, OPEN_LOCK_EXCLUSIVE, 0o600, number=number,
                               error=17 if existing else open_errno)
                if existing:
                    fd = self.open(leaf, READ_RECORD, number=number, error=open_errno)
            else:
                fd = self.open(leaf, OPEN_LOCK, 0o600, number=number, error=open_errno)
            if open_first:
                self.directory()
            if open_errno:
                return
            self.regular(fd, leaf, 0, number=number, mode=0o100644 if result == "unsafe" else 0o100600)
            if result != "unsafe":
                self.call(13, fd=fd, args=(number, 6), result=0 if result == "held" else -1,
                          errno=0 if result == "held" else 35)
            if result != "held":
                self.close(fd, number)
                return
        return fd, number

    def publish(self, kind, *, state="durable", after_open=None, after_write=None):
        leaf = self.sample.leaves[kind]
        result = 2 if state == "durable" else 1
        with self.span(2, result=result, args=(kind, int(kind in (CLAIM, RECEIPT)), _RECORD_SIZE), tag=leaf):
            self.ready()
            self.record_fields(kind)
            with self.span(4, result=result, args=(_RECORD_SIZE,), tag=leaf):
                fd = self.open(leaf, CREATE, 0o600, error=0 if state == "durable" else 17)
                if state != "durable":
                    for step in range(1, 7):
                        self.point(44, args=(step,), result=-1)
                    return
                if after_open:
                    after_open()
                self.call(14, fd=fd, args=(_FILE_FD, 0o600))
                self.point(44, args=(1,))
                self.call(15, fd=fd, args=(_FILE_FD, _RECORD_SIZE, 0), result=_RECORD_SIZE)
                self.point(44, args=(2,))
                if after_write:
                    after_write()
                self.regular(fd, leaf, _RECORD_SIZE)
                self.point(44, args=(3,))
                self.call(17, fd=fd, args=(_FILE_FD, 51))
                self.point(44, args=(4,))
                self.close(fd)
                self.point(44, args=(5,))
                self.call(19, args=(self.directory_fd,))
                self.point(44, args=(6,))

    def fresh(self, *, success=1):
        self.call(28, result=success, data=(self.now, _TICK + self.sample.counter, _NOW, _EXPIRES, _TICK, 1))

    def cut(self, cut, ordinal=0, *, watcher=None):
        with self.span(31, args=(cut, ordinal), result=1):
            if watcher:
                watcher()

    def anchor(self, point, kind, ordinal=0):
        with self.span(29, args=(point, kind, ordinal), result=1):
            self.operand(4, self.sample.tag(kind))

    def apply_prefix(self, *, wrong=False):
        self.operand(14, ZERO)  # Standalone preview binding
        self.auth(_APPLY)
        self.ready()
        self.predicate(1)
        self.predicate(2)
        self.point(38, args=(_NOW, _EXPIRES), result=0)
        self.operand(2, _INTENT)
        self.operand(4, _WRONG_CONFIRM if wrong else self.sample.tag(PREVIEW))
        self.operand(3, _PLAN)
        self.operand(9, ZERO)
        self.read(PREVIEW)
        self.predicate(3)
        self.predicate(4)
        self.predicate(5, value=int(not wrong))
        if not wrong:
            self.predicate(6)
            self.predicate(7)

    def show(self, category, phase):
        complete = int(category == 5)
        self.point(33, args=(phase, complete, 0, complete), result=category)

    def output(self, category, phase, *, selected=False, status=False, chunks=None):
        if not status:
            self.predicate(29, value=int(selected))
        if selected:
            self.auth(_PROJECT, direct=True)
        name = {(1, 0): "denial", (2, 0): "unused", (5, 1): "verified-receipt",
                (7, 0): "u0", (7, 1): "u1"}[category, phase]
        # fmt.println writes the outer header. fixture_write_output traces
        # only the LF-terminated payload, including a selected result.
        payload = _HEADERS["winner" if selected else name].split(b"\n", 1)[1]
        writes = ((len(payload), 0, len(payload), 0),) if chunks is None else chunks
        for remaining, offset, result, errno in writes:
            self.call(15, args=(1, remaining, offset), result=result, errno=errno)

    def status_observer(self, branch):
        with self.span(41):
            self.auth(_STATUS)
            self.read(PREVIEW)
            self.predicate(11)
            self.predicate(12)
            with self.span(42):
                self.operand(4, self.sample.tag(PREVIEW))
                yield from self.reopen(branch)
            self.auth(_STATUS)
            self.show(*status_outcome(branch))

    def reopen(self, branch):
        if branch == "unused":
            self.read(CONSUMED, "missing")
            self.read(ACTION, "missing")
            return
        self.read(CONSUMED)
        self.predicate(13)
        self.predicate(14)
        self.anchor(1, CONSUMED)
        for kind, label in ((ACTION, "action"), (CLAIM, "claim"), (RECEIPT, "receipt")):
            state = next((s for s in ("missing", "short") if branch == f"{s}-{label}"), "verified")
            if branch in ("outstanding", "late-outstanding", "early-reply") and kind == RECEIPT:
                state = "missing"
            self.read(kind, state)
            if kind == RECEIPT and state == "missing":
                self.read(RESOLUTION, "missing")
                if branch == "late-outstanding":
                    yield
                return
            if state != "verified":
                return
            if kind == ACTION:
                for site in (15, 16, 17, 18):
                    self.predicate(site)
                self.live()
            elif kind == CLAIM:
                for site in (19, 20, 21, 22, 23):
                    self.predicate(site, 1)
            else:
                self.predicate(24, 1)

    def status(self, branch, *, chunks=None):
        self.enter(verb=4)
        run_to_completion(self.status_observer(branch))
        self.output(*status_outcome(branch), status=True, chunks=chunks)

    def observe(self, branch, *, before_lock=None):
        run_to_completion(self.observation(branch, before_lock=before_lock))

    def observation(self, branch, *, before_lock=None):
        self.enter()
        with self.span(40):
            self.apply_prefix(wrong=branch == "wrong-confirmation")
            if branch == "wrong-confirmation":
                category, phase = 1, 0
            elif branch in ("busy", "stale-missing", "unused-expiry", "lock-unsafe-mode", "lock-symlink"):
                self.read(CONSUMED, "missing")
                if before_lock:
                    before_lock()
                category, phase = self.observe_lock(branch), 0
            elif branch in ("short-consumed", "truncated-consumed", "bad-consumed-mac"):
                self.read(CONSUMED, "bad-mac" if branch == "bad-consumed-mac" else "short",
                          measured=_RECORD_SIZE - 1 if branch == "truncated-consumed" else 0)
                category, phase = 7, 0
            else:
                self.read(CONSUMED)
                for site in (8, 9, 10):
                    self.predicate(site)
                yield from self.status_observer(branch)
                category, phase = status_outcome(branch)
            if branch in _DIRECT_OBSERVATIONS:
                self.show(category, phase)
        self.output(category, phase)

    def observe_lock(self, branch):
        failure = {"busy": "busy", "lock-unsafe-mode": "unsafe", "lock-symlink": "symlink"}
        if branch in failure:
            options = self.sample.contender_lock if branch == "busy" else {}
            if branch == "lock-symlink":
                options = {"open_errno": 62}
            self.lock(1, failure[branch], **options)
            return 7
        fd = self.lock(1)
        self.predicate(26)
        self.fresh(success=int(branch != "unused-expiry"))
        if branch == "stale-missing":
            self.cut(0)
            self.publish(CONSUMED, state="exists")
        self.close(*fd)
        return 1 if branch == "unused-expiry" else 7

    def win(self, branch, observer):
        def observe_here(name):
            def run():
                ack = self.sample.ticket()
                observer.observe(_IN_WRITE.get(branch, branch))
                reap, release = self.sample.ticket(), self.sample.ticket()
                self.sample.barrier_tickets.extend((ack, reap, release))
            return run if branch == name else None

        def hold_before_wire():
            self.sample.stamp_barrier()  # Writer acknowledged Before_Wire.
            next(late)  # Reader reached Resolution_Missing.
            self.sample.stamp_barrier()  # Reader acknowledged Resolution_Missing.
            self.sample.stamp_barrier()  # Release writer while reader stays paused.

        self.enter()
        with self.span(40):
            self.apply_prefix()
            self.read(CONSUMED, "missing")
            submission = self.lock(1)
            self.predicate(26)
            self.fresh()
            self.cut(0, watcher=observe_here("busy"))
            self.publish(CONSUMED, after_open=observe_here("short-consumed"),
                         after_write=observe_here("verified-consumed-in-write"))
            self.cut(1, watcher=observe_here("missing-action"))
            self.auth(_APPLY)
            self.live()
            resource = self.lock(2)
            self.publish(ACTION, after_open=observe_here("short-action"),
                         after_write=observe_here("verified-action-in-write"))
            self.close(*resource)
            self.cut(2, watcher=observe_here("missing-claim"))
            self.auth(_PHASE)
            self.fresh()
            self.call(45, args=(1,))
            self.predicate(34, 1)
            self.predicate(35, 1)
            self.auth(_WIRE)
            self.fresh()
            self.publish(CLAIM, after_open=observe_here("short-claim"),
                         after_write=observe_here("verified-claim-in-write"))
            self.anchor(0, CLAIM, 1)
            self.cut(3, 1)
            late = observer.observation(branch) if branch == "late-outstanding" else None
            self.cut(4, 1, watcher=hold_before_wire if late is not None else None)
            self.exchange(observe_here("outstanding"))
            self.cut(5, 1, watcher=observe_here("early-reply"))
            self.auth(_WIRE)
            self.predicate(25, 1)
            self.auth(_PUBLISH)
            self.cut(6, 1)
            self.anchor(2, RECEIPT, 1)
            self.publish(RECEIPT, after_open=observe_here("short-receipt"),
                         after_write=observe_here("verified-receipt-in-write"))
            self.cut(7, 1)
            self.auth(_PUBLISH)
            self.close(*submission)
            self.show(5, 1)
        self.output(5, 1, selected=True)
        if late is not None:
            self.sample.stamp_barrier()  # Reap writer.
            self.sample.stamp_barrier()  # Release reader.
            run_to_completion(late)

    def exchange(self, watcher):
        with self.span(32, args=(1,), data=(1, 200)):
            self.auth(_WIRE)
            # Transport admits perform, the hop and dial before connecting.
            for _ in range(3):
                self.auth(_SEND)
            self.point(34, args=(4444,), result=0)
            accept = self.sample.ticket()
            self.auth(_SEND)  # First-write gate
            self.fresh()
            self.predicate(27, 1)
            self.predicate(32)
            self.point(35, result=0)
            self.auth(_SEND)  # Separate body write
            request = self.sample.ticket()
            if watcher:
                watcher()
            reply = self.sample.ticket()
            peer = self.sample.peer
            connection = len(peer.accepts) + 1
            observed = Request(connection, request, reply, "POST", "api.x.com", "/2/tweets",
                               "application/json", _BODY, True, 200, _RESPONSE)
            self.sample.peer = replace(peer, accepts=(*peer.accepts, (connection, accept)),
                                       requests=(*peer.requests, observed))


class Sample:
    def __init__(self, branch="busy", winner=1, *, fault=None, contender_lock=None,
                 lock_grammar=1, creator=None, preexisting_submission=False):
        self.counter = 0
        self.barrier_tickets = []
        digest = b"y" * 32 if lock_grammar == 2 else b"x" * 32
        self.bindings = tuple(Binding(role, _NONCE, bytes([role]) * 32, digest, *_DIRECTORY_ID,
                                      lock_grammar=lock_grammar)
                              for role in (1, 2))
        self.preexisting_submission = preexisting_submission
        self.creator = None if preexisting_submission or fault else winner if creator is None else creator
        self.contender_lock = contender_lock or {}
        self.traces = tuple(Trace(self, i) for i in (1, 2))
        self.peer = Peer(4444, (), (), 0, 0)
        names = names_for_intent()
        self.leaves = {kind: wire_commitment(1, leaf) for kind, leaf in names.items()}
        self.inodes = {leaf: i for i, leaf in enumerate(self.leaves.values(), 41)}
        self.records, self.record_bytes, entries = {}, {}, {}
        for kind, parent in ((PREVIEW, None), (CONSUMED, PREVIEW), (ACTION, CONSUMED),
                             (CLAIM, CONSUMED), (RECEIPT, CLAIM)):
            raw = pack_record(kind, ZERO if parent is None else self.tag(parent))
            self.record_bytes[kind] = raw
            rec = record_evidence(nonce=_NONCE, leaf=names[kind], expected_prefix=raw[:-32],
                                  observed=raw, key=_KEY)
            self.records[kind] = rec
            entries[rec.leaf] = self.entry(rec.leaf, len(raw), rec.fingerprint)
        for name, payload in (("clock", _CLOCK), ("key", _KEY), ("submission", b""), ("resource", b"")):
            leaf = self.leaves[name]
            entries[leaf] = self.entry(leaf, len(payload), fingerprint(payload))
        initial = {self.leaves[name]: entries[self.leaves[name]] for name in (PREVIEW, "clock", "key")}
        if preexisting_submission:
            initial[self.leaves["submission"]] = entries[self.leaves["submission"]]
        assertion = [wire_commitment(4, self.tag(PREVIEW))] * (1 if fault else 2)
        now = _EXPIRES + 1 if fault == "unused-expiry" else _NOW
        win, obs = self.traces[winner - 1], self.traces[2 - winner]
        if fault:
            self.records = {PREVIEW: self.records[PREVIEW]}
            if fault == "missing-grant":
                win.enter(missing_grant=True)
            else:
                if fault in ("lock-unsafe-mode", "lock-symlink", "unused-expiry"):
                    leaf = self.leaves["submission"]
                    mode, payload = {
                        "lock-unsafe-mode": (0o100644, b""),
                        "lock-symlink": (0o120777, names[PREVIEW]),
                        "unused-expiry": (0o100600, b""),
                    }[fault]
                    initial[leaf] = self.entry(leaf, len(payload), fingerprint(payload), mode)
                else:
                    leaf = self.leaves[CONSUMED]
                    raw = self.record_bytes[CONSUMED]
                    malformed = raw[:-1]
                    if fault == "bad-consumed-mac":
                        malformed += bytes((raw[-1] ^ 1,))
                    initial[leaf] = self.entry(leaf, len(malformed), fingerprint(malformed))
                win.now = now
                win.observe(fault)
            entries = dict(initial)
        elif branch == "stale-missing":
            def publish_while_missing_is_held():
                self.stamp_barrier()  # Reader acknowledged Consumed_Missing.
                win.win(branch, obs)
                self.stamp_barrier()  # Reap writer.
                self.stamp_barrier()  # Release reader.

            obs.observe(branch, before_lock=publish_while_missing_is_held)
        else:
            if branch == "wrong-confirmation":
                assertion[obs.role - 1] = wire_commitment(4, _WRONG_CONFIRM)
                obs.observe(branch)
            win.win(branch, obs)
            if branch == "verified-receipt":
                obs.observe(branch)
        self.fixture = Fixture(501, _INHERITED_FDS[:len(assertion)], _NOW, _EXPIRES,
                               (now,) * len(assertion), _TICK,
                               self.records, initial, entries, tuple(assertion), self.leaves["clock"],
                               self.leaves["submission"], self.leaves["resource"],
                               self.leaves[RESOLUTION], self.counter, tuple(self.barrier_tickets),
                               fault_consumed=self.leaves[CONSUMED] if fault else ZERO,
                               grant_absent=fault == "missing-grant")

    def tag(self, kind):
        return self.record_bytes[kind][-32:]

    def ticket(self):
        self.counter += 1
        return self.counter

    def stamp_barrier(self):
        self.barrier_tickets.append(self.ticket())

    def entry(self, leaf, size, digest, mode=0o100600):
        return Entry(Metadata(9, self.inodes[leaf], mode, 501, 1, size), digest)

    def audit(self, *, fixture=None, peer=None, bindings=None, files=None, preexisting_submission=None):
        if preexisting_submission is None:
            preexisting_submission = self.preexisting_submission
        return audit_pair(event_files=files if files is not None else tuple(t.data() for t in self.traces),
                          bindings=bindings if bindings is not None else self.bindings,
                          fixture=fixture or self.fixture, peer=peer or self.peer,
                          preexisting_submission=preexisting_submission)

    def reader(self, branch, inventory, *, now=_NOW, reapply=False, chunks=None):
        self.counter = 0
        trace = Trace(self, 1)
        trace.now = now
        if reapply:
            trace.observe(branch)
        else:
            trace.status(branch, chunks=chunks)
        fixture = replace(self.fixture, initial=inventory, final=inventory,
                          directory_fd=_INHERITED_FDS[:1], now=(now,),
                          confirmation=(wire_commitment(4, self.tag(PREVIEW)),),
                          ticket_count=self.counter, barrier_tickets=())
        return trace, fixture


_HEADERS = {
    "winner": b'0 Complete 1 true\n{"category":"Complete","phase":1,"confirmed":1,"acknowledged":0,"durable":true}\n{"id":"81"}\n',
    "verified-receipt": b'0 Complete 1 true\n{"category":"Complete","phase":1,"confirmed":1,"acknowledged":0,"durable":true}\n',
    "unused": b'1 Unsent 0 false\n{"category":"Unsent","phase":0,"confirmed":0,"acknowledged":0,"durable":false}\n',
    "u0": b'1 Unknown 0 false\n{"category":"Unknown","phase":0,"confirmed":0,"acknowledged":0,"durable":false}\n',
    "u1": b'1 Unknown 0 false\n{"category":"Unknown","phase":1,"confirmed":0,"acknowledged":0,"durable":false}\n',
    "denial": b'2 Denied 0 false\n{"category":"Denied","phase":0,"confirmed":0,"acknowledged":0,"durable":false}\n',
}


def mutate(trace, code, stage, *, occurrence=0, field=7, value=None, parent=None, args=()):
    """Edit an independently chosen field in exactly one slot."""
    def matches(fields):
        if fields[5:7] != (code, stage) or fields[9:9 + len(args)] != args:
            return False
        if parent is None:
            return True
        start = trace.slots[fields[2] - 1]
        if not start[3]:
            return False
        owner = trace.slots[start[3] - 1]
        return owner[5] == parent[0] and owner[9:9 + len(parent[1])] == parent[1]

    candidates = [i for i, fields in enumerate(trace.slots) if matches(fields)]
    index = candidates[occurrence]
    slot = trace.slots[index]
    trace.slots[index] = slot[:field] + (value,) + slot[field + 1:]


def move_tickets(sample, moved, *, before):
    """Reschedule cross-role evidence while preserving reservation IDs."""
    moved = set(moved)
    tickets = [n for n in range(1, sample.counter + 1) if n not in moved]
    offset = tickets.index(before)
    tickets[offset:offset] = sorted(moved)
    new = {old: n for n, old in enumerate(tickets, 1)}
    for trace in sample.traces:
        trace.slots = [(slot[0], new[slot[1]], *slot[2:]) for slot in trace.slots]
    sample.fixture = replace(sample.fixture, barrier_tickets=tuple(new[t] for t in sample.fixture.barrier_tickets))
    request, = sample.peer.requests
    sample.peer = replace(sample.peer, accepts=tuple((connection, new[t]) for connection, t in sample.peer.accepts),
                          requests=(replace(request, head_ticket=new[request.head_ticket],
                                            reply_ticket=new[request.reply_ticket]),))


def submission_openings(trace):
    stream = decode_events(trace.data(), trace.binding)
    scope = next(op for op in stream.all(5) if op.args == (1,))
    return stream.within(scope, code=8)


class RaceOracleTest(unittest.TestCase):
    def test_exclusive_grammar_is_selected_by_pinned_binary(self):
        historic, exclusive = Sample(), Sample(lock_grammar=2)
        self.assertIsNone(historic.audit().submission_creator)
        self.assertEqual(exclusive.audit().submission_creator, 1)
        for sample, version in ((historic, 2), (exclusive, 1)):
            with self.subTest(version=version), self.assertRaises(AuditError):
                sample.audit(bindings=tuple(replace(b, lock_grammar=version) for b in sample.bindings))
        with self.assertRaisesRegex(AuditError, "^pair bindings$"):
            exclusive.audit(bindings=(exclusive.bindings[0], replace(exclusive.bindings[1], lock_grammar=1)))
        for version in (0, 3, True):
            with self.subTest(version=version), self.assertRaisesRegex(AuditError, "unsupported submission lock grammar"):
                exclusive.audit(bindings=tuple(replace(b, lock_grammar=version) for b in exclusive.bindings))
        with self.assertRaisesRegex(AuditError, "^foreign event binding$"):
            exclusive.audit(bindings=tuple(replace(b, binary_sha256=b"z" * 32) for b in exclusive.bindings))
        with self.assertRaisesRegex(AuditError, "^foreign event binding$"):
            exclusive.audit(files=tuple(trace.data() for trace in reversed(exclusive.traces)))

    def test_exclusive_pair_directed_creation_and_lookup(self):
        for winner in (1, 2):
            for branch in ("busy", "stale-missing", "verified-receipt"):
                with self.subTest(winner=winner, branch=branch):
                    sample = Sample(branch, winner, lock_grammar=2)
                    prediction = sample.audit()
                    self.assertEqual(prediction.submission_creator, winner)
                    verify_control(prediction=prediction, expected_observer=branch, winner=winner)
            with self.subTest(winner=winner, branch="preexisting"):
                sample = Sample(winner=winner, lock_grammar=2, preexisting_submission=True)
                prediction = sample.audit()
                self.assertIsNone(prediction.submission_creator)
                verify_control(prediction=prediction, expected_observer="busy", winner=winner)
                with self.assertRaisesRegex(AuditError, "unexpected effect"):
                    sample.audit(preexisting_submission=False)
                leaf = sample.fixture.submission
                old = sample.fixture.initial[leaf]
                changed = replace(old, metadata=replace(old.metadata, inode=old.metadata.inode + 100))
                with self.assertRaisesRegex(AuditError, "replacement"):
                    sample.audit(fixture=replace(sample.fixture, initial={**sample.fixture.initial, leaf: changed}))

    def test_exclusive_creator_can_lose_flock_with_overlapping_opens(self):
        for winner in (1, 2):
            with self.subTest(winner=winner):
                sample = Sample(winner=winner, lock_grammar=2, creator=3 - winner)
                holder, creator = sample.traces[winner - 1], sample.traces[2 - winner]
                lookup, _ = submission_openings(holder)
                create, = submission_openings(creator)
                with self.assertRaisesRegex(AuditError, "^impossible causal order$"):
                    sample.audit()
                move_tickets(sample, (s[1] for s in creator.slots if s[1] <= create.begin.ticket),
                             before=lookup.begin.ticket)
                lookup, _ = submission_openings(holder)
                create, = submission_openings(creator)
                self.assertLess(create.begin.ticket, lookup.begin.ticket)
                self.assertLess(lookup.end.ticket, create.end.ticket)
                prediction = sample.audit()
                self.assertEqual(prediction.submission_creator, creator.role)
                verify_control(prediction=prediction, expected_observer="busy", winner=winner)

    def test_exclusive_pair_rejects_forged_busy_and_stale_acquisition(self):
        for winner in (1, 2):
            for branch, location in (("busy", "before-flock"), ("busy", "after-close"),
                                     ("stale-missing", "before-close")):
                with self.subTest(winner=winner, branch=branch, location=location):
                    sample = Sample(branch, winner, lock_grammar=2)
                    holder, observer = sample.traces[winner - 1], sample.traces[2 - winner]
                    held = decode_events(holder.data(), holder.binding)
                    flock = held.all(13)[0]
                    release = next(op for op in held.all(18) if op.begin.fd_id == flock.begin.fd_id)
                    if location == "before-flock":
                        move_tickets(sample, (s[1] for s in observer.slots), before=flock.begin.ticket)
                    else:
                        stream = decode_events(observer.data(), observer.binding)
                        scope, = stream.all(5)
                        before = held.all(33)[0].begin.ticket if location == "after-close" else release.begin.ticket
                        move_tickets(sample, (s[1] for s in observer.slots if s[1] >= scope.begin.ticket), before=before)
                    with self.assertRaisesRegex(AuditError, "^impossible causal order$"):
                        sample.audit()

    def test_exclusive_pair_rejects_open_errors_and_conflicting_creation(self):
        for winner in (1, 2):
            for errno in (2, 5, 35):
                with self.subTest(winner=winner, errno=errno):
                    sample = Sample(winner=winner, lock_grammar=2, contender_lock={"open_errno": errno})
                    with self.assertRaisesRegex(AuditError, rf"role {3 - winner} submission lock-open-io "
                                                           rf"\(errno {errno}, exclusive create errno 17\)"):
                        sample.audit()
            with self.subTest(winner=winner, error="first-open ENOENT"):
                sample = Sample(winner=winner, lock_grammar=2, contender_lock={"creates": True, "open_errno": 2})
                with self.assertRaisesRegex(AuditError, rf"role {3 - winner} submission lock-open-io \(errno 2\)"):
                    sample.audit()
            with self.subTest(winner=winner, error="two exclusive creations"):
                sample = Sample(winner=winner, lock_grammar=2, contender_lock={"creates": True})
                with self.assertRaisesRegex(AuditError, "exactly one exclusive creation"):
                    sample.audit()
            for creator, message in ((0, "exactly one"), (winner, "pinned preexisting")):
                with self.subTest(winner=winner, creator=creator):
                    sample = Sample(winner=winner, lock_grammar=2, creator=creator)
                    fixture = sample.fixture
                    if creator:
                        leaf = fixture.submission
                        fixture = replace(fixture, initial={**fixture.initial, leaf: fixture.final[leaf]})
                    with self.assertRaisesRegex(AuditError, message):
                        sample.audit(fixture=fixture, preexisting_submission=bool(creator))

            sample = Sample("stale-missing", winner, lock_grammar=2)
            observer = sample.traces[2 - winner]
            mutate(observer, 8, 2, parent=(4, (_RECORD_SIZE,)), field=8, value=2)
            with self.assertRaisesRegex(AuditError, "uncertain or misreported publication"):
                sample.audit()

    def test_exclusive_pair_binds_both_opens_to_the_inspected_inode(self):
        for winner in (1, 2):
            with self.subTest(winner=winner):
                sample = Sample(winner=winner, lock_grammar=2)
                observer = sample.traces[2 - winner]
                with self.assertRaisesRegex(AuditError, "different directory descriptor than its inherited pin"):
                    sample.audit(fixture=replace(sample.fixture, directory_fd=tuple(reversed(_INHERITED_FDS))))
                mutate(observer, 9, 2, parent=(7, (8, 0)), field=10, value=199)
                with self.assertRaisesRegex(AuditError, "pinned inode or metadata mismatch"):
                    sample.audit()

    def test_exclusive_fault_and_status_entry_points(self):
        for fault in ("missing-grant", "unused-expiry", "lock-unsafe-mode", "lock-symlink",
                      "truncated-consumed", "bad-consumed-mac"):
            with self.subTest(fault=fault):
                sample = Sample(fault=fault, lock_grammar=2)
                trace = sample.traces[0]
                row = audit_fault(event_file=trace.data(), binding=trace.binding, fixture=sample.fixture,
                                  peer=sample.peer, fault=fault)
                self.assertEqual(row.cause, fault)
        sample = Sample("verified-receipt", lock_grammar=2)
        for reapply in (False, True):
            with self.subTest(reapply=reapply):
                trace, fixture = sample.reader("verified-receipt", sample.fixture.final,
                                               now=_NOW + 301, reapply=reapply)
                row = audit_status(event_file=trace.data(), binding=trace.binding, fixture=fixture,
                                   peer=Peer(4444, (), (), 0, 0), reapply=reapply)
                self.assertEqual(row.phase, 1)

    def test_native_pair_rejects_same_inode_with_wrong_inherited_descriptor(self):
        for winner in (1, 2):
            sample = Sample(winner=winner)
            self.assertEqual(sample.audit().winner, winner)
            for index, trace in enumerate(sample.traces):
                with self.subTest(winner=winner, role=trace.role):
                    stream = decode_events(trace.data(), trace.binding)
                    self.assertEqual((stream.binding.device, stream.binding.inode), _DIRECTORY_ID)
                    pins = list(sample.fixture.directory_fd)
                    self.assertEqual(stream.directory_fd, pins[index])
                    pins[index] = _OTHER_FDS[index]
                    # Change only this role's expected number. All recorded
                    # operations still agree on the original number and inode.
                    with self.assertRaisesRegex(AuditError, rf"^role {trace.role} used a different directory descriptor"):
                        sample.audit(fixture=replace(sample.fixture, directory_fd=tuple(pins)))

    def test_native_files_consume_reservations_with_an_independent_parent_pin(self):
        # Every directory fstat identifies the same pinned device and inode.
        for branch, fault in (
            ("busy", None), ("stale-missing", None), ("short-consumed", None), ("short-action", None),
            ("short-claim", None), ("short-receipt", None), ("outstanding", None),
            ("late-outstanding", None), ("early-reply", None), ("verified-receipt-in-write", None),
            ("busy", "missing-grant"), ("busy", "unused-expiry"), ("busy", "lock-unsafe-mode"),
            ("busy", "lock-symlink"), ("busy", "truncated-consumed"), ("busy", "bad-consumed-mac"),
        ):
            with self.subTest(branch=branch, fault=fault):
                sample = Sample(branch, fault=fault)
                fixture = sample.fixture
                for trace, pin in zip(sample.traces, fixture.directory_fd):
                    stream = decode_events(trace.data(), trace.binding)
                    self.assertEqual(stream.directory_fd, pin)
                    files = FileAudit(stream, fixture)
                    files.read_key()
                    for clock in stream.all(24):
                        NativeEvidence(stream, fixture, files).site(clock, 30, (28, 0), result=1)
                        files.read(clock, fixture.clock)
                    for read in stream.all(1):
                        kind, extent = read.args
                        self.assertEqual(extent, 951)
                        files.read(read, sample.leaves[kind], kind)
                    for lock in stream.all(5):
                        leaf = fixture.submission if lock.args == (1,) else fixture.resource
                        files.locks(lock, leaf)
                    for create in stream.all(2):
                        files.publish(create, sample.leaves[create.args[0]])
                    required = fault != "missing-grant"
                    size = 0
                    if required:
                        show, = stream.all(33)
                        phase, _, _, _ = show.args
                        terminal = {
                            (1, 0): "denial", (5, 1): "winner" if trace.role == 1 and not fault
                            else "verified-receipt", (7, 0): "u0", (7, 1): "u1",
                        }[show.result, phase]
                        size = len(_HEADERS[terminal].split(b"\n", 1)[1])
                    files.driver_output(required=required, expected_size=size, separate_lf=False)

        sample = Sample("verified-receipt")
        final = sample.fixture.final
        before_receipt = {leaf: entry for leaf, entry in final.items() if leaf != sample.leaves[RECEIPT]}
        for branch, inventory in (("unused", sample.fixture.initial), ("outstanding", before_receipt),
                                  ("verified-receipt", final)):
            with self.subTest(status=branch):
                trace, fixture = sample.reader(branch, inventory)
                stream = decode_events(trace.data(), trace.binding)
                files = FileAudit(stream, fixture)
                files.read_key()
                for read in stream.all(1):
                    kind = read.args[0]
                    files.read(read, sample.leaves[kind], kind)
                terminal = "u1" if branch == "outstanding" else branch
                files.driver_output(required=True, expected_size=len(_HEADERS[terminal].split(b"\n", 1)[1]),
                                    separate_lf=False)

        sample = Sample("stale-missing")
        sample.audit()
        observer = sample.traces[1]
        mutate(observer, 44, 3, args=(1,), value=1)
        stream = decode_events(observer.data(), observer.binding)
        create, = stream.all(2)
        with self.assertRaisesRegex(AuditError, "uncertain or misreported publication"):
            FileAudit(stream, sample.fixture).publish(create, sample.leaves[CONSUMED])
        with self.assertRaisesRegex(AuditError, "uncertain or misreported publication"):
            sample.audit()

    def test_clean_rows_both_ways(self):
        cases = (
            ("busy", "busy", "u0"), ("stale-missing", "stale-missing", "u0"),
            ("short-consumed", "short-consumed", "u0"), ("missing-action", "missing-action", "u0"),
            ("short-action", "short-action", "u0"), ("missing-claim", "missing-claim", "u1"),
            ("short-claim", "short-claim", "u1"), ("outstanding", "outstanding", "u1"),
            ("late-outstanding", "outstanding", "u1"), ("short-receipt", "short-receipt", "u1"),
            ("verified-receipt", "verified-receipt", "verified-receipt"),
            ("verified-consumed-in-write", "missing-action", "u0"),
            ("verified-action-in-write", "missing-claim", "u1"),
            ("verified-claim-in-write", "outstanding", "u1"),
            ("verified-receipt-in-write", "verified-receipt", "verified-receipt"),
            ("wrong-confirmation", "wrong-confirmation", "denial"),
        )
        for (branch, expected, terminal), role in ((case, role) for case in cases for role in (1, 2)):
            with self.subTest(branch=branch, winner=role):
                sample = Sample(branch, role)
                predicted = sample.audit()
                row = verify_control(prediction=predicted, expected_observer=expected, winner=role,
                                     issued_overlap=branch == "outstanding")
                self.assertEqual(row.phase, 1 if terminal in ("u1", "verified-receipt") else 0)
                raw = tuple(Terminal(0, _HEADERS["winner" if i == role else terminal], b"")
                            for i in (1, 2))
                reopened = Terminal(0, _HEADERS["verified-receipt"], b"")
                settled = Settlement(reopened, reopened, sample.fixture.final, sample.fixture.final,
                                     _NOW + 301, _NOW + 301, Peer(4444, (), (), 0, 0), Peer(4444, (), (), 0, 0))
                got = verify_pair(prediction=predicted, terminals=raw, settlement=settled)
                self.assertTrue(got["any"])
                self.assertEqual(got["all"], terminal not in ("u0", "u1"))

    def test_acknowledged_prefix_and_independently_reaped_status(self):
        sample = Sample("outstanding")
        prediction = sample.audit()
        f = sample.fixture
        keys = (CONSUMED, ACTION, CLAIM, "submission", "resource")
        prefix = {**f.initial, **{sample.leaves[k]: f.final[sample.leaves[k]] for k in keys}}
        hold = Hold(*f.barrier_tickets, prefix, dict(prefix))
        verify_hold(prediction=prediction, fixture=f, hold=hold, checkpoint="Held_POST")
        for altered, reason in (
            (replace(hold, observer_reaped=hold.released), "during the acknowledged hold"),
            (replace(hold, after=f.final), "prefix or missing suffix"),
        ):
            with self.assertRaisesRegex(AuditError, reason):
                verify_hold(prediction=prediction, fixture=f, hold=altered, checkpoint="Held_POST")
        for branch, baseline, category, phase, expected in (
            ("unused", f.initial, 2, 0, "status-before-consume"),
            ("outstanding", prefix, 7, 1, "status-outstanding"),
            ("verified-receipt", f.final, 5, 1, "status-verified-receipt"),
        ):
            with self.subTest(branch=branch):
                status, fixture = sample.reader(branch, baseline)
                event = status.data()
                peer = Peer(4444, (), (), 0, 0)
                row = audit_status(event_file=event, binding=status.binding, fixture=fixture, peer=peer)
                self.assertEqual((row.cause, row.phase), (expected, phase))
                with self.assertRaisesRegex(AuditError, "^role 1 used a different directory descriptor"):
                    audit_status(event_file=event, binding=status.binding, peer=peer,
                                 fixture=replace(fixture, directory_fd=_OTHER_FDS[:1]))
                self.assertEqual(status_outcome(branch), (category, phase))
                terminal = "u1" if branch == "outstanding" else branch
                verify_terminal(row=row, terminal=Terminal(0, _HEADERS[terminal], b""))

    def test_native_fault_shapes_are_distinct_from_overlap(self):
        for fault, header, frame in (
            ("missing-grant", D, False), ("unused-expiry", D, True),
            ("lock-unsafe-mode", U, True), ("lock-symlink", U, True),
            ("truncated-consumed", U, True), ("bad-consumed-mac", U, True),
        ):
            with self.subTest(fault=fault):
                sample = Sample(fault=fault)
                trace = sample.traces[0]
                row = audit_fault(event_file=trace.data(), binding=trace.binding,
                                  fixture=sample.fixture, peer=sample.peer, fault=fault)
                self.assertEqual(row, Row(fault, header, 0, frame=frame))
                with self.assertRaisesRegex(AuditError, "^role 1 used a different directory descriptor"):
                    audit_fault(event_file=trace.data(), binding=trace.binding, peer=sample.peer, fault=fault,
                                fixture=replace(sample.fixture, directory_fd=_OTHER_FDS[:1]))
                raw = _HEADERS["u0" if header == U else "denial"] if frame else b"2 Denied 0 false\n"
                verify_terminal(row=row, terminal=Terminal(0, raw, b""))
                wrong = "truncated-consumed" if fault != "truncated-consumed" else "bad-consumed-mac"
                with self.assertRaises(AuditError):
                    audit_fault(event_file=trace.data(), binding=trace.binding,
                                fixture=sample.fixture, peer=sample.peer, fault=wrong)

        sample = Sample(fault="missing-grant")
        trace = sample.traces[0]
        with self.assertRaisesRegex(AuditError, "^missing grant lacks independent account evidence$"):
            audit_fault(event_file=trace.data(), binding=trace.binding, peer=sample.peer,
                        fixture=replace(sample.fixture, grant_absent=False), fault="missing-grant")
        mutate(trace, 23, 2, value=0)
        with self.assertRaisesRegex(AuditError, "^wrong current-grant refusal$"):
            audit_fault(event_file=trace.data(), binding=trace.binding, fixture=sample.fixture,
                        peer=sample.peer, fault="missing-grant")

    def test_audit_rejects_single_event_mutations_despite_same_outputs(self):
        cases = (
            ("busy", 1, 13, 2, 0, 8, 5, r"^role 2 submission flock-io \(errno 5\)$"),
            ("busy", 1, 13, 2, 0, 8, 4, r"^role 2 submission flock-io \(errno 4\)$"),
            ("busy", 1, 13, 1, 0, 10, 2, "exclusive nonblocking"),
            ("busy", 1, 8, 2, 0, 8, 5, "incorrectly classified"),  # Consumed ENOENT -> EIO
            ("busy", 0, 2, 2, 0, 7, 0, "not durable"),
            ("busy", 0, 18, 2, -1, 7, -1, "^invalid syscall result or errno$"),
            ("busy", 1, 33, 3, 0, 9, 1, "branch operation"),  # false phase
            ("busy", 0, 34, 3, 0, 9, 4445, "wrong dial endpoint"),
            ("busy", 0, 35, 3, 0, 5, 34, "branch operation"),  # second dial
            ("busy", 0, 9, 2, 0, 10, 99, "inode or metadata"),  # approval clock inode
            ("busy", 0, 24, 2, 0, 9, _NOW - 1, "^unverified approval clock$"),
            ("busy", 0, 21, 3, 0, 15, b"b" * 32, "live operand commitments"),
            ("wrong-confirmation", 1, 21, 3, 0, 15, b"b" * 32, "live operand commitments"),
            ("short-action", 1, 1, 2, -1, 7, 0, "summary disagrees"),
            ("short-action", 1, 9, 2, -1, 10, 200, "different or unsafe inode"),
            ("verified-receipt", 1, 21, 3, 0, 15, b"z" * 32, "^record commitment order, count or operand$"),
            ("outstanding", 1, 1, 1, -1, 9, RECEIPT, "read leaf, kind or extent"),
            ("wrong-confirmation", 1, 30, 3, 0, 7, 1, "^scoped business result disagrees with fixture$"),
        )
        for branch, actor, code, stage, occurrence, field, value, reason in cases:
            with self.subTest(branch=branch, code=code, stage=stage, field=field, value=value):
                sample = Sample(branch)
                sample.audit()
                parent, args = {
                    ("busy", 8): ((1, (CONSUMED, _RECORD_SIZE)), ()),
                    ("busy", 9): ((7, (_FILE_FD, len(_CLOCK))), ()),
                    ("busy", 21): ((40, ()), (3,)),
                    ("wrong-confirmation", 21): ((40, ()), (4,)),
                    ("wrong-confirmation", 30): ((40, ()), (5, 0)),
                    ("verified-receipt", 21): ((1, (RECEIPT, _RECORD_SIZE)), (12,)),
                }.get((branch, code), (None, ()))
                mutate(sample.traces[actor], code, stage, occurrence=occurrence, field=field,
                       value=value, parent=parent, args=args)
                with self.assertRaisesRegex(AuditError, reason):
                    sample.audit()

    def test_native_failed_close_and_approval_clock_bytes(self):
        sample = Sample()
        sample.audit()
        winner = sample.traces[0]
        mutate(winner, 18, 2, occurrence=-1, value=-1)
        mutate(winner, 18, 2, occurrence=-1, field=8, value=5)
        with self.assertRaisesRegex(AuditError, "^missing, duplicated or failed close$"):
            sample.audit()

        sample = Sample()
        clock = sample.fixture.clock
        initial, final = dict(sample.fixture.initial), dict(sample.fixture.final)
        initial[clock] = final[clock] = replace(initial[clock],
                                               fingerprint=fingerprint(Struct("<qq").pack(_NOW - 1, _EXPIRES)))
        fixture = replace(sample.fixture, initial=initial, final=final)
        with self.assertRaisesRegex(AuditError, "^approval clock bytes differ from the independent inventory$"):
            sample.audit(fixture=fixture)
        mutate(sample.traces[0], 21, 3, field=15, value=wire_commitment(2, bytes(16)),
               parent=(24, ()), args=(2,))
        with self.assertRaisesRegex(AuditError, "^clock read for different intent$"):
            sample.audit()

    def test_native_lock_open_order_and_pinned_directory(self):
        sample = Sample()
        sample.audit()
        observer = sample.traces[1]
        lock_parent = (5, (1,))
        with self.subTest(evidence="lock operated on a different descriptor"):
            mutate(observer, 8, 1, field=9, value=_OTHER_FDS[1], parent=lock_parent)
            with self.assertRaisesRegex(AuditError, "^open descriptor lifetime$"):
                sample.audit()
            mutate(observer, 8, 1, field=9, value=_INHERITED_FDS[1], parent=lock_parent)
            sample.audit()
        with self.subTest(evidence="directory fstat reported another inode"):
            directory = (6, (_INHERITED_FDS[1],))
            mutate(observer, 9, 2, field=10, value=_DIRECTORY_ID[1] + 1, parent=directory)
            with self.assertRaisesRegex(AuditError, "^fstat on unpinned directory$"):
                sample.audit()
        with self.subTest(evidence="lock opened before directory validation"):
            sample = Sample(contender_lock={"open_first": True})
            with self.assertRaisesRegex(AuditError, "^impossible synchronous operation order$"):
                sample.audit()
        for winner in (1, 2):
            with self.subTest(evidence="lock open ENOENT before flock", winner=winner):
                sample = Sample(winner=winner, contender_lock={"open_errno": 2})
                with self.assertRaisesRegex(AuditError, rf"^role {3 - winner} submission lock-open-io \(errno 2\)$"):
                    sample.audit()

        sample = Sample()
        fixture = sample.fixture
        leaf = fixture.resource
        resource = fixture.final[leaf]
        initial = {**fixture.initial, leaf: resource}
        sample.audit(fixture=replace(fixture, initial=initial))
        initial[leaf] = replace(resource, metadata=replace(resource.metadata, inode=200))
        with self.assertRaisesRegex(AuditError, "^unexpected effect, replacement or changed prior evidence$"):
            sample.audit(fixture=replace(fixture, initial=initial))

    def test_native_stdout_extent_and_newline_write_shape(self):
        sample = Sample("verified-receipt")
        size = len(_HEADERS["verified-receipt"].split(b"\n", 1)[1])
        peer = Peer(4444, (), (), 0, 0)
        for chunks, reason in (
            (((size, 0, -1, 4), (size, 0, 8, 0), (size - 8, 8, size - 8, 0)), None),
            (((size - 1, 0, size - 1, 0),), "^incomplete driver stdout$"),
            (((size + 1, 0, size + 1, 0),), "^incomplete driver stdout$"),
            (((size, 0, 8, 0), (size - 8, 7, size - 8, 0)), "^driver stdout offset or remaining count$"),
            (((size - 1, 0, size - 1, 0), (1, 0, 1, 0)), "^driver stdout newline write shape$"),
        ):
            with self.subTest(chunks=chunks):
                trace, fixture = sample.reader("verified-receipt", sample.fixture.final, chunks=chunks)
                if reason is None:
                    row = audit_status(event_file=trace.data(), binding=trace.binding, fixture=fixture, peer=peer)
                    verify_terminal(row=row, terminal=Terminal(0, _HEADERS["verified-receipt"], b""))
                else:
                    with self.assertRaisesRegex(AuditError, reason):
                        audit_status(event_file=trace.data(), binding=trace.binding, fixture=fixture, peer=peer)

    def test_native_settled_status_and_identical_reapply(self):
        sample = Sample("verified-receipt")
        peer = Peer(4444, (), (), 0, 0)
        for reapply, cause in ((False, "status-verified-receipt"), (True, "verified-receipt")):
            with self.subTest(reapply=reapply):
                trace, fixture = sample.reader("verified-receipt", sample.fixture.final,
                                               now=_NOW + 301, reapply=reapply)
                row = audit_status(event_file=trace.data(), binding=trace.binding, fixture=fixture,
                                   peer=peer, reapply=reapply)
                self.assertEqual(row.cause, cause)
                with self.assertRaisesRegex(AuditError, "^role 1 used a different directory descriptor"):
                    audit_status(event_file=trace.data(), binding=trace.binding, peer=peer, reapply=reapply,
                                 fixture=replace(fixture, directory_fd=_OTHER_FDS[:1]))
                verify_terminal(row=row, terminal=Terminal(0, _HEADERS["verified-receipt"], b""))
                if reapply:
                    with self.assertRaisesRegex(AuditError, r"^settled reapply needs the separate \+301 clock$"):
                        audit_status(event_file=trace.data(), binding=trace.binding,
                                     fixture=replace(fixture, now=(_NOW + 299,)), peer=peer, reapply=True)

    def test_seal_layout_and_ticket_failures(self):
        sample = Sample()
        sample.audit()
        w, o = sample.traces
        with self.assertRaisesRegex(AuditError, "foreign event binding"):
            sample.audit(files=(o.data(), w.data()))
        for offset, value, reason in (
            (136, 1, "unsealed"), (144, 0, "unsealed"), (192, 0, "slot publication"),
            (FILE_SIZE - 1, 1, "unused slots"),
        ):
            with self.subTest(offset=offset):
                raw = bytearray(w.data())
                raw[offset] = value
                with self.assertRaisesRegex(AuditError, reason):
                    sample.audit(files=(bytes(raw), o.data()))
        with self.assertRaisesRegex(AuditError, "duplicate.*ticket"):
            sample.audit(fixture=replace(sample.fixture, barrier_tickets=(*sample.fixture.barrier_tickets, 1)))
        mutate(w, 35, 3, field=1, value=w.slots[0][1])
        with self.assertRaisesRegex(AuditError, "duplicate ticket"):
            decode_events(w.data(), w.binding)

    def test_no_winner_and_double_sender(self):
        for count in (0, 2):
            with self.subTest(winners=count):
                sample = Sample("verified-receipt")
                sample.counter = 0
                sample.peer = Peer(4444, (), (), 0, 0)
                sample.traces = tuple(Trace(sample, role) for role in (1, 2))
                for trace in sample.traces:
                    if count == 0:
                        trace.observe("verified-receipt")
                    else:
                        trace.win("verified-receipt", None)
                self.assertEqual(len(sample.peer.requests), count)
                with self.assertRaisesRegex(AuditError, "no unique winner"):
                    sample.audit(fixture=replace(sample.fixture, ticket_count=sample.counter))

    def test_peer_and_independent_chain_changes(self):
        sample = Sample("outstanding")
        predicted = sample.audit()
        request, = sample.peer.requests
        for field, value in (("body", b'{"text":"Other"}'), ("authority", "wrong.example"),
                             ("authorization_matches", False), ("response", b'{}'),
                             ("body", b'{"text":"Wrong","text":"Hi"}')):
            with self.subTest(field=field, value=value), self.assertRaises(AuditError):
                sample.audit(peer=replace(sample.peer, requests=(replace(request, **{field: value}),)))
        with self.assertRaisesRegex(AuditError, "extra connection"):
            sample.audit(peer=replace(sample.peer, accepts=(*sample.peer.accepts, (2, request.head_ticket))))
        # Swapping accept and reply preserves the complete ticket count.
        connection, tick = sample.peer.accepts[0]
        with self.assertRaisesRegex(AuditError, "impossible causal order"):
            sample.audit(peer=replace(sample.peer, accepts=((connection, request.reply_ticket),),
                                      requests=(replace(request, reply_ticket=tick),)))
        with self.assertRaisesRegex(AuditError, "expected winner"):
            verify_control(prediction=predicted, expected_observer="outstanding", winner=2)
        for branch in ("late-outstanding", "early-reply"):
            outside_hold = Sample(branch).audit()
            with self.assertRaisesRegex(AuditError, "not held"):
                verify_control(prediction=outside_hold, expected_observer="outstanding", winner=1, issued_overlap=True)
        bad_chain = dict(sample.fixture.records)
        bad_chain[RECEIPT] = replace(bad_chain[RECEIPT], parent_as_tag=bad_chain[PREVIEW].commitments[2])
        with self.assertRaisesRegex(AuditError, "parent chain"):
            sample.audit(fixture=replace(sample.fixture, records=bad_chain))
        final = dict(sample.fixture.final)
        final[sample.leaves[RESOLUTION]] = final[sample.leaves[RECEIPT]]
        with self.assertRaisesRegex(AuditError, "unexpected effect"):
            sample.audit(fixture=replace(sample.fixture, final=final))

    def test_terminal_and_settlement_controls(self):
        sample = Sample("verified-receipt")
        prediction = sample.audit()
        for row, good, bad in (
            (prediction.roles[0], "winner", "verified-receipt"),
            (prediction.roles[1], "verified-receipt", "winner"),
            (prediction.roles[1], "verified-receipt", "u1"),
            (Row("outstanding", U, 1), "u1", "verified-receipt"),
            (Row("outstanding", U, 1), "u1", "u0"),
        ):
            with self.subTest(good=good, bad=bad):
                verify_terminal(row=row, terminal=Terminal(0, _HEADERS[good], b""))
                with self.assertRaises(AuditError):
                    verify_terminal(row=row, terminal=Terminal(0, _HEADERS[bad], b""))
        raw = _HEADERS["winner"]
        for terminal in (Terminal(1, raw, b""), Terminal(0, raw, b"diagnostic"),
                         Terminal(0, raw[:-1], b""), Terminal(0, raw + b"\n", b""),
                         Terminal(0, raw.replace(b'"phase":1', b'"phase":0,"phase":1'), b""),
                         Terminal(0, raw + b"provider-only-canary\n", b""),
                         Terminal(0, raw + b"synthetic-x\n", b"")):
            with self.subTest(terminal=terminal), self.assertRaises(AuditError):
                verify_terminal(row=prediction.roles[0], terminal=terminal)
        with self.assertRaisesRegex(AuditError, "secret or canary"):
            verify_terminal(row=prediction.roles[0], terminal=Terminal(0, raw, b""), forbidden=(b'"81"',))
        winner = Terminal(0, raw, b"")
        observer = Terminal(0, _HEADERS["verified-receipt"], b"")
        empty = Peer(4444, (), (), 0, 0)
        settled = Settlement(observer, observer, sample.fixture.final, sample.fixture.final,
                             _NOW + 301, _NOW + 301, empty, empty)
        verify_pair(prediction=prediction, terminals=(winner, observer), settlement=settled)
        for altered, reason in (
            (replace(settled, apply=winner), "settlement apply"),
            (replace(settled, apply_now=_NOW + 299), "settlement clock"),
            (replace(settled, inventory_after_status={}), "settlement changed"),
            (replace(settled, peer_after_apply=sample.peer), "traffic"),
        ):
            with self.subTest(reason=reason), self.assertRaisesRegex(AuditError, reason):
                verify_pair(prediction=prediction, terminals=(winner, observer), settlement=altered)

    def test_literal_historical_predicates_and_insufficient_evidence(self):
        for name, index in (("safe4", 271), ("attach1", 261)):
            raw = Path(__file__).with_name(f"race_oracle_{name}.txt").read_bytes()
            parsed = historical_extract(raw, name=name)
            self.assertEqual(parsed["classification"], "insufficient evidence")
            self.assertEqual(parsed["failureIndex"], index)
            self.assertEqual(parsed["write_wire"], "untested")
            with self.assertRaises(AuditError):
                historical_extract(raw.replace(b"Unknown", b"Denied"), name=name)
        for first, second, expected in (
            ("winner", "u0", (True, False)), ("u0", "winner", (True, False)),
            ("winner", "u1", (True, False)), ("u1", "winner", (True, False)),
            ("winner", "verified-receipt", (True, True)), ("denial", "winner", (True, True)),
            ("winner", "denial", (True, True)), ("denial", "denial", (False, True)),
        ):
            with self.subTest(first=first, second=second):
                got = historical_predicates((_HEADERS[first], _HEADERS[second]))
                self.assertEqual((got["any"], got["all"]), expected)
        self.assertEqual(historical_predicates((None, _HEADERS["winner"]))["missingIndices"], [0])
        sample = Sample("busy")
        report = historical_pair(stdout=(_HEADERS["u0"], _HEADERS["winner"]), peer=sample.peer)
        self.assertEqual((report["firstFailureLine"], report["take"], report["write_wire"]),
                         (271, True, True))
        altered = replace(sample.peer.requests[0], body=b'{"text":"Different"}')
        report = historical_pair(stdout=(_HEADERS["winner"], _HEADERS["denial"]),
                                 peer=replace(sample.peer, requests=(altered,)))
        self.assertEqual(report["firstFailureLine"], 273)


if __name__ == "__main__":
    unittest.main()
