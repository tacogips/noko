"""Compare captured custody cuts and reconcile each closed invocation."""

from collections import Counter
from dataclasses import dataclass, replace
from pathlib import Path
from time import monotonic_ns
from typing import Literal

from custody_events import LOCAL, Prefix, diagnostic, measure, reconcile_cleanup, select_cut
from custody_inventory import bound_inventory, invalidate, read_trace
from custody_itf import Entry, Expected, InvalidEvidence, TAGS, check_store, check_violations, require, wire_label
from custody_types import Observation, Snapshot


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


class _Ledger:
    def __init__(self, *, replay):
        self.replay = replay
        self.prefix = Prefix()


def _full_differences(expected, actual):
    cells = dict(expected.state)
    differences = ["cell " + "/".join(tag) for tag, value in actual.state if cells[tag] != value]
    for name in ("result", "last", "violations", "dispatchError"):
        if getattr(actual, name) != getattr(expected, name):
            differences.append(name)
    differences.append("full observation lacks independent whole-machine evidence")
    return tuple(differences)


def _compare(expected, actual, ledger, *, window=None):
    require(type(expected) is Expected, "expected type")
    expected.__post_init__()
    require(not expected.violations, "faulty expected control")
    checked = ()
    try:
        require(type(actual) is Snapshot, "snapshot type")
        require(type(actual.events) is tuple and len(actual.events) <= 256, "event count/type")
        Snapshot.__post_init__(actual)
        value = actual.value
        if type(value) is Observation:
            check_store(value.state, full=True)
            wire_label(value.last)
            check_violations(value.violations)
            return Comparison("mismatch", (), _full_differences(expected, value))

        check_store(value.cells, full=False)
        if ledger.replay:
            reason, candidate = select_cut(expected.last, ledger.prefix)
            if reason == LOCAL:
                measured, measured_result, candidate = measure(
                    expected.last, actual.events, replace(candidate, window=window),
                )
        else:
            reason, measured, measured_result = diagnostic(expected.last, actual.events)
            candidate = ledger.prefix

        if reason != LOCAL:
            require(not actual.events and not value.cells and value.result is None, "claims at unsupported cut")
            require(value.reason == reason, "incorrect unsupported reason")
            ledger.prefix = candidate
            return Comparison("unsupported", (), (reason,))

        require(value.reason == LOCAL, "incorrect local observation reason")
        supplied = dict(value.cells)
        checked = tuple(tag for tag, cell in measured if supplied.get(tag) == cell)
        require(len(checked) == len(measured), "missing or inconsistent measured cells")
        require(len(supplied) == len(measured), "additional claims lack independent witnesses")
        require(value.result == measured_result, "missing or inconsistent measured result")

        expected_cells = dict(expected.state)
        differences = ["cell " + "/".join(tag) for tag, cell in measured if expected_cells[tag] != cell]
        if measured_result is not None and measured_result != expected.result:
            differences.append("result")
        if differences:
            return Comparison("mismatch", checked, tuple(differences))
        ledger.prefix = candidate
        return Comparison("partial", checked, ())
    except (InvalidEvidence, AttributeError, ValueError) as exc:
        return Comparison("mismatch", checked, (str(exc),))


def compare(expected: Expected, actual: Snapshot) -> Comparison:
    return _compare(expected, actual, _Ledger(replay=False))


def _close_and_audit(api, session, primary):
    errors = []
    record = None
    if primary is not None:
        errors.append(primary)
    try:
        api.close(session)
    except BaseException as error:
        errors.append(error)
    try:
        record = api.audit(session)
        require(type(record) is api.Audit, "audit type")
    except BaseException as error:
        errors.append(error)
    if errors:
        failure = errors[0] if len(errors) == 1 else BaseExceptionGroup("custody replay or cleanup failed", errors)
        failure.custody_audit = record
        raise failure
    return record


def _replay(root, entry, consume=None, finish=None):
    require(entry.corpus in ("sampled", "directed"), "control cannot be replayed")
    rows = read_trace(root, entry)
    require(len(rows) == entry.rows and bool(rows), "empty or truncated replay")
    import custody_session as api

    ledger = _Ledger(replay=True)
    reports, consumed = [], []
    session = api.start()
    primary = None
    try:
        for index, row in enumerate(rows):
            require(row.index == index, "noncontiguous replay rows")
            window = None
            if index:
                before = monotonic_ns()
                api.advance(session, row.last)
                window = before, monotonic_ns()
            actual = api.snapshot(session)
            result = _compare(row, actual, ledger, window=window)
            if result.status == "mismatch":
                failure = InvalidEvidence(f"{entry.name} row {index}: {', '.join(result.differences)}")
                if consume is not None:
                    try:
                        consume(entry, row, actual, result)
                    except BaseException as error:
                        raise BaseExceptionGroup("custody divergence and consumer failure",
                                                 [failure, error]) from None
                raise failure
            reports.append(result)
            consumed.extend(actual.events)
            if consume is not None:
                consume(entry, row, actual, result)
    except BaseException as error:
        error.add_note(f"Custody trace {entry.name}, row {index}")
        primary = error

    record = _close_and_audit(api, session, primary)
    try:
        reconcile_cleanup(ledger.prefix, record.identity, tuple(consumed), record.delivery,
                          record.export, record.cleanup)
        require(len(reports) == entry.rows, "incomplete replay report")
        if finish is not None:
            finish(entry, rows[-1], reports[-1], record)
    except InvalidEvidence as error:
        failure = InvalidEvidence(f"{entry.name} cleanup: {error}")
        failure.custody_audit = record
        raise failure from error
    return tuple(reports)


def replay(root: Path, entry: Entry) -> tuple[Comparison, ...]:
    try:
        return _replay(root, entry)
    except BaseException:
        invalidate()
        raise


_CALL_EXITS = {
    "endpoint.prepare.exit", "endpoint.spawned.exit", "endpoint.adopt.exit",
    "endpoint.send.exit", "endpoint.receive.exit", "fixture.wait.exit",
}
_TWIN_GAPS = {
    "cloexec_twin_run.itf.json": "cloexec",
    "eof_twin_run.itf.json": "EOF",
    "veto_twin_run.itf.json": "veto",
}


def replay_corpus(root: Path, evidence: Path, consume, *, publish=None):
    """Stream indexed cuts, then publish totals after all audits and inventory recheck."""
    requested, operations, results, effects = Counter(), Counter(), Counter(), Counter()
    checked, open_fields, reasons, statuses = Counter(), Counter(), Counter(), Counter()
    emitted, calls, cleanup, terminal, twin_gaps = (Counter() for _ in range(5))
    identities = set()

    def account(entry, row, actual, comparison):
        requested[wire_label(row.last)] += 1
        statuses[comparison.status] += 1
        reasons.update(comparison.differences)
        if comparison.status == "mismatch":
            consume(entry, row, actual, comparison)
            return
        if comparison.status == "partial":
            checked.update(comparison.checked)
            for event in actual.events:
                failed = event.error is not None
                operations[event.edge, event.operation] += 1
                effects[event.edge, event.operation, failed] += 1
                emitted["cut", event.edge, event.owner, event.operation, failed] += 1
                if event.operation in _CALL_EXITS:
                    calls[event.edge, event.owner, event.operation, failed] += 1
            if actual.value.result is not None:
                results[row.last.edge, row.last.op, actual.value.result] += 1
            reasons[actual.value.reason] += 1
        if comparison.status != "complete":
            open_fields.update(("last", "violations", "dispatchError"))
            if actual.value.result is None:
                open_fields["result"] += 1
            gap = _TWIN_GAPS.get(entry.name) if entry.corpus == "directed" else None
            if gap is not None and comparison.status == "unsupported":
                twin_gaps[gap, wire_label(row.last), actual.value.reason] += 1
        consume(entry, row, actual, comparison)

    def finish(entry, row, report, record):
        require(record.identity not in identities, "repeated audit identity")
        identities.add(record.identity)
        terminal[wire_label(row.last), report.status] += 1
        for event in record.cleanup:
            failed = event.error is not None
            cleanup[event.edge, event.owner, event.operation, failed] += 1
            emitted["cleanup", event.edge, event.owner, event.operation, failed] += 1

    with bound_inventory(root, evidence) as entries:
        sessions = comparisons = advances = complete_traces = 0
        for entry in entries:
            if entry.corpus == "control":
                continue
            try:
                result = _replay(root, entry, account, finish)
            except BaseException:
                invalidate()
                raise
            sessions += 1
            comparisons += len(result)
            advances += entry.rows - 1
            complete_traces += all(cut.status == "complete" for cut in result)
        require((sessions, comparisons, advances) == (1715, 142873, 141158), "incomplete corpus accounting")
        require(statuses["complete"] == complete_traces == 0, "unexpected full correspondence")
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
            "effectsByEmitterAndPhase": sorted(emitted.items()), "completedCalls": sorted(calls.items()),
            "cleanupEffects": sorted(cleanup.items()), "terminalCuts": sorted(terminal.items()),
            "twinGaps": sorted(twin_gaps.items()),
        })
    return sessions, comparisons, advances
