"""Taskproof command adapter and owner-local foreground runner.

Pass pins from independently checked build and formal receipts. This adapter
checks custody and protocol framing against those pins. It neither establishes
formal provenance nor replaces the native schema, observation or cleanup gates.
"""

import argparse
from contextlib import ExitStack, contextmanager
import ctypes
from dataclasses import dataclass
from difflib import unified_diff
import errno
import hashlib
import json
import os
from pathlib import Path
import re
import selectors
import signal
import stat
import subprocess
import sys
import time

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent))
import proof_dispatch as dispatch
import native_tests
import check_modes

from . import controls, inventory

SQLITE = Path("vendor/hako/lib/libhako_sqlite.a")
EMITTER = "workhost.taskproof_emit_interrupt"
JOIN_ENV = "TASKPROOF_JOIN_DIR"
TIMEOUT = controls.CHILD_TIMEOUT
HEX = re.compile(r"[0-9a-f]{64}")
OPEN_FLAGS = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK
SOURCE = "tests/taskproof/{}.qnt"
OBLIGATIONS = (
    "History-corpus", "Authority-corpus", "History-scalar", "vectors", "Interrupt-corpus",
    *(f"Interrupt-one:{name}" for name, _ in inventory.DIRECTED["Interrupt"]),
    "control-inventory",
)


def require(condition, message):
    if not condition:
        raise dispatch.Rejected(message)


def digest(data):
    return hashlib.sha256(data).hexdigest()


def _pin(pin, *, data=False, limit=None, empty=False, private=False):
    require(isinstance(pin, dispatch.Input), f"missing independent file pin: {pin}")
    require(type(pin.sha256) is str and HEX.fullmatch(pin.sha256), f"invalid digest: {pin.path}")
    try:
        mark, content = dispatch._read(pin.path, data=data, limit=limit, empty=empty, private=private)
    except (OSError, dispatch.Rejected) as error:
        raise dispatch.Rejected(f"missing or invalid observed input: {pin.path}") from error
    require(mark["sha256"] == pin.sha256, f"observed input changed: {pin.path}")
    return content


def mode_selected(mode):
    require(mode in check_modes.select(("none", "speed")), f"unselected Taskproof mode: {mode}")


def producer(model, stream):
    """The exact Phase 1 product recipe, usable by the shared Dispatch."""
    require(model in inventory.DIRECTED and stream in ("directed", "random"), "unknown Taskproof lane")
    source = SOURCE.format(model)
    if stream == "directed":
        cases = tuple((name.rsplit("-", 1)[0], rows) for name, rows in inventory.DIRECTED[model])
        argv = ("quint", "test", source, "--backend", "rust", "--match", "_run$")
        tail = ("--out-itf", "{output}/{test}-{seq}.itf.json")
    else:
        cases = tuple((None, rows) for _, rows in inventory.RANDOM)
        argv = ("quint", "run", source, "--backend", "rust", "--invariant", "safe")
        tail = ("--max-samples", "1000", "--max-steps", "60", "--n-traces", "1000",
                "--out-itf", "{output}/run-{seq}.itf.json")
    return dispatch.Producer(
        f"{model}-{stream}", (*argv, "--seed", str(inventory.SEED), *tail),
        dispatch.TraceSet(inventory.VARIABLES[model], cases, inventory.SEED, inventory.MAX_BYTES),
        destination=f"{model}/{stream}",
    )


@dataclass(frozen=True)
class Lane:
    """Projection of an accepted producer receipt onto its staged product pins.

    Pins are in producer declaration/sequence order. Native traversal is
    bytewise filename order, within each lane.
    """

    recipe: dispatch.Producer
    revision: str
    root: Path
    products: tuple[dispatch.Input, ...]


@dataclass(frozen=True)
class Selection:
    """Two complete lanes, or a named member of one accepted lane."""

    lanes: tuple[Lane, ...]
    name: str | None = None


@dataclass(frozen=True)
class Build:
    """Pins from one successful current build, supplied by the coordinator."""

    role: str
    revision: str
    mode: str
    tree: Path
    binary: dispatch.Input
    log: dispatch.Input
    closure: tuple[dispatch.Input, ...]
    exit: int
    variant: str = "clean"


@dataclass(frozen=True)
class ReviewedDiff:
    """Coordinator binding from the reviewed mutation name to exact diff bytes."""

    name: str
    file: dispatch.Input


@dataclass(frozen=True)
class Route:
    checkout: Path
    output: Path
    revision: str
    mode: str
    sqlite: dispatch.Input
    replay: Build
    mutation_diff: ReviewedDiff | None = None


@dataclass(frozen=True)
class Result:
    """Terminal receipt with pins taken after closing the complete raw logs."""

    command: dispatch.Command
    exit: int | None
    state: str
    logs_closed: bool
    stdout: dispatch.Input
    stderr: dispatch.Input | None = None
    outcome: dispatch.Input | None = None


def _pins(items, *, empty=False):
    require(type(items) is tuple and items, "missing independent input closure")
    for item in items:
        _pin(item, empty=empty)
    require(len({item.path for item in items}) == len(items), "duplicate input pin")


def _build(route, build, role, variant):
    require((build.role, build.revision, build.mode, build.variant)
            == (role, route.revision, route.mode, variant), f"wrong {role} build identity")
    require(type(build.exit) is int and build.exit == 0, f"unsuccessful {role} build")
    dispatch._canonical(build.tree)
    require(build.binary.path.is_relative_to(route.output)
            and build.log.path.is_relative_to(route.output)
            and build.log.path != build.binary.path, f"{role} build artifacts outside output root")
    require(route.sqlite in build.closure, f"missing linked SQLite pin: {route.sqlite.path}")
    _pins(build.closure)
    _pin(build.binary)
    require(os.access(build.binary.path, os.X_OK), f"missing executable: {build.binary.path}")
    _pin(build.log, empty=True, private=True)
    return build.binary, build.log, *build.closure


def _route(route):
    mode_selected(route.mode)
    require(re.fullmatch(r"[0-9a-f]{40}", route.revision), "missing full checked revision")
    dispatch._canonical(route.checkout)
    dispatch._directory(route.output)
    sqlite = route.checkout / SQLITE
    require(sqlite.is_file() and isinstance(route.sqlite, dispatch.Input) and route.sqlite.path == sqlite,
            f"missing observed SQLite link input: {sqlite}")
    diff = None if route.mutation_diff is None else route.mutation_diff.file
    if diff is not None:
        require(diff.path.is_relative_to(route.output), "mutation diff outside output root")
        _pin(diff, private=True)
    variant = "clean" if diff is None else diff.sha256
    build_inputs = _build(route, route.replay, "replay", variant)
    if diff is None:
        require(route.replay.tree == route.checkout, "clean build from another tree")
    else:
        require(route.replay.tree != route.checkout and route.replay.tree.is_relative_to(route.output),
                "mutation build is outside its private tree")
        build_inputs = (*build_inputs, diff)
    return variant, build_inputs


def _environment(scratch):
    dispatch._directory(scratch)
    home = scratch / "home"
    dispatch._directory(home, ())
    return (("HOME", str(home)), ("TMPDIR", str(scratch)), ("TMP", str(scratch)),
            ("TEMP", str(scratch)), ("LC_ALL", "C"), ("NO_COLOR", "1"))


def _text(value):
    require("\0" not in value and not any(0xd800 <= ord(char) <= 0xdfff for char in value),
            "invalid JSON string")
    return value


def _decode(data, *, wire=False):
    def pairs(items):
        result = {}
        for key, value in items:
            require(_text(key) not in result, f"duplicate JSON key: {key}")
            result[key] = value
        return result

    def integer(token):
        require(token != "-0", "negative zero in JSON")
        return int(token)

    def bad_number(token):
        raise dispatch.Rejected(f"invalid JSON number: {token}")

    try:
        text = data.decode("utf-8")
        if wire:
            require(text.startswith("{") and text.endswith("}\n"), "expected one JSON object and LF")
            # Quoted text may contain spaces, including in original paths.
            tokens = re.sub(r'"(?:[^"\\]|\\.)*"', '""', text[:-1])
            require(not any(char.isspace() for char in tokens), "noncompact JSON record")
        return json.loads(text, object_pairs_hook=pairs, parse_int=integer,
                          parse_float=bad_number, parse_constant=bad_number)
    except (UnicodeError, ValueError, RecursionError) as error:
        raise dispatch.Rejected(f"invalid Taskproof JSON: {error}") from error


def _fields(record, names, what):
    require(type(record) is dict and record.keys() == set(names), f"wrong {what} fields")


def _itf(pin, model, count):
    doc = _decode(_pin(pin, data=True, limit=inventory.MAX_BYTES))
    _fields(doc, ("#meta", "vars", "states"), "ITF envelope")
    meta = doc["#meta"]
    keys = {"format", "format-description", "description", "timestamp", "status", "source"}
    require(type(meta) is dict, "missing ITF producer metadata")
    _fields(meta, keys | ({"seed"} if "seed" in meta else set()), "ITF metadata")
    require(meta["source"] == SOURCE.format(model) and meta["format"] == "ITF"
            and meta["format-description"] == "https://apalache-mc.org/docs/adr/015adr-trace.html"
            and meta["status"] == "ok" and isinstance(meta["description"], str)
            and _text(meta["description"]).startswith("Created by Quint on ")
            and type(meta["timestamp"]) is int and 0 < meta["timestamp"] < 2**63,
            f"wrong ITF producer metadata: {pin.path}")
    if "seed" in meta:
        seed = inventory.SEED
        require(meta["seed"] in (seed, str(seed), {"#bigint": str(seed)}), f"wrong ITF seed: {pin.path}")
    variables = inventory.VARIABLES[model]
    require(doc["vars"] == list(variables), f"wrong ITF variables: {pin.path}")
    rows = doc["states"]
    require(type(rows) is list and len(rows) == count, f"wrong row count: {pin.path} expected {count}")
    ops = []
    for index, row in enumerate(rows):
        _fields(row, ("#meta", *variables), "ITF row")
        _fields(row["#meta"], ("index",), "ITF row metadata")
        actual = row["#meta"]["index"]
        require(type(actual) is int and actual == index, f"wrong ITF row index: {pin.path}")
        fields = row["input"]
        op = fields.get("op") if type(fields) is dict else None
        require(type(op) is str and re.fullmatch(r"[a-z][a-z_]*", op)
                and (op == "init") == (index == 0), f"wrong ITF op: {pin.path} row {index}")
        ops.append(op)
    return tuple(ops)


@dataclass(frozen=True)
class Product:
    stream: str
    index: int
    file: dispatch.Input
    ops: tuple[str, ...]


def _inventory(actual, expected, directory):
    actual, expected = set(actual), set(expected)
    require(actual == expected, f"unexpected inventory in {directory}: "
            f"missing {sorted(expected - actual)}, extra {sorted(actual - expected)}")


def _selection(route, model, selection):
    require(type(selection.lanes) is tuple, "mutable receipt selection")
    lanes = selection.lanes
    single = selection.name is not None
    require(len(lanes) == (1 if single else 2), "incomplete Taskproof selection")
    streams = ("random",) if single and lanes[0].recipe.label == f"{model}-random" else ("directed",)
    if not single:
        streams = ("directed", "random")
    products, uses = [], []
    for stream, lane in zip(streams, lanes, strict=True):
        recipe = producer(model, stream)
        cases = inventory.RANDOM if stream == "random" else inventory.DIRECTED[model]
        require(lane.recipe == recipe and lane.revision == route.revision,
                f"wrong {model} {stream} producer recipe or revision")
        require(lane.root.name == stream and lane.root.parent.name == model
                and lane.root.is_relative_to(route.output), f"wrong {model} {stream} lane root")
        dispatch._directory(lane.root)
        expected = tuple(name for name, _ in cases)
        _inventory((path.name for path in lane.root.iterdir()), expected, lane.root)
        require(type(lane.products) is tuple and all(isinstance(item, dispatch.Input) for item in lane.products),
                f"missing pinned {model} {stream} receipt inventory")
        _inventory((item.path for item in lane.products), (lane.root / name for name in expected), lane.root)
        require(tuple(item.path for item in lane.products) == tuple(lane.root / name for name in expected),
                f"wrong ordered {model} {stream} receipt inventory")
        entries = {name: (pin, rows) for (name, rows), pin in zip(cases, lane.products, strict=True)}
        names = (selection.name,) if single else tuple(sorted(entries))
        require(all(name in entries for name in names), f"unknown {model} {stream} product: {names}")
        for index, name in enumerate(names):
            pin, count = entries[name]
            products.append(Product("one" if single else stream, index, pin, _itf(pin, model, count)))
        dispatch._directory(lane.root)
        _inventory((path.name for path in lane.root.iterdir()), entries, lane.root)
        uses.append(dispatch.Use(recipe.label, names if single else (), None if single else lane.root))
    if single:
        argv = ("one", model, str(products[0].file.path))
    else:
        require(lanes[0].root.parent == lanes[1].root.parent, "corpus lanes from different roots")
        argv = ("traces", model, *(str(lane.root) for lane in lanes))
    return argv, tuple(products), tuple(uses)


def _lines(model, argv, products):
    if argv[0] == "one":
        path = json.dumps(argv[2], ensure_ascii=False)
        return (f"taskproof {model} one path={path} rows={len(products[0].ops)}",)
    directed = inventory.TOTALS[model]
    return tuple(f"taskproof {model} {name} expected_seed={inventory.SEED} traces={count} rows={rows}"
                 for name, (count, rows) in (("directed", directed), ("random", inventory.RANDOM_TOTALS)))


def _command(route, label, argv, env, inputs, lines, **options):
    return dispatch.Command(label, argv, route.replay.tree, env, tuple(dict.fromkeys(inputs)),
                            TIMEOUT, mode=route.mode, lines=lines,
                            select="|".join(map(re.escape, lines)), **options)


def corpus(route, model, directed, random, scratch):
    """Plan exactly one History or Authority corpus from accepted producer pins."""
    require(model in ("History", "Authority"), "corpus accepts History and Authority only; Interrupt requires a pair")
    variant, inputs = _route(route)
    require(variant == "clean", "corpus requires a clean build")
    argv, products, uses = _selection(route, model, Selection((directed, random)))
    return _command(route, f"{route.mode}-{model}-corpus", (str(route.replay.binary.path), *argv),
                    _environment(scratch), (*inputs, *(product.file for product in products)),
                    _lines(model, argv, products), products=uses)


def scalar(route, scratch):
    """Plan the separately pinned two-row History fixture."""
    variant, inputs = _route(route)
    require(variant == "clean", "scalar fixture requires a clean build")
    name, count, sha = inventory.SCALAR
    pin = dispatch.Input(route.checkout / "tests/taskproof/replay/history" / name, sha)
    product = Product("one", 0, pin, _itf(pin, "History", count))
    argv = ("one", "History", str(pin.path))
    return _command(route, f"{route.mode}-History-scalar", (str(route.replay.binary.path), *argv),
                    _environment(scratch), (*inputs, pin), _lines("History", argv, (product,)))


@contextmanager
def _cancellation():
    signals = (signal.SIGINT, signal.SIGTERM, signal.SIGHUP)
    previous = {}
    interrupted = []

    def cancel(number, _frame):
        interrupted.append(number)

    try:
        for number in signals:
            previous[number] = signal.signal(number, cancel)
        yield interrupted
    finally:
        for number, handler in previous.items():
            signal.signal(number, handler)


def _drain(pipes, deadline, interrupted):
    while pipes.get_map() and not interrupted:
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            break
        for key, _ in pipes.select(min(remaining, 0.1)):
            block = os.read(key.fd, 65536)
            if block:
                key.data.write(block)
            else:
                pipes.unregister(key.fileobj)
    return not pipes.get_map()


def _group_has_descendants(leader):
    if sys.platform == "darwin":
        # PROC_PGRP_ONLY takes a group ID and returns bytes of pid_t entries.
        libproc = ctypes.CDLL("/usr/lib/libproc.dylib", use_errno=True)
        members = (ctypes.c_int * 64)()
        ctypes.set_errno(0)
        size = libproc.proc_listpids(2, leader, members, ctypes.sizeof(members))
        if (not 0 <= size < ctypes.sizeof(members) or size % ctypes.sizeof(ctypes.c_int)
                or (size == 0 and ctypes.get_errno())):
            raise OSError("cannot enumerate Taskproof child group")
        return any(member not in (0, leader) for member in members[:size // ctypes.sizeof(ctypes.c_int)])
    if sys.platform == "linux":
        if os.readlink("/proc/self") != str(os.getpid()):
            raise OSError("Taskproof procfs is outside the runner PID namespace")
        with os.scandir("/proc") as entries:
            for entry in entries:
                if not entry.name.isdecimal() or int(entry.name) == leader:
                    continue
                try:
                    if os.getpgid(int(entry.name)) == leader:
                        return True
                except ProcessLookupError:
                    continue
        return False
    raise OSError(errno.ENOTSUP, "cannot enumerate Taskproof child group on this platform")


def _capture(command, stdout, stderr):
    # Keep the leader waitable until after the group check and last signal.
    with _cancellation() as interrupted, selectors.DefaultSelector() as pipes, ExitStack() as streams:
        if interrupted:
            return "interrupted", None, False
        try:
            child = subprocess.Popen(
                command.argv, cwd=command.cwd, env=dict(command.env), umask=0o077,
                stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT if stderr is None else subprocess.PIPE,
                process_group=0,
            )
        except OSError:
            return "launch-error", None, False
        complete = False
        finished = False
        capture_error = False
        descendants = False
        cleanup_error = None
        deadline = time.monotonic() + command.timeout
        streams.enter_context(child.stdout)
        if child.stderr is not None:
            streams.enter_context(child.stderr)
        try:
            for source, log in ((child.stdout, stdout), (child.stderr, stderr)):
                if source is not None:
                    pipes.register(source, selectors.EVENT_READ, log)
            complete = _drain(pipes, deadline, interrupted)
            while complete and not interrupted:
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    break
                if not hasattr(os, "waitid"):
                    raise OSError(errno.ENOTSUP, "Taskproof requires non-reaping waitid")
                status = os.waitid(os.P_PID, child.pid, os.WEXITED | os.WNOHANG | os.WNOWAIT)
                if status is not None and status.si_pid == child.pid:
                    finished = True
                    descendants = _group_has_descendants(child.pid)
                    break
                time.sleep(min(remaining, 0.01))
        except OSError:
            capture_error = True
        finally:
            if not finished or descendants or capture_error:
                try:
                    os.killpg(child.pid, signal.SIGKILL)
                except OSError as error:
                    if not isinstance(error, ProcessLookupError):
                        cleanup_error = "group-kill-error"
                    if not finished:
                        # Signal the unreaped direct child without Popen.poll().
                        try:
                            os.kill(child.pid, signal.SIGKILL)
                        except ProcessLookupError:
                            pass
                        except OSError:
                            cleanup_error = cleanup_error or "child-kill-error"
                # A writer outside the group can prevent EOF even after cleanup.
                if not capture_error:
                    try:
                        complete = _drain(pipes, time.monotonic() + 1, ())
                    except OSError:
                        capture_error = True
            try:
                child.wait(timeout=1)
            except (OSError, subprocess.TimeoutExpired):
                cleanup_error = cleanup_error or "reap-error"
        if cleanup_error:
            return cleanup_error, child.returncode, complete and not capture_error
        if interrupted:
            return "interrupted", child.returncode, complete and not capture_error
        if capture_error:
            return "capture-error", child.returncode, False
        if descendants:
            return "descendants", child.returncode, complete
        if not finished:
            return "timeout", child.returncode, complete
        return ("signaled" if child.returncode < 0 else "exited"), child.returncode, complete


def _outcome(result):
    def log(pin):
        return {"path": str(pin.path), "sha256": pin.sha256}

    return dispatch._json({
        "label": result.command.label, "mode": result.command.mode,
        "argv": result.command.argv, "cwd": str(result.command.cwd),
        "env": result.command.env, "expectedExit": result.command.exit, "timeout": result.command.timeout,
        "state": result.state, "exit": result.exit, "logsClosed": result.logs_closed,
        "stdout": log(result.stdout), "stderr": None if result.stderr is None else log(result.stderr),
    })


def _foreground(command, evidence, *, merged=False):
    dispatch._command(command, {"modes": check_modes.select(("none", "speed"))})
    dispatch._directory(evidence)
    dispatch._canonical(command.cwd)
    env = dict(command.env)
    scratch = _environment(Path(env["TMPDIR"]))
    join = ((JOIN_ENV, env[JOIN_ENV]),) if JOIN_ENV in env else ()
    require(command.env == (*scratch, *join), "unexpected Taskproof child environment")
    require(not evidence.is_relative_to(Path(env["TMPDIR"]))
            and all(use.root is None or not evidence.is_relative_to(use.root) for use in command.products),
            "child evidence overlaps scratch or selected products")
    require(Path(command.argv[0]) in {item.path for item in command.inputs if isinstance(item, dispatch.Input)},
            "missing pinned Taskproof executable")
    _pins(command.inputs, empty=True)
    require(all(not path.exists() and not path.is_symlink() for path in command.outputs),
            f"stale child outputs: {command.label}")
    directory = evidence / command.label
    dispatch._mkdir(directory)
    paths = (directory / "stdout.log",) if merged else (directory / "stdout.log", directory / "stderr.log")
    with ExitStack() as stack:
        logs = [stack.enter_context(dispatch._open_new(path)) for path in paths]
        state, status, complete = _capture(command, logs[0], None if merged else logs[1])
        for log in logs:
            dispatch._sync(log)
        identities = [_stat_key(os.fstat(log.fileno())) for log in logs]
    pins = []
    for path, identity in zip(paths, identities, strict=True):
        mark = dispatch._describe(path, private=True, empty=True)
        require(_stat_key(path.lstat()) == identity, f"child log replaced: {path}")
        pins.append(dispatch.Input(path, mark["sha256"]))
    result = Result(command, status, state, complete, pins[0], None if merged else pins[1])
    path = directory / "outcome.json"
    mark = dispatch._write(path, _outcome(result))
    _pins(command.inputs, empty=True)
    return Result(command, status, state, complete, result.stdout, result.stderr,
                  dispatch.Input(path, mark["sha256"]))


# These are wire shapes, not expected host values. Native replay owns their
# semantic comparison. In particular a measured false or zero is preserved.
HOST = (
    ("B", "called sampled due selector signalStopped heartbeat ownershipChecked"),
    ("S", "status heartbeatRefusal"),
)
CALL = (
    ("B", "returned callsKnown selectorStopped elapsedObserved"),
    ("N", "signalChecks signalTrue calls retries heartbeatCalls"),
    ("I", "elapsedLow elapsedHigh"),
    ("[]I", "wallReads tickReads ownerReads checkpointReads"),
)
FACT = (("U", "value"), ("B", "known"))
GUARD = (
    ("B", "active wallSound tickSound polled interrupted"),
    ("I", "createdWall createdTick wall tick anchorWall anchorTick pollWall pollTick"),
    ("U", "ordinal measurementOrdinal"),
    ("S", "failure stop"),
    (FACT, "elapsed idle"),
)
CONFIRMATION = (
    ("B", "present pinPresent pinOwnerMatches pinMissing"),
    ("U", "ordinal pinOrdinal"),
    ("I", "pinAt"),
    (FACT, "elapsed idle pinElapsed pinIdle"),
)
LEASE = (
    ("B", "present renewedKnown renewalChanged"),
    ("N", "actor ttl"),
    ("I", "expiry renewedTick"),
)
DELTA = (
    ("B", "observed unchanged pinBefore pinAfter"),
    ("U", "ordinalBefore ordinalAfter"),
    ("N", "executionsBefore executionsAfter payloadsBefore payloadsAfter warningsBefore warningsAfter"),
    ("I", "expiryBefore expiryAfter"),
)
HOST_ROW = (
    ("N", "index"),
    ("S", "op"),
    (HOST, "host"),
    (CALL, "call"),
    (GUARD, "guard"),
    (CONFIRMATION, "confirmation"),
    (LEASE, "lease"),
    (DELTA, "delta"),
)
WIDTHS = {"I": (-2**63, 2**63), "N": (0, 2**63), "U": (0, 2**64)}


def _shape(record, schema, site):
    _fields(record, (name for _, names in schema for name in names.split()), site)
    for kind, names in schema:
        for name in names.split():
            value = record[name]
            field = f"{site}.{name}"
            if type(kind) is tuple:
                _shape(value, kind, field)
            elif kind == "B":
                require(type(value) is bool, f"wrong boolean: {field}")
            elif kind == "S":
                require(type(value) is str, f"wrong string: {field}")
                _text(value)
            elif kind == "[]I":
                require(type(value) is list, f"wrong integer list: {field}")
                require(all(type(item) is int and -2**63 <= item < 2**63 for item in value),
                        f"wrong integer width: {field}")
            else:
                low, high = WIDTHS[kind]
                require(type(value) is int and low <= value < high, f"wrong integer width: {field}")


def _inactive(value):
    if type(value) is dict:
        return all(_inactive(item) for item in value.values())
    return value in (False, 0, "", [])


@dataclass(frozen=True)
class Directory:
    path: Path
    device: int
    inode: int


@contextmanager
def _directory(path, names, held=None):
    dispatch._canonical(path)
    fd = os.open(path, OPEN_FLAGS | os.O_DIRECTORY)
    try:
        info = os.fstat(fd)
        identity = Directory(path, info.st_dev, info.st_ino)
        require(held is None or held == identity, f"join directory replaced: {path}")
        require(info.st_uid == os.geteuid() and stat.S_IMODE(info.st_mode) == 0o700,
                f"join directory is not private: {path}")
        _inventory(os.listdir(fd), names, path)
        yield fd, identity
        current = path.lstat()
        require(os.path.samestat(info, current) and current.st_uid == info.st_uid
                and current.st_mode == info.st_mode, f"join directory changed: {path}")
    finally:
        os.close(fd)


def _stat_key(info):
    return (info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns, info.st_ctime_ns,
            info.st_nlink, info.st_mode, info.st_uid)


@contextmanager
def _record(fd, name, *, limit=None):
    with os.fdopen(os.open(name, OPEN_FLAGS, dir_fd=fd), "rb") as stream:
        before = os.fstat(stream.fileno())
        require(stat.S_ISREG(before.st_mode) and stat.S_IMODE(before.st_mode) == 0o600
                and before.st_uid == os.geteuid() and before.st_nlink == 1
                and 0 < before.st_size and (limit is None or before.st_size <= limit),
                f"invalid join record: {name}")
        yield stream, before.st_size
        after = os.fstat(stream.fileno())
        current = os.stat(name, dir_fd=fd, follow_symlinks=False)
        require(stream.tell() == before.st_size and _stat_key(before) == _stat_key(after) == _stat_key(current),
                f"changed or incomplete join record: {name}")


def _record_bytes(fd, name, limit):
    with _record(fd, name, limit=limit) as (stream, size):
        data = stream.read(size + 1)
        require(len(data) == size, f"changed join record length: {name}")
    return data


def _host_log(fd, products, request_sha):
    sha = hashlib.sha256()
    total = 0
    with _record(fd, "host.jsonl") as (stream, size):
        for product in products:
            data = stream.readline(size - stream.tell() + 1)
            sha.update(data)
            site = f"{product.stream}[{product.index}] {product.file.path}"
            header = _decode(data, wire=True)
            _fields(header, ("requestSha256", "stream", "index", "path", "itfSha256", "rows"), site)
            require(header["requestSha256"] == request_sha and header["stream"] == product.stream
                    and type(header["index"]) is int and header["index"] == product.index
                    and header["path"] == str(product.file.path) and header["itfSha256"] == product.file.sha256,
                    f"wrong host product identity: {site}")
            rows = header["rows"]
            require(type(rows) is list and len(rows) == len(product.ops), f"wrong host row count: {site}")
            for index, (row, op) in enumerate(zip(rows, product.ops, strict=True)):
                _shape(row, HOST_ROW, f"{site} row {index}")
                require((row["index"], row["op"]) == (index, op), f"wrong host row identity: {site} row {index}")
                if index == 0 or not row["host"]["called"]:
                    require(all(_inactive(row[field]) for field in ("host", "call", "delta")),
                            f"unexpected host observation: {site} row {index}")
                require(row["call"]["callsKnown"] or row["call"]["calls"] == 0,
                        f"unattributed host call count: {site} row {index}")
            total += len(rows)
        require(stream.read(1) == b"", "extra host product or trailing bytes")
    return sha.hexdigest(), total


def _record_identity(fd, name):
    return _stat_key(os.stat(name, dir_fd=fd, follow_symlinks=False))


def _request_unchanged(fd, request, identity):
    require(_record_bytes(fd, "request.json", len(request)) == request
            and _record_identity(fd, "request.json") == identity, "request.json changed")


def _joined(held, request, identity, products, *, consumed=False):
    request_sha = digest(request)
    names = {"request.json", "host.jsonl", "complete.json"}
    if consumed:
        names.add("consumed")
    with _directory(held.path, names, held) as (fd, _):
        _request_unchanged(fd, request, identity)
        identities = tuple(_record_identity(fd, name) for name in ("host.jsonl", "complete.json"))
        host_sha, rows = _host_log(fd, products, request_sha)
        raw = _record_bytes(fd, "complete.json", 512)
        complete = _decode(raw, wire=True)
        _fields(complete, ("requestSha256", "hostSha256", "traces", "rows"), "completion")
        require(complete["requestSha256"] == request_sha and complete["hostSha256"] == host_sha
                and type(complete["traces"]) is int and complete["traces"] == len(products)
                and type(complete["rows"]) is int and complete["rows"] == rows,
                "wrong host completion hashes or counts")
        if consumed:
            require(_record_bytes(fd, "consumed", 64) == request_sha.encode("ascii"), "wrong consumed marker")
        _inventory(os.listdir(fd), names, held.path)
        _request_unchanged(fd, request, identity)
        require(identities == tuple(_record_identity(fd, name) for name in ("host.jsonl", "complete.json")),
                "host records changed during validation")
    directory = held.path
    pins = (dispatch.Input(directory / "request.json", request_sha),
            dispatch.Input(directory / "host.jsonl", host_sha),
            dispatch.Input(directory / "complete.json", digest(raw)))
    return pins, identities


def _result(result, expected, output, *, merged=False):
    require(result.command == expected, f"wrong child receipt: {expected.label}")
    require(result.state == "exited" and result.logs_closed is True,
            f"incomplete child receipt: {expected.label} ({result.state}, {result.exit}): {result.stdout.path}")
    require(type(result.exit) is int and result.exit == expected.exit,
            f"{expected.label}: expected exit {expected.exit}, got {result.exit}")
    require((result.stderr is None) == merged, f"wrong stream capture: {expected.label}")
    paths = (result.stdout,) if merged else (result.stdout, result.stderr)
    if result.outcome is not None:
        paths = (*paths, result.outcome)
    join = dict(expected.env).get(JOIN_ENV)
    require(all(pin.path.is_relative_to(output) and (join is None or not pin.path.is_relative_to(Path(join)))
                for pin in paths) and len({pin.path for pin in paths}) == len(paths),
            f"child logs must be separate from join records: {expected.label}")
    if result.outcome is not None:
        require(_pin(result.outcome, data=True, private=True) == _outcome(result),
                f"wrong terminal record: {expected.label}")
        paths = paths[:-1]
    return tuple(_pin(pin, data=True, private=True, empty=not merged) for pin in paths)


def _clean_streams(result, command, output):
    stdout, stderr = _result(result, command, output)
    require(stdout == ("\n".join(command.lines) + "\n").encode("utf-8") and stderr == b"",
            "wrong clean replay streams")


def _evidence_root(route, path, *, join=None):
    dispatch._directory(path)
    require(path.is_relative_to(route.output) and (join is None or not path.is_relative_to(join)),
            "child evidence outside its owner output or inside join directory")


def run_corpus(route, model, directed, random, scratch, evidence):
    command = corpus(route, model, directed, random, scratch)
    _evidence_root(route, evidence)
    result = _foreground(command, evidence)
    _selection(route, model, Selection((directed, random)))
    _clean_streams(result, command, route.output)
    return result


def run_scalar(route, scratch, evidence):
    command = scalar(route, scratch)
    _evidence_root(route, evidence)
    result = _foreground(command, evidence)
    _clean_streams(result, command, route.output)
    return result


def _file_inputs(route, emitter, selection):
    variant, replay_inputs = _route(route)
    emit_inputs = _build(route, emitter, "emitter", variant)
    require(emitter.tree == route.replay.tree and emitter.binary.path != route.replay.binary.path
            and emitter.binary.sha256 != route.replay.binary.sha256 and emitter.log.path != route.replay.log.path,
            "emitter and replay require separate builds of the same tree")
    argv, products, uses = _selection(route, "Interrupt", selection)
    return variant, replay_inputs, emit_inputs, argv, products, uses


class InterruptPair:
    """A single-use pair. Any failed validation leaves its directory spent."""

    def __init__(self, route, emitter, directory, selection, emit_scratch, replay_scratch):
        variant, replay_inputs, emit_inputs, argv, products, uses = _file_inputs(route, emitter, selection)
        diagnostic = None
        if route.mutation_diff is not None:
            mutation = route.mutation_diff.name
            candidates = [item.witness for item in controls.MUTATIONS if item.name == mutation
                          and item.witness.model == "Interrupt"]
            require(len(candidates) == 1 and selection.name == candidates[0].name + ".itf.json",
                    f"unreviewed Interrupt mutant witness: {mutation}")
            diagnostic = candidates[0].diagnostic(products[0].file.path)

        self._emit_env = _environment(emit_scratch)
        self._replay_env = _environment(replay_scratch)
        require(emit_scratch != replay_scratch, "Interrupt children require separate scratch")
        dispatch._label(directory.name)
        dispatch._directory(directory.parent)
        require(directory.is_relative_to(route.output) and not directory.exists() and not directory.is_symlink()
                and all(not directory.is_relative_to(lane.root.parent) for lane in selection.lanes)
                and all(not directory.is_relative_to(scratch) and not scratch.is_relative_to(directory)
                        for scratch in (emit_scratch, replay_scratch)), "unsafe or stale Interrupt directory")
        request = {
            "version": 1, "invocation": _text(directory.name), "revision": route.revision,
            "mode": route.mode, "variant": variant, "emitterSha256": emitter.binary.sha256,
            "replaySha256": route.replay.binary.sha256, "argv": argv,
        }
        self._request = (json.dumps(request, separators=(",", ":"), ensure_ascii=False) + "\n").encode("utf-8")
        directory.mkdir(mode=0o700)
        with _directory(directory, ()) as (fd, held):
            flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW
            with os.fdopen(os.open("request.json", flags, mode=0o600, dir_fd=fd), "wb") as record:
                require(record.write(self._request) == len(self._request), "short request write")
                dispatch._sync(record)
            os.fsync(fd)
            self._request_identity = _record_identity(fd, "request.json")

        self._held = held
        self._route, self._emitter, self._selection = route, emitter, selection
        self._inputs = variant, replay_inputs, emit_inputs, argv, products, uses
        self._diagnostic = diagnostic
        self._join_var = ((JOIN_ENV, str(directory)),)
        self._emit_command = dispatch.Command(
            f"{route.mode}-{directory.name}-emit",
            (str(emitter.binary.path), f"-tests:{EMITTER}"),
            emitter.tree, (*self._emit_env, *self._join_var),
            tuple(dict.fromkeys((*emit_inputs, *replay_inputs,
                                 *(product.file for product in products),
                                 dispatch.Input(directory / "request.json", digest(self._request))))),
            TIMEOUT, outputs=(directory / "host.jsonl", directory / "complete.json"),
            mode=route.mode, tests=(EMITTER,),
        )
        self._phase = "fresh"

    def _current(self):
        require(_file_inputs(self._route, self._emitter, self._selection) == self._inputs,
                "Interrupt inputs changed")

    def interrupt_emit(self):
        require(self._phase == "fresh", "Interrupt emitter already issued or pair refused")
        self._phase = "refused"
        self._current()
        with _directory(self._held.path, ("request.json",), self._held) as (fd, _):
            _request_unchanged(fd, self._request, self._request_identity)
        self._phase = "emit"
        return self._emit_command

    def interrupt_replay(self, receipt):
        require(self._phase == "emit", "Interrupt replay requires one completed emitter")
        self._phase = "refused"
        self._current()
        (log,) = _result(receipt, self._emit_command, self._route.output, merged=True)
        require(log.endswith(b"\n"), "incomplete emitter transcript")
        try:
            native_tests.clean((EMITTER,), receipt.exit, log.decode("utf-8"))
        except (native_tests.Rejected, UnicodeError) as error:
            raise dispatch.Rejected(f"invalid emitter transcript: {receipt.stdout.path}") from error
        _, replay_inputs, emitter_inputs, argv, products, uses = self._inputs
        self._records, self._record_identities = _joined(self._held, self._request, self._request_identity, products)
        self._emit_receipt = receipt
        mutant = self._diagnostic is not None
        lines = (self._diagnostic.removesuffix("\n"),) if mutant else _lines("Interrupt", argv, products)
        route = self._route
        self._replay_command = _command(
            route, f"{route.mode}-{self._held.path.name}-replay", (str(route.replay.binary.path), *argv),
            (*self._replay_env, *self._join_var),
            (*replay_inputs, *emitter_inputs, *(product.file for product in products),
             receipt.stdout, *self._records), lines,
            products=uses, exit=int(mutant), outputs=() if mutant else (self._held.path / "consumed",),
        )
        self._phase = "replay"
        return self._replay_command

    def finish(self, receipt):
        """Validate the complete pair once and return its pinned protocol files."""
        require(self._phase == "replay", "Interrupt pair has no outstanding replay")
        self._phase = "refused"
        records = self._finished_records(receipt)
        self._phase = "finished"
        return records

    def _finished_records(self, receipt):
        self._current()
        _result(self._emit_receipt, self._emit_command, self._route.output, merged=True)
        if self._diagnostic is None:
            _clean_streams(receipt, self._replay_command, self._route.output)
        else:
            stdout, stderr = _result(receipt, self._replay_command, self._route.output)
            require(stdout == b"" and stderr == self._diagnostic.encode("utf-8"),
                    "wrong mutant replay streams or first difference")
        _, _, _, _, products, _ = self._inputs
        joined = _joined(self._held, self._request, self._request_identity, products, consumed=True)
        require(joined == (self._records, self._record_identities),
                "host records changed after emission")
        return (*self._records, dispatch.Input(self._held.path / "consumed", digest(self._request)))


@dataclass(frozen=True)
class PairRun:
    """Protocol receipts. Stage 3 credits mutation effects independently."""

    emit: Result
    replay: Result
    records: tuple[dispatch.Input, ...]


def _source_closure(build, sqlite):
    return {
        pin.path.relative_to(build.tree) if pin.path.is_relative_to(build.tree) else pin.path: pin.sha256
        for pin in build.closure if pin != sqlite
    }


def _mutation_inputs(pair, clean):
    route = pair._route
    if route.mutation_diff is None:
        require(clean is None, "unexpected clean prerequisite for a clean pair")
        return ()
    require(isinstance(clean, InterruptPair) and clean._phase == "finished"
            and clean._route.mutation_diff is None and hasattr(clean, "_foreground_run"),
            "mutant requires a finished clean foreground pair")
    require((clean._route.checkout, clean._route.revision, clean._route.mode, clean._selection.name)
            == (route.checkout, route.revision, route.mode, pair._selection.name)
            and clean._inputs[4][0].file.sha256 == pair._inputs[4][0].file.sha256,
            "clean pair does not bind the same Interrupt witness")
    require(clean._finished_records(clean._foreground_run.replay) == clean._foreground_run.records,
            "clean pair records changed")
    reviewed = route.mutation_diff
    mutation = next(item for item in controls.MUTATIONS if item.name == reviewed.name
                    and item.witness.model == "Interrupt")
    source, target = route.checkout / mutation.source, route.replay.tree / mutation.source
    original = dispatch._read(source, data=True)[1]
    before, after = mutation.before.encode(), mutation.after.encode()
    require(before != after and original.count(before) == 1, "mutation source lacks the unique reviewed replacement")
    changed = original.replace(before, after)
    diff = "".join(unified_diff(original.decode().splitlines(keepends=True),
                                changed.decode().splitlines(keepends=True),
                                fromfile=mutation.source, tofile=mutation.source)).encode()
    require(_pin(reviewed.file, data=True, private=True) == diff, "diff differs from the named reviewed replacement")
    pins = (dispatch.Input(source, digest(original)), dispatch.Input(target, digest(changed)))
    _pins(pins)
    original_pin, target_pin = pins
    for baseline, mutant in ((clean._emitter, pair._emitter), (clean._route.replay, route.replay)):
        require(target_pin in mutant.closure, f"{mutant.role} mutant closure lacks the reviewed target pin")
        require(original_pin in baseline.closure, f"{baseline.role} clean closure lacks the reviewed source pin")
        expected = _source_closure(baseline, route.sqlite)
        expected[Path(mutation.source)] = target_pin.sha256
        require(_source_closure(mutant, route.sqlite) == expected,
                f"{mutant.role} mutant closure differs outside the reviewed edit")
    return pins


def run_pair(pair, evidence, *, clean=None):
    """Run one fresh pair in the foreground and retain each terminal receipt."""
    require(pair._phase == "fresh", "Interrupt runner requires a fresh pair")
    try:
        _evidence_root(pair._route, evidence, join=pair._held.path)
        extra = _mutation_inputs(pair, clean)
        emit = _foreground(pair.interrupt_emit(), evidence, merged=True)
        if extra:
            _pins(extra)
        replay = _foreground(pair.interrupt_replay(emit), evidence)
        require(_mutation_inputs(pair, clean) == extra, "mutation inputs changed during the pair")
        run = PairRun(emit, replay, pair.finish(replay))
        pair._foreground_run = run
        return run
    except BaseException:
        pair._phase = "refused"
        raise


@dataclass(frozen=True)
class Evidence:
    """Coordinator-accepted evidence for one obligation at one revision and mode."""

    mode: str
    obligation: str
    revision: str
    accepted: bool
    files: tuple[dispatch.Input, ...]


def require_evidence(revision, entries):
    """Check coverage and freshness of independently accepted receipt pins."""
    require(re.fullmatch(r"[0-9a-f]{40}", revision), "missing full checked revision")
    required = {(mode, name) for mode in check_modes.select(("none", "speed")) for name in OBLIGATIONS}
    seen = set()
    for entry in entries:
        key = entry.mode, entry.obligation
        require(key in required, f"unexpected Taskproof evidence: {key}")
        require(key not in seen, f"repeated Taskproof evidence: {key}")
        require(entry.revision == revision and entry.accepted is True, f"stale or uncredited Taskproof evidence: {key}")
        _pins(entry.files)
        seen.add(key)
    require(seen == required, f"missing accepted Taskproof evidence: {sorted(required - seen)}")


def main(argv=None):
    parser = argparse.ArgumentParser(description="Check Taskproof evidence coverage")
    parser.add_argument("--revision", required=True)
    args = parser.parse_args(argv)
    try:
        # The source-only CLI has no accepted receipt loader. Only the
        # coordinator-facing Python API can supply reviewed evidence.
        require_evidence(args.revision, ())
    except dispatch.Rejected as error:
        print(f"taskproof: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
