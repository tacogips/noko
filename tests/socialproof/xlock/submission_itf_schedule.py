"""Map decoded inputs to ordered witness targets and caller-controlled stimuli.

Targets are obligations for a later independent capture. A mapped target
does not assert that the current driver can stop there or observe it.
"""

from collections import Counter
from dataclasses import dataclass, replace
from typing import TYPE_CHECKING

from submission_itf_types import CLOCKS, CUTS, READ_SLOTS, Input, State, require

if TYPE_CHECKING:
    from submission_itf import Trace, TraceCommitment


@dataclass(frozen=True)
class Invocation:
    actor: int
    generation: int


@dataclass(frozen=True)
class Launch:
    checkpoint: int
    invocation: Invocation
    verb: str
    wall_seconds: int
    tick_seconds: int
    parent: Invocation | None
    standalone_reader_role: int | None
    confirmation: str


@dataclass(frozen=True)
class Clock:
    checkpoint: int
    invocation: Invocation
    site: str
    wall_seconds: int
    tick_seconds: int


@dataclass(frozen=True)
class Cut:
    checkpoint: int
    invocation: Invocation
    site: int
    ordinal: int
    proceed: bool


@dataclass(frozen=True)
class Peer:
    checkpoint: int
    invocation: Invocation
    script: str


@dataclass(frozen=True)
class Boundary:
    checkpoint: int
    after_checkpoint: int
    invocation: Invocation
    kind: str


@dataclass(frozen=True)
class Site:
    scope: str
    code: int | None = None
    selector: int | None = None
    record_kind: int | None = None
    record_ordinal: int | None = None


@dataclass(frozen=True)
class Target:
    checkpoint: int
    invocation: Invocation | None
    op: str
    slot: int
    occurrence: int
    site: Site


@dataclass(frozen=True)
class Schedule:
    fixture: str | None
    launches: tuple[Launch, ...]
    controls: tuple[Clock | Cut | Peer | Boundary, ...]
    targets: tuple[Target, ...]


@dataclass(frozen=True)
class Expectation:
    checkpoint: int
    input: Input
    state: State


@dataclass(frozen=True)
class TracePlan:
    commitment: "TraceCommitment"
    schedule: Schedule
    expectations: tuple[Expectation, ...]


# Paths start at the model boundary. A later capture binds actual native
# parents and IDs, including standalone versus delegated Status and the
# separate primitive root. Selectors distinguish sites sharing a code.
SITES = {
    "init": Site("preflight"),
    "fixture": Site("inventory"),
    "enter": Site("X admission", 22),
    "nest": Site("Before_Consume callback", 31, 0),
    "disappear": Site("pinned lookup gap"),
    "crash": Site("process death and reap"),
    "hostCommit": Site("host publication"),
    "statusReturn": Site("status", 33),
    "scanLive": Site("status/reopen", 27),
    "directory": Site("submission", 6),
    "exclusive": Site("submission", 8, 1),
    "lookup": Site("submission", 8, 2),
    "validate": Site("submission", 7),
    "flock": Site("submission", 13),
    "closeRejected": Site("submission", 18),
    "release": Site("apply", 18),
    "files": Site("apply", 30, 26),
    "fresh": Site("apply", 28, 1),
    "phaseAuth": Site("apply", 28, 2),
    "wireAuth": Site("apply", 28, 3),
    "send": Site("apply/exchange", 28, 4),
    "observe": Site("apply/exchange and peer", 32),
    "actionAuth": Site("apply after After_Consume", 25, 2),
    "publishAuth": Site("apply before Before_Receipt", 25, 6),
    "returnAuth": Site("apply after After_Receipt", 25, 6),
    "resource": Site("apply/resource", 5, 2),
    "resourceClose": Site("apply/resource", 18),
}

RECORD_ORDINAL = (0, 0, 1, 1)
PEER_SCRIPTS = {"matched": "accept_and_reply", "lost": "accept_and_drop_reply",
                "ambiguous": "malformed_reply"}


def _site(event):
    op, slot = event.op, event.slot
    if op in READ_SLOTS:
        scope = "apply" if op == "readApply" else "status/reopen"
        return Site(scope, 1, record_kind=slot + 2, record_ordinal=RECORD_ORDINAL[slot])
    if op in ("write", "sync"):
        # Complete write and evaluated sync steps belong to the same
        # create-once lifetime. Keep separate checkpoints for each.
        scope = "apply/resource" if slot == 1 else "apply"
        code = 2 if op == "write" else 44
        return Site(scope, code, record_kind=slot + 2, record_ordinal=RECORD_ORDINAL[slot])
    if op in CUTS:
        site = CUTS.index(op)
        return Site("apply", 31, site, record_ordinal=int(site >= 3))
    if op == "preview":
        scope = "status" if event.value == "status" else "apply"
        return Site(scope, 41 if scope == "status" else 40, record_kind=1, record_ordinal=0)
    return SITES[op]


def map_schedule(inputs: tuple[Input, ...]) -> Schedule:
    """Plan from validated model Input alone, before receiving native evidence."""
    launches = {}
    active = {}
    fixture = None
    controls = []
    targets = []
    occurrences = Counter()

    for checkpoint, event in enumerate(inputs):
        op, actor = event.op, event.actor
        current = active.get(actor)
        if op == "fixture":
            fixture = event.value
        elif op == "enter":
            generation = 1 if current is None else current.generation + 1
            require(generation <= 2, "invocation generation")
            current = Invocation(actor, generation)
            active[actor] = current
            status_role = 1 if event.value == "status" else None
            launches[current] = Launch(checkpoint, current, event.value, event.wall, event.tick,
                                       None, status_role, "matching")
        elif actor:
            require(current is not None, "operation without invocation")
            if op == "nest":
                require(3 not in active, "duplicate nested invocation")
                child = Invocation(3, 1)
                active[3] = child
                launches[child] = Launch(checkpoint, child, "apply", event.wall, event.tick,
                                         current, None, "matching")
            elif op == "preview" and event.value == "wrongConfirmation":
                # The mismatch belongs to the public invocation, before preview reads.
                launches[current] = replace(launches[current], confirmation="mismatch")
            elif op in CLOCKS:
                controls.append(Clock(checkpoint, current, op, event.wall, event.tick))
            elif op in CUTS:
                site = CUTS.index(op)
                controls.append(Cut(checkpoint, current, site, int(site >= 3),
                                    event.value == "continue"))
            elif op == "observe":
                controls.append(Peer(checkpoint, current, PEER_SCRIPTS[event.value]))
            elif op in ("crash", "disappear"):
                controls.append(Boundary(checkpoint, checkpoint - 1, current, op))

        site = _site(event)
        key = (current, op, event.slot, site)
        occurrences[key] += 1
        targets.append(Target(checkpoint, current, op, event.slot, occurrences[key], site))

    return Schedule(fixture, tuple(launches.values()), tuple(controls), tuple(targets))


def plan_trace(trace: "Trace") -> TracePlan:
    """Bind ordered checkpoints and full expectations to a validated trace."""
    schedule = map_schedule(tuple(row.input for row in trace.rows))
    expectations = tuple(Expectation(row.index, row.input, row.state) for row in trace.rows)
    return TracePlan(trace.commitment, schedule, expectations)
