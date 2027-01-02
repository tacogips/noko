"""Frozen ordinary desktop image inventory and side-effect-free replay plans."""
from dataclasses import dataclass
import os
from pathlib import Path
import re
import sys

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[2]
sys.path.insert(0, str(ROOT / "tests"))

from proof_dispatch import Command, Input, Producer, Rejected, TraceSet, Use, _read, _require
import check_modes

from derive_inventory import DIRECTED_ROWS, HEX, MODEL, MODEL_SHA, digest, model_runs


VECTOR = HERE / "inventory-v1.tsv"
# Independently transcribed from the dispatch-order review aid. The committed
# bytes and driver still require independent review before use.
VECTOR_SHA = "ace3c6d0bd20ba3d3331b0d9e7a24af50c6f79080343da782fb397d715e1ed99"
MAX_BYTES = 4_194_304
VARIABLES = ("input", "op", "reply", "requested", "s")
TOTAL_ROWS = 84_620
LANES = {
    "held-directed": "directed", "held-random": "random",
    "image-directed": "directed", "image-random": "random",
}
LIVE = ("image-directed", "image-random")
HELD = ("held-directed", "held-random")
NAME = re.compile(r"(?:[A-Za-z_]\w*_run|0|[1-9][0-9]{0,2})\.itf\.json", re.ASCII)
ROW_COUNT = re.compile(r"[1-9][0-9]?")


@dataclass(frozen=True)
class Case:
    name: str
    rows: int

    def __post_init__(self):
        _require(type(self.name) is str and NAME.fullmatch(self.name), f"invalid case name: {self.name!r}")
        _require(type(self.rows) is int and 1 <= self.rows <= 81, f"invalid row count: {self.rows!r}")


@dataclass(frozen=True)
class Entry:
    case: Case
    file_sha256: str
    rows_sha256: str

    def __post_init__(self):
        _require(type(self.case) is Case, "expected a frozen Case")
        _require(all(type(sha) is str and HEX.fullmatch(sha)
                     for sha in (self.file_sha256, self.rows_sha256)), "invalid artifact digest")


@dataclass(frozen=True)
class Inventory:
    directed: tuple[Entry, ...]
    random: tuple[Entry, ...]


def parse_vector(raw, runs):
    _require(raw.endswith(b"\n"), "missing final LF in version 1 vector")
    lanes = {"directed": [], "random": []}
    streams = []
    try:
        for line in raw.decode("ascii")[:-1].split("\n"):
            stream, name, count, file_sha, rows_sha = line.split("\t")
            _require(stream in lanes and ROW_COUNT.fullmatch(count), f"invalid inventory row: {line!r}")
            lanes[stream].append(Entry(Case(name, int(count)), file_sha, rows_sha))
            streams.append(stream)
    except (UnicodeError, ValueError) as error:
        raise Rejected(f"invalid dispatch inventory: {error}") from error
    _require(streams == ["directed"] * 107 + ["random"] * 1000, "incorrect inventory lane order or size")
    directed, random = tuple(lanes["directed"]), tuple(lanes["random"])
    expected_directed = tuple(Case(f"{name}.itf.json", rows) for name, rows in zip(runs, DIRECTED_ROWS, strict=True))
    _require(tuple(entry.case for entry in directed) == expected_directed, "incorrect directed declaration order or length")
    _require(tuple(entry.case for entry in random) == tuple(Case(f"{i}.itf.json", 81) for i in range(1000)),
             "incorrect random numeric order or length")
    for field in ("file_sha256", "rows_sha256"):
        _require(len({getattr(entry, field) for entry in (*directed, *random)}) == 1107,
                 f"duplicate inventory {field}")
    _require(sum(entry.case.rows for entry in (*directed, *random)) == TOTAL_ROWS, "incorrect total row count")
    return Inventory(directed, random)


def inventory(model: Path, ledger: Input) -> Inventory:
    _require(isinstance(model, Path) and type(ledger) is Input and isinstance(ledger.path, Path)
             and type(ledger.sha256) is str and ledger.sha256 == VECTOR_SHA, "unrecognized inventory pin")
    try:
        model_raw = _read(model, data=True, limit=MAX_BYTES)[1]
        runs = model_runs(model_raw)
        raw = _read(ledger.path, data=True, limit=MAX_BYTES)[1]
        _require(digest(raw) == VECTOR_SHA, f"incorrect inventory bytes: {ledger.path}")
        return parse_vector(raw, runs)
    except (OSError, ValueError, OverflowError) as error:
        raise Rejected(f"inventory rejected: {error}") from error


def expected_inventory():
    return inventory(ROOT / MODEL, Input(VECTOR, VECTOR_SHA))


def canonical_operand(path):
    _require(isinstance(path, Path) and path.is_absolute() and path.anchor == "/" and ".." not in path.parts
             and path.resolve() == path, f"expected a canonical absolute operand: {path}")


def environment(mode_directory):
    home, tmp = mode_directory / "home", mode_directory / "tmp"
    return (("HOME", str(home)), ("TMPDIR", str(tmp)), ("TMP", str(tmp)), ("TEMP", str(tmp)),
            ("PATH", os.defpath), ("LC_ALL", "C"), ("NO_COLOR", "1"),
            ("XDG_CONFIG_HOME", str(home / "config")), ("XDG_DATA_HOME", str(home / "data")),
            ("XDG_CACHE_HOME", str(home / "cache")), ("XDG_STATE_HOME", str(home / "state")))


def commands(binary: Path, lane: Path, producer: str,
             cases: tuple[Case, ...], mode: str) -> tuple[Command, ...]:
    _require(type(producer) is str and producer in LANES, f"unknown producer: {producer!r}")
    _require(type(mode) is str and mode in check_modes.select(("none", "speed")), f"unknown mode: {mode!r}")
    mode_directory = binary.parent if isinstance(binary, Path) else None
    try:
        canonical_operand(binary)
        canonical_operand(lane)
    except (OSError, RuntimeError) as error:
        raise Rejected(f"invalid replay path: {error}") from error
    stream = LANES[producer]
    expected_root = mode_directory / ("snapshots" if producer in HELD else "products")
    _require(binary.name == "desktop-image-replay" and mode_directory.name == mode
             and lane == expected_root / stream, f"wrong binary or lane root: {producer}")
    entries = getattr(expected_inventory(), stream)
    _require(type(cases) is tuple and all(type(case) is Case for case in cases)
             and cases == tuple(entry.case for entry in entries), f"wrong ordered case roster: {producer}")
    return _commands(binary, lane, producer, entries, mode)


def live_commands(run: Path, plan: Inventory, mode: str) -> tuple[Command, ...]:
    _require(type(mode) is str and mode in check_modes.select(("none", "speed")), f"unknown mode: {mode!r}")
    _require(type(plan) is Inventory and plan == expected_inventory(), "unrecognized live inventory")
    try:
        canonical_operand(run)
        binary = run / mode / "desktop-image-replay"
        canonical_operand(binary)
        roster = []
        for producer in LIVE:
            stream = LANES[producer]
            lane = run / "current" / "products" / stream
            canonical_operand(lane)
            for entry in getattr(plan, stream):
                canonical_operand(lane / entry.case.name)
            roster.extend(_commands(binary, lane, producer, getattr(plan, stream), mode))
        return tuple(roster)
    except (OSError, RuntimeError) as error:
        raise Rejected(f"invalid live replay path: {error}") from error


def _commands(binary, lane, producer, entries, mode):
    result = []
    held = producer in HELD
    env = environment(binary.parent)
    for ordinal, entry in enumerate(entries):
        path = lane / entry.case.name
        result.append(Command(
            f"{mode}-{producer}-{ordinal}", (str(binary), str(entry.case.rows), str(path)),
            ROOT, env, (Input(path, entry.file_sha256),) if held else (),
            180, products=() if held else (Use(producer, (entry.case.name,)),),
            mode=mode, select=".*", lines=(f"Replayed 1 traces and {entry.case.rows} rows",),
        ))
    return tuple(result)


def producers(plan: Inventory) -> tuple[Producer, ...]:
    """Describe the later production lanes. The archived path never calls this."""
    _require(type(plan) is Inventory and plan == expected_inventory(), "unrecognized producer inventory")
    directed = tuple((entry.case.name.removesuffix(".itf.json"), entry.case.rows) for entry in plan.directed)
    random = tuple((None, entry.case.rows) for entry in plan.random)
    return (
        Producer("image-directed", ("quint", "test", MODEL, "--backend", "rust", "--match",
                                     "_run$", "--seed", "12345", "--out-itf", "{output}/{test}.itf.json"),
                 TraceSet(VARIABLES, directed, 12345, MAX_BYTES), destination="directed"),
        Producer("image-random", ("quint", "run", MODEL, "--backend", "rust", "--invariant", "safe",
                                   "--max-samples", "1000", "--max-steps", "80", "--seed", "12345",
                                   "--n-traces", "1000", "--out-itf", "{output}/{seq}.itf.json"),
                 TraceSet(VARIABLES, random, 12345, MAX_BYTES), destination="random"),
    )
