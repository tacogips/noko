"""Pair reviewed formal products with current, foreground native invocations.

A suite supplies an independent Producer/Command plan. Plan paths are absolute
except formal argv, which is relative to the checkout as in formal.py. Product
paths are predictable via product_dir(). Call produce(), invoke(), and mutate()
by plan identity, then finish(). Keep the returned completion descriptor in
the owner's join record and call revalidate() before accepting it. This module
does not own the formal store, owner locks, or publication of join references.
"""
from contextlib import suppress
from dataclasses import dataclass
import hashlib
import importlib
import json
import math
import os
from pathlib import Path
import re
import shutil
import signal
import stat
import subprocess
import sys
import tempfile

import native_tests


ROOT = Path(__file__).resolve().parents[1]
HELPER = Path(__file__).resolve()
sys.path.insert(0, str(ROOT / "scripts"))
import check_modes


class Rejected(ValueError):
    pass


def _require(condition, message):
    if not condition:
        raise Rejected(message)


def _digest(data):
    return hashlib.sha256(data).hexdigest()


def _json(value):
    return (json.dumps(value, sort_keys=True, allow_nan=False) + "\n").encode()


def _pairs(pairs):
    result = {}
    for key, value in pairs:
        _require(key not in result, f"duplicate JSON key: {key}")
        result[key] = value
    return result


def _bad_number(value):
    raise Rejected(f"invalid JSON number: {value}")


def _float(value):
    number = float(value)
    _require(math.isfinite(number), f"invalid JSON number: {value}")
    return number


def _decode(data):
    return json.loads(data, object_pairs_hook=_pairs, parse_constant=_bad_number, parse_float=_float)


def _canonical(path):
    _require(path.is_absolute() and path == path.resolve(strict=True),
             f"expected canonical absolute path: {path}")


def _directory(path, names=None):
    _canonical(path)
    info = path.lstat()
    _require(stat.S_ISDIR(info.st_mode) and stat.S_IMODE(info.st_mode) == 0o700
             and info.st_uid == os.geteuid(), f"expected private directory: {path}")
    if names is not None:
        _require({item.name for item in path.iterdir()} == set(names), f"unexpected inventory: {path}")


def _mkdir(path):
    path.mkdir(mode=0o700)
    _directory(path)


def _read(path, *, data=False, limit=None, private=False, empty=False, linked=False):
    _canonical(path)
    with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb") as stream:
        info = os.fstat(stream.fileno())
        _require(stat.S_ISREG(info.st_mode) and (linked or info.st_nlink == 1) and (empty or info.st_size > 0)
                 and (limit is None or info.st_size <= limit), f"invalid evidence file: {path}")
        if private:
            _require(info.st_uid == os.geteuid() and stat.S_IMODE(info.st_mode) == 0o600,
                     f"expected private evidence file: {path}")
        if data:
            content = stream.read(info.st_size + 1)
            _require(len(content) == info.st_size, f"short or growing evidence file: {path}")
            sha = _digest(content)
        else:
            content = None
            sha = hashlib.file_digest(stream, "sha256").hexdigest()
        after = os.fstat(stream.fileno())
        current = path.lstat()
        _require(os.path.samestat(info, current) and after.st_nlink == current.st_nlink == info.st_nlink
                 and (info.st_size, info.st_mtime_ns, info.st_ctime_ns)
                 == (after.st_size, after.st_mtime_ns, after.st_ctime_ns)
                 == (current.st_size, current.st_mtime_ns, current.st_ctime_ns),
                 f"evidence changed during read: {path}")
    _canonical(path)
    return {"path": str(path), "length": info.st_size, "sha256": sha}, content


def _describe(path, **options):
    return _read(path, **options)[0]


def _open_new(path):
    return os.fdopen(os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "wb")


def _sync(stream):
    stream.flush()
    os.fsync(stream.fileno())


def _write(path, data):
    with _open_new(path) as stream:
        stream.write(data)
        _sync(stream)
    fd = os.open(path.parent, os.O_RDONLY | os.O_DIRECTORY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)
    return _describe(path, private=True, empty=True)


def _replace_private(path, data):
    _directory(path.parent)
    fd, name = tempfile.mkstemp(dir=path.parent)
    pending = Path(name)
    try:
        with os.fdopen(fd, "wb") as stream:
            stream.write(data)
            _sync(stream)
        pending.replace(path)
    finally:
        pending.unlink(missing_ok=True)


def _intact(entry, *, private=False, data=False):
    try:
        actual, content = _read(Path(entry["path"]), private=private, data=data,
                                limit=entry["length"], empty=True)
    except (OSError, Rejected) as error:
        raise Rejected(f"evidence changed: {entry['path']}") from error
    _require(_json(entry) == _json(actual), f"evidence changed: {entry['path']}")
    return content


def _origin():
    directory = str(ROOT / "scripts/migration")
    if directory not in sys.path:
        sys.path.insert(0, directory)
    adapter = importlib.import_module("formal_origin")
    _require(Path(adapter.__file__).resolve() == Path(directory) / "formal_origin.py",
             "formal origin adapter is outside this checkout")
    return adapter


def _label(label):
    _require(type(label) is str and re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_.-]*", label),
             f"invalid plan identity: {label!r}")


def _unique(items, what):
    _require(len(set(items)) == len(items), f"duplicate {what}")


def _policy():
    release = os.environ.get("ODIN_CHECK_RELEASE", "")
    fresh = os.environ.get("RAVEN_VERIFY_FRESH", "")
    _require(release in ("", "1") and fresh in ("", "0", "1"), "invalid check mode or freshness")
    hosted = any(os.environ.get(key, "").lower() in {"1", "true"} for key in ("CI", "GITHUB_ACTIONS"))
    modes = list(check_modes.select(("none", "speed")))
    return {"modes": modes, "fresh": check_modes.release() or fresh == "1" or hosted}


def _flags(argv, flag):
    values = []
    for index, arg in enumerate(argv):
        if arg == flag:
            _require(index + 1 < len(argv) and not argv[index + 1].startswith("--"), f"missing {flag}")
            values.append(argv[index + 1])
        elif arg.startswith(flag + "="):
            values.append(arg[len(flag) + 1:])
    return values


@dataclass(frozen=True)
class TraceSet:
    """Ordered (run name or None, exact row count or inclusive row range) cases.

    The reviewed argv contains a separate --out-itf at its literal position,
    with the value {output}/BASENAME. Named cases use declaration order and
    seeded cases use sequence order, regardless of file enumeration order.
    """
    variables: tuple[str, ...]
    cases: tuple[tuple[str | None, int | tuple[int, int]], ...]
    seed: int
    max_bytes: int


@dataclass(frozen=True)
class Producer:
    label: str
    argv: tuple[str, ...]
    traces: TraceSet | None = None
    reason: str | None = None
    destination: str | None = None  # Relative to the private products root.


@dataclass(frozen=True)
class Input:
    """An independently pinned file, e.g. a historical fixture or probe."""
    path: Path
    sha256: str


@dataclass(frozen=True)
class Use:
    producer: str
    names: tuple[str, ...] = ()  # Empty means the complete ordered lane.
    root: Path | None = None  # Reviewed driver operand for a whole lane or tree.


@dataclass(frozen=True)
class Command:
    label: str
    argv: tuple[str, ...]
    cwd: Path
    env: tuple[tuple[str, str], ...]
    inputs: tuple[Path | Input, ...]
    timeout: int
    products: tuple[Use, ...] = ()
    outputs: tuple[Path, ...] = ()
    mode: str = "none"
    exit: int = 0
    tests: tuple[str, ...] = ()
    unfiltered: bool = False
    # Full-line regexp selects the independent ordered expected log rows.
    select: str = ""
    lines: tuple[str, ...] = ()


@dataclass(frozen=True)
class Mutation:
    label: str
    baseline: tuple[str, ...]
    mutant: tuple[str, ...]
    restored: tuple[str, ...]
    # For env-only mutations the selector is set only on the mutant child.
    source: Path | None = None
    before: bytes = b""
    after: bytes = b""
    env_key: str | None = None


def _trace_plan(producer):
    spec = producer.traces
    argv = producer.argv
    _require(type(argv) is tuple and argv and all(type(arg) is str and arg for arg in argv),
             f"invalid formal argv: {producer.label}")
    _require(not any(_flags(argv, flag) for flag in ("--reason", "--out"))
             and not set(argv) & {"--always-run", "--reuse-only", "group"},
             f"unmanaged formal invocation: {producer.label}")
    destinations = _flags(argv, "--out-itf")
    if spec is None:
        _require(not destinations, f"unaccounted products: {producer.label}")
        return None, None, ()
    _require(len(destinations) == 1 and argv.count("--out-itf") == 1
             and destinations[0].startswith("{output}/"), f"missing managed destination: {producer.label}")
    template = destinations[0].removeprefix("{output}/")
    _require(Path(template).name == template and template.endswith(".itf.json"), "invalid ITF template")
    quint = argv.index("quint")
    kind, source = argv[quint + 1:quint + 3]
    _require(kind in {"test", "run"} and source.endswith(".qnt") and _flags(argv, "--backend") == ["rust"]
             and type(spec.seed) is int and spec.seed >= 0 and _flags(argv, "--seed") == [str(spec.seed)]
             and type(spec.max_bytes) is int and spec.max_bytes > 0 and spec.cases,
             f"invalid ITF producer recipe: {producer.label}")
    _require(type(spec.variables) is tuple and type(spec.cases) is tuple
             and spec.variables and all(type(name) is str and name and name != "#meta" for name in spec.variables),
             f"invalid ITF variables: {producer.label}")
    _unique(spec.variables, "ITF variables")
    named = kind == "test"
    _require(template.count("{test}") == int(named) and template.count("{seq}") <= 1
             and (named or "{seq}" in template), f"invalid ITF naming recipe: {template}")
    if named:
        matches = _flags(argv, "--match")
        _require(len(matches) == 1, "named trace selection is missing")
    else:
        _require(_flags(argv, "--n-traces") == [str(len(spec.cases))], "seeded trace count differs from plan")
        steps, = _flags(argv, "--max-steps")
        samples, = _flags(argv, "--max-samples")
        _require(steps.isdecimal() and samples.isdecimal() and int(steps) > 0
                 and int(samples) >= len(spec.cases), "invalid seeded sample or depth bound")
    cases = []
    for index, case in enumerate(spec.cases):
        _require(type(case) is tuple and len(case) == 2, "mutable ITF case")
        name, rows = case
        if named:
            _require(type(name) is str and re.fullmatch(r"[A-Za-z_][A-Za-z_0-9]*", name)
                     and re.search(matches[0], name), f"invalid named run: {name}")
        else:
            _require(name is None, "seeded case has a named selector")
        filename = template.replace("{test}", name or "").replace("{seq}", str(index))
        _require(re.fullmatch(r"[A-Za-z0-9_.-]+\.itf\.json", filename), f"invalid ITF filename: {filename}")
        _require(type(rows) is int or type(rows) is tuple and len(rows) == 2, "invalid ITF row plan")
        low, high = (rows, rows) if type(rows) is int else rows
        _require(type(low) is int and type(high) is int and 1 <= low <= high
                 and (named or high <= int(steps) + 1), f"invalid ITF row bounds: {filename}")
        cases.append((filename, name, low, high))
    _unique([case[0] for case in cases], "product filenames")
    if named:
        _unique([case[1] for case in cases], "named traces")
    return template, source, tuple(cases)


def _trace(data, source, run, variables, low, high):
    doc = _decode(data)
    _require(type(doc) is dict and doc.keys() == {"#meta", "vars", "states"}, "invalid ITF envelope")
    meta, names, rows = doc["#meta"], doc["vars"], doc["states"]
    sources = (source,) if run is None else (source, f"{source}::{run}", f"{source} {run}")
    _require(type(meta) is dict and meta.get("format") == "ITF" and meta.get("status") == "ok"
             and meta.get("source") in sources, "invalid ITF source or status")
    _require(type(names) is list and all(type(name) is str for name in names)
             and len(names) == len(variables) and set(names) == set(variables), "invalid ITF variables")
    _require(type(rows) is list and low <= len(rows) <= high, "invalid ITF row count")
    keys = {"#meta", *variables}
    for index, row in enumerate(rows):
        _require(type(row) is dict and row.keys() == keys, f"invalid ITF row {index}")
        info = row["#meta"]
        _require(type(info) is dict and info.keys() == {"index"} and type(info["index"]) is int
                 and info["index"] == index, f"invalid ITF row index {index}")
    return len(rows)


def _command(command, policy):
    _label(command.label)
    _require(type(command.argv) is tuple and command.argv and all(type(arg) is str for arg in command.argv)
             and command.argv[0] and type(command.timeout) is int and command.timeout > 0
             and type(command.exit) is int, f"invalid command: {command.label}")
    _require(command.mode in policy["modes"]
             and all(flag == f"-o:{command.mode}" for flag in command.argv if flag.startswith("-o:")),
             f"invalid Odin check mode: {command.label}")
    _require(all(type(field) is tuple for field in (command.env, command.inputs, command.outputs,
                                                   command.products, command.tests, command.lines))
             and all(type(pair) is tuple and len(pair) == 2 and all(type(item) is str for item in pair)
                     for pair in command.env), f"mutable command plan: {command.label}")
    _unique([key for key, _ in command.env], "environment variables")
    _unique([_operand(item) for item in command.inputs], "command inputs")
    _unique(command.outputs, "command outputs")
    _require(not {_operand(item) for item in command.inputs} & set(command.outputs), f"command overwrites its inputs: {command.label}")
    _require(bool(command.lines) == bool(command.select)
             and (not command.outputs or command.exit == 0)
             and (command.exit == 0 or command.lines)
             and (command.outputs or command.tests or command.lines),
             f"command has no complete verdict: {command.label}")
    selection = [arg.removeprefix("-tests:") for arg in command.argv if arg.startswith("-tests:")]
    _require(not selection or not command.unfiltered and selection == [",".join(command.tests)],
             f"unexpected native test selection: {command.label}")
    if command.tests:
        native_tests.selection(command.tests)
        _require(command.exit == 0 or (command.exit == 1 and len(command.tests) == 1 and not command.unfiltered),
                 f"invalid expected native test result: {command.label}")
    _require(not command.unfiltered or command.tests, f"unfiltered roster is missing: {command.label}")


def _check_output(command, exit_code, output):
    _require(type(exit_code) is int and exit_code == command.exit, f"unexpected status: {command.label}")
    if command.tests:
        if command.exit:
            native_tests.failed_only(command.tests[0], exit_code, output)
        else:
            if command.unfiltered:
                native_tests.complete(exit_code, output)
            native_tests.clean(command.tests, exit_code, output)
    if command.select:
        rows = tuple(line for line in output.splitlines() if re.fullmatch(command.select, line))
        _require(rows == command.lines, f"wrong or incomplete log rows: {command.label}")


def _foreground(command, directory):
    path = directory / "child.log"
    status = None
    state = "interrupted"
    with _open_new(path) as output:
        try:
            child = subprocess.Popen(command.argv, cwd=command.cwd, env=dict(command.env),
                                     stdin=subprocess.DEVNULL, stdout=output, stderr=subprocess.STDOUT,
                                     process_group=0)
            try:
                status = child.wait(timeout=command.timeout)
                state = "exited"
            except subprocess.TimeoutExpired:
                state = "timeout"
            finally:
                if state != "exited":
                    with suppress(ProcessLookupError):
                        os.killpg(child.pid, signal.SIGKILL)
                    status = child.wait()
        except OSError as error:
            output.write(f"\n{error}\n".encode())
        finally:
            _sync(output)
            record = {"state": state, "exit": status, "log": _describe(path, private=True, empty=True)}
            _write(directory / "outcome.json", _json(record))
    _require(state == "exited" and type(status) is int, f"uncompleted child ({state}, {status}): {path}")
    return record


def _operand(item):
    return item.path if isinstance(item, Input) else item


def _resolved(item):
    path = _operand(item)
    _require(path.is_absolute() and ".." not in path.parts, f"expected absolute input: {path}")
    real = path.resolve(strict=True)
    pinned = isinstance(item, Input)
    if pinned:
        _canonical(path)
    entry = _describe(real, linked=not pinned)
    if pinned:
        _require(entry["sha256"] == item.sha256, f"pinned input changed: {path}")
    return {"operand": str(path), "file": entry, "pinned": pinned}


def snapshot(source: Input, directory: Path, *, max_bytes: int):
    """Copy an independently pinned archive into an empty private directory."""
    _directory(directory, ())
    _require(type(max_bytes) is int and max_bytes > 0, "expected a positive archive byte limit")
    entry, content = _read(source.path, data=True, limit=max_bytes)
    _require(entry["sha256"] == source.sha256, f"pinned input changed: {source.path}")
    replica = _write(directory / source.path.name, content)
    _intact(entry)
    return replica


def _check_input(entry):
    path = Path(entry["operand"])
    item = Input(path, entry["file"]["sha256"]) if entry["pinned"] else path
    _require(_resolved(item) == entry, f"input changed: {path}")


def _formal_files(receipt, checkout):
    entries = []
    for operand, expected in receipt["inputs"]["files"].items():
        item = _resolved(checkout / operand)
        _require(checkout / expected["resolved"] == Path(item["file"]["path"])
                 and item["file"]["sha256"] == expected["sha256"], f"stale formal input: {operand}")
        entries.append(item)
    _require(entries, "missing formal source closure")
    return entries


def _product_check(record, names=None):
    files = [item["file"] for item in record["products"]]
    if files:
        parent = Path(files[0]["path"]).parent
        _directory(parent, [Path(item["path"]).name for item in files])
    for entry in files:
        if names is None or Path(entry["path"]).name in names:
            _intact(entry, private=True)


def _record_check(record, mutable=()):
    for entry in record["inputs"]:
        if Path(entry["operand"]) not in mutable:
            _check_input(entry)
    if "origin" in record:
        _origin().revalidate(record["origin"])
        _product_check(record)
    else:
        _require(record["state"] == "exited" and type(record["exit"]) is int
                 and record["exit"] == record["expectedExit"], "invalid child outcome")
        raw = _intact(record["outcome"], private=True, data=True)
        _require(_decode(raw) == {key: record[key] for key in ("state", "exit", "log")},
                 "native outcome differs from its completion record")
        request = _decode(_intact(record["request"], private=True, data=True))
        outcome_fields = {"request", "outcome", "state", "exit", "log", "outputs"}
        _require(_json(request) == _json({key: val for key, val in record.items() if key not in outcome_fields}),
                 "native invocation differs from its completion record")
        _intact(record["log"], private=True)
        for entry in record["outputs"]:
            _intact(entry)


def _manifest_check(body, product_root):
    for entry in body["inputs"]:
        _check_input(entry)
    for phase in ("producers", "commands", "mutations"):
        planned = body["plan"][phase]
        _require([entry["label"] for entry in body[phase]] == planned, f"incomplete {phase}")
        _unique(planned, phase)
    commands = {command["label"]: command for command in body["commands"]}
    products = {entry["file"]["path"]: entry["file"]
                for producer in body["producers"] for entry in producer["products"]}
    directories = {}
    for product in map(Path, products):
        _require(product.is_relative_to(product_root), f"product outside private tree: {product}")
        while product != product_root:
            directories.setdefault(product.parent, set()).add(product.name)
            product = product.parent
    for parent, children in directories.items():
        _directory(parent, children)
    mutable = {}
    for mutation in body["mutations"]:
        source = mutation["source"]
        if source is None:
            continue
        _intact(source, private=True)
        path = Path(source["path"])
        for phase, expected in (("baseline", source), ("mutant", mutation["changed"]), ("restored", source)):
            observed = [item["file"] for label in mutation[phase] for item in commands[label]["inputs"]
                        if item["operand"] == str(path)]
            _require(observed and all(item == expected for item in observed),
                     f"wrong mutation input in {phase}: {mutation['label']}")
            for label in mutation[phase]:
                mutable.setdefault(label, set()).add(path)
    for producer in body["producers"]:
        _record_check(producer)
    for command in body["commands"]:
        _require(all(products.get(entry["path"]) == entry for entry in command["products"]),
                 f"unaccounted consumer products: {command['label']}")
        _record_check(command, mutable.get(command["label"], ()))


def revalidate(descriptor, *, checkout, owner, revision):
    """Validate an externally pinned completion descriptor and all its links."""
    body = _decode(_intact(descriptor, private=True, data=True))
    _require(body["schema"] == 1 and (body["checkout"], body["owner"], body["revision"], body["policy"])
             == (str(checkout), owner, revision, _policy()), "stale owner completion")
    _manifest_check(body, Path(descriptor["path"]).parent / "products")
    return body


class Dispatch:
    """A fresh private evidence directory and a closed owner plan.

    The caller supplies a clean candidate revision, a unique absolute evidence
    path under a retained root, and independently reviewed command/input rosters.
    Shared inputs include the suite driver, inventory and closure; command
    inputs include any built dependencies and private fixtures. No native
    invocation inherits the ambient environment.
    """

    def __init__(self, directory, *, checkout, owner, revision, inputs, producers, commands, mutations=()):
        _canonical(checkout)
        _canonical(directory.parent)
        _require(type(owner) is str and owner, "missing owner identity")
        _require(type(revision) is str and revision and inputs and producers and commands,
                 "empty direct owner plan")
        self.directory, self.checkout, self.owner, self.revision = directory, checkout, owner, revision
        self._policy = _policy()
        self._producers = self._index(producers, "producer")
        self._commands = self._index(commands, "command")
        self._mutations = self._index(mutations, "mutation")
        self._lanes = {entry.label: _trace_plan(entry) for entry in producers}
        _unique([entry.argv for entry in producers], "formal producer identity")
        roots = [self.product_dir(entry.label) for entry in producers if entry.traces]
        _unique(roots, "product destinations")
        _require(all(not left.is_relative_to(right) for left in roots for right in roots if left != right),
                 "overlapping product destinations")
        sources = (*inputs, HELPER, Path(native_tests.__file__), Path(check_modes.__file__))
        self._inputs = [_resolved(path) for path in dict.fromkeys(sources)]
        self._mutation_commands = {}
        self._mutant_outputs = set()
        for mutation in mutations:
            self._plan_mutation(mutation)
        self._plan_products(producers, commands, mutations)
        self._active = None
        self._done = {"producers": {}, "commands": {}, "mutations": {}}
        self._closed = False
        _mkdir(directory)
        for child in ("restore", "products", "native"):
            _mkdir(directory / child)

    @staticmethod
    def _index(entries, what):
        for entry in entries:
            _label(entry.label)
        _unique([entry.label for entry in entries], what)
        return {entry.label: entry for entry in entries}

    def _names(self, use):
        _require(type(use.names) is tuple, "mutable product selection")
        expected = tuple(case[0] for case in self._lanes[use.producer][2])
        names = use.names or expected
        _unique(names, "command products")
        _require(names and set(names) <= set(expected), f"unknown product: {use}")
        return names

    def _plan_products(self, producers, commands, mutations):
        coverage = {entry.label: set() for entry in producers if entry.traces}
        kinds = {case[1] is None for label in coverage for case in self._lanes[label][2]}
        _require(kinds == {False, True}, "owner plan requires named and seeded products")
        mutant_commands = {label for mutation in mutations for label in mutation.mutant}
        for command in commands:
            _command(command, self._policy)
            labels = [use.producer for use in command.products]
            _unique(labels, "command product lanes")
            operands = set(command.argv) | set(dict(command.env).values())
            operands.update(arg.split("=", 1)[1] for arg in command.argv if "=" in arg)
            if command.label not in mutant_commands:
                paths = {_operand(item) for item in command.inputs} | set(map(Path, operands))
                _require(not paths & self._mutant_outputs, f"clean command uses mutant output: {command.label}")
            expected_operands = set()
            for use in command.products:
                names = self._names(use)
                lane = self.product_dir(use.producer)
                if use.root is None:
                    expected_operands.update(str(lane / name) for name in names)
                else:
                    _require(not use.names and lane.is_relative_to(use.root)
                             and use.root.is_relative_to(self.directory / "products"),
                             f"invalid whole-lane operand: {command.label}")
                    expected_operands.add(str(use.root))
                    siblings = {label for label in coverage if self.product_dir(label).is_relative_to(use.root)}
                    _require(siblings <= {item.producer for item in command.products if item.root == use.root},
                             f"command lacks whole-tree product accounting: {command.label}")
                if command.exit == 0 and (command.tests or command.lines):
                    coverage[use.producer].update(names)
            product_operands = {item for item in operands if Path(item).is_relative_to(self.directory / "products")}
            _require(expected_operands == product_operands, f"wrong product operands: {command.label}")
        for label, seen in coverage.items():
            _require(seen == set(self._names(Use(label))), f"missing planned consumers: {label}")

    def _consumer_products(self, command):
        selected = []
        directories = {}
        for use in command.products:
            producer = self._done["producers"].get(use.producer)
            _require(producer is not None, f"producer has not completed: {use.producer}")
            names = self._names(use)
            for entry in producer["inputs"]:
                _check_input(entry)
            _product_check(producer, names)
            entries = {item["name"]: item["file"] for item in producer["products"]}
            selected.extend(entries[name] for name in names)
            if use.root is not None:
                lane = self.product_dir(use.producer)
                while lane != use.root:
                    directories.setdefault(lane.parent, set()).add(lane.name)
                    lane = lane.parent
        for path, children in directories.items():
            _directory(path, children)
        return selected

    def _plan_mutation(self, mutation):
        phases = (mutation.baseline, mutation.mutant, mutation.restored)
        _require(all(type(phase) is tuple and phase for phase in phases), f"incomplete mutation phases: {mutation.label}")
        for phase in phases:
            for label in phase:
                _require(label in self._commands and label not in self._mutation_commands,
                         f"unknown or reused mutation command: {label}")
                self._mutation_commands[label] = mutation.label
        clean, negative, restored = (self._commands[phase[-1]] for phase in phases)
        _require(clean.exit == restored.exit == 0 and negative.exit != 0
                 and clean.products == negative.products == restored.products
                 and clean.mode == negative.mode == restored.mode and clean.tests == restored.tests,
                 f"unpaired mutation verdicts: {mutation.label}")
        if mutation.source is None:
            key = mutation.env_key
            _require(not mutation.before and not mutation.after and key
                     and key not in dict(clean.env) and key not in dict(restored.env) and dict(negative.env).get(key),
                     f"missing or leaked mutant selector: {mutation.label}")
        else:
            _canonical(mutation.source)
            _require(not mutation.source.is_relative_to(self.checkout) and mutation.env_key is None and mutation.before
                     and mutation.before != mutation.after
                     and all(any(mutation.source in tuple(map(_operand, self._commands[label].inputs))
                                 for label in phase) for phase in phases), f"invalid private mutation target: {mutation.label}")
        _require(not negative.tests or set(negative.tests) <= set(clean.tests),
                 f"mutant failure does not belong to the baseline selection: {mutation.label}")
        self._mutant_outputs.update(path for label in mutation.mutant for path in self._commands[label].outputs)

    def _current(self):
        _require(not self._closed and self._policy == _policy(), "closed dispatch or changed policy")
        for entry in self._inputs:
            _check_input(entry)

    def product_dir(self, label):
        """The canonical consumer directory for one planned producer."""
        _require(self._producers[label].traces is not None, f"producer has no corpus: {label}")
        relative = Path(self._producers[label].destination or label)
        _require(not relative.is_absolute() and relative.parts and ".." not in relative.parts,
                 f"invalid product destination: {relative}")
        for item in relative.parts:
            _label(item)
        return self.directory / "products" / relative

    def produce(self, label):
        """Restore exactly one formal identity and snapshot its closed corpus."""
        self._current()
        producer = self._producers[label]
        template, source, cases = self._lanes[label]
        work = self.directory / "restore" / label
        _mkdir(work)
        adapter = _origin()
        adapter_input = _resolved(Path(adapter.__file__).absolute())
        argv = list(producer.argv)
        expected = argv[:]
        if template is not None:
            at = argv.index("--out-itf") + 1
            argv[at] = str(work / template)
            expected[at] = "{traces}/" + template
        receipt = adapter.run(argv, outputs=work if template is not None else None, reason=producer.reason)
        # Detach the durable receipt from any mutable object held by the adapter.
        receipt = _decode(_json(receipt))
        adapter.revalidate(receipt)
        inputs = [adapter_input, *_formal_files(receipt, self.checkout)]
        _require(all(receipt["inputs"] != prior["origin"]["inputs"]
                     for prior in self._done["producers"].values()), f"duplicate formal origin identity: {label}")
        # Raw product commands retain the Quint launcher and exact flag spellings
        # in formal.py's fingerprint, with just the destination normalized.
        if template is not None:
            expected = expected[expected.index("quint"):]
            _require(receipt["inputs"]["argv"] == expected, f"wrong formal receipt recipe: {label}")
        seen = {}
        for entry in receipt["products"]:
            name = Path(entry["path"]).name
            _require(name not in seen, f"duplicate origin product: {name}")
            seen[name] = entry
        _require(set(seen) == {case[0] for case in cases}, f"wrong origin products: {label}")
        _directory(work, seen)
        products = []
        if template is not None:
            target = self.product_dir(label)
            for parent in reversed(target.parents):
                if parent.is_relative_to(self.directory / "products"):
                    if parent.exists():
                        _directory(parent)
                    else:
                        _mkdir(parent)
            _mkdir(target)
            for filename, run, low, high in cases:
                restored, data = _read(work / filename, data=True, limit=producer.traces.max_bytes)
                _require(restored == {**seen[filename], "path": str(work / filename)},
                         f"restored bytes do not match origin: {filename}")
                rows = _trace(data, source, run, producer.traces.variables, low, high)
                entry = _write(target / filename, data)
                products.append({"name": filename, "run": run, "rows": rows, "file": entry})
            _directory(work, seen)
            for filename, entry in seen.items():
                _intact({**entry, "path": str(work / filename)})
        record = {"label": label, "argv": argv, "origin": receipt, "inputs": inputs, "products": products,
                  "tracePlan": None if not cases else {
                      "source": source, "variables": producer.traces.variables, "cases": cases,
                      "seed": producer.traces.seed, "maxBytes": producer.traces.max_bytes}}
        _record_check(record)
        self._current()
        self._done["producers"][label] = record

    def invoke(self, label):
        """Run the exact planned child once, checking the same inputs on exit."""
        self._current()
        command = self._commands[label]
        _require(self._mutation_commands.get(label) == self._active, f"wrong mutation phase for {label}")
        _canonical(command.cwd)
        work = self.directory / "native" / label
        _mkdir(work)
        env = dict(command.env)
        binary = command.argv[0]
        search_path = os.pathsep.join(str(command.cwd / path) for path in env.get("PATH", os.defpath).split(os.pathsep))
        executable = shutil.which(str(command.cwd / binary) if "/" in binary else binary, path=search_path)
        _require(executable is not None, f"missing executable: {binary}")
        inputs = [_resolved(Path(executable)), *map(_resolved, command.inputs)]
        products = self._consumer_products(command)
        for path in command.outputs:
            _canonical(path.parent)
            _require(not os.path.lexists(path), f"output already exists: {path}")
        invocation = {"label": label, "argv": command.argv, "cwd": str(command.cwd),
                      "environment": {key: _digest(value.encode()) for key, value in command.env},
                      "mode": command.mode, "inputs": inputs, "products": products,
                      "expectedExit": command.exit, "timeout": command.timeout,
                      "tests": command.tests, "unfiltered": command.unfiltered,
                      "select": command.select, "lines": command.lines}
        request = _write(work / "invocation.json", _json(invocation))
        result = _foreground(command, work)
        outcome = _describe(work / "outcome.json", private=True)
        log = _intact(result["log"], private=True, data=True)
        try:
            if command.tests:
                _require(log.endswith(b"\n"), "incomplete native test transcript")
            _check_output(command, result["exit"], log.decode(errors="replace"))
        except (Rejected, native_tests.Rejected) as error:
            raise Rejected(f"{error}\ncomplete child log: {result['log']['path']}") from error
        outputs = [_describe(path) for path in command.outputs]
        for entry in inputs:
            _check_input(entry)
        _require(self._consumer_products(command) == products, f"consumer products changed: {label}")
        self._current()
        self._done["commands"][label] = {**invocation, **result, "request": request,
                                        "outputs": outputs, "outcome": outcome}

    def mutate(self, label):
        """Run baseline, isolated mutant, then restored baseline with fresh children."""
        self._current()
        mutation = self._mutations[label]
        _require(self._active is None and label not in self._done["mutations"], f"mutation already active: {label}")
        self._active = label
        source = mutation.source
        original = changed = clean = None
        try:
            if source is not None:
                _directory(source.parent)
                clean, original = _read(source, private=True, data=True)
                _require(original.count(mutation.before) == 1, f"mutation anchor is not unique: {source}")
            for command in mutation.baseline:
                self.invoke(command)
            if source is not None:
                _intact(clean, private=True)
                _replace_private(source, original.replace(mutation.before, mutation.after, 1))
                changed = _describe(source, private=True)
            for command in mutation.mutant:
                self.invoke(command)
            if source is not None:
                _intact(changed, private=True)
                _replace_private(source, original)
            for command in mutation.restored:
                self.invoke(command)
            if source is not None:
                _intact(clean, private=True)
            self._done["mutations"][label] = {"label": label, "baseline": mutation.baseline,
                                              "mutant": mutation.mutant, "restored": mutation.restored,
                                              "source": clean, "changed": changed, "envKey": mutation.env_key}
        finally:
            self._active = None
            if source is not None and clean is not None:
                try:
                    _intact(clean, private=True)
                except Rejected:
                    _replace_private(source, original)
                    _intact(clean, private=True)

    def finish(self):
        """Close the plan with one exclusive completion manifest outside the corpora."""
        self._current()
        plan = {}
        body = {"schema": 1, "checkout": str(self.checkout), "owner": self.owner,
                "revision": self.revision, "policy": self._policy, "inputs": self._inputs}
        for phase, planned in (("producers", self._producers), ("commands", self._commands),
                               ("mutations", self._mutations)):
            completed = self._done[phase]
            _require(planned.keys() == completed.keys(), f"incomplete {phase}: {planned.keys() - completed.keys()}")
            plan[phase] = list(planned)
            body[phase] = [completed[label] for label in planned]
        body["plan"] = plan
        _manifest_check(body, self.directory / "products")
        self._closed = True
        return _write(self.directory / "completion.json", _json(body))
