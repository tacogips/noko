"""Expose only captured partial observations from isolated return endpoints."""

from itertools import count

from custody_fixture import FixtureError, Worker
from custody_types import Event, Observation, Partial, Snapshot, Stimulus


_N = "none"
_LANES = {1: ("D", "X", "Y", "slot61"), 2: ("E", "L", "X", "slot60")}
_SHAPES = ("one", "maximum")
_NO_CUT = "No local endpoint observation for this input."
_LOCAL = "Local return-pipe effects only."
_SESSION_IDS = count(1)


class IncompleteObservation(RuntimeError):
    """This cut has no complete observation."""


class _Edge:
    __slots__ = ("worker", "next_op", "shape", "blocked")

    def __init__(self):
        self.worker = None
        self.next_op = "setupProbe"
        self.shape = _N
        self.blocked = False


class Session:
    """Unique owner of this trace's private workers and ordered event ledger."""

    __slots__ = ("_edges", "_closed", "_faulted", "_identity", "_serial", "_ledger", "_cleanup_events",
                 "_snapshot")

    def __init__(self):
        self._edges = {edge: _Edge() for edge in _LANES}
        self._closed = False
        self._faulted = False
        self._identity = next(_SESSION_IDS)
        self._serial = 0
        self._ledger = {edge: [] for edge in _LANES}
        self._cleanup_events = ()
        self._snapshot = Snapshot(Partial((), None, "Initialization is unobserved."), ())

    def __reduce_ex__(self, protocol):
        raise TypeError("Custody sessions cannot be copied or serialized.")

    def __enter__(self):
        _require_open(self)
        return self

    def __exit__(self, kind, primary, traceback):
        try:
            close(self)
        except BaseException as cleanup:
            if primary is not None:
                raise BaseExceptionGroup("Custody operation and cleanup failed.",
                                         [primary, cleanup]) from None
            raise


def _require_open(session):
    if type(session) is not Session:
        raise TypeError("A custody session is required.")
    if session._closed:
        raise RuntimeError("Custody session is closed.")


def start() -> Session:
    return Session()


def _label(op, edge, actor, *, handle=_N, source=_N, cause=_N, shape=_N, site=None,
           progress=_N, target=_N):
    return Stimulus(op, edge, actor, handle, source, cause, shape, site or op, _N, progress, target)


def _matches(stimulus, actor, **coordinates):
    return stimulus == _label(stimulus.op, stimulus.edge, actor, **coordinates)


def _request(lane, stimulus):
    edge, op = stimulus.edge, stimulus.op
    _, parent, child, slot = _LANES[edge]
    cause, shape, progress = _N, _N, _N
    if op == "read" and stimulus.shape == lane.shape and lane.shape in _SHAPES:
        if (lane.next_op == "exit" and _matches(stimulus, parent, site="exit", handle="R",
                                               source="A", shape=lane.shape, progress="complete")):
            return ["read", "live", lane.shape, "complete"]
        if (lane.next_op == "read" and _matches(stimulus, parent, cause="wrongObject",
                                               handle="R", source="B", shape=lane.shape,
                                               progress="complete")):
            return ["read", "wrongObject", lane.shape, "complete"]
    if op != lane.next_op:
        return None
    match op:
        case "setupProbe":
            if stimulus.cause not in (_N, "occupied" + slot[4:], "probeError"):
                return None
            if not _matches(stimulus, parent, cause=stimulus.cause, target=slot):
                return None
            cause = "occupied" if stimulus.cause.startswith("occupied") else stimulus.cause
        case "allocate" | "configure":
            if not _matches(stimulus, parent):
                return None
        case "lift" | "dropW" | "dropT" | "dropR":
            handles = {"lift": "T", "dropW": "W", "dropT": "T", "dropR": "R"}
            if not _matches(stimulus, parent, handle=handles[op]):
                return None
        case "spawn":
            if not _matches(stimulus, parent, handle="T", source="A"):
                return None
        case "adopt":
            if not _matches(stimulus, child, handle="C", source="A"):
                return None
        case "send":
            if (stimulus.shape not in _SHAPES
                    or not _matches(stimulus, child, handle="C", source="A", shape=stimulus.shape)):
                return None
            shape = stimulus.shape
        case "dropC":
            if not _matches(stimulus, child, handle="C"):
                return None
        case "exit" | "wait":
            actor = child if op == "exit" else parent
            if not _matches(stimulus, actor, source="A", target="zero"):
                return None
        case "read":
            shape, progress = stimulus.shape, stimulus.progress
            if (shape != lane.shape or shape not in _SHAPES
                    or (progress != "complete" and (shape, progress) != ("maximum", "partial"))
                    or not _matches(stimulus, parent, handle="R", source="A",
                                    shape=shape, progress=progress)):
                return None
        case "eof":
            if not _matches(stimulus, parent, handle="R", target="positiveRead"):
                return None
        case "decode":
            if not _matches(stimulus, parent, handle="R", shape=lane.shape):
                return None
        case _:
            return None
    return [op, cause, shape, progress]


def _parked(stimulus, lane):
    _, parent, child, _ = _LANES[stimulus.edge]
    if lane.next_op == "send":
        return (
            (stimulus.op == "execCheck" and _matches(stimulus, child, handle="C"))
            or (stimulus.op == "parentCheck" and _matches(stimulus, child, handle="C", source="A"))
        )
    if lane.next_op == "read":
        return stimulus.op == "group" and _matches(stimulus, parent, source="A", target="zero/assured")
    return False


def _outer_is_parked(stimulus):
    # These stimuli do not operate on the synthetic local descriptors.
    return stimulus in (
        _label("freezeX", 0, "X", source="A"),
        _label("measure", 0, "Y", source="A"),
        _label("finishY", 0, "Y", source="A"),
        _label("manifest", 0, "X", source="A"),
        _label("after", 0, "X", source="A"),
        _label("removeX", 0, "X"),
        _label("log", 0, "L", source="A"),
    )


def _events(session, edge, rows):
    if type(rows) is not list or len(rows) > 256:
        raise FixtureError("Invalid fixture event batch.")
    batch = []
    for row in rows:
        if type(row) is not list or len(row) != 9:
            raise FixtureError("Invalid fixture event record.")
        owner, generation, op, handle, fd, requested, returned, error, digest = row
        if (owner not in ("parent", "child") or type(generation) is not int or not 0 <= generation <= 8 or
                (digest is not None and (type(digest) is not str or len(digest) != 64))):
            raise FixtureError("Invalid fixture event origin or digest.")
        serial = session._serial + len(batch) + 1
        # Local acquisition slots remain comparable within an edge without
        # allowing another session's events to attest to these handles.
        token = (session._identity << 8) | (edge << 4) | generation
        batch.append(Event(serial, owner, token, edge, op, handle, fd, requested, returned,
                           error, None if digest is None else bytes.fromhex(digest)))
    session._serial += len(batch)
    session._ledger[edge].extend(batch)
    return tuple(batch)


def _unsupported(session, reason=_NO_CUT):
    session._snapshot = Snapshot(Partial((), None, reason), ())


def advance(session: Session, stimulus: Stimulus) -> None:
    _require_open(session)
    if session._faulted:
        raise RuntimeError("Custody session has failed.")
    if type(stimulus) is not Stimulus:
        raise TypeError("An exact custody stimulus is required.")
    stimulus.__post_init__()
    edge = stimulus.edge
    if edge == 0:
        if not _outer_is_parked(stimulus):
            for lane in session._edges.values():
                if lane.worker is not None:
                    lane.blocked = True
        _unsupported(session)
        return
    lane = session._edges[edge]
    if lane.blocked:
        _unsupported(session, "Local custody is open after an unsupported effect.")
        return
    command = _request(lane, stimulus)
    if command is None:
        if lane.worker is not None and not _parked(stimulus, lane):
            lane.blocked = True
        _unsupported(session)
        return
    try:
        if lane.worker is None:
            lane.worker = Worker(edge)
        next_op, result, claims, events = lane.worker.exchange(command)
        if type(claims) is not list or len(claims) > 197:
            raise FixtureError("Invalid fixture claim batch.")
        prefix = _LANES[edge][0]
        store = tuple(sorted(((prefix, handle, field), (value, _N, _N))
                             for handle, field, value in claims))
        session._snapshot = Snapshot(Partial(store, result, _LOCAL), _events(session, edge, events))
        lane.next_op = next_op
        if stimulus.op == "send":
            lane.shape = stimulus.shape
    except BaseException:
        session._faulted = True
        raise


def snapshot(session: Session) -> Snapshot:
    _require_open(session)
    if session._faulted:
        raise RuntimeError("Custody session has failed.")
    return session._snapshot


def observe(session: Session) -> Observation:
    actual = snapshot(session).value
    if type(actual) is Partial:
        raise IncompleteObservation(actual.reason)
    return actual


def close(session: Session) -> None:
    if type(session) is not Session:
        raise TypeError("A custody session is required.")
    if session._closed:
        return
    session._closed = True
    errors = []
    cleanup = []
    for edge, lane in session._edges.items():
        if lane.worker is not None:
            try:
                cleanup.extend(_events(session, edge, lane.worker.close()))
            except BaseException as error:
                errors.append(error)
                if lane.worker.failed is not None:
                    try:
                        cleanup.extend(_events(session, edge, lane.worker.failed))
                    except BaseException as evidence_error:
                        errors.append(evidence_error)
            if lane.worker.final_status is not None:
                cleanup.extend(_events(session, edge, [
                    ["parent", 0, "teardown.supervisor.wait", "control", None, None,
                     lane.worker.final_status, None, None],
                ]))
    session._cleanup_events = tuple(cleanup)
    if errors:
        raise BaseExceptionGroup("Custody fixture cleanup failed.", errors)
