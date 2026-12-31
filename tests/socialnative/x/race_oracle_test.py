"""Deterministic offline wire fixtures. No driver or provider is invoked."""

from contextlib import contextmanager
from dataclasses import replace
import hmac
from pathlib import Path
import unittest

from race_oracle import (
    AuditError, Binding, C, D, U, Fixture, Hold, Peer, Request, Row, Settlement, Terminal,
    audit_fault, audit_pair, audit_status, historical_extract, historical_pair, historical_predicates, verify_control, verify_hold, verify_pair, verify_terminal,
)
from race_oracle_events import HEADER, SLOT, FILE_SIZE, ZERO, decode_events
from race_oracle_files import (
    ACTION, CLAIM, CONSUMED, PREVIEW, RECEIPT, RESOLUTION, RECORD_SIZE,
    CREATE, OPEN_LOCK, READ_CLOCK, READ_RECORD, Entry, Metadata, commitment,
    fingerprint, fixture_leaves, record_evidence,
)


_RESPONSE = b'{"data": {"id": "81", "text": "Hi"}}'
_NONCE = bytes(range(32))
_KEY = bytes(range(1, 33))
_NOW = 1767441600
_APPLY = (2, 0, 0, 1, 18, 0)
_STATUS = (7, 0, 0, 1, 18, 0)
_PHASE = (2, 0, 1, 1, 18, 0)
_WIRE = (2, 0, 1, 1, 18, 3)
_SEND = (5, 2, 1, 1, 18, 3)
_PUBLISH = (6, 2, 1, 1, 18, 3)
_PROJECT = (6, 2, 0, 1, 18, 0)


class Trace:
    def __init__(self, sample, role):
        self.sample = sample
        self.role = role
        self.slots = []
        self.stack = []
        self.binding = Binding(role, _NONCE, bytes([role]) * 32, b"x" * 32, 9, 12)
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
        yield idx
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

    def predicate(self, site, ordinal=0, value=1, commitments=()):
        if not commitments:
            return self.point(30, args=(site, ordinal), result=value)
        with self.span(30, args=(site, ordinal), result=value):
            for domain, opaque in commitments:
                self.point(21, args=(domain,), result=0, tag=opaque)

    def enter(self, *, missing_grant=False, verb=3):
        with self.span(22, args=(verb, 18), result=1 if missing_grant else 5):
            with self.span(23, args=(18, 18, 1, 1), result=10 if missing_grant else 0):
                self.predicate(31, value=int(not missing_grant))
        if missing_grant or verb == 4:
            return
        self.predicate(30)
        with self.span(24, result=1, data=(_NOW, _NOW + 300)):
            self.read_clock()
            self.predicate(28)

    def auth(self, args, *, direct=False):
        if direct:
            with self.span(26, args=args, result=1):
                self.call(36, args=(1,))
            return
        with self.span(25, args=args, result=1):
            with self.span(27, args=(1,), result=1):
                self.point(27, args=(2,))
            self.auth(args, direct=True)

    def directory(self):
        with self.span(6, result=1, args=(4,)):
            self.call(9, args=(4,), data=(9, 12, 0o40700, 501, 2, 512))
            self.point(10, args=(4, 0o40700, 0o40700))
            self.point(10, args=(1, 501, 501))
            self.call(11, args=(4, 0x100), errno=2)

    def open(self, leaf, flags, mode=0, error=0):
        return self.call(8, args=(4, flags, mode), tag=leaf, result=-1 if error else 7,
                         errno=error, opens=not error)

    def regular(self, fd, leaf, size, *, measured=None, mode=0o100600):
        actual = size if measured is None else measured
        with self.span(7, fd=fd, args=(7, size), result=int(actual == size and mode == 0o100600)):
            inode = self.sample.inodes[leaf]
            self.call(9, fd=fd, args=(7,), data=(9, inode, mode, 501, 1, actual))
            self.point(10, args=(1, 501, 501))
            self.point(10, args=(2, 1, 1))
            self.point(10, args=(3, actual, size), result=int(actual == size))
            if actual != size:
                return
            self.point(10, args=(4, mode, 0o100600), result=int(mode == 0o100600))
            if mode == 0o100600:
                self.call(11, fd=fd, args=(7, 0x100), errno=2)

    def close(self, fd, fd_number=7):
        self.call(18, fd=fd, args=(fd_number,))

    def read_clock(self):
        leaf = self.sample.leaves["clock"]
        with self.span(3, args=(16,), result=1, tag=leaf):
            fd = self.open(leaf, READ_CLOCK)
            self.regular(fd, leaf, 16)
            self.call(16, fd=fd, args=(7, 16, 0), result=16)
            self.close(fd)
            self.call(19, args=(4,))

    def record_commitments(self, kind):
        for domain, value in enumerate(self.sample.records[kind].commitments, start=2):
            self.point(21, args=(domain,), tag=value, result=0)

    def read(self, kind, state="verified"):
        leaf = self.sample.leaves[kind]
        status = {"missing": 0, "io": 1, "short": 1, "bad-mac": 1, "verified": 2}[state]
        with self.span(1, result=status, args=(kind, RECORD_SIZE), tag=leaf):
            self.directory()
            fd = self.open(leaf, READ_RECORD, error={"missing": 2, "io": 5}.get(state, 0))
            if state in ("missing", "io"):
                return
            self.regular(fd, leaf, RECORD_SIZE, measured=0 if state == "short" else None)
            if state != "short":
                self.call(16, fd=fd, args=(7, RECORD_SIZE, 0), result=RECORD_SIZE)
            self.point(20, args=(8, kind), result=int(state != "short"))
            if state != "short":
                for i in range(1, 8):
                    self.point(20, args=(i, kind), result=int(state != "bad-mac" or i != 7))
            if state == "verified":
                self.call(17, fd=fd, args=(7, 51))
            self.point(20, args=(9, kind), result=1 if state == "verified" else -1)
            self.close(fd)
            self.point(20, args=(10, kind))
            if state == "verified":
                self.call(19, args=(4,))
            self.point(20, args=(11, kind), result=1 if state == "verified" else -1)
            if state == "verified":
                self.record_commitments(kind)

    def lock(self, kind, result="held"):
        leaf = self.sample.leaves["submission" if kind == 1 else "resource"]
        # A submission lock can coexist with journal reads and the resource lock.
        fd_number = 8 if kind == 1 else 9
        with self.span(5, result=fd_number if result == "held" else -1, args=(kind,), tag=leaf):
            self.directory()
            if result == "symlink":
                self.open(leaf, OPEN_LOCK, 0o600, 62)
                return None
            fd = self.open(leaf, OPEN_LOCK, 0o600)
            # Rebase the supplemental FD if the fixture opened several live files.
            start = len(self.slots) - 1
            self.regular(fd, leaf, 0, mode=0o100644 if result == "unsafe" else 0o100600)
            if result != "unsafe":
                self.call(13, fd=fd, args=(7, 6), result=0 if result == "held" else -1,
                          errno=0 if result == "held" else 35)
            if result != "held":
                self.close(fd)
            for index in range(start, len(self.slots)):
                slot = self.slots[index]
                if index == start:
                    self.slots[index] = slot[:7] + (fd_number,) + slot[8:]
                elif slot[4] == fd and slot[6] != 2:
                    self.slots[index] = slot[:9] + (fd_number,) + slot[10:]
        return fd, fd_number

    def publish(self, kind, *, state="durable", after_open=None, after_write=None):
        leaf = self.sample.leaves[kind]
        result = 2 if state == "durable" else 1
        with self.span(2, result=result, args=(kind, int(kind in (CLAIM, RECEIPT)), RECORD_SIZE), tag=leaf):
            self.directory()
            with self.span(4, result=result, args=(RECORD_SIZE,), tag=leaf):
                fd = self.open(leaf, CREATE, 0o600, 0 if state == "durable" else 17)
                if state != "durable":
                    return
                self.call(14, fd=fd, args=(7, 0o600))
                if after_open:
                    after_open()
                self.call(15, fd=fd, args=(7, RECORD_SIZE, 0), result=RECORD_SIZE)
                if after_write:
                    after_write()
                self.regular(fd, leaf, RECORD_SIZE)
                self.call(17, fd=fd, args=(7, 51))
                self.close(fd)
                self.call(19, args=(4,))
            self.record_commitments(kind)

    def fresh(self, *, success=1):
        self.call(28, result=success, data=(self.now, 5701, _NOW, _NOW + 300, 5700, 1))

    def cut(self, cut, ordinal=0):
        self.point(31, args=(cut, ordinal))

    def anchor(self, point, kind, ordinal=0):
        self.point(29, args=(point, kind, ordinal))

    def apply_prefix(self, *, wrong=False):
        self.enter()
        self.auth(_APPLY)
        self.directory()
        self.predicate(1)
        preview = self.sample.records[PREVIEW].commitments
        self.predicate(2, commitments=((2, preview[0]), (3, preview[1])))
        self.read(PREVIEW)
        self.predicate(3)
        self.predicate(4)
        operand = commitment(_NONCE, 4, b"z" * 32) if wrong else preview[2]
        self.predicate(5, value=int(not wrong), commitments=((4, operand),))
        if not wrong:
            self.predicate(6)
            self.predicate(7)

    def show(self, category, phase, *, selected=False, status=False):
        complete = int(category == 5)
        self.point(33, args=(phase, complete, 0, complete), result=category)
        if not status:
            self.predicate(29, value=int(selected))
        if selected:
            self.auth(_PROJECT, direct=True)

    def status_observer(self, branch, *, standalone=False):
        if not standalone:
            self.read(CONSUMED)
            for site in (8, 9, 10):
                self.predicate(site)
        self.auth(_STATUS)
        self.read(PREVIEW)
        self.predicate(11)
        self.predicate(12)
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
                return
            if state != "verified":
                return
            if kind == ACTION:
                for site in (15, 16, 17, 18):
                    self.predicate(site)
                self.point(27, args=(1,))
            elif kind == CLAIM:
                for site in (19, 20, 21, 22, 23):
                    self.predicate(site)
            else:
                self.predicate(24, 1)

    def observe(self, branch, *, before_lock=None):
        self.apply_prefix(wrong=branch == "wrong-confirmation")
        if branch == "wrong-confirmation":
            self.show(1, 0)
        elif branch in ("busy", "stale-missing", "unused-expiry", "lock-unsafe-mode", "lock-symlink"):
            self.read(CONSUMED, "missing")
            if before_lock:
                before_lock()
            if branch in ("busy", "lock-unsafe-mode", "lock-symlink"):
                self.lock(1, {"busy": "busy", "lock-unsafe-mode": "unsafe", "lock-symlink": "symlink"}[branch])
                self.show(7, 0)
            else:
                fd = self.lock(1)
                self.predicate(26)
                if branch == "unused-expiry":
                    self.fresh(success=0)
                    self.close(*fd)
                    self.show(1, 0)
                else:
                    self.fresh()
                    self.cut(0)
                    self.publish(CONSUMED, state="exists")
                    self.close(*fd)
                    self.show(7, 0)
        elif branch in ("short-consumed", "truncated-consumed", "bad-consumed-mac"):
            self.read(CONSUMED, "bad-mac" if branch == "bad-consumed-mac" else "short")
            self.show(7, 0)
        else:
            self.status_observer(branch)
            if branch != "late-outstanding":
                self.finish_status(branch)

    def finish_status(self, branch):
        self.auth(_STATUS)
        self.show(5 if branch == "verified-receipt" else 7, int(not branch.endswith("-action")))

    def win(self, branch, observer):
        self.apply_prefix()
        self.read(CONSUMED, "missing")
        submission = self.lock(1)
        self.predicate(26)
        self.fresh()
        self.cut(0)

        def observe_here(name):
            def run():
                ack = self.sample.ticket()
                observer.observe(branch)
                reap, release = self.sample.ticket(), self.sample.ticket()
                self.sample.barrier_tickets.extend((ack, reap, release))
            return run if branch == name else None

        def watch(name):
            action = observe_here(name)
            if action:
                action()

        watch("busy")
        self.publish(CONSUMED, after_open=observe_here("short-consumed"),
                     after_write=observe_here("verified-consumed-in-write"))
        self.cut(1)
        watch("missing-action")
        self.auth(_APPLY)
        self.point(27, args=(1,))
        resource = self.lock(2)
        self.publish(ACTION, after_open=observe_here("short-action"),
                     after_write=observe_here("verified-action-in-write"))
        self.close(*resource)
        self.cut(2)
        watch("missing-claim")
        self.auth(_PHASE)
        self.fresh()
        self.auth(_WIRE)
        self.fresh()
        self.publish(CLAIM, after_open=observe_here("short-claim"),
                     after_write=observe_here("verified-claim-in-write"))
        self.anchor(0, CLAIM, 1)
        self.cut(3, 1)
        self.cut(4, 1)
        watch("late-outstanding")
        with self.span(32, args=(1,), data=(1, 200)):
            self.auth(_WIRE)
            self.point(34, args=(4444,), result=0)
            accept = self.sample.ticket()
            self.auth(_SEND)
            self.fresh()
            self.predicate(27, 1, commitments=((7, self.sample.records[CLAIM].commitments[5]),))
            self.predicate(32, 1)
            self.point(35, result=0)
            request = self.sample.ticket()
            watch("outstanding")
            reply = self.sample.ticket()
            self.sample.peer = Peer(4444, ((1, accept),),
                                    (Request(1, request, reply, "POST", "api.x.com", "/2/tweets",
                                             "application/json", b'{"text":"Hi"}', True, 200, _RESPONSE),), 0, 0)
        self.cut(5, 1)
        watch("early-reply")
        self.auth(_WIRE)
        self.predicate(25, 1, commitments=((8, self.sample.records[RECEIPT].commitments[6]),))
        self.auth(_PUBLISH)
        self.cut(6, 1)
        self.anchor(2, RECEIPT, 1)
        self.publish(RECEIPT, after_open=observe_here("short-receipt"),
                     after_write=observe_here("verified-receipt-in-write"))
        self.cut(7, 1)
        self.auth(_PUBLISH)
        self.close(*submission)
        self.show(5, 1, selected=True)


class Sample:
    def __init__(self, branch="busy", winner=1, *, fault=None):
        self.counter = 0
        self.barrier_tickets = []
        self.traces = tuple(Trace(self, i) for i in (1, 2))
        self.peer = Peer(4444, (), (), 0, 0)
        coordinates = bytearray(RECORD_SIZE - 32)
        coordinates[12:28] = b"i" * 16
        coordinates[44:236] = b"p" * 192
        names = fixture_leaves(bytes(coordinates))
        self.leaves = {kind: commitment(_NONCE, 1, leaf) for kind, leaf in names.items()}
        self.inodes = {leaf: i for i, leaf in enumerate(self.leaves.values(), 41)}
        self.records = {}
        tails, entries = {}, {}
        for kind, parent in ((PREVIEW, 0), (CONSUMED, PREVIEW), (ACTION, CONSUMED),
                             (CLAIM, CONSUMED), (RECEIPT, CLAIM)):
            raw = bytearray(RECORD_SIZE)
            raw[:12] = b"NOKOSOC\1" + bytes((kind, 1, 18, 0))
            raw[12:28] = b"i" * 16
            raw[44:236] = b"p" * 192
            raw[268:300] = tails.get(parent, ZERO)
            if kind in (CLAIM, RECEIPT):
                raw[300:332] = b"w" * 32
                raw[392] = 1
            if kind == RECEIPT:
                raw[332:364] = fingerprint(_RESPONSE)
                raw[404:409] = b"\x05\x02\x0081"
            raw[364:388] = b"".join(value.to_bytes(8, "little") for value in (_NOW, _NOW + 300, 5700))
            raw[388] = 1
            prefix = bytes(raw[:-32])
            tails[kind] = hmac.digest(_KEY, prefix, "sha256")
            raw[-32:] = tails[kind]
            rec = record_evidence(nonce=_NONCE, leaf=names[kind], expected_prefix=prefix,
                                  observed=bytes(raw), key=_KEY)
            self.records[kind] = rec
            entries[rec.leaf] = self.entry(rec.leaf, RECORD_SIZE, rec.fingerprint)
        clock = self.leaves["clock"]
        entries[clock] = self.entry(clock, 16, fingerprint(_NOW.to_bytes(8, "little") +
                                                          (_NOW + 300).to_bytes(8, "little")))
        initial = {self.leaves[PREVIEW]: entries[self.leaves[PREVIEW]], clock: entries[clock]}
        for lock in ("submission", "resource"):
            leaf = self.leaves[lock]
            entries[leaf] = self.entry(leaf, 0, fingerprint(b""))
        assertion = [self.records[PREVIEW].commitments[2]] * (1 if fault else 2)
        win, obs = self.traces[winner - 1], self.traces[2 - winner]
        if fault:
            self.records = {PREVIEW: self.records[PREVIEW]}
            if fault == "missing-grant":
                win.enter(missing_grant=True)
            else:
                leaf = self.leaves["submission" if fault.startswith("lock-") else CONSUMED]
                if fault != "unused-expiry":
                    size = RECORD_SIZE if fault == "bad-consumed-mac" else 0
                    mode = {"lock-unsafe-mode": 0o100644, "lock-symlink": 0o120777}.get(fault, 0o100600)
                    initial[leaf] = self.entry(leaf, size, fingerprint(b"fixture-fault"), mode)
                else:
                    leaf = self.leaves["submission"]
                    # lock_private can create an empty persistent lock on this path.
                    initial[leaf] = entries[leaf]
                    win.now += 301
                win.observe(fault)
            entries = dict(initial)
        elif branch == "stale-missing":
            obs.observe(branch, before_lock=lambda: win.win(branch, obs))
        else:
            in_write = {
                "verified-consumed-in-write": "missing-action",
                "verified-action-in-write": "missing-claim",
                "verified-claim-in-write": "outstanding",
                "verified-receipt-in-write": "verified-receipt",
            }
            if branch in in_write:
                original = obs.observe
                obs.observe = lambda _: original(in_write[branch])
            win.win(branch, obs)
            if branch in ("wrong-confirmation", "verified-receipt"):
                if branch == "wrong-confirmation":
                    assertion[obs.role - 1] = commitment(_NONCE, 4, b"z" * 32)
                obs.observe(branch)
            elif branch == "late-outstanding":
                obs.finish_status(branch)
        self.fixture = Fixture(501, (4,) * len(assertion), _NOW, _NOW + 300,
                               tuple(t.now for t in self.traces[:len(assertion)]), 5700,
                               self.records, initial, entries, tuple(assertion), clock,
                               self.leaves["submission"], self.leaves["resource"],
                               self.leaves[RESOLUTION], self.counter, tuple(self.barrier_tickets),
                               fault_consumed=self.leaves[CONSUMED] if fault else ZERO)

    def ticket(self):
        self.counter += 1
        return self.counter

    def entry(self, leaf, size, digest, mode=0o100600):
        return Entry(Metadata(9, self.inodes[leaf], mode, 501, 1, size), digest)

    def audit(self, *, fixture=None, peer=None, bindings=None, files=None):
        return audit_pair(event_files=files if files is not None else tuple(t.data() for t in self.traces),
                          bindings=bindings if bindings is not None else tuple(t.binding for t in self.traces),
                          fixture=fixture or self.fixture, peer=peer or self.peer)


_HEADERS = {
    "winner": b'0 Complete 1 true\n{"category":"Complete","phase":1,"confirmed":1,"acknowledged":0,"durable":true}\n{"id":"81"}\n',
    "verified-receipt": b'0 Complete 1 true\n{"category":"Complete","phase":1,"confirmed":1,"acknowledged":0,"durable":true}\n',
    "u0": b'1 Unknown 0 false\n{"category":"Unknown","phase":0,"confirmed":0,"acknowledged":0,"durable":false}\n',
    "u1": b'1 Unknown 0 false\n{"category":"Unknown","phase":1,"confirmed":0,"acknowledged":0,"durable":false}\n',
    "denial": b'2 Denied 0 false\n{"category":"Denied","phase":0,"confirmed":0,"acknowledged":0,"durable":false}\n',
}


def mutate(trace, code, stage, *, occurrence=0, field=7, value=None, scope=None):
    """Edit an independently chosen field in exactly one slot."""
    candidates = [i for i, fields in enumerate(trace.slots)
                  if fields[5:7] == (code, stage) and (scope is None or fields[3] == scope)]
    index = candidates[occurrence]
    slot = trace.slots[index]
    trace.slots[index] = slot[:field] + (value,) + slot[field + 1:]


class RaceOracleTest(unittest.TestCase):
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
                sample.counter = 0
                status = Trace(sample, 1)
                status.enter(verb=4)
                status.status_observer(branch, standalone=True)
                status.auth(_STATUS)
                status.show(category, phase, status=True)
                fixture = replace(f, initial=baseline, final=baseline, directory_fd=(4,),
                                  ticket_count=sample.counter, barrier_tickets=())
                row = audit_status(event_file=status.data(), binding=status.binding,
                                   fixture=fixture, peer=Peer(4444, (), (), 0, 0))
                self.assertEqual((row.cause, row.phase), (expected, phase))
                if branch == "unused":
                    terminal = b'1 Unsent 0 false\n{"category":"Unsent","phase":0,"confirmed":0,"acknowledged":0,"durable":false}\n'
                else:
                    terminal = _HEADERS["u1" if branch == "outstanding" else "verified-receipt"]
                verify_terminal(row=row, terminal=Terminal(0, terminal, b""))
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
                raw = _HEADERS["u0" if header == U else "denial"] if frame else b"2 Denied 0 false\n"
                verify_terminal(row=row, terminal=Terminal(0, raw, b""))
                wrong = "truncated-consumed" if fault != "truncated-consumed" else "bad-consumed-mac"
                with self.assertRaises(AuditError):
                    audit_fault(event_file=trace.data(), binding=trace.binding,
                                fixture=sample.fixture, peer=sample.peer, fault=wrong)

    def test_audit_rejects_single_event_mutations_despite_same_outputs(self):
        cases = (
            ("busy", 1, 13, 2, 0, 8, 5, "non-contention"),  # EIO in place of EWOULDBLOCK
            ("busy", 1, 13, 2, 0, 8, 4, "non-contention"),  # EINTR
            ("busy", 1, 13, 1, 0, 10, 2, "exclusive nonblocking"),
            ("busy", 1, 8, 2, 2, 8, 5, "incorrectly classified"),  # Consumed ENOENT -> EIO
            ("busy", 0, 2, 2, 0, 7, 0, "not durable"),
            ("busy", 0, 18, 2, -1, 7, -1, "failed close"),
            ("busy", 1, 33, 3, 0, 9, 1, "branch operation"),  # false phase
            ("busy", 0, 34, 3, 0, 9, 4445, "wrong dial endpoint"),
            ("busy", 0, 35, 3, 0, 5, 34, "branch operation"),  # second dial
            ("busy", 0, 9, 2, 0, 10, 99, "inode or metadata"),  # approval clock inode
            ("busy", 0, 24, 2, 0, 9, _NOW - 1, "clock differs"),
            ("busy", 0, 21, 3, 1, 15, b"b" * 32, "live operand commitments"),
            ("wrong-confirmation", 1, 21, 3, -1, 15, b"b" * 32, "live operand commitments"),
            ("short-action", 1, 1, 2, -1, 7, 0, "summary disagrees"),
            ("short-action", 1, 9, 2, -1, 10, 200, "different or unsafe inode"),
            ("verified-receipt", 1, 21, 3, -1, 15, b"z" * 32, "commitments disagree"),
            ("outstanding", 1, 1, 1, -1, 9, RECEIPT, "read leaf, kind or extent"),
            ("wrong-confirmation", 1, 30, 3, -1, 7, 1, "predicate disagrees"),
        )
        for branch, actor, code, stage, occurrence, field, value, reason in cases:
            with self.subTest(branch=branch, code=code, stage=stage, field=field, value=value):
                sample = Sample(branch)
                sample.audit()
                mutate(sample.traces[actor], code, stage, occurrence=occurrence, field=field, value=value)
                with self.assertRaisesRegex(AuditError, reason):
                    sample.audit()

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
                sample.traces = tuple(Trace(sample, role) for role in (1, 2))
                for trace in sample.traces:
                    if count == 0:
                        trace.observe("verified-receipt")
                    else:
                        trace.win("verified-receipt", None)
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
