"""Immutable values shared by the independent custody replay boundaries."""

from dataclasses import dataclass, fields
from typing import Literal


type Tag = tuple[str, str, str]
type Cell = tuple[str, str, str]
type Store = tuple[tuple[Tag, Cell], ...]
type Violations = frozenset[tuple[str, str]]
type Result = Literal["skipped", "ok", "absent", "refused", "unavailable"]


def _atom(value):
    if type(value) is not str or not value or any(0xD800 <= ord(c) <= 0xDFFF for c in value):
        raise ValueError("Expected a nonempty Unicode string.")


def _tuple(value, length):
    if type(value) is not tuple or len(value) != length:
        raise ValueError("Invalid tuple value.")
    for atom in value:
        _atom(atom)


def _store(value):
    if type(value) is not tuple:
        raise ValueError("Invalid store.")
    previous = None
    for pair in value:
        if type(pair) is not tuple or len(pair) != 2:
            raise ValueError("Invalid store pair.")
        tag, cell = pair
        _tuple(tag, 3)
        _tuple(cell, 3)
        if previous is not None and previous >= tag:
            raise ValueError("Store tags must be unique and sorted.")
        previous = tag


def _edge(value):
    if type(value) is not int or value not in (0, 1, 2):
        raise ValueError("Invalid edge.")


def _result(value):
    if type(value) is not str or value not in ("skipped", "ok", "absent", "refused", "unavailable"):
        raise ValueError("Invalid result.")


@dataclass(frozen=True, slots=True)
class Stimulus:
    op: str
    edge: Literal[0, 1, 2]
    actor: str
    handle: str
    source: str
    cause: str
    shape: str
    site: str
    selection: str
    progress: str
    target: str

    def __post_init__(self):
        for field in fields(self):
            (_edge if field.name == "edge" else _atom)(getattr(self, field.name))


@dataclass(frozen=True, slots=True)
class Observation:
    state: Store
    last: Stimulus
    result: Result
    violations: Violations
    dispatchError: bool

    def __post_init__(self):
        _store(self.state)
        _result(self.result)
        if type(self.last) is not Stimulus or type(self.violations) is not frozenset:
            raise ValueError("Invalid observation.")
        self.last.__post_init__()
        for pair in self.violations:
            _tuple(pair, 2)
        if type(self.dispatchError) is not bool:
            raise ValueError("Invalid dispatch error.")


@dataclass(frozen=True, slots=True)
class Event:
    serial: int
    owner: str
    generation: int
    edge: Literal[0, 1, 2]
    operation: str
    handle: str
    fd: int | None
    requested: int | None
    returned: int | None
    error: str | None
    digest: bytes | None

    def __post_init__(self):
        _edge(self.edge)
        for value in (self.owner, self.operation, self.handle):
            _atom(value)
        for value in (self.serial, self.generation):
            if type(value) is not int or value < 0:
                raise ValueError("Invalid event token.")
        for value in (self.fd, self.requested, self.returned):
            if value is not None and type(value) is not int:
                raise ValueError("Invalid event number.")
        if self.fd is not None and self.fd < 0:
            raise ValueError("Invalid event descriptor.")
        if self.error is not None:
            _atom(self.error)
        if self.digest is not None and (type(self.digest) is not bytes or len(self.digest) != 32):
            raise ValueError("Invalid event digest.")


@dataclass(frozen=True, slots=True)
class Partial:
    cells: Store
    result: Result | None
    reason: str

    def __post_init__(self):
        _store(self.cells)
        if self.result is not None:
            _result(self.result)
        _atom(self.reason)


@dataclass(frozen=True, slots=True)
class Snapshot:
    value: Observation | Partial
    events: tuple[Event, ...]

    def __post_init__(self):
        if type(self.value) not in (Observation, Partial) or type(self.events) is not tuple:
            raise ValueError("Invalid snapshot.")
        self.value.__post_init__()
        previous = -1
        for event in self.events:
            if type(event) is not Event or event.serial <= previous:
                raise ValueError("Invalid event ordering.")
            event.__post_init__()
            previous = event.serial
