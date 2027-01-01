"""Compare actual cut observations against expected custody rows."""

from collections import Counter
from dataclasses import dataclass
from pathlib import Path
from typing import Literal

from custody_itf import (
    Entry, Expected, InvalidEvidence, N, TAGS, RESULTS, check_store, check_violations, require, wire_label,
)
from custody_inventory import bound_inventory, invalidate, read_trace
from custody_types import Event, Observation, Partial, Snapshot


@dataclass(frozen=True, slots=True)
class Comparison:
    status: Literal["complete", "partial", "unsupported", "mismatch"]
    checked: tuple[tuple[str, str, str], ...]
    differences: tuple[str, ...]

    def __post_init__(self):
        require(type(self.status) is str and self.status in ("complete", "partial", "unsupported", "mismatch"),
                "comparison status")
        require(type(self.checked) is tuple and all(type(t) is tuple and t in TAGS for t in self.checked)
                and tuple(sorted(set(self.checked))) == self.checked, "comparison checked tags")
        require(type(self.differences) is tuple and all(type(s) is str and s for s in self.differences),
                "comparison differences")
        require((self.status == "mismatch" or self.status == "unsupported") == bool(self.differences),
                "comparison status/reasons")
        require(self.status != "unsupported" or not self.checked, "unsupported claims")


_EDGE = {1: ("D", "X", "Y", 61, 4808, 726), 2: ("E", "L", "X", 60, 5869, 768)}
_HANDLE_FIELDS = "life number nonblocking cloexec"
_CLOSE_FIELDS = _HANDLE_FIELDS + " attempted closePhase"


@dataclass(frozen=True, slots=True)
class _EventSpec:
    operation: str
    handle: str = N


def _specs(*specs):
    return tuple(_EventSpec(*spec.split("/")) for spec in specs)


def _pattern(last):
    """Supported cuts, in terms of actual operations and independent samples."""
    if last.edge == 0:
        return ()
    op, cause = last.op, last.cause
    if op == "setupProbe":
        if cause == N:
            return _specs("probe")
        return _specs("probe", "prepareExit", "slotIntact")
    if op == "read" and (cause == "wrongObject" or last.site == "exit"):
        return _specs("receiveEnter/R", "receiveRefused/R", "registrationClear/R", "readerRetained/R", "readTrap/R")
    if cause != N:
        return ()
    if op == "read":
        if last.shape not in ("one", "maximum") or last.site != "read":
            return ()
        return _specs("read/R")
    if op in ("exit", "wait") and last.target != "zero":
        return ()
    if op == "eof" and last.site != "eof":
        return ()
    if op == "decode" and last.shape not in ("one", "maximum"):
        return ()
    return {
        "allocate": _specs("pipe/R", "pipe/W", "flags/R", "flags/W"),
        "configure": _specs("setNonblocking/R", "flags/R", "setNonblocking/W", "flags/W"),
        "lift": _specs("duplicate/W", "flags/T"),
        "dropW": _specs("close/W", "slotFree/W", "prepareExit", "passSet/T", "flags/R", "flags/T"),
        "spawn": _specs("spawn/C", "inherited/C", "bind/T"),
        "dropT": _specs("close/T", "slotFree/T", "spawnedExit"),
        "adopt": _specs("fifo/C", "writeOnly/C", "flags/C", "adoptExit/C"),
        "send": _specs("fixtureInput/C", "fixturePrefix/C", "deadline/C", "cancelled/C", "validate/C", "write/C",
                       "deadline/C", "cancelled/C"),
        "dropC": _specs("close/C", "slotFree/C", "sendExit"),
        "exit": _specs("completion"),
        "wait": _specs("wait"),
        "eof": _specs("read/R", "frameGate/R"),
        "decode": _specs("decode/R"),
        "dropR": _specs("close/R", "slotFree/R", "receiveExit"),
    }.get(op, ())


def _validate_event(event):
    require(type(event) is Event, "event type")
    require(type(event.serial) is int and event.serial >= 0 and type(event.owner) is str and bool(event.owner)
            and type(event.generation) is int and event.generation > 0
            and type(event.edge) is int and event.edge in (1, 2)
            and type(event.operation) is str and bool(event.operation)
            and type(event.handle) is str and event.handle in (N, "R", "W", "T", "C"), "event identity")
    for value in (event.fd, event.requested, event.returned):
        require(value is None or type(value) is int, "event integer")
    require(event.fd is None or event.fd >= 0, "event descriptor")
    require(event.error is None or (type(event.error) is str and bool(event.error)), "event error")
    require(event.digest is None or (type(event.digest) is bytes and len(event.digest) == 32), "event digest")


def _flags(event, fd, *, nb, cloexec):
    # The event stores independently sampled F_GETFL and F_GETFD booleans.
    require(event.fd == fd and event.requested == int(nb) and event.returned == int(cloexec)
            and event.error is None and event.digest is None, "descriptor flags")


def _success(event, *, fd=None, returned=0, requested=None, digest=None):
    require((event.fd, event.requested, event.returned, event.error, event.digest)
            == (fd, requested, returned, None, digest), "unexpected raw effect " + event.operation)


class _EdgeLedger:
    def __init__(self):
        self.descriptors = {}
        self.stage = None
        self.gap = False
        self.written = None
        self.prefix = None
        self.child_generation = None
        self.read_size = 0
        self.first_read = True
        self.waited = False

    def supported(self, last, pattern):
        if not pattern:
            return False
        if last.op == "setupProbe":
            return self.stage is None and not self.gap
        if self.gap:
            return False
        relation = {
            "allocate": ("setupProbe",), "configure": ("allocate",), "lift": ("configure",),
            "dropW": ("lift",), "spawn": ("dropW",), "dropT": ("spawn",), "adopt": ("dropT",),
            "send": ("adopt",), "dropC": ("send",), "exit": ("dropC",), "wait": ("exit",),
            "read": ("dropC",) if last.site == "exit" else ("wait", "read"),
            "eof": ("read",), "decode": ("eof",), "dropR": ("decode",),
        }
        return self.stage in relation.get(last.op, ())

    def skip(self, last):
        # These caller-only cuts do not mutate the held endpoint resources.
        if last.cause == N and last.op in ("execCheck", "parentCheck", "group", "join"):
            return
        if self.stage is not None or last.op == "setupProbe":
            self.gap = True

    def descriptor(self, event, handle=None):
        known = self.descriptors.get(handle or event.handle)
        require(known is not None and known == (event.fd, event.owner, event.generation),
                "stale or foreign descriptor identity")
        return known[0]

    def record(self, event):
        require(event.fd is not None and event.handle not in self.descriptors, "descriptor acquisition identity")
        require(not any(event.fd == fd and event.owner == owner
                        for fd, owner, _ in self.descriptors.values()), "aliased descriptor acquisition")
        self.descriptors[event.handle] = event.fd, event.owner, event.generation


class _Ledger:
    def __init__(self, *, replay):
        self.replay = replay
        self.serial = None
        self.edges = {edge: _EdgeLedger() for edge in _EDGE}

    def validate(self, events, edge):
        require(type(events) is tuple and len(events) <= 256, "event count/type")
        for event in events:
            _validate_event(event)
            first = event.serial in (0, 1) if self.replay else True
            require(first if self.serial is None else event.serial == self.serial + 1,
                    "missing, duplicate or reordered event serial")
            require(event.edge == edge, "cross-edge event")
            self.serial = event.serial


def _claim_handle(claims, edge, handle, *, closed=False, nb=False, cloexec=True):
    cells = ("released", "free", N, N, "yes", "settled") if closed else (
        "owned", "original", "yes" if nb else N, "yes" if cloexec else N)
    for field, value in zip((_CLOSE_FIELDS if closed else _HANDLE_FIELDS).split(), cells, strict=True):
        claims[edge, handle, field] = (value, N, N)


def _measured(last, events, lane, *, replay):
    """Decode the raw witnesses without consulting the model's expected cells."""
    edge, parent, child, slot, cap, one = _EDGE[last.edge]
    pattern = _pattern(last)
    refused_read = last.op == "read" and (last.cause == "wrongObject" or last.site == "exit")
    if last.op == "read" and not refused_read and (lane.first_read or not replay):
        pattern = _specs("receiveEnter/R") + pattern
    require(tuple(_EventSpec(e.operation, e.handle) for e in events) == pattern,
            "missing, surplus or out-of-order raw operation")
    claims = {}

    def claim(field, value):
        claims[edge, N, field] = (value, N, N)

    # Event owner/generation refer to the actual acquisition. For a shared
    # parent/child lane only the modeled actor at this cut supplies witnesses.
    actor = child if last.op in ("adopt", "send", "dropC", "exit") else parent
    for event in events:
        owner = child if event.operation in ("spawn", "inherited") else actor
        require(event.owner == owner, "raw event owner")

    op, result = last.op, "ok"
    if op == "setupProbe":
        probe = events[0]
        require(probe.fd == slot and probe.requested is None and probe.digest is None, "probe reserved slot")
        if probe.error == "EBADF" and probe.returned is None:
            claim("setup", "free")
            result = "absent"
            require(len(events) == 1, "unexpected free probe effects")
        else:
            require(len(events) == 3, "incomplete refusing probe")
            if probe.error is None:
                require(probe.returned is not None and probe.returned >= 0, "occupied probe result")
                claim("setup", "occupied")
            else:
                require(probe.returned is None and probe.error != "EBADF", "probe error result")
                claim("setup", "error")
            require(events[1].error is not None and events[1].returned is None
                    and events[1].fd is None and events[1].requested is None and events[1].digest is None,
                    "prepare refusal")
            _success(events[2], fd=slot)
            result = "refused"
    elif op in ("allocate", "configure"):
        for handle, acquisition, sampled in (("R", events[0], events[1]), ("W", events[2], events[3])) \
                if op == "configure" else (("R", events[0], events[2]), ("W", events[1], events[3])):
            fd = acquisition.fd
            require(fd is not None and fd not in (60, 61), "pipe descriptor landed on reserved slot")
            _success(acquisition, fd=fd, returned=fd if op == "allocate" else 0,
                     requested=None if op == "allocate" else 0)
            require((sampled.generation, sampled.owner) == (acquisition.generation, acquisition.owner),
                    "flags sampled on foreign descriptor")
            if op == "allocate":
                lane.record(acquisition)
            elif replay:
                lane.descriptor(acquisition)
            _flags(sampled, fd, nb=op == "configure", cloexec=True)
            _claim_handle(claims, edge, handle, nb=op == "configure")
    elif op == "lift":
        duplicate, sampled = events
        require(duplicate.fd is not None, "duplicate source")
        if replay:
            lane.descriptor(duplicate)
        _success(duplicate, fd=duplicate.fd, requested=slot, returned=slot)
        _flags(sampled, slot, nb=True, cloexec=True)
        lane.record(sampled)
        _claim_handle(claims, edge, "T", nb=True)
    elif op in ("dropW", "dropT", "dropC", "dropR"):
        closed, checked, exited = events[:3]
        require(closed.fd is not None and (closed.generation, closed.owner) == (checked.generation, checked.owner),
                "close and resample identity")
        if replay:
            lane.descriptor(closed)
            del lane.descriptors[closed.handle]
        _success(closed, fd=closed.fd)
        require((checked.fd, checked.requested, checked.returned, checked.error, checked.digest)
                == (closed.fd, None, None, "EBADF", None), "close slot resample")
        if op == "dropR":
            require(type(exited.returned) is int and 0 < exited.returned <= cap and exited.digest is not None,
                    "receive return evidence")
            if replay:
                require(lane.written == (exited.returned, exited.digest) and lane.read_size == exited.returned,
                        "returned bytes differ from actual write/read")
            _success(exited, returned=exited.returned, digest=exited.digest)
            claim("readerReleased", "yes")
            claim("pending", "A")
        else:
            _success(exited)
        _claim_handle(claims, edge, closed.handle, closed=True)
        if op == "dropW":
            passed, reader, transfer = events[3:]
            _success(passed, fd=slot, requested=1, returned=1)
            for sample in (reader, transfer):
                fd = lane.descriptor(sample) if replay else sample.fd
                require(fd is not None, "retained descriptor")
                _flags(sample, fd, nb=True, cloexec=True)
                _claim_handle(claims, edge, sample.handle, nb=True)
        elif op == "dropT":
            claim("transferDebt", N)
    elif op == "spawn":
        spawned, inherited, bound = events
        _success(spawned, fd=slot, requested=1, returned=1)
        _flags(inherited, slot, nb=True, cloexec=False)
        require(inherited.generation == spawned.generation, "foreign spawned child")
        lane.child_generation = inherited.generation
        lane.record(inherited)
        if replay:
            lane.descriptor(bound)
        _success(bound, fd=slot, returned=1)
        claim("spawnCount", "1")
        claim("spawnPass", "sole")
        claim("transferDebt", "yes")
        _claim_handle(claims, edge, "C", nb=True, cloexec=False)
        # The caller's entire spawn result is outside this endpoint cut.
        result = None
    elif op == "adopt":
        fifo, mode, sampled, exited = events
        for event in events:
            if replay:
                lane.descriptor(event)
        _success(fifo, fd=slot, returned=1)
        _success(mode, fd=slot, returned=1)
        _flags(sampled, slot, nb=True, cloexec=True)
        _success(exited, fd=slot)
        _claim_handle(claims, edge, "C", nb=True)
        claim("adopted", "yes")
    elif op == "send":
        fixed, prefix, deadline, cancelled, validation, write, after_deadline, after_cancelled = events
        for event in events:
            if replay:
                lane.descriptor(event)
        for event in (deadline, cancelled, after_deadline, after_cancelled):
            _success(event, fd=slot)
        require(write.digest is not None and write.requested in (one, cap), "write extent/digest")
        require(prefix.digest is not None, "missing independent input prefix")
        _success(fixed, fd=slot, requested=write.requested, digest=write.digest)
        _success(prefix, fd=slot, requested=17, digest=prefix.digest)
        _success(validation, fd=slot, requested=write.requested, digest=write.digest)
        _success(write, fd=slot, requested=write.requested, returned=write.requested, digest=write.digest)
        lane.written = write.returned, write.digest
        lane.prefix = prefix.digest
        claim("sendCount", "1")
        claim("fullWrite", "yes")
        claim("stream", "one" if write.returned == one else "maximum")
        claim("streamSource", "A")
    elif op in ("exit", "wait"):
        event = events[0]
        require(type(event.returned) is int and event.returned == 0, "actual child return status")
        if replay:
            # C may already have been closed. The child object identity outlives it.
            require(lane.child_generation == event.generation, "unrelated child status")
        _success(event)
        claim("kernelStatus", "zero")
        if op == "wait":
            require(not lane.waited, "second wait")
            lane.waited = True
            for field, value in (("reapCount", "1"), ("waited", "A"), ("status", "zero"), ("childState", "reaped")):
                claim(field, value)
        else:
            result = None
    elif refused_read:
        enter, refusal, invalidated, retained, trap = events
        for event in events:
            if replay:
                lane.descriptor(event)
        require(enter.fd is not None and enter.requested is not None and enter.requested > 0
                and enter.returned is not None and enter.returned > 0, "read object provenance")
        require((enter.requested != enter.returned) if last.cause == "wrongObject" else
                (enter.requested == enter.returned and not lane.waited), "wrong refusing read precondition")
        if replay:
            require(enter.requested == lane.child_generation
                    and (lane.waited == (last.cause == "wrongObject")), "registered refusing child provenance")
        require(enter.error is None and enter.digest is None and refusal.error is not None
                and refusal.fd == enter.fd and refusal.returned is None and refusal.requested is None
                and refusal.digest is None, "read refusal outcome")
        _success(invalidated, fd=enter.fd)
        _success(retained, fd=enter.fd)
        _success(trap, fd=enter.fd)
        _claim_handle(claims, edge, "R", nb=True)
        claim("receiveCount", "0")
        claim("receiveObject", N)
        claim("ioObserved", N)
        result = "refused"
    elif op == "read":
        read = events[-1]
        require(read.fd is not None, "reader descriptor")
        if replay:
            lane.descriptor(read)
        if len(events) == 2:
            enter = events[0]
            if replay:
                lane.descriptor(enter)
                require(lane.waited and enter.requested == lane.child_generation,
                        "read without actual wait of the registered child")
            require(enter.fd == read.fd and enter.requested == enter.returned and enter.requested is not None
                    and enter.requested > 0 and enter.error is None and enter.digest is None, "registered read object")
        require(type(read.requested) is int and type(read.returned) is int
                and 0 < read.returned <= read.requested <= cap + 1 - lane.read_size
                and read.error is None and read.digest is not None, "positive read extent")
        if replay:
            require(lane.written is not None, "missing independently written input")
        size = lane.written[0] if lane.written else (cap if read.returned == 17 else read.returned)
        lane.read_size += read.returned
        require(size in (one, cap) and lane.read_size <= size, "read outside independently written extent")
        progress = "complete" if lane.read_size == size else "partial"
        require(progress == "complete" or (size == cap and read.returned == 17 and lane.first_read),
                "unapproved split read")
        if progress == "complete" and replay:
            require(read.digest == lane.written[1], "read cumulative bytes differ from write")
        elif replay:
            require(read.digest == lane.prefix, "split read prefix differs from independently supplied bytes")
        claim("readShape", "one" if size == one else "maximum")
        claim("readProgress", progress)
        claim("receiveObject", "A")
        claim("receiveCount", "1")
        claim("receiveSource", "A")
        claim("ioObserved", "yes")
        lane.first_read = False
    elif op in ("eof", "decode"):
        for event in events:
            if replay:
                lane.descriptor(event)
        if op == "eof":
            read, gate = events
            require(read.fd is not None and type(read.requested) is int and read.requested > 0, "positive EOF probe")
            _success(read, fd=read.fd, requested=read.requested)
            if replay:
                require(lane.written is not None and lane.read_size == lane.written[0]
                        and read.requested == cap + 1 - lane.read_size, "EOF read extent")
            require(type(gate.requested) is int and 0 < gate.requested <= cap and gate.digest is not None,
                    "frame gate bytes")
            _success(gate, fd=read.fd, requested=gate.requested, digest=gate.digest)
            if replay:
                require(lane.written == (gate.requested, gate.digest), "frame gate input drift")
            for field, value in (("eof", "yes"), ("frameGate", "real"), ("streamAccepted", "yes")):
                claim(field, value)
        else:
            event = events[0]
            require(event.fd is not None and event.requested in (one, cap) and event.digest is not None,
                    "decode input extent")
            _success(event, fd=event.fd, requested=event.requested, digest=event.digest)
            if replay:
                require(lane.written == (event.requested, event.digest), "decode input drift")
            claim("decoded", "yes")
            claim("decodedSource", "A")
    return claims, result


def _compare(expected, actual, ledger):
    require(type(expected) is Expected, "expected type")
    expected.__post_init__()
    require(not expected.violations, "faulty expected control")
    checked = ()
    try:
        require(type(actual) is Snapshot, "snapshot type")
        ledger.validate(actual.events, expected.last.edge)
        value = actual.value
        require(type(value) in (Observation, Partial), "snapshot value type")
        full = type(value) is Observation
        cells = value.state if full else value.cells
        check_store(cells, full=full)
        if full:
            wire_label(value.last)
            check_violations(value.violations)
            require(type(value.dispatchError) is bool, "actual dispatch error type")
        else:
            require(type(value.reason) is str and bool(value.reason.strip()), "missing partial reason")
        result = value.result
        require((type(result) is str and result in RESULTS) or (not full and result is None), "actual result type")
        expected_cells = dict(expected.state)
        checked = tuple(tag for tag, _ in cells)
        differences = ["cell " + "/".join(tag) for tag, cell in cells if expected_cells[tag] != cell]
        if result is not None and result != expected.result:
            differences.append("result")
        if full:
            if value.last != expected.last:
                differences.append("last")
            if value.violations != expected.violations:
                differences.append("violations")
            if value.dispatchError != expected.dispatchError:
                differences.append("dispatchError")
            # The reviewed increment has no independent whole-machine observer.
            differences.append("full observation lacks independent whole-machine evidence")
        if differences:
            return Comparison("mismatch", checked, tuple(differences))

        last = expected.last
        lane = ledger.edges.get(last.edge)
        pattern = _pattern(last)
        supported = bool(pattern) if not ledger.replay else lane is not None and lane.supported(last, pattern)
        if not supported:
            require(not actual.events and not cells and result is None, "claims at unsupported cut")
            if lane is not None:
                lane.skip(last)
            elif last.op in ("cancel", "die", "lose"):
                for edge, (_, parent, child, *_) in _EDGE.items():
                    if last.actor in (parent, child):
                        ledger.edges[edge].skip(last)
            return Comparison("unsupported", (), (value.reason,))
        require(bool(actual.events), "missing required raw evidence")
        measured, measured_result = _measured(last, actual.events, lane, replay=ledger.replay)
        supplied = dict(cells)
        require(all(supplied.get(tag) == cell for tag, cell in measured.items()), "missing or inconsistent measured cells")
        require(all(tag in measured for tag in supplied), "additional claims lack independent witnesses")
        require(result == measured_result, "missing or inconsistent measured result")
        lane.stage = last.op
        return Comparison("partial", checked, ())
    except InvalidEvidence as exc:
        return Comparison("mismatch", checked, (str(exc),))


def compare(expected: Expected, actual: Snapshot) -> Comparison:
    return _compare(expected, actual, _Ledger(replay=False))


def _replay(root, entry, consume=None):
    require(entry.corpus in ("sampled", "directed"), "control cannot be replayed")
    rows = read_trace(root, entry)
    require(len(rows) == entry.rows and bool(rows), "empty or truncated replay")
    from custody_session import advance, close, snapshot, start

    ledger = _Ledger(replay=True)
    reports = []
    session = start()
    try:
        for row in rows:
            if row.index:
                advance(session, row.last)
            actual = snapshot(session)
            result = _compare(row, actual, ledger)
            reports.append(result)
            if consume is not None:
                consume(entry, row, actual, result)
            if result.status == "mismatch":
                # Preserve the first divergent cut. Further advances would no
                # longer test the expected prefix.
                raise InvalidEvidence(f"{entry.name} row {row.index}: {', '.join(result.differences)}")
    except BaseException as primary:
        try:
            close(session)
        except BaseException as cleanup:
            raise BaseExceptionGroup("custody replay and cleanup failed", [primary, cleanup]) from None
        raise
    else:
        close(session)
    require(len(reports) == entry.rows, "incomplete replay report")
    return tuple(reports)


def replay(root: Path, entry: Entry) -> tuple[Comparison, ...]:
    try:
        return _replay(root, entry)
    except BaseException:
        invalidate()
        raise


def replay_corpus(root: Path, evidence: Path, consume, *, publish=None):
    """Stream indexed cuts, then publish totals only after the final custody check."""
    requested, operations, results, effects = Counter(), Counter(), Counter(), Counter()
    checked, open_fields, reasons, statuses = Counter(), Counter(), Counter(), Counter()

    def account(entry, row, actual, comparison):
        requested[wire_label(row.last)] += 1
        statuses[comparison.status] += 1
        for reason in comparison.differences:
            reasons[reason] += 1
        if comparison.status == "mismatch":
            consume(entry, row, actual, comparison)
            return
        if comparison.status in ("partial", "complete"):
            checked.update(comparison.checked)
            operations.update((event.edge, event.operation) for event in actual.events)
            effects.update((event.edge, event.operation, event.error is not None)
                           for event in actual.events)
            if actual.value.result is not None:
                results[row.last.edge, row.last.op, actual.value.result] += 1
            if comparison.status == "partial":
                reasons[actual.value.reason] += 1
        if comparison.status != "complete":
            open_fields.update(("last", "violations", "dispatchError"))
            if comparison.status == "unsupported" or actual.value.result is None:
                open_fields["result"] += 1
        consume(entry, row, actual, comparison)

    with bound_inventory(root, evidence) as entries:
        sessions = comparisons = advances = complete_traces = 0
        for entry in entries:
            if entry.corpus == "control":
                continue
            try:
                result = _replay(root, entry, account)
            except BaseException:
                invalidate()
                raise
            sessions += 1
            comparisons += len(result)
            advances += entry.rows - 1
            complete_traces += all(cut.status == "complete" for cut in result)
        require((sessions, comparisons, advances) == (1715, 142873, 141158), "incomplete corpus accounting")
    if publish is not None:
        for tag in TAGS:
            count = comparisons - checked[tag]
            if count:
                open_fields["/".join(tag)] = count
        publish({
            "sessionsClosed": sessions, "rows": comparisons, "advanceCalls": advances,
            "requested": sorted(requested.items()), "measuredOperations": sorted(operations.items()),
            "measuredResults": sorted(results.items()), "observedEffects": sorted(effects.items()),
            "checkedTags": sorted(checked.items()), "openFields": sorted(open_fields.items()),
            "reasons": sorted(reasons.items()), "statuses": sorted(statuses.items()),
            "completeCuts": statuses["complete"], "completeTraces": complete_traces, "accepted": False,
        })
    return sessions, comparisons, advances
