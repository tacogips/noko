"""Independent structural reader for Raven E's native-helper observation.

The coordinator supplies an independently prepared plan before the launch and
holds the launch context until readback after final exit. A successful read
supplies raw evidence for independent normalization. The producer's "result"
is an untrusted claim, with only its structure and index checked here.
"""

import base64
import binascii
from contextlib import contextmanager
from dataclasses import dataclass
import hashlib
import json
import os
from pathlib import Path
import re
import signal
import stat
import unicodedata

FILENAME = "observation-v1.json"
REUSE = "real-lean/proofs/extracted/ReuseRule.lean/"
PROGRAM_STORE = "real-quint/specs/program_store.qnt"
AUDIT_SLOT = b"<W>/p/.raven/audit/run.<R>/RavenAudited.lean"
AUDIT_NEGATIVES = frozenset(
    f"real-lean/tests/lean_negative/{source}.lean/{mode}"
    for source in ("FalseTheorem", "Unfinished")
    for mode in ("axioms", "defs", "exports")
)
SHA256 = re.compile(r"[0-9a-f]{64}")
OCTAL_MODE = re.compile(r"0o(?:0|[1-7][0-7]{0,3})")
SCRATCH = re.compile(r"native helpers [a-z0-9_]{8}")
WORK = re.compile(r"w\.[a-z0-9_]{8}")


class ObservationError(ValueError):
    """The supplied plan or the observed evidence could not be validated."""


@dataclass(frozen=True)
class CountSeal:
    declarations: int
    theorems: int
    evidence_sha256: str


@dataclass(frozen=True)
class Entry:
    """Snapshot identity. value is an octal mode or the literal link target."""

    kind: str
    value: str
    length: int | None = None
    sha256: str | None = None


@dataclass(frozen=True)
class RowPlan:
    case_id: str
    ordinal: int
    input_digest: str
    argv: tuple[str, ...]  # Raven arguments after argv[0].
    cwd: str  # Relative to work, or "<ROOT>".
    projects: tuple[str, ...]
    inputs: tuple[tuple[str, Entry], ...]
    outputs: tuple[tuple[str, Entry | None], ...]  # Delta after side, including removals.
    exit_code: int
    stdout: bytes
    stderr: bytes  # Literal except for the six approved AUDIT_SLOT rows.


@dataclass(frozen=True)
class SealedPlan:
    rows: tuple[RowPlan, ...]
    fixture_count: int
    lean_path: str
    quint_path: str
    reuse_counts: CountSeal
    max_document_bytes: int  # Independent read budget.


@dataclass(frozen=True)
class Readback:
    document: bytes  # Exact bytes through EOF, for coordinator custody.
    rows: tuple[dict, ...]  # Raw streams and raw file data decoded to bytes.


def _require(condition, message):
    if not condition:
        raise ObservationError(message)


def _canonical(value):
    return json.dumps(value, sort_keys=True, separators=(",", ":"),
                      ensure_ascii=True, allow_nan=False).encode("ascii")


def _object(pairs):
    result = {}
    for key, value in pairs:
        _require(key not in result, "duplicate JSON field")
        result[key] = value
    return result


def _fields(value, keys, label):
    _require(type(value) is dict and value.keys() == set(keys.split()), f"{label}: wrong fields")


def _sha(value):
    return type(value) is str and SHA256.fullmatch(value) is not None


def _text(value):
    return type(value) is str and "\0" not in value


def _absolute(value):
    _require(_text(value) and value.startswith("/") and
             all(part not in ("", ".", "..") for part in value[1:].split("/")),
             "expected canonical absolute path")
    return Path(value)


def _relative(value, *, dot=False):
    _require(_text(value) and ((dot and value == ".") or
             all(part not in ("", ".", "..") for part in value.split("/"))),
             "expected canonical relative path")


def _alias(value):
    # Preserve actual path spelling for every exact comparison. Also refuse
    # distinct spellings that can name one entry on the staged Mac filesystem.
    return unicodedata.normalize("NFC", unicodedata.normalize("NFD", value).casefold())


def _path_index(names):
    seen = {}
    for name in names:
        _relative(name)
        parts = name.split("/")
        for count in range(1, len(parts) + 1):
            prefix = "/".join(parts[:count])
            _require(seen.setdefault(_alias(prefix), prefix) == prefix, "aliased path index")


def _exit_code(value):
    return type(value) is int and -signal.NSIG < value <= 255


def _bytes(value, label):
    _fields(value, "base64 length", label)
    encoded, length = value["base64"], value["length"]
    _require(type(encoded) is str and type(length) is int and length >= 0 and
             len(encoded) == 4 * ((length + 2) // 3), f"{label}: invalid byte length")
    try:
        decoded = base64.b64decode(encoded, validate=True)
    except (ValueError, binascii.Error) as error:
        raise ObservationError(f"{label}: invalid base64") from error
    _require(len(decoded) == length and base64.b64encode(decoded).decode("ascii") == encoded,
             f"{label}: noncanonical bytes or wrong length")
    return decoded


def _entry(value, *, raw=False):
    """Validate input identities or decode a raw snapshot entry in place."""
    _require(type(value) is dict, "invalid snapshot entry")
    keys = set(value)
    if keys == {"mode", "data"} and raw:
        data = _bytes(value["data"], "snapshot data")
        value["data"] = data
        entry = Entry("file", value["mode"], len(data), hashlib.sha256(data).hexdigest())
    elif keys == {"mode", "length", "sha256"} and not raw:
        entry = Entry("file", value["mode"], value["length"], value["sha256"])
    elif len(keys) == 1 and keys <= {"dir", "fifo", "link"}:
        kind, spelling = next(iter(value.items()))
        entry = Entry(kind, spelling)
    else:
        raise ObservationError("wrong snapshot entry fields")
    _validate_entry(entry)
    return entry


def _validate_entry(entry):
    _require(type(entry) is Entry and _text(entry.value), "invalid snapshot identity")
    if entry.kind == "link":
        _require(bool(entry.value), "empty link target")
    else:
        _require(entry.kind in ("dir", "fifo", "file") and OCTAL_MODE.fullmatch(entry.value),
                 "invalid snapshot kind or mode")
    if entry.kind == "file":
        _require(type(entry.length) is int and entry.length >= 0 and _sha(entry.sha256),
                 "invalid snapshot size or digest")
    else:
        _require(entry.length is None and entry.sha256 is None, "unexpected snapshot size or digest")


def _tree(index):
    for name in index:
        parent = name.rpartition("/")[0]
        if parent:
            _require(parent in index and index[parent].kind == "dir", "snapshot parent is not a directory")


def _audit_stream(template, data, work):
    # Only this full path can vary, at precisely the one spot in the sealed
    # diagnostic. Match the entire stream including its final LF.
    _require(template.count(AUDIT_SLOT) == 1, "missing sealed audit diagnostic slot")
    prefix, suffix = template.split(AUDIT_SLOT)
    directory = os.fsencode(work / "p/.raven/audit/run.")
    pattern = re.escape(prefix + directory) + rb"[a-z0-9_]{8}" + re.escape(b"/RavenAudited.lean" + suffix)
    _require(re.fullmatch(pattern, data) is not None, "raw audit diagnostic differs")


def _reuse_stdout(mode, counts):
    tail = "only propext/Classical.choice/Quot.sound)\n"
    if mode == "axioms":
        return (f"axiom audit ok: Input.lean ({counts.declarations} declarations, "
                f"{counts.theorems} theorems, {tail}").encode("ascii")
    if mode == "defs":
        return f"definition audit ok: Input.lean ({counts.declarations} declarations, {tail}".encode("ascii")
    return b""


def _checked_index(items, *, removals=False):
    _require(type(items) is tuple and all(type(pair) is tuple and len(pair) == 2 and
                                        _text(pair[0]) for pair in items), "expected immutable sealed index")
    result = dict(items)
    _require(len(result) == len(items), "duplicate sealed index entry")
    _path_index(result)
    for entry in result.values():
        if entry is not None or not removals:
            _validate_entry(entry)
    return result


def _check_plan(plan):
    _require(type(plan) is SealedPlan, "missing independent plan")
    counts = plan.reuse_counts
    _require(type(counts) is CountSeal and _sha(counts.evidence_sha256) and
             type(counts.declarations) is int and type(counts.theorems) is int and
             0 < counts.theorems <= counts.declarations, "missing or invalid ReuseRule count seal")
    _absolute(plan.lean_path)
    _absolute(plan.quint_path)
    _require(type(plan.max_document_bytes) is int and plan.max_document_bytes > 0 and
             type(plan.fixture_count) is int and plan.fixture_count > 0,
             "invalid sealed launch bounds")
    _require(type(plan.rows) is tuple and len(plan.rows) == 130, "E needs 130 sealed rows")
    names = set()
    for index, row in enumerate(plan.rows):
        area = "real-quint/" if index < 31 else "real-lean/"
        _require(type(row) is RowPlan and _text(row.case_id) and row.case_id.startswith(area)
                 and type(row.ordinal) is int and row.ordinal == plan.fixture_count + index
                 and _sha(row.input_digest), "invalid sealed E case order or identity")
        _relative(row.case_id)
        _require(row.case_id not in names, "duplicate sealed case ID")
        names.add(row.case_id)
        _require(type(row.argv) is tuple and row.argv and all(map(_text, row.argv)) and
                 type(row.projects) is tuple and row.projects and all(map(_text, row.projects)) and
                 len({_alias(project) for project in row.projects}) == len(row.projects),
                 "invalid sealed argv or project index")
        for project in row.projects:
            _relative(project, dot=True)
        if row.cwd != "<ROOT>":
            _relative(row.cwd, dot=True)
        inputs = _checked_index(row.inputs)
        outputs = _checked_index(row.outputs, removals=True)
        _path_index(inputs.keys() | outputs.keys())
        _tree(inputs)
        if row.cwd not in (".", "<ROOT>"):
            _require(row.cwd in inputs and inputs[row.cwd].kind == "dir", "sealed cwd is absent")
        after = {**inputs, **outputs}
        _tree({name: entry for name, entry in after.items() if entry is not None})
        _require(_exit_code(row.exit_code) and type(row.stdout) is bytes and type(row.stderr) is bytes,
                 "invalid sealed streams or exit")
        if row.case_id in AUDIT_NEGATIVES:
            _require(row.stderr.count(AUDIT_SLOT) == 1, "invalid sealed audit diagnostic")
        if row.case_id.startswith(REUSE):
            mode = row.case_id.removeprefix(REUSE)
            product = {"p/.raven/audit": Entry("dir", "0o755")}
            if mode == "exports":
                data = b"[]\n"
                product["p/out.json"] = Entry("file", "0o644", len(data), hashlib.sha256(data).hexdigest())
            _require(mode in ("axioms", "defs", "exports") and row.exit_code == 0 and
                     row.stdout == _reuse_stdout(mode, counts) and not row.stderr and outputs == product,
                     "ReuseRule row differs from independent count seal or expected products")
        if row.case_id == PROGRAM_STORE:
            _require(row.exit_code == 1 and not row.stdout and not outputs and
                     row.stderr == b"codegen: action var op must have a named sum type\n",
                     "sealed program_store expectation differs")
    required = {PROGRAM_STORE, *(REUSE + mode for mode in ("axioms", "defs", "exports"))} | AUDIT_NEGATIVES
    _require(required <= names, "missing required E cases")
    _path_index(names)


@contextmanager
def _directory(path):
    flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
    fd = os.open("/", flags)
    try:
        for part in path.parts[1:]:
            _require(part in os.listdir(fd), "physical directory spelling differs")
            child = os.open(part, flags, dir_fd=fd)
            os.close(fd)
            fd = child
        yield fd
    finally:
        os.close(fd)


def _stat_key(info):
    return (info.st_dev, info.st_ino, info.st_mode, info.st_uid, info.st_nlink,
            info.st_size, info.st_mtime_ns, info.st_ctime_ns)


def _same_entry(parent, name, info):
    return _stat_key(os.stat(name, dir_fd=parent, follow_symlinks=False)) == _stat_key(info)


def _directory_key(fd):
    # Contents may change during the run. The bound directory and its
    # ownership and mode must stay the same.
    info = os.fstat(fd)
    return (info.st_dev, info.st_ino, info.st_uid, info.st_mode)


def _disjoint(left, right):
    return not left.is_relative_to(right) and not right.is_relative_to(left)


def _explicit_output(root, build_root):
    _require(build_root.is_relative_to(root.parent) and build_root != root.parent and
             _disjoint(root, build_root), "expected explicit build root within private staging directory")
    # E's checkout_dir uses an ASCII slug and the first eight digest bytes
    # of the physical checkout path. The supplied build root is already physical.
    slug = re.sub(rb"[^a-zA-Z0-9_.-]+", b"-", os.fsencode(root.name))[:64].strip(b".-") or b"project"
    digest = hashlib.sha256(os.fsencode(root)).hexdigest()[:16]
    return build_root / f"{slug.decode('ascii')}-{digest}"


@contextmanager
def _bind_output(root, output, *, linked):
    with _directory(root) as checkout_fd, _directory(output) as output_fd:
        checkout_key = _directory_key(checkout_fd)
        output_key = _directory_key(output_fd)
        _require(output_key[2] == os.geteuid(), "expected owned physical output directory")
        slot = ".raven"
        link_key = None
        if linked:
            link_key = _stat_key(os.stat(slot, dir_fd=checkout_fd, follow_symlinks=False))

        def check_output():
            if linked:
                with _directory(root.parent) as staging:
                    info = os.fstat(staging)
                    _require(info.st_uid == os.geteuid() and stat.S_IMODE(info.st_mode) == 0o700,
                             "expected owned 0700 staging directory")
            with _directory(root) as checkout, _directory(output) as current:
                _require(_directory_key(checkout) == checkout_key and _directory_key(current) == output_key,
                         "checkout or physical output directory changed")
                if linked:
                    _require(slot in os.listdir(checkout), "output slot spelling differs")
                    link = os.stat(slot, dir_fd=checkout, follow_symlinks=False)
                    _require(stat.S_ISLNK(link.st_mode) and link.st_uid == os.geteuid() and
                             _stat_key(link) == link_key, "output symlink changed or is invalid")
                    _require(os.readlink(slot, dir_fd=checkout) == str(output) and
                             _same_entry(checkout, slot, link), "output symlink target differs")

        check_output()
        yield check_output


@contextmanager
def _regular(parent, name):
    fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=parent)
    with os.fdopen(fd, "rb") as stream:
        info = os.fstat(fd)
        _require(stat.S_ISREG(info.st_mode) and info.st_nlink == 1 and info.st_uid == os.geteuid(),
                 f"{name}: expected owned regular file with one link")
        os.set_blocking(fd, True)
        yield stream, info
        _require(_stat_key(os.fstat(fd)) == _stat_key(info) and _same_entry(parent, name, info),
                 f"{name}: file changed during read")


def _binary_identity(path):
    with _directory(path.parent) as parent, _regular(parent, path.name) as (stream, info):
        _require(info.st_mode & stat.S_IXUSR and info.st_size > 0, "expected private installed executable")
        digest = hashlib.file_digest(stream, "sha256").hexdigest()
    return {"path": str(path), "device": info.st_dev, "inode": info.st_ino,
            "mode": info.st_mode, "links": info.st_nlink, "length": info.st_size,
            "mtime_ns": info.st_mtime_ns, "ctime_ns": info.st_ctime_ns, "sha256": digest}


def _reported_files(files, outputs):
    _require(type(files) is dict and files.keys() == outputs.keys(), "reported file index differs")
    for name, output in outputs.items():
        value = files[name]
        if output is None:
            _require(value is None, "reported removal differs")
        elif output.kind == "file":
            _require(type(value) is dict and value.get("mode") == output.value, "reported mode differs")
            if "text" in value:
                _fields(value, "mode text", "reported file")
                _require(type(value["text"]) is str and len(value["text"].encode("utf-8")) <= 16384,
                         "invalid reported short file")
            else:
                _fields(value, "mode length sha256", "reported large file")
                _require(type(value["length"]) is int and value["length"] > 16384 and _sha(value["sha256"]),
                         "invalid reported large file")
        else:
            _fields(value, output.kind, "reported entry")
            _require(value[output.kind] == output.value, "reported entry differs")


def _validate_snapshots(row, expected):
    inputs = dict(expected.inputs)
    outputs = dict(expected.outputs)
    for name, index in (("inputs", inputs), ("raw_files", outputs)):
        _require(type(row[name]) is dict and row[name].keys() == index.keys(), f"{name}: index differs")
    for name, identity in inputs.items():
        _require(_entry(row["inputs"][name]) == identity, "input identity differs")
    for name, output in outputs.items():
        change = row["raw_files"][name]
        _fields(change, "before after", "raw change")
        before, after = change["before"], change["after"]
        old = None if before is None else _entry(before, raw=True)
        new = None if after is None else _entry(after, raw=True)
        _require(old == inputs.get(name) and new == output and before != after, "raw file delta differs")
    _reported_files(row["result"]["files"], outputs)


def _validate_row(row, expected, plan, root, binary, output):
    _fields(row, "case_id ordinal input_digest argv cwd work base projects tool_paths inputs "
                 "raw_files exit stdout stderr result", "row")
    _require(row["case_id"] == expected.case_id and type(row["ordinal"]) is int and
             row["ordinal"] == expected.ordinal and row["input_digest"] == expected.input_digest,
             "case ID, ordinal or input digest differs")
    work = _absolute(row["work"])
    scratch = work.parent
    _require(scratch.parent == output and SCRATCH.fullmatch(scratch.name) and
             WORK.fullmatch(work.name), "unexpected scratch or work path")
    cwd = root if expected.cwd == "<ROOT>" else work / expected.cwd
    _require(row["cwd"] == str(cwd) and row["base"] == str(scratch / "base"), "cwd or BASE differs")
    argv = [str(binary), *(arg.replace("<W>", str(work)) for arg in expected.argv)]
    _require(row["argv"] == argv, "argv differs")
    # These project paths are in deleted work trees. E's real cases have no
    # initial project-path symlinks, so compute the mark from physical scratch
    # spelling without consulting the current filesystem or the producer.
    projects = [[project, hashlib.sha256(os.fsencode(work / project)).hexdigest()[:16]]
                for project in expected.projects]
    _require(row["projects"] == projects, "project index or mark differs")
    quint = expected.case_id.startswith("real-quint/")
    tools = scratch / "tools"
    search = os.path.dirname(plan.quint_path) if quint else str(tools)
    tool_paths = {"PATH": os.pathsep.join((str(tools / "forbidden"), search, "/usr/bin", "/bin")),
                  "RAVEN_TOOL_LEAN": None if quint else plan.lean_path,
                  "quint_lookup": plan.quint_path if quint else None}
    _require(row["tool_paths"] == tool_paths, "tool paths differ")

    result = row["result"]
    _fields(result, "exit stdout stderr files", "reported result")
    _require(_exit_code(row["exit"]) and row["exit"] == expected.exit_code and
             _exit_code(result["exit"]) and result["exit"] == row["exit"], "signed exit differs")
    for stream in ("stdout", "stderr"):
        row[stream] = _bytes(row[stream], stream)
        _require(type(result[stream]) is str and len(result[stream]) <= 16384, "invalid reported stream")
        result[stream].encode("utf-8")
    _require(row["stdout"] == expected.stdout, "raw stdout differs")
    if expected.case_id in AUDIT_NEGATIVES:
        _audit_stream(expected.stderr, row["stderr"], work)
    else:
        _require(row["stderr"] == expected.stderr, "raw stderr differs")
    if expected.case_id.startswith(REUSE) or expected.case_id == PROGRAM_STORE:
        _require(result["stdout"] == expected.stdout.decode("ascii") and
                 result["stderr"] == expected.stderr.decode("ascii"), "reported stream differs from seal")
    _validate_snapshots(row, expected)
    return work


class _Launch:
    def __init__(self, sink, fd, identity, root, plan, binary, output, check_output):
        self.sink = sink
        self.fd = fd
        self.identity = identity
        self.root = root
        self.plan = plan
        self.binary = binary
        self.output = output
        self._check_output = check_output

    def _check_sink(self):
        _require(self.fd is not None, "observation launch context has closed")
        with _directory(self.sink) as current:
            visible, held = os.fstat(current), os.fstat(self.fd)
            _require(os.path.samestat(visible, held) and
                     (held.st_dev, held.st_ino, held.st_uid, held.st_mode) == self.identity,
                     "observation directory changed")
        return _stat_key(held)

    def read(self):
        """Read and validate the final file after the coordinator joins the producer."""
        try:
            return self._read()
        except (OSError, ValueError, RecursionError) as error:
            if isinstance(error, ObservationError):
                raise
            raise ObservationError(f"cannot read helper observation: {error}") from error

    def _read(self):
        directory = self._check_sink()
        self._check_output()
        _require(os.listdir(self.fd) == [FILENAME], "expected sole observation file")
        with _regular(self.fd, FILENAME) as (stream, info):
            _require(stat.S_IMODE(info.st_mode) == 0o600 and
                     0 < info.st_size <= self.plan.max_document_bytes, "observation file mode or size differs")
            document = stream.read(info.st_size + 1)
            _require(len(document) == info.st_size, "observation file length changed")
        envelope = json.loads(document.decode("ascii"), object_pairs_hook=_object)
        _fields(envelope, "version payload sha256", "envelope")
        _require(type(envelope["version"]) is int and envelope["version"] == 1, "wrong observation version")
        _require(_canonical(envelope) + b"\n" == document, "noncanonical observation or unexpected EOF")
        payload = envelope["payload"]
        _fields(payload, "token binary row_count rows", "payload")
        _require(_sha(envelope["sha256"]) and
                 envelope["sha256"] == hashlib.sha256(_canonical(payload)).hexdigest(),
                 "payload digest differs")
        _require(payload["token"] == self.sink.name, "launch token differs")
        _require(_canonical(payload["binary"]) == _canonical(self.binary), "reported binary identity differs")
        rows = payload["rows"]
        _require(type(rows) is list and type(payload["row_count"]) is int and
                 len(rows) == payload["row_count"] == len(self.plan.rows), "row count differs")
        work_paths = set()
        scratch = None
        binary = self.root / "bin/raven"
        for row, expected in zip(rows, self.plan.rows, strict=True):
            try:
                work = _validate_row(row, expected, self.plan, self.root, binary, self.output)
                _require(scratch is None or work.parent == scratch, "rows use different scratch directories")
                _require(work not in work_paths, "aliased row work path")
            except ObservationError as error:
                raise ObservationError(f"{expected.case_id}: {error}") from error
            scratch = work.parent
            work_paths.add(work)
        _require(_binary_identity(binary) == self.binary, "staged binary changed")
        self._check_output()
        _require(os.listdir(self.fd) == [FILENAME] and _same_entry(self.fd, FILENAME, info) and
                 self._check_sink() == directory, "observation changed during validation")
        return Readback(document, tuple(rows))


@contextmanager
def open_launch(sink: Path, *, root: Path, plan: SealedPlan, build_root: Path | None = None):
    """Bind the sink, plan, CLI and physical output before launch.

    Supply the coordinator's physical RAVEN_BUILD_ROOT for the prepared E
    layout. Omitting it requires a physical checkout-local .raven directory.
    """
    _check_plan(plan)
    sink, root = _absolute(os.fspath(sink)), _absolute(os.fspath(root))
    linked = build_root is not None
    output = (_explicit_output(root, _absolute(os.fspath(build_root))) if linked else root / ".raven")
    _require(_disjoint(sink, root) and _disjoint(sink, output), "sink overlaps checkout or physical output")
    with _bind_output(root, output, linked=linked) as check_output, _directory(sink) as fd:
        info = os.fstat(fd)
        _require(info.st_uid == os.geteuid() and stat.S_IMODE(info.st_mode) == 0o700 and
                 not os.listdir(fd), "expected an empty owned 0700 sink")
        binary = _binary_identity(root / "bin/raven")
        identity = (info.st_dev, info.st_ino, info.st_uid, info.st_mode)
        launch = _Launch(sink, fd, identity, root, plan, binary, output, check_output)
        try:
            yield launch
        finally:
            launch.fd = None
