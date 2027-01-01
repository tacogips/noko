"""Independent custody protocol cases and adversarial raw evidence."""

from dataclasses import replace
import fcntl
from hashlib import sha256
import os
import select
import stat
import sys
import unittest

from custody_compare import _Ledger, _compare
from custody_events import Prefix, measure, reconcile_cleanup, select_cut
from custody_itf import InvalidEvidence
from custody_types import Event, Partial, Snapshot, Stimulus


N = "none"
LOCAL = "Local return-pipe effects only."
NO_CUT = "No local endpoint observation for this input."
OPEN = "Local custody is open after an unsupported effect."
TOKENS = ("control", "R", "W", "T", "C", "A", "B", "sentinel", "stray")
RID = sha256(b"test reader identity").digest()
WID = sha256(b"test writer identity").digest()
G, F, S = fcntl.F_GETFD, fcntl.F_GETFL, fcntl.F_SETFD
NB, WR, CLO = os.O_NONBLOCK, os.O_WRONLY, fcntl.FD_CLOEXEC
PLATFORM_EXIT = hasattr(select, "kqueue") or hasattr(os, "pidfd_open")
PLATFORM_WAITID = hasattr(os, "waitid") and hasattr(os, "WNOWAIT")


def wire(edge, shape):
    """Author a wire without the reader or fixture packer."""
    def words(*values):
        return b"".join(value.to_bytes(16, "big", signed=True) for value in values)

    def path(value):
        if shape == "maximum":
            value = b"/" + b"/".join([value * 255] * 3 + [value * 254])
        return len(value).to_bytes(2, "big") + value

    def uint(value):
        return value.to_bytes(4, "big")

    maximum = shape == "maximum"
    w, t, c, s = map(path, (b"w", b"t", b"c", b"s") if maximum else (b"/w", b"/t/\xff", b"/c", b"/s"))
    parent = uint(2147483647 if maximum else 900)
    images = (
        c + words(19, 305, 0o100700, os.geteuid(), 20, 1, 23, -1, 217, 0) + b"c" * 32
        + s + words(19, 306, 0o100700, os.geteuid(), 20, 1, 23, -1, 217, 0) + b"d" * 32
    )
    body = (w + words(100, 101, 102) + t + b"M" * 32 + images + parent * 2
            + b"\x11" * 32 + b"\x12" * 32 + b"\x13" * 32 + b"\x14" * 32
            + uint(16777216 if maximum else 151) + b"i" * 32 + b"a" * 32 + b"b" * 32)
    if edge == 2:
        body += words(101, 102) + t + parent
    return b"NKPR\x01" + bytes((edge,)) + len(body).to_bytes(2, "big") + body


def raw(op, handle="control", fd=None, q=None, r=None, error=None, digest=None, *, owner="parent"):
    return owner, op, handle, fd, q, r, error, digest


def events(rows, *, edge=1, identity=7, start=1):
    return tuple(Event(serial, owner, (identity << 8) | (edge << 4) | TOKENS.index(handle),
                       edge, op, handle, fd, q, r, error, digest)
                 for serial, (owner, op, handle, fd, q, r, error, digest) in enumerate(rows, start))


def sample(handle, fd, flags, *, clo=CLO, digest=WID, owner="parent"):
    return (
        raw("sample.identity", handle, fd, digest=digest, owner=owner),
        raw("sample.F_GETFL", handle, fd, r=flags, owner=owner),
        raw("sample.F_GETFD", handle, fd, r=clo, owner=owner),
    )


def closing(handle, fd, flags, *, phase="endpoint", clo=CLO, digest=WID, owner="parent"):
    return (
        *sample(handle, fd, flags, clo=clo, digest=digest, owner=owner),
        raw(phase + ".close.attempt", handle, fd, owner=owner),
        raw(phase + ".close", handle, fd, r=0, owner=owner),
        raw("sample.afterClose", handle, fd, error="EBADF", owner=owner),
    )


def live(handle, *, clo="yes", nb="yes"):
    return {f"{handle}__life": "owned", f"{handle}__number": "original",
            f"{handle}__nonblocking": nb, f"{handle}__cloexec": clo}


def closed(handle):
    return {f"{handle}__life": "released", f"{handle}__number": "free",
            f"{handle}__nonblocking": N, f"{handle}__cloexec": N,
            f"{handle}__attempted": "yes", f"{handle}__closePhase": "settled"}


def probe_raw(slot):
    return (raw("endpoint.prepare.enter"),
            raw("endpoint.setupProbe", fd=slot, q=G, error="OSError:9"))


def drop_t_raw(slot, pid):
    return (
        raw("endpoint.spawned.enter", "A"), raw("endpoint.spawned.binding", "A", r=pid),
        raw("endpoint.transferDebt", "T", slot, r=1), *closing("T", slot, WR | NB),
        raw("endpoint.spawned.exit", "A", r=0), raw("endpoint.transferDebt", "T", slot, r=0),
    )


def read_raw(fd, pid, cap, data, *, start=0, partial=False):
    part = data[start:start + 17] if partial else data[start:]
    count = cap + 1 - start
    first = () if start else (
        raw("endpoint.receive.enter", "A", fd, r=pid), raw("endpoint.deadlineNs", q=2_000_000_000),
        raw("endpoint.cancelled", r=0),
    )
    limit = (raw("fixture.readLimit", "R", fd, q=17),) if partial else ()
    return (*first, raw("endpoint.read.enter", "R", fd, q=count), *limit,
            raw("endpoint.read.exit", "R", fd, q=17 if partial else count, r=len(part),
                digest=sha256(part).digest()),
            raw("endpoint.cancelled", r=0), raw("endpoint.cancelled", r=0))


def cuts(edge=1, shape="maximum", split=False):
    """One authored transcript. Values following each stimulus are independent assertions."""
    p, k, slot, cap = ("X", "Y", 61, 4808) if edge == 1 else ("L", "X", 60, 5869)
    fd, writer, pid = 9, 11, 303
    data = wire(edge, shape)
    digest = sha256(data).digest()
    check = raw("endpoint.cancelled", r=0)
    child_check = raw("endpoint.cancelled", r=0, owner="child")
    mode = 4528 if sys.platform == "darwin" else stat.S_IFIFO | 0o600
    written_flags = WR | NB | (0x10000 if sys.platform == "darwin" else 0)

    def step(op, rows, cells, result="ok", *, actor=p, handle=N, source=N, cause=N, shape=N, site=None,
             progress=N, target=N):
        stimulus = Stimulus(op, edge, actor, handle, source, cause, shape, site or op, N, progress, target)
        return stimulus, rows, cells, result

    yield step("setupProbe", probe_raw(slot), {"none__setup": "free"}, "absent", target=f"slot{slot}")
    yield step("allocate", (
        raw("endpoint.allocate", "R", fd, r=fd), *sample("R", fd, 0, digest=RID),
        raw("endpoint.allocate", "W", writer, r=writer), *sample("W", writer, WR),
    ), live("R", nb=N) | live("W", nb=N))
    configure = []
    for handle, number in (("R", fd), ("W", writer)):
        configure.extend((raw("endpoint.configure.setBlocking", handle, number, q=0, r=0),
                          raw("endpoint.configure.getBlocking", handle, number, r=0),
                          raw("endpoint.configure.fcntl", handle, number, q=G, r=CLO)))
    yield step("configure", (*configure, *sample("R", fd, NB, digest=RID), *sample("W", writer, NB | WR)),
               live("R") | live("W"))
    yield step("lift", (raw("endpoint.lift", "W", writer, q=slot, r=slot), *sample("T", slot, NB | WR)),
               live("T"), handle="T")
    yield step("dropW", (*closing("W", writer, NB | WR), *sample("R", fd, NB, digest=RID),
                         *sample("T", slot, NB | WR), raw("endpoint.prepare.exit", r=0),
                         raw("endpoint.passFd", "T", slot, r=1)),
               closed("W") | live("R") | live("T"), handle="W")
    yield step("spawn", (*sample("T", slot, NB | WR), raw("fixture.spawn.passFd", "T", slot, q=1),
                         raw("fixture.spawn", "A", r=pid), *sample("C", slot, NB | WR, clo=0, owner="child")),
               live("T") | live("C", clo=N) | {"none__spawnCount": "1", "none__spawnPass": "sole"},
               None, handle="T", source="A")
    yield step("dropT", drop_t_raw(slot, pid), closed("T") | {"none__transferDebt": N}, handle="T")

    def c(op, fd=slot, q=None, r=None, digest=None):
        return raw(op, "C", fd, q, r, digest=digest, owner="child")

    yield step("adopt", (
        c("endpoint.adopt.enter"), c("endpoint.adopt.fcntl", q=G, r=0),
        c("endpoint.adopt.fstat", r=mode), c("endpoint.adopt.fcntl", q=F, r=NB | WR),
        c("endpoint.adopt.fcntl", q=S, r=0), c("endpoint.adopt.setFlags", q=CLO),
        c("endpoint.adopt.fcntl", q=G, r=CLO), *sample("C", slot, NB | WR, owner="child"),
        c("endpoint.adopt.exit", r=0),
    ), live("C") | {"none__adopted": "yes", "none__writerOrigin": "A"}, actor=k, handle="C", source="A")
    yield step("send", (
        c("endpoint.send.enter"), raw("endpoint.deadlineNs", q=2_000_000_000, owner="child"), child_check,
        c("endpoint.send.decode.enter", None, q=len(data), digest=digest),
        c("endpoint.send.decode.exit", None, r=0), child_check,
        c("endpoint.write.enter", q=len(data), digest=digest), c("endpoint.write.exit", r=len(data), digest=digest),
        child_check,
    ), {"none__sendCount": "1", "none__fullWrite": "yes", "none__stream": shape, "none__streamSource": "A"},
               actor=k, handle="C", source="A", shape=shape)
    yield step("dropC", (*closing("C", slot, written_flags, owner="child"), child_check,
                         c("endpoint.send.exit", r=0)), closed("C"), actor=k, handle="C")
    exit_rows = [raw("fixture.child.exitAck", "A", r=0, owner="child"), raw("fixture.child.controlEOF", "A")]
    exit_cells = {}
    if PLATFORM_EXIT:
        exit_rows.insert(0, raw("fixture.exit.arm", "A", fd=None if hasattr(select, "kqueue") else 13, r=pid))
        exit_rows.append(raw("fixture.exit.observed", "A", r=pid))
        exit_cells["none__childState"] = "exited"
        if PLATFORM_WAITID:
            exit_rows.append(raw("fixture.exit.waitid", "A", q=os.CLD_EXITED, r=0))
            exit_cells["none__kernelStatus"] = "zero"
    yield step("exit", tuple(exit_rows), exit_cells, "ok" if PLATFORM_EXIT else None,
               actor=k, source="A", target="zero")
    yield step("wait", (raw("fixture.wait.enter", "A", q=30_000_000_000), raw("fixture.wait.exit", "A", r=0)),
               {"none__reapCount": "1", "none__waited": "A", "none__status": "zero",
                "none__childState": "reaped", "none__kernelStatus": "zero"}, source="A", target="zero")
    read_cells = {"none__readShape": shape, "none__receiveSource": "A"}
    receive_cells = {"none__receiveObject": "A", "none__receiveCount": "1", "none__ioObserved": "yes"}
    progress = "partial" if split else "complete"
    yield step("read", read_raw(fd, pid, cap, data, partial=split),
               read_cells | receive_cells | {"none__readProgress": progress},
               handle="R", source="A", shape=shape, progress=progress)
    if split:
        yield step("read", read_raw(fd, pid, cap, data, start=17),
                   read_cells | {"none__readProgress": "complete"},
                   handle="R", source="A", shape=shape, progress="complete")
    count = cap + 1 - len(data)
    yield step("eof", (
        raw("endpoint.read.enter", "R", fd, q=count),
        raw("endpoint.read.exit", "R", fd, count, 0, digest=sha256(b"").digest()), check, check,
        raw("endpoint.frameGate", "R", fd, r=len(data), digest=digest),
    ), {"none__eof": "yes", "none__frameGate": "real", "none__streamAccepted": "yes"},
               handle="R", target="positiveRead")
    yield step("decode", (raw("endpoint.receive.decode.enter", "R", fd, q=len(data)),
                          raw("endpoint.receive.decode.exit", "R", fd, r=0), check),
               {"none__decoded": "yes", "none__decodedSource": "A"}, handle="R", shape=shape)
    yield step("dropR", (*closing("R", fd, NB, digest=RID), check,
                         raw("endpoint.receive.exit", "A", fd, r=len(data), digest=digest)),
               closed("R") | {"none__readerReleased": "yes", "none__pending": "A"}, handle="R")


def cells_for(edge, cells):
    lane = "D" if edge == 1 else "E"
    return tuple(sorted(((lane, *key.split("__")), (value, N, N)) for key, value in cells.items()))


def validated_rows(edge=1, shape="maximum", split=False):
    """Yield literal evidence with its original serials and expected row."""
    from test_custody_compare import make_row

    serial = 1
    for stimulus, rows, cells, result in cuts(edge, shape, split):
        batch = events(rows, edge=edge, start=serial)
        serial += len(batch)
        label = {key: getattr(stimulus, key) for key in stimulus.__slots__}
        label["edge"] = "D" if edge == 1 else "E"
        expected = make_row(label, "ok" if result is None else result, **{
            f"{label['edge']}__{name}": value for name, value in cells.items()
        })
        yield expected, Snapshot(Partial(cells_for(edge, cells), result, LOCAL), batch)


class CustodyEventTest(unittest.TestCase):
    def test_both_edges_and_vectors_through_exact_prefix(self):
        for edge in (1, 2):
            for shape, split in (("one", False), ("maximum", False), ("maximum", True)):
                ledger = _Ledger(replay=True)
                batches = []
                for expected, actual in validated_rows(edge, shape, split):
                    with self.subTest(edge=edge, shape=shape, op=expected.last.op, split=split):
                        self.assertEqual(_compare(expected, actual, ledger).differences, ())
                    batches.extend(actual.events)
                cleanup = events((raw("teardown.supervisor.wait", r=0),), edge=edge, start=len(batches) + 1)
                stream = (*batches, *cleanup)
                reconcile_cleanup(ledger.prefix, 7, tuple(batches), stream if edge == 1 else (),
                                  stream if edge == 2 else (), cleanup)

    def test_mutate_every_event_field_and_claim_without_committing_prefix(self):
        ledger = _Ledger(replay=True)
        for expected, actual in validated_rows(split=True):
            prefix = ledger.prefix
            for index, original in enumerate(actual.events):
                fields = {
                    "serial": original.serial + 1, "owner": "child" if original.owner == "parent" else "parent",
                    "generation": original.generation ^ 256 if prefix.identity else original.generation ^ 16,
                    "edge": 2, "operation": "endpoint.unexpected", "handle": "B" if original.handle != "B" else "A",
                    "fd": 0 if original.fd is None else None, "requested": 0 if original.requested is None else None,
                    "returned": -1 if original.returned is None else None,
                    "error": "EIO" if original.error is None else None,
                    "digest": bytes(32) if original.digest is None else None,
                }
                for field, replacement in fields.items():
                    with self.subTest(op=expected.last.op, index=index, field=field):
                        changed = replace(original, **{field: replacement})
                        # Bypass construction to verify the comparison boundary too.
                        altered = object.__new__(Snapshot)
                        object.__setattr__(altered, "value", actual.value)
                        object.__setattr__(altered, "events", (*actual.events[:index], changed,
                                                               *actual.events[index + 1:]))
                        # For dynamic digests, remove the value above. Initially bound
                        # digests cannot be independently recovered from an event.
                        self.assertEqual(_compare(expected, altered, ledger).status, "mismatch")
                        self.assertIs(ledger.prefix, prefix)
            for index, (tag, value) in enumerate(actual.value.cells):
                for cells in (
                    actual.value.cells[:index] + actual.value.cells[index + 1:],
                    (*actual.value.cells[:index], (tag, ("invalid", N, N)), *actual.value.cells[index + 1:]),
                ):
                    with self.subTest(op=expected.last.op, claim=tag, value=value):
                        altered = replace(actual, value=replace(actual.value, cells=cells))
                        self.assertEqual(_compare(expected, altered, ledger).status, "mismatch")
                        self.assertIs(ledger.prefix, prefix)
            altered = replace(actual, value=replace(actual.value, result="refused"))
            self.assertEqual(_compare(expected, altered, ledger).status, "mismatch")
            self.assertEqual(_compare(expected, actual, ledger).status, "partial")

    def test_ledger_cannot_supply_omitted_or_substituted_cleanup(self):
        stimulus, rows, _, _ = next(cuts())
        initial = events(rows)
        _, _, prefix = measure(stimulus, initial, Prefix())
        cleanup = events((raw("teardown.supervisor.wait", r=0),), start=3)
        stream = (*initial, *cleanup)
        reconcile_cleanup(prefix, 7, initial, stream, (), cleanup)
        for identity, parent, sibling, tail, reason in (
            (6, stream, (), cleanup, "audit identity"),
            (7, initial, (), cleanup, "audit ledger projection"),
            (7, stream, cleanup, cleanup, "audit ledger projection"),
            (7, stream, (), (), "missing required raw evidence"),
            (7, stream, (), (replace(cleanup[0], serial=4),), "reordered event serial"),
            (7, (replace(initial[0], generation=8 << 8 | 16), *stream[1:]), (), cleanup,
             "audit ledger projection"),
        ):
            with self.subTest(reason=reason), self.assertRaisesRegex(InvalidEvidence, reason):
                reconcile_cleanup(prefix, identity, initial, parent, sibling, tail)

    def test_outer_and_lane_parks_and_permanent_block(self):
        prefix = Prefix()
        setup, rows, _, _ = next(cuts(edge=2))
        outer = Stimulus("select", 0, "L", N, N, N, N, "select", "armed", N, N)
        self.assertEqual(select_cut(outer, prefix), (NO_CUT, prefix))
        _, _, prefix = measure(setup, events(rows, edge=2), prefix)
        freeze = Stimulus("freezeX", 0, "X", N, "A", N, N, "freezeX", N, N, N)
        self.assertEqual(select_cut(freeze, prefix), (NO_CUT, prefix))
        self.assertEqual(select_cut(outer, prefix)[0], NO_CUT)
        blocked = select_cut(outer, prefix)[1]
        self.assertEqual(select_cut(setup, blocked)[0], OPEN)
        self.assertFalse(blocked.delivery.started)
        self.assertEqual(select_cut(next(cuts())[0], blocked)[0], LOCAL)

    def test_setup_refusals_and_no_second_local_probe(self):
        for edge, slot in ((1, 61), (2, 60)):
            setup = next(cuts(edge=edge))[0]
            for cause, rows, result in (
                (f"occupied{slot}", (
                    raw("fixture.collision", "sentinel", slot, digest=RID),
                    raw("endpoint.prepare.enter"), raw("endpoint.setupProbe", fd=slot, q=G, r=CLO),
                    raw("endpoint.prepare.exit", error="RuntimeError"),
                    raw("fixture.sentinelIntact", "sentinel", slot, digest=RID),
                ), "occupied"),
                ("probeError", (
                    raw("endpoint.prepare.enter"), raw("fixture.probeError", fd=slot, q=G, error="EIO"),
                    raw("endpoint.setupProbe", fd=slot, q=G, error="OSError:5"),
                    raw("endpoint.prepare.exit", error="OSError:5"),
                ), "error"),
            ):
                with self.subTest(edge=edge, cause=cause):
                    batch = events(rows, edge=edge)
                    claims, verdict, prefix = measure(replace(setup, cause=cause), batch, Prefix())
                    self.assertEqual((claims, verdict), (cells_for(edge, {"none__setup": result}), "refused"))
                    self.assertEqual(select_cut(setup, prefix)[0], NO_CUT)
                    tail = events((raw("teardown.supervisor.wait", r=0),), edge=edge, start=len(batch) + 1)
                    stream = (*batch, *tail)
                    reconcile_cleanup(prefix, 7, batch, stream if edge == 1 else (),
                                      stream if edge == 2 else (), tail)

    def test_refusal_traps_distinct_child_wait_and_intact_cleanup(self):
        for edge, parent, cap in ((1, "X", 4808), (2, "L", 5869)):
            for wrong in (False, True):
                with self.subTest(edge=edge, wrong=wrong):
                    prefix = Prefix()
                    consumed = []
                    for stimulus, rows, _, _ in cuts(edge, "one"):
                        if stimulus.op == ("read" if wrong else "exit"):
                            break
                        batch = events(rows, edge=edge, start=prefix.serial + 1)
                        _, _, prefix = measure(stimulus, batch, prefix)
                        consumed.extend(batch)
                    subject, pid = ("B", 307) if wrong else ("A", 303)
                    b_wait = (raw("fixture.spawn", "B", r=307),
                              raw("fixture.wait.enter", "B", q=1), raw("fixture.wait.exit", "B", r=0)) if wrong else ()
                    rows = (
                        *b_wait,
                        raw("endpoint.receive.registeredStatus", "A", r=0 if wrong else None),
                        raw("endpoint.receive.enter", subject, 9, r=pid), raw("fixture.readTrapArmed", "R", 9),
                        raw("endpoint.deadlineNs", q=2_000_000_000),
                        raw("endpoint.receive.exit", subject, 9, error="RuntimeError"),
                        raw("endpoint.receive.invalidated", "A"), raw("fixture.readTrapUntouched", "R", 9, r=0),
                        *sample("R", 9, NB, digest=RID),
                    )
                    label = Stimulus("read", edge, parent, "R", subject, "wrongObject" if wrong else N,
                                     "one", "read" if wrong else "exit", N, "complete", N)
                    batch = events(rows, edge=edge, start=prefix.serial + 1)
                    claims, result, end = measure(label, batch, prefix)
                    self.assertEqual(claims, cells_for(edge, live("R") | {
                        "none__receiveCount": "0", "none__receiveObject": N, "none__ioObserved": N,
                    }))
                    self.assertEqual(result, "refused")
                    self.assertEqual(select_cut(label, end)[0], NO_CUT)
                    for index in ((2, 4, 5, 9) if wrong else (1, 2, 6)):
                        changed = replace(batch[index], returned=-1)
                        with self.assertRaisesRegex(InvalidEvidence, "unexpected raw effect"):
                            measure(label, (*batch[:index], changed, *batch[index + 1:]), prefix)
                    consumed.extend(batch)
                    data = wire(edge, "one")
                    child = () if wrong else (raw("fixture.child.controlEOF", "A"), raw("teardown.wait", "A", r=0))
                    tail = events((
                        *child, raw("teardown.payloadRead", "R", 9, cap + 1, len(data), digest=sha256(data).digest()),
                        raw("teardown.payloadRead", "R", 9, cap + 1 - len(data), 0, digest=sha256(b"").digest()),
                        *closing("R", 9, NB, phase="teardown", digest=RID),
                        raw("teardown.supervisor.wait", r=0),
                    ), edge=edge, start=end.serial + 1)
                    stream = (*consumed, *tail)
                    reconcile_cleanup(end, 7, tuple(consumed), stream if edge == 1 else (),
                                      stream if edge == 2 else (), tail)
                    altered = (*tail[:-8], replace(tail[-8], digest=b"!" * 32), *tail[-7:])
                    altered_stream = (*consumed, *altered)
                    with self.assertRaisesRegex(InvalidEvidence, "unexpected raw effect teardown.payloadRead"):
                        reconcile_cleanup(end, 7, tuple(consumed),
                                          altered_stream if edge == 1 else (),
                                          altered_stream if edge == 2 else (), altered)

    def test_correlated_wrong_write_and_stale_continuation(self):
        ledger = _Ledger(replay=True)
        for expected, actual in validated_rows(split=True):
            if expected.last.op == "send":
                forged = sha256(b"wrong bytes").digest()
                changed = tuple(replace(event, digest=forged) if event.digest is not None else event
                                for event in actual.events)
                self.assertEqual(_compare(expected, replace(actual, events=changed), ledger).differences,
                                 ("independent wire vector",))
            if expected.last.op == "read" and expected.last.progress == "partial":
                first = actual
                before = ledger.prefix
                wrong_claim = replace(expected, last=replace(expected.last, progress="complete"))
                self.assertEqual(_compare(wrong_claim, actual, ledger).differences,
                                 ("read progress differs from stimulus",))
                self.assertIs(ledger.prefix, before)
            if expected.last.op == "read" and expected.last.progress == "complete":
                before = ledger.prefix
                stale_label = replace(expected, last=replace(expected.last, progress="partial"))
                self.assertEqual(_compare(stale_label, actual, ledger).differences, ("claims at unsupported cut",))
                self.assertIs(ledger.prefix, before)
                digest = next(event.digest for event in first.events if event.operation == "endpoint.read.exit")
                changed = tuple(replace(event, digest=digest) if event.operation == "endpoint.read.exit" else event
                                for event in actual.events)
                self.assertEqual(_compare(expected, replace(actual, events=changed), ledger).differences,
                                 ("unexpected raw effect endpoint.read.exit",))
            self.assertEqual(_compare(expected, actual, ledger).status, "partial")

    def test_real_cleanup_at_each_barrier(self):
        import custody_session as api

        for edge in (1, 2):
            rows = tuple(validated_rows(edge, shape="maximum", split=True))
            for stop, (last, _) in enumerate(rows, 1):
                with self.subTest(edge=edge, op=last.last.op, progress=last.last.progress):
                    ledger, consumed = _Ledger(replay=True), []
                    with api.start() as session:
                        for expected, _ in rows[:stop]:
                            api.advance(session, expected.last)
                            actual = api.snapshot(session)
                            self.assertEqual(_compare(expected, actual, ledger).differences, ())
                            consumed.extend(actual.events)
                    audit = api.audit(session)
                    reconcile_cleanup(ledger.prefix, audit.identity, tuple(consumed), audit.delivery,
                                      audit.export, audit.cleanup)

    def test_all_parks_and_lane_discards_preserve_cleanup_history(self):
        def label(op, edge, actor, *, handle=N, source=N, site=None, target=N):
            return Stimulus(op, edge, actor, handle, source, N, N, site or op, N, N, target)

        prefix = Prefix()
        for edge in (2, 1):
            for stimulus, rows, _, _ in cuts(edge):
                batch = events(rows, edge=edge, start=prefix.serial + 1)
                _, _, prefix = measure(stimulus, batch, prefix)
                if stimulus.op == ("adopt" if edge == 2 else "wait"):
                    break
        for park in (
            label("freezeX", 0, "X", source="A"),
            label("measure", 0, "Y", source="A"),
            label("finishY", 0, "Y", source="A"),
            label("manifest", 0, "X", source="A"),
            label("after", 0, "X", source="A"),
            label("removeX", 0, "X"),
            label("log", 0, "L", source="A"),
            label("execCheck", 2, "X", handle="C"),
            label("parentCheck", 2, "X", handle="C", source="A"),
            label("group", 1, "X", source="A", target="zero/assured"),
        ):
            with self.subTest(park=park):
                self.assertEqual(select_cut(park, prefix), (NO_CUT, prefix))

        lost_custody = label("discard", 1, N, site="unwind", target="lostCustody")
        for stimulus in (
            label("join", 1, "X", source="A"),
            label("discard", 1, "X", site="unwind", target="pendingValue"),
            lost_custody,
        ):
            with self.subTest(op=stimulus.op, target=stimulus.target):
                reason, updated = select_cut(stimulus, prefix)
                self.assertEqual(reason, NO_CUT)
                self.assertEqual(updated.delivery, replace(prefix.delivery, blocked=True))
                self.assertIs(updated.export, prefix.export)

        with self.assertRaisesRegex(InvalidEvidence, r"^stimulus tuple$"):
            select_cut(replace(lost_custody, actor="X"), prefix)

    def test_cleanup_keeps_started_worker_order_across_edges(self):
        prefix, consumed = Prefix(), ()
        for edge in (2, 1):
            stimulus, rows, _, _ = next(cuts(edge))
            batch = events(rows, edge=edge, start=prefix.serial + 1)
            _, _, prefix = measure(stimulus, batch, prefix)
            consumed += batch
        raw_close = (raw("teardown.supervisor.wait", r=0),)
        cleanup = (*events(raw_close, edge=1, start=5), *events(raw_close, edge=2, start=6))
        reconcile_cleanup(prefix, 7, consumed, (*consumed[2:], cleanup[0]), (*consumed[:2], cleanup[1]), cleanup)
        flipped = (*events(raw_close, edge=2, start=5), *events(raw_close, edge=1, start=6))
        with self.assertRaisesRegex(InvalidEvidence, "cross-edge event"):
            reconcile_cleanup(prefix, 7, consumed, (*consumed[2:], flipped[1]), (*consumed[:2], flipped[0]), flipped)
