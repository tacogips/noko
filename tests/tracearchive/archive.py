"""Identity and ITF checks independent of the replay drivers."""

from dataclasses import dataclass
from fnmatch import fnmatchcase
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import re
import stat


class Failure(Exception):
    pass


def require(condition, message):
    if not condition:
        raise Failure(message)


def unique_object(pairs):
    result = {}
    for key, value in pairs:
        require(key not in result, f"duplicate JSON key {key!r}")
        result[key] = value
    return result


def invalid_constant(value):
    raise Failure(f"non-JSON constant {value}")


def decode(data):
    try:
        return json.loads(data.decode("utf-8"), object_pairs_hook=unique_object,
                          parse_constant=invalid_constant)
    except (UnicodeError, ValueError) as error:
        raise Failure(f"invalid JSON: {error}") from error


def regular(path):
    require(path.resolve(strict=True) == path, f"symlink in path {path}")
    with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb") as stream:
        require(stat.S_ISREG(os.fstat(stream.fileno()).st_mode), f"not a regular file: {path}")
        return stream.read()


def blob(data):
    # Git object identity of the inherited bytes, as recorded in the introduction tree.
    return hashlib.sha1(f"blob {len(data)}\0".encode() + data, usedforsecurity=False).hexdigest()


@dataclass(frozen=True)
class Recording:
    name: str
    object_id: str
    rows: int
    model: str
    reason: str = ""
    route: str = ""

    @property
    def path(self):
        return f"tests/regression/{self.name}.itf.json"


RECORDINGS = {
    "gate.arming_overflow": Recording("gate_arming_overflow", "168772a088e87bb9d05182c4522a27153bca2e00", 7,
                                      "gate_controller_spec", "native +255 tick"),
    "gate.no_fault_latch": Recording("gate_no_fault_latch", "982fa91fe99b128dbcc0488a71f12620f6cee5d9", 7,
                                     "gate_controller_spec", "Tick clears Fault"),
    "gate.open_above_threshold": Recording("gate_open_above_threshold", "7cb14249ccf9bf2e53172388900cfda3f1172ceb", 5,
                                           "gate_controller_spec", "missing pressure guard"),
    "rate_limiter.odin": Recording("rate_limiter_odin_mutant", "d92e01fd24dbd6f804284a5abbadcebde477f2d1", 14,
                                  "rate_limiter", "strict Odin fit"),
    "rate_limiter.lean": Recording("rate_limiter_lean_mutant", "d92e01fd24dbd6f804284a5abbadcebde477f2d1", 14,
                                  "rate_limiter", "strict compiled Lean fit"),
    "rate_limiter.quint": Recording("rate_limiter_quint_mutant", "18d021dec072d85ee0497a48598953cdf112d5a2", 2,
                                   "rate_limiter", "corrupt Quint consumed"),
    "counter_cap": Recording("counter_cap_mutant", "3df214a234d0daf3f038b481c2fa2729acc6e711", 4,
                             "counter", route="examples/counter_declarative"),
    "kv_keep_expired": Recording("kv_keep_expired_mutant", "c2cff70d8d7f3296d810cf2b2f890700619c3034", 3,
                                 "kv_lease", route="examples/kv_lease"),
}
SKIPS = {r.path: f"verify:trace-archive requires {target} {r.reason}."
         for target, r in RECORDINGS.items() if r.reason}
ROUTES = {r.path: r.route for r in RECORDINGS.values() if r.route}
VARS = {
    "gate_controller_spec": "st last result prev_mode prev_faults faulted steps".split(),
    "rate_limiter": ("prev_rejected consumed last_kind rejected last_arg budget_used last "
                     "prev_tokens tokens prev_consumed capacity").split(),
    "counter": "amount op value".split(),
    "kv_lease": "active clock last store".split(),
}
FORMAT_URL = "https://apalache-mc.org/docs/adr/015adr-trace.html"
UNIT = {"#tup": []}
U16 = 2**16 - 1
U32 = 2**32 - 1
I32 = (-2**31, 2**31 - 1)
MODES = {f"Mode_{name}" for name in ("Closed", "Arming", "Open", "Fault")}
EVENTS = {f"Event_{name}" for name in ("Tick", "Request_Open", "Request_Close", "Reset")}


def fields(value, names, where):
    require(type(value) is dict and set(value) == set(names), f"{where}: wrong object fields")


def integer(value, low, high, where):
    if type(value) is dict:
        fields(value, ["#bigint"], where)
        value = value["#bigint"]
        require(type(value) is str and re.fullmatch(r"0|-?[1-9][0-9]{0,19}", value),
                f"{where}: invalid decimal bigint")
        value = int(value)
    require(type(value) is int and low <= value <= high, f"{where}: expected integer in [{low}, {high}]")
    return value


def variant(value, tags, where):
    fields(value, ["tag", "value"], where)
    tag = value["tag"]
    require(type(tag) is str and tag in tags, f"{where}: unknown tag {tag!r}")
    return tag, value["value"]


def unit(value, where):
    require(value == UNIT, f"{where}: invalid unit payload")


def enum(value, tags, where):
    _, payload = variant(value, tags, where)
    unit(payload, where)


def gate(row, prev, index):
    tag, arg = variant(row["last"], ("Init", "Sense", "Step", "Update", "Margin"), "gate last")
    require(index != 0 or tag == "Init", "gate first action must be Init")
    if tag == "Init":
        integer(arg, *I32, "Init threshold")
    elif tag == "Sense":
        integer(arg, 0, U16, "Sense pressure")
    elif tag == "Step":
        enum(arg, EVENTS, "Step event")
    elif tag == "Update":
        fields(arg, ["ev", "pressure"], "Update")
        enum(arg["ev"], EVENTS, "Update event")
        integer(arg["pressure"], 0, U16, "Update pressure")
    else:
        unit(arg, "Margin")
    state = row["st"]
    fields(state, ["mode", "pressure", "threshold", "arm_ticks", "faults"], "gate state")
    enum(state["mode"], MODES, "st.mode")
    integer(state["pressure"], 0, U16, "st.pressure")
    integer(state["threshold"], *I32, "st.threshold")
    integer(state["arm_ticks"], 0, 3, "st.arm_ticks")
    integer(state["faults"], 0, U32, "st.faults")
    result = {"Step": "Accepted", "Update": "Accepted", "Margin": "Headroom"}.get(tag, "NoResult")
    _, arg = variant(row["result"], [result], "gate result")
    if result == "Accepted":
        require(type(arg) is bool, "Accepted result is not boolean")
    elif result == "Headroom":
        integer(arg, *I32, "Headroom result")
    else:
        unit(arg, "NoResult")
    enum(row["prev_mode"], MODES, "prev_mode")
    mode = prev["st"]["mode"] if prev else {"tag": "Mode_Closed", "value": UNIT}
    faults = integer(prev["st"]["faults"], 0, U32, "prior faults") if prev else 0
    require(row["prev_mode"] == mode, "prev_mode differs from the preceding state")
    require(integer(row["prev_faults"], 0, U32, "prev_faults") == faults, "prev_faults differs")
    require(row["faulted"] is False, "faulted must stay false")
    require(integer(row["steps"], 0, 6, "steps") == index, "gate steps differ from index")


def limiter(row, prev, index):
    tag, payload = variant(row["last"], ("Init", "Refill", "Consume", "Reset"), "limiter last")
    require((tag == "Init") == (index == 0), "limiter Init must occur exactly at index zero")
    if tag == "Reset":
        unit(payload, "Reset")
        arg = 0
    else:
        arg = integer(payload, 0, U32, f"{tag} argument")
    require(row["last_kind"] == tag.lower(), "last_kind differs from last.tag")
    require(integer(row["last_arg"], 0, U32, "last_arg") == arg, "last_arg differs from last.value")
    numbers = {field: integer(row[field], 0, U32, field)
               for field in ("tokens", "capacity", "consumed", "rejected")}
    require(numbers["tokens"] <= numbers["capacity"], "tokens exceed capacity")
    for field in ("tokens", "consumed", "rejected"):
        expected = integer(prev[field], 0, U32, f"prior {field}") if prev else 0
        require(integer(row[f"prev_{field}"], 0, U32, f"prev_{field}") == expected,
                f"prev_{field} differs from preceding row")
    budget = 0 if tag in ("Init", "Reset") else integer(prev["budget_used"], 0, 4, "prior budget_used") + 1
    require(integer(row["budget_used"], 0, 4, "budget_used") == budget, "budget_used transition differs")
    if tag in ("Init", "Reset"):
        require(numbers["tokens"] == numbers["capacity"] and numbers["consumed"] == numbers["rejected"] == 0,
                "Init/Reset state has incorrect accounting")
    if tag == "Init":
        require(numbers["capacity"] == arg, "Init capacity differs from its argument")
    else:
        require(numbers["capacity"] == integer(prev["capacity"], 0, U32, "prior capacity"), "capacity changed")


def counter(row, _prev, index):
    require(row["op"] == ("init" if index == 0 else "add"), "counter action differs")
    integer(row["amount"], 0, 10, "counter amount")
    integer(row["value"], 0, 10, "counter value")


def kv(row, prev, index):
    tag, arg = variant(row["last"], ("Init", "Put", "Tick"), "KV action")
    require((tag == "Init") == (index == 0), "KV Init placement differs")
    clock = integer(row["clock"], 0, U32, "clock")
    before = integer(prev["clock"], 0, U32, "prior clock") if prev else 0
    if tag == "Init":
        unit(arg, "KV Init")
    elif tag == "Put":
        fields(arg, ["k", "ttl", "v"], "Put")
        require(type(arg["k"]) is str, "invalid Put key")
        integer(arg["ttl"], 1, U32, "Put ttl")
        integer(arg["v"], *I32, "Put value")
    else:
        before += integer(arg, 0, U32, "Tick delta")
    require(clock == before, "clock differs from recorded action")
    fields(row["active"], ["#set"], "active")
    fields(row["store"], ["#map"], "store")
    active, store = row["active"]["#set"], row["store"]["#map"]
    require(type(active) is list and all(type(key) is str for key in active), "invalid active set")
    require(len(set(active)) == len(active), "duplicate active key")
    require(type(store) is list, "invalid store map")
    keys = set()
    for pair in store:
        require(type(pair) is list and len(pair) == 2 and type(pair[0]) is str, "invalid store entry")
        key, entry = pair
        require(key not in keys, "duplicate store key")
        keys.add(key)
        fields(entry, ["expires_at", "value"], "store entry")
        integer(entry["expires_at"], clock + 1, U32, "expires_at")
        integer(entry["value"], *I32, "store value")
    require(keys == set(active), "active differs from store keys")


VALIDATORS = dict(gate_controller_spec=gate, rate_limiter=limiter, counter=counter, kv_lease=kv)


def validate(document, recording):
    fields(document, ["#meta", "vars", "states"], "ITF envelope")
    meta = document["#meta"]
    pinned = recording.model in ("gate_controller_spec", "rate_limiter")
    names = ["format", "source", "description"]
    if pinned:
        names += ["format-description", "status", "timestamp"]
    fields(meta, names, "ITF metadata")
    require(meta["format"] == "ITF" and meta["source"] == f"specs/{recording.model}.qnt", "ITF format/source differs")
    require(type(meta["description"]) is str and meta["description"], "missing ITF description")
    if pinned:
        status = "violation" if recording.name == "gate_open_above_threshold" else "ok"
        require(meta["format-description"] == FORMAT_URL and meta["status"] == status, "ITF metadata drift")
        require(type(meta["timestamp"]) is int and meta["timestamp"] > 0, "invalid ITF timestamp")
    variables = VARS[recording.model]
    require(document["vars"] == variables, "ITF vars differ")
    rows = document["states"]
    require(type(rows) is list and rows, "empty or missing states")
    for i, row in enumerate(rows):
        fields(row, ["#meta", *variables], f"row {i}")
        fields(row["#meta"], ["index"], f"row {i} metadata")
        index = row["#meta"]["index"]
        require(type(index) is int and index == i, f"row {i}: non-sequential index")
        try:
            VALIDATORS[recording.model](row, rows[i - 1] if i else None, i)
        except Failure as error:
            raise Failure(f"row {i}: {error}") from error


def check_routes(config):
    require(type(config) is dict, "raven.json is not an object")
    archive = "tests/regression"
    for section, wanted in (("skip", SKIPS), ("traces", ROUTES)):
        entries = config.get(section)
        require(type(entries) is dict, f"raven.json has no {section} mapping")
        found = {}
        for path, value in entries.items():
            normalized = os.path.normpath(path.replace("\\", "/"))
            require(path == normalized and not PurePosixPath(path).is_absolute(), f"noncanonical {section} path {path}")
            if (normalized == archive or normalized.startswith(archive + "/")
                    or any(probe.startswith(path + "/") or fnmatchcase(probe, path)
                           for probe in SKIPS.keys() | ROUTES.keys())):
                found[path] = value
        require(found == wanted, f"raven.json {section} archive entries differ: {found!r}")


def inventory(root):
    directory = root / "tests/regression"
    require(directory.resolve(strict=True) == directory and directory.is_dir(), "unsafe regression directory")
    require({p.name for p in directory.iterdir()} == {Path(r.path).name for r in RECORDINGS.values()},
            "regression directory has missing or extra entries")
    check_routes(decode(regular(root / "raven.json")))
    documents = {}
    identities = set()
    for target, recording in RECORDINGS.items():
        path = root / recording.path
        info = path.lstat()
        identity = (info.st_dev, info.st_ino)
        require(identity not in identities, f"{path}: aliased archive input")
        identities.add(identity)
        data = regular(path)
        require(blob(data) == recording.object_id, f"{path}: archive blob drift")
        doc = decode(data)
        validate(doc, recording)
        require(len(doc["states"]) == recording.rows, f"{path}: archive row count drift")
        documents[target] = doc
    return documents
