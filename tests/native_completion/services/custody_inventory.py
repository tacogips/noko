"""Held inputs for the original sampled, directed and control corpora."""

from collections import Counter
from contextlib import ExitStack, contextmanager
from contextvars import ContextVar
from dataclasses import dataclass
from hashlib import sha256
import json
import math
import os
from pathlib import Path, PurePosixPath
import re
import stat
from types import MappingProxyType

from custody_itf import (
    CASES, CONTROL, CORE, DISPOSITION, EDGE_NAME, PARTS,
    SAMPLED_SOURCE, Entry, Expected, InvalidEvidence, decode, require, strict_json, wire_label,
)

CORE_HASH = "460631652d600550df06d7eb9534b0a1200e9c827427415c892ce67792055fd4"
CASES_HASH = "d4f0527ca020a38627b988e83c3998cf53d3d03cd84e8ef89dd56bbab29a4085"
SAMPLE_KEY = "00d8ab1f3f83541a9dfa67bfa7a4a4241d8551b6e840833ded76986bf2e47c62"
SAMPLE_RESULT = "6bf3ad64f362fbcc5dc9f2528b99d249dc6d79826be2025afb3d40ce065709b7"
SAMPLE_TABLE = "b625a58756707f4b700ed01226b229a7020d9526233fa06a667541727f95546e"
SAMPLE_TRANSCRIPT = "8b43aa5efcfe22af51afaf33371164ad8b2d84b1e4c374b5f2e16972bbbb38a1"
SAMPLE_ENGINE = "9bc66159b992b7bf52785afb95d5c2314e0e3b966dcdb4f4d2115fe2800aabdd"
SAMPLE_INVENTORY = "71a009013672306e1fa8e49e5554c49049d86c29d6c58777879fb8593d61b674"
DIRECTED_TABLE = "67dd49556ac398cdf684b5e92a1a4a7c358adadc148b8c58283f174d8faf6934"
EVIDENCE_INDEX = "f9728c36c73853f75b78db8287bd08fddbec28d267a35d328fea934b6ac9d911"
ORIGIN = "335b79525bccba0942424e5908f2afa908463be0"
RAVEN = "9fb5bc05a5e8e5299daec843e15e59b1f72c0258"
RAVEN_BINARY = "54ee7edf2373eb30b157ca1b2b048d63782bb40e3af587c65224176c3cba7985"
QUINT = "1d4a83e1a13d6b13a35a8b51a952ab16419e372ee7c3507b69e869abd1b0d7aa"
EVALUATOR = "c11e59471b5759354943f675824f03522649fd798a9357677d8a31bf5d5c8cde"
PART_KEYS = MappingProxyType(dict(zip((*PARTS, "controls"), (
    "504d96d67331d435e15b26ef34bb700208a8ba6bfd27c30dfdd14f00487d8d45",
    "5fe0df70ceecb28310c424fd897b2139560b526bdb86d59aeaa1a42aec70b41a",
    "926ed1775b5e750c336f8b740dce224956b5d19be602f7aea13184c773ee7670",
    "4772a12df7f7368aca822b829d330b63a604c6ef951921870cbcd7f24aa08146",
    "4da6b19ac62b4fb80696fbf3574694345f767fdabfae79142b21f4a70a805221",
    "bb3aebb68e18a34968fbd02e5ad108e39d615854b6218ecdd9ecf4184d54fa9e",
    "a0d78001b574b4f17dbe56da05c0237e299e8746ced9582c31e103b71abfbf3c",
    "397b4f3ad495a2d76bf81270460fbeb9dc94a977a17fcd14fe840042abdaf024",
    "277bf19d1b6b194f2a922f639703c5b1e3cc247b652f85ce4c3f485f60c8b35b",
    "c24d4b6671c55f007338936e42919b22be77b0166238ece5344cec759591e49a",
    "90a2f20226858e93486955cbd94fc8854b248bfed7afefad6690ef9f484bdb01",
    "bb10ce21b4e3b4272b4966aeb588504b139daa079368f8d68d96caeb66a07075",
    "ecd4928b1719020be2506c17da944c1b71e66a88b3618914a849e53a5b2885ac",
    "4932778b9f84bc601c5e680e61dd2e028c9a45100a99021f75ba113a56bb4065",
), strict=True)))
LABELS = ("sampled", *PART_KEYS)
LOG_LIMIT = 67_108_864
LINE_LIMIT = 4_194_304
METADATA_LIMIT = 16_777_216
_CONTROL_TWINS = MappingProxyType({
    "origin_effect_control.itf.json": "origin_twin_run.itf.json",
    "cloexec_effect_control.itf.json": "cloexec_twin_run.itf.json",
    "wait_effect_control.itf.json": "wait_twin_run.itf.json",
    "veto_effect_control.itf.json": "veto_twin_run.itf.json",
    "eof_publication_control.itf.json": "eof_twin_run.itf.json",
})


def _hex(value):
    require(type(value) is str and re.fullmatch("[a-f0-9]{64}", value) is not None, "SHA-256 field")
    return bytes.fromhex(value)


def _leaf(name):
    require(type(name) is str and re.fullmatch(r"[A-Za-z0-9_.-]+", name) is not None
            and name not in (".", ".."), "unsafe evidence basename")
    return name


def _stamp(s):
    if hasattr(s, "st_birthtime_ns"):
        birth = s.st_birthtime_ns
    else:
        birth = getattr(s, "st_birthtime", None)
    return (s.st_dev, s.st_ino, s.st_mode, s.st_nlink, s.st_uid, s.st_gid, s.st_size,
            birth, s.st_mtime_ns, s.st_ctime_ns)


@contextmanager
def _managed_fd(fd):
    try:
        yield fd
    except BaseException as primary:
        try:
            os.close(fd)
        except BaseException as cleanup:
            raise BaseExceptionGroup("evidence operation and close failed", [primary, cleanup]) from None
        raise
    else:
        os.close(fd)


@dataclass(frozen=True, slots=True)
class _Directory:
    parent: int
    name: str
    fd: int
    stamp: tuple

    def check(self, *, name_only=False):
        named = os.stat(self.name, dir_fd=self.parent, follow_symlinks=False)
        stamp = _stamp(named)
        held = _stamp(os.fstat(self.fd))
        if name_only:
            # An ancestor can gain unrelated children while the owned roots
            # stay intact. Compare its identity and ownership, not its listing.
            require((stamp[:3], stamp[4:6], stamp[7]) == (held[:3], held[4:6], held[7])
                    == (self.stamp[:3], self.stamp[4:6], self.stamp[7]), "ancestor identity drift")
        else:
            require(stamp == held == self.stamp, "directory identity drift")

    def listing(self, names):
        self.check()
        require(set(os.listdir(self.fd)) == set(names), "directory listing")
        self.check()


def _directory(stack, parent, name):
    fd = stack.enter_context(_managed_fd(os.open(
        name, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC, dir_fd=parent)))
    held = _Directory(parent, name, fd, _stamp(os.fstat(fd)))
    held.check()
    return held


def _root(stack, path):
    path = path.absolute()
    require(path.anchor == "/" and len(path.parts) > 1 and ".." not in path.parts, "unsafe root")
    fd = stack.enter_context(_managed_fd(os.open("/", os.O_RDONLY | os.O_DIRECTORY | os.O_CLOEXEC)))
    # Hold every component to prevent a parent rename from redirecting a later check.
    parents = []
    for name in path.parts[1:]:
        held = _directory(stack, fd, name)
        parents.append(held)
        fd = held.fd
    return parents[-1], parents


def _file(directory, name, *, length=None, digest=None, limit=None):
    name = _leaf(name)
    directory.check()
    before = os.stat(name, dir_fd=directory.fd, follow_symlinks=False)
    require(stat.S_ISREG(before.st_mode) and before.st_nlink == 1, "unsafe evidence file")
    size = before.st_size if length is None else length
    require(type(size) is int and size >= 0 and before.st_size == size
            and (limit is None or size <= limit), "file length")
    stamp = _stamp(before)
    with _managed_fd(os.open(name, os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW | os.O_CLOEXEC,
                             dir_fd=directory.fd)) as fd:
        require(_stamp(os.fstat(fd)) == stamp, "file substituted at open")
        data = bytearray()
        while len(data) < size:
            block = os.read(fd, min(262_144, size - len(data)))
            require(bool(block), "file ended early")
            data.extend(block)
        require(os.read(fd, 1) == b"", "file overrun")
        require(_stamp(os.fstat(fd)) == stamp, "held file drift")
        require(_stamp(os.stat(name, dir_fd=directory.fd, follow_symlinks=False)) == stamp, "named file drift")
    directory.check()
    require(digest is None or sha256(data).digest() == digest, "evidence digest")
    return bytes(data), stamp


def _original_json(raw):
    # Original evidence summaries and result manifests have fractional elapsed
    # times. They do not share the ITF number schema.
    def obj(pairs):
        require(len({name for name, _ in pairs}) == len(pairs), "duplicate original JSON member")
        return dict(pairs)

    def floating(value):
        number = float(value)
        require(math.isfinite(number), "nonfinite manifest number")
        return number

    try:
        return json.loads(raw.decode("utf-8"), object_pairs_hook=obj, parse_float=floating,
                          parse_constant=floating)
    except (ValueError, RecursionError) as exc:
        raise InvalidEvidence("original JSON") from exc


def _names(core, cases):
    require(re.findall(rb"(?m)^\s*import\b[^\n]*", core) == [], "core import closure")
    require(re.findall(rb"(?m)^ *import\b[^\n]*", cases) ==
            [b'  import delivery_custody.* from "./delivery_custody"'], "cases import closure")
    runs = tuple(re.findall(r"(?m)^  run ([A-Za-z0-9_]+)\b", cases.decode("utf-8")))
    require(len(runs) == len(set(runs)) == 720, "directed declaration count")
    ordinary = tuple(v for v in runs if v.endswith("_run"))
    controls = tuple(v for v in runs if v in CONTROL)
    require(len(ordinary) == 715 and len(controls) == 5, "run declaration classification")
    parts = {part: ordinary[i::13] for i, part in enumerate(PARTS)}
    parts["controls"] = controls
    return runs, parts


def _description(value):
    require(type(value) is dict and value.keys() == {"path", "sha256", "length"}, "file description")
    path = value["path"]
    require(type(path) is str and path.startswith("/") and "\x00" not in path, "original evidence path")
    original = PurePosixPath(path)
    require(str(original) == path and ".." not in original.parts, "noncanonical original evidence path")
    name = _leaf(original.name)
    size, digest = value["length"], _hex(value["sha256"])
    require(type(size) is int and size >= 0, "original file length")
    return original.parent, name, size, digest


def _products(products, names, parent):
    require(type(products) is list and len(products) == len(names), "original product count")
    records = {}
    for item in products:
        folder, leaf, size, digest = _description(item)
        require(folder == parent and leaf in names and leaf not in records and size > 0,
                "original product identity")
        records[leaf] = (size, digest)
    require(list(records) == sorted(names), "original product order")
    return records


def _key(inputs):
    return sha256(json.dumps(inputs, sort_keys=True, separators=(",", ":")).encode()).hexdigest()


def _option(argv, flag):
    require(argv.count(flag) == 1, "original option " + flag)
    index = argv.index(flag)
    require(index + 1 < len(argv), "original option value")
    return argv[index + 1]


def _result(raw, key, part):
    result = _original_json(raw)
    require(result["key"] == key and result["result"] == "passed" and result["cleanup"] == "complete"
            and type(result["exit"]) is int and result["exit"] == 0
            and type(result["processExit"]) is int and result["processExit"] == 0, "original verdict")
    inputs = result["inputs"]
    require(_key(inputs) == key and inputs["raven"] == RAVEN and inputs["version"] == 3
            and inputs["stdin"] == "devnull", "original input fingerprint")
    require(inputs["files"][CORE]["sha256"] == CORE_HASH, "original C digest")
    if part != "sampled":
        require(inputs["files"][CASES]["sha256"] == CASES_HASH, "original T digest")
    require(inputs["tools"]["quint"]["sha256"] == QUINT
            and inputs["tools"]["raven"]["sha256"] == RAVEN_BINARY, "original tools")
    require(all(type(result[k]) in (int, float) for k in ("started", "finished"))
            and 0 < result["started"] < result["finished"], "original attempt times")
    argv, canon = result["argv"], inputs["argv"]
    require(type(argv) is list and type(canon) is list and all(type(v) is str for v in argv + canon),
            "original argv")
    output = PurePosixPath(_option(argv, "--out-itf"))
    template = "out_{seq}.itf.json" if part == "sampled" else "{test}.itf.json"
    require(output.is_absolute() and ".." not in output.parts and output.name == template
            and output.parent.name.startswith(key[:12] + "."), "original attempt output")
    require(argv[:-1] == canon[:-1] and argv[-2] == "--out-itf" and canon[-1] == "{traces}/" + template,
            "original/canonical argv")
    return result, argv, output.parent


def _lines(raw):
    require(raw.endswith(b"\n") and b"\r" not in raw, "incomplete original transcript")
    lines = raw[:-1].split(b"\n")
    require(all(len(line) <= LINE_LIMIT for line in lines), "oversized transcript line")
    return [line.decode("utf-8") for line in lines]


def _sample_transcript(raw, products, argv):
    require(sha256(raw).hexdigest() == SAMPLE_TRANSCRIPT, "sample wrapper stdout pin")
    lines = _lines(raw)
    require(len(lines) == 1008 and lines[0].startswith("launch ") and lines[1].startswith("run ")
            and lines[-2] == "verified 1000 1317806817 97000" and lines[-1].startswith("inventory "),
            "sample wrapper transcript")
    launch = strict_json(lines[0][7:].encode())
    require(type(launch) is list and len(launch) == 2 and type(launch[0]) is str
            and launch[1] == argv[3:-2], "sample launch arguments")
    run = _original_json(lines[1][4:].encode())
    require(type(run["code"]) is int and run["code"] == 0 and run["stdout"] == SAMPLE_ENGINE
            and run["stderr"] == sha256(b"").hexdigest() and run["wall"] > 0 and run["peakRss"] > 0,
            "sample engine result")
    engine = lines[2:-2]
    require(sha256(("\n".join(engine) + "\n").encode()).hexdigest() == SAMPLE_ENGINE, "sample engine stream")
    expected = [f"Parsing Parsing file: {SAMPLED_SOURCE}", "Simulation Starting simulation", "Result true"]
    expected.extend(f"Trace out_{i}.itf.json" for i in range(1000))
    require([line.lstrip(" ") for line in engine[:-1]] == expected
            and all(line and line == line.rstrip() for line in engine)
            and re.fullmatch(r" *Elapsed [0-9]+\.[0-9]{2}(?:s|ms|µs|ns)", engine[-1]) is not None,
            "sample engine transcript")
    rows_raw = lines[-1][10:].encode()
    require(sha256(rows_raw).hexdigest() == SAMPLE_INVENTORY, "sample inventory transcript pin")
    rows = strict_json(rows_raw)
    require(len(rows) == 1000, "sample inventory transcript count")
    for i, row in enumerate(rows):
        leaf = f"out_{i}.itf.json"
        size, digest = products[leaf]
        require(row == [i, leaf, size, digest.hex(), 97], "sample inventory transcript row")


def _directed_stdout(raw, names):
    lines = _lines(raw)
    passed = []
    for line in lines:
        found = re.findall(r"\bok ([A-Za-z0-9_]+) passed 1 test\b", line)
        require(len(found) <= 1, "ambiguous directed verdict line")
        passed.extend(found)
    require(len(passed) == len(names) and set(passed) == set(names), "directed passed names")


@dataclass(frozen=True, slots=True)
class _Pin:
    entry: Entry
    tail: bytes | None = None
    terminal: str | None = None
    steps: tuple = ()


def _sample_pin(row, ordinal, leaf, product):
    require(type(row) is list and len(row) == 5, "sample table row")
    index, old, new, tail, count = row
    _hex(old)
    length, digest = product
    require(type(index) is int and index == ordinal and type(count) is int and count == 97
            and _hex(new) == digest, "sample new digest/index/count")
    return _Pin(Entry("sampled", ordinal, "sampled", leaf, length, digest, count, SAMPLED_SOURCE), _hex(tail))


@dataclass(frozen=True, slots=True)
class _FilePin:
    directory: _Directory
    name: str
    stamp: tuple
    fd: int | None = None

    def check(self):
        now = os.stat(self.name, dir_fd=self.directory.fd, follow_symlinks=False)
        require(_stamp(now) == self.stamp, "preflight file identity drift")
        if self.fd is not None:
            require(_stamp(os.fstat(self.fd)) == self.stamp, "held manifest or stream drift")


class _Inventory:
    def __init__(self, stack, root, evidence):
        self.root = root.absolute()
        self.stack = stack
        original, self.ancestors = _root(stack, root)
        receipts, parents = _root(stack, evidence)
        self.ancestors.extend(parents)
        self.listings = [(original, LABELS), (receipts, (*LABELS, "qscompare122.json", "quagg121.json", "qv129.json"))]
        self.traces = {part: _directory(stack, original.fd, part) for part in LABELS}
        self.evidence = {part: _directory(stack, receipts.fd, part) for part in LABELS}
        self.directories = [original, receipts, *self.traces.values(), *self.evidence.values()]
        require(len({directory.stamp[:2] for directory in self.directories}) == len(self.directories),
                "aliased evidence directories")
        self.files = {}
        self.identities = set()
        self.pins = {}
        self.ready = False
        self.failed = False

        core_dir, parents = _root(stack, Path(__file__).absolute().parent)
        # Ancestors shared by the checkout and the private roots are checked by
        # name and held identity; individual trace and evidence files are unique.
        self.ancestors.extend(parents)
        core = self._meta(core_dir, Path(CORE).name, CORE_HASH, length=96_322)
        cases = self._meta(core_dir, Path(CASES).name, CASES_HASH, length=108_953)
        runs, parts = _names(core, cases)
        index = _original_json(self._meta(receipts, "qv129.json", EVIDENCE_INDEX))
        require(type(index) is list and len(index) == 13 and len({item["key"] for item in index}) == 13
                and all(item["originCommit"] == ORIGIN and item["process"] == 0
                        and item["input"]["raven"] == RAVEN for item in index), "original evidence index")
        samples = strict_json(self._meta(receipts, "qscompare122.json", SAMPLE_TABLE))
        aggregate = _original_json(self._meta(receipts, "quagg121.json", DIRECTED_TABLE))
        expect = self._sample_pins(samples)
        directed = self._directed_pins(aggregate, runs, parts)
        self.entries = tuple(pin.entry for pin in (*expect, *directed))
        self.pins = {(pin.entry.part, pin.entry.name): pin for pin in (*expect, *directed)}
        self._preflight()

    def _record_file(self, directory, name, stamp, fd=None):
        key = (directory.fd, name)
        if key in self.files:
            require(self.files[key].stamp == stamp, "held input changed since preflight")
        else:
            require(not self.ready and stamp[:2] not in self.identities, "replaced or aliased evidence file")
            self.identities.add(stamp[:2])
            self.files[key] = _FilePin(directory, name, stamp, fd)

    def _meta(self, directory, name, digest, *, length=None, limit=METADATA_LIMIT):
        raw, stamp = _file(directory, name, length=length, digest=_hex(digest) if digest else None, limit=limit)
        fd = self.stack.enter_context(_managed_fd(os.open(
            _leaf(name), os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW | os.O_CLOEXEC, dir_fd=directory.fd)))
        self._record_file(directory, name, stamp, fd)
        self.files[directory.fd, name].check()
        return raw

    def _manifest(self, part):
        directory = self.evidence[part]
        key = SAMPLE_KEY if part == "sampled" else PART_KEYS[part]
        streams = ("output.log", "stderr.log") if part == "sampled" else ("output.log",)
        self.listings.append((directory, ("result.json", *streams)))
        return _result(self._meta(directory, "result.json", SAMPLE_RESULT if part == "sampled" else None), key, part)

    def _stream(self, part, record, parent, name):
        folder, leaf, size, digest = _description(record)
        require(folder == parent and leaf == name, "original stream identity")
        return self._meta(self.evidence[part], leaf, digest.hex(), length=size, limit=LOG_LIMIT)

    def _sample_pins(self, samples):
        require(type(samples) is list and len(samples) == 1000, "sample table count")
        result, argv, parent = self._manifest("sampled")
        require(result["inputs"]["seconds"] == 540 and result["inputs"]["stream"] == "separate", "sample settings")
        require(argv[1] == "-IB" and argv[2].endswith("/qsrun121.py")
                and argv[3].endswith("/rust-evaluator-v0.8.0/quint_evaluator")
                and argv[4:-2] == ["run", SAMPLED_SOURCE, "--main", "delivery_custody", "--init", "init",
                                   "--step", "step", "--inv", "safe", "--seed", "12345",
                                   "--max-samples", "1000", "--max-steps", "96", "--n-traces", "1000"],
                "sample command")
        require(result["inputs"]["files"][argv[3]]["sha256"] == EVALUATOR, "sample evaluator binary")
        names = tuple(f"out_{i}.itf.json" for i in range(1000))
        products = _products(result["products"], set(names), parent)
        require(result["streams"].keys() == {"stdout", "stderr"}, "sample stream set")
        require(self._stream("sampled", result["streams"]["stderr"], parent, "stderr.log") == b"", "sample stderr")
        _sample_transcript(self._stream("sampled", result["streams"]["stdout"], parent, "output.log"), products, argv)
        pins = tuple(_sample_pin(row, i, leaf, products[leaf])
                     for i, (row, leaf) in enumerate(zip(samples, names, strict=True)))
        require(sum(p.entry.size for p in pins) == 1_317_806_817, "sample total bytes")
        self.listings.append((self.traces["sampled"], names))
        return pins

    def _directed_pins(self, aggregate, runs, parts):
        require(aggregate.keys() == {"commit", "model", "verdicts", "records", "cuts", "effects"}
                and aggregate["commit"] == ORIGIN and aggregate["model"] == CASES_HASH, "directed aggregate identity")
        records, verdicts = aggregate["records"], aggregate["verdicts"]
        require(records.keys() == set(runs) and verdicts.keys() == PART_KEYS.keys(), "directed aggregate members")
        pins = []
        for part, names in parts.items():
            result, argv, parent = self._manifest(part)
            require(result["inputs"]["seconds"] == 180 and result["inputs"]["stream"] == "merged",
                    "directed settings")
            selector = "_control$" if part == "controls" else "^(" + "|".join(names) + ")$"
            require(argv[:-1] == ["quint", "test", CASES, "--main", "delivery_custody_cases",
                                  "--match", selector, "--backend", "rust", "--seed", "12345", "--out-itf"],
                    "directed exact selector/options")
            leaves = tuple(name + ".itf.json" for name in names)
            products = _products(result["products"], set(leaves), parent)
            v = verdicts[part]
            require(v.keys() == {"key", "passed", "rows", "bytes", "seconds", "log"}
                    and v["key"] == PART_KEYS[part] and v["passed"] == len(names)
                    and v["seconds"] == round(result["finished"] - result["started"], 3)
                    and result["streams"] == {"stdout": v["log"]}, "directed part evidence")
            _directed_stdout(self._stream(part, v["log"], parent, "output.log"), names)
            self.listings.append((self.traces[part], leaves))
            part_pins = []
            for name, leaf in zip(names, leaves, strict=True):
                r = records[name]
                length, digest = products[leaf]
                ordinal = runs.index(name)
                require(r.keys() == {"part", "ordinal", "length", "digest", "rows", "states", "terminal"}
                        and type(r["ordinal"]) is int and r["ordinal"] == ordinal and r["part"] == part
                        and type(r["length"]) is int and r["length"] == length
                        and _hex(r["digest"]) == digest, "directed product join")
                require(type(r["states"]) is list and len(r["states"]) == r["rows"], "directed step summary count")
                entry = Entry("control" if part == "controls" else "directed", ordinal, part,
                              leaf, length, digest, r["rows"], CASES)
                part_pins.append(_Pin(entry, terminal=r["terminal"], steps=tuple(tuple(s) for s in r["states"])))
            require(sum(p.entry.rows for p in part_pins) == v["rows"]
                    and sum(p.entry.size for p in part_pins) == v["bytes"], "directed part totals")
            pins.extend(part_pins)
        controls = [p for p in pins if p.entry.corpus == "control"]
        require(sum(p.entry.rows for p in pins) == 46_049 and sum(p.entry.size for p in pins) == 623_411_828
                and sum(p.entry.rows for p in controls) == 176 and sum(p.entry.size for p in controls) == 2_382_847
                and Counter(p.terminal for p in pins) == {
                    "refused": 507, "unavailable": 199, "match": 9, "legacy": 1, "pending": 4,
                }, "directed corpus totals")
        return tuple(sorted(pins, key=lambda pin: pin.entry.ordinal))

    def _read(self, entry):
        require(type(entry) is Entry, "trace entry type")
        entry.__post_init__()
        pin = self.pins.get((entry.part, entry.name))
        require(pin is not None and pin.entry == entry, "entry outside held inventory")
        directory = self.traces[entry.part]
        data, stamp = _file(directory, entry.name, length=entry.size, digest=entry.sha256)
        self._record_file(directory, entry.name, stamp)
        if pin.tail is not None:
            marker = b',"states":'
            index = data.find(marker)
            require(index > 0 and sha256(memoryview(data)[index + len(marker):]).digest() == pin.tail,
                    "sample states-tail digest")
        rows = decode(data, entry)
        if pin.terminal is not None:
            _check_steps(rows, pin)
        return rows

    def _preflight(self):
        for directory, names in self.listings:
            directory.listing(names)
        cuts = {stem + ".itf.json": bounds[0] for stem, bounds in CONTROL.items()}
        twin_controls = {twin: control for control, twin in _CONTROL_TWINS.items()}
        require(_CONTROL_TWINS.keys() == cuts.keys() and len(twin_controls) == len(cuts),
                "control twin bindings")
        twins = {}
        controls = {}
        for entry in self.entries:
            rows = self._read(entry)
            name = entry.name
            if entry.corpus == "control":
                require(name in cuts and name not in controls, "control twin identity")
                first = cuts[name]
                controls[name] = _prefix(rows, first), rows[first].last
            elif entry.corpus == "directed" and name in twin_controls:
                control = twin_controls[name]
                require(control not in twins, "duplicate directed twin")
                first = cuts[control]
                require(len(rows) == first + 33 and rows[first].result == "refused"
                        and dict(rows[-1].state)[DISPOSITION][0] in ("refused", "unavailable"), "twin cleanup/refusal")
                twins[control] = _prefix(rows, first), rows[first].last
            del rows
        require(controls.keys() == twins.keys() == cuts.keys() and controls == twins, "twin prefixes")
        self.recheck()
        self.ready = True

    def recheck(self):
        for directory in self.ancestors:
            directory.check(name_only=True)
        for directory in self.directories:
            directory.check()
        for directory, names in self.listings:
            directory.listing(names)
        for file in self.files.values():
            file.check()


def _prefix(rows, cutoff):
    # Prefix equality is checked with a canonical digest; only one typed trace
    # is held, even when a twin lives in a later part.
    digest = sha256()
    for row in rows[:cutoff]:
        digest.update(json.dumps((row.index, row.state, wire_label(row.last), row.result,
                                  sorted(row.violations), row.dispatchError), separators=(",", ":")).encode())
        digest.update(b"\n")
    return digest.digest()


def _check_steps(rows, pin):
    previous = rows[0].state
    for row, recorded in zip(rows, pin.steps, strict=True):
        changed = sum(before != after for before, after in zip(previous, row.state, strict=True))
        disposition = dict(row.state)[DISPOSITION][0]
        require(len(recorded) == 8 and type(recorded[6]) is int and type(recorded[7]) is bool
                and recorded == (row.last.op, EDGE_NAME[row.last.edge], row.last.site, row.last.cause,
                                 row.result, disposition, changed, bool(row.violations)), "directed step summary")
        previous = row.state
    require(disposition == pin.terminal, "directed terminal")


_ACTIVE = ContextVar("custody_inventory", default=None)


@contextmanager
def bound_inventory(root: Path, evidence: Path):
    """Keep one preflight and its directory identities through replay and final recheck."""
    require(_ACTIVE.get() is None, "nested custody inventory")
    try:
        with ExitStack() as stack:
            held = _Inventory(stack, root, evidence)
            token = _ACTIVE.set(held)
            try:
                yield held.entries
            finally:
                _ACTIVE.reset(token)
            require(not held.failed, "inventory invalidated")
            held.recheck()
    except (KeyError, IndexError, TypeError, UnicodeError) as exc:
        raise InvalidEvidence("malformed original evidence") from exc


def inventory(root: Path, evidence: Path) -> tuple[Entry, ...]:
    with bound_inventory(root, evidence) as entries:
        return entries


def read_trace(root: Path, entry: Entry) -> tuple[Expected, ...]:
    held = _ACTIVE.get()
    require(held is not None and held.ready and not held.failed, "no live preflight custody inventory")
    try:
        require(root.absolute() == held.root, "wrong replay root")
        return held._read(entry)
    except BaseException:
        held.failed = True
        raise


def invalidate():
    held = _ACTIVE.get()
    if held is not None:
        held.failed = True
