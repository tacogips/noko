"""Strict, expected-only decoding of the two pinned custody ITF formats."""

from dataclasses import dataclass
from hashlib import sha256
import json
import re
from types import MappingProxyType
from typing import Literal

from custody_types import Cell, Result, Stimulus, Store, Tag, Violations


class InvalidEvidence(ValueError):
    """An input violates the frozen custody reader contract."""


def require(condition, field):
    if not condition:
        raise InvalidEvidence(field)


CORE = "tests/native_completion/services/delivery_custody.qnt"
CASES = "tests/native_completion/services/delivery_custody_cases.qnt"
SAMPLED_SOURCE = (
    "/Users/taco/noko-recovery-20261227-0838.1rUWluyB/finish-20261231/iship95/" + CORE
)
NONE = "none"
N = NONE
U64 = (1 << 64) - 1
FORMAT = "https://apalache-mc.org/docs/adr/015adr-trace.html"
RESULTS = frozenset("skipped ok absent refused unavailable".split())
LABEL_FIELDS = "op edge actor handle source cause shape site selection progress target".split()
EDGE = MappingProxyType({N: 0, "D": 1, "E": 2})
EDGE_NAME = (N, "D", "E")
PARTS = tuple(f"part{i:02}" for i in range(13))
CONTROL = MappingProxyType({
    "origin_effect_control": (32, 32, "D", "wrongObjectConsumption"),
    "cloexec_effect_control": (13, 13, "E", "unsafeExec"),
    "wait_effect_control": (29, 29, "D", "prematureReceive"),
    "veto_effect_control": (61, 61, N, "erroneousMatch"),
    "eof_publication_control": (34, 36, "D", "publicationWithoutCertificate"),
})


@dataclass(frozen=True, slots=True)
class Entry:
    corpus: Literal["sampled", "directed", "control"]
    ordinal: int
    part: str
    name: str
    size: int
    sha256: bytes
    rows: int
    source: str

    def __post_init__(self):
        require(type(self.corpus) is str and self.corpus in ("sampled", "directed", "control"), "corpus")
        require(type(self.ordinal) is int and self.ordinal >= 0, "ordinal")
        require(all(type(v) is str for v in (self.part, self.name, self.source)), "entry strings")
        require(type(self.sha256) is bytes and len(self.sha256) == 32, "entry digest")
        require(type(self.size) is int and type(self.rows) is int and self.size > 0 and self.rows > 0,
                "entry bounds")
        if self.corpus == "sampled":
            require(self.ordinal < 1000 and self.part == "sampled" and self.rows == 97
                    and self.name == f"out_{self.ordinal}.itf.json" and self.source == SAMPLED_SOURCE
                    and self.size <= 1_317_806_817, "sampled entry")
        else:
            require(self.ordinal < 720 and self.source == CASES and self.rows <= 46_049
                    and self.size <= 623_411_828, "directed bounds")
            if self.corpus == "control":
                control = CONTROL.get(self.name.removesuffix(".itf.json"))
                require(control is not None and self.name.endswith(".itf.json")
                        and self.part == "controls" and self.rows == control[1] + 1, "control entry")
            else:
                require(self.part in PARTS and re.fullmatch(r"[A-Za-z0-9_]+_run\.itf\.json", self.name)
                        is not None, "directed entry")


CUTS = MappingProxyType({
    "L": tuple(("select entry60 entry61 freezeL setupProbe allocate configure lift dropW spawn wait "
                "group read eof decode dropR log join exitChecks stack removeL retain receipt outer "
                "pins reader decide unwind").split()),
    "X": tuple(("adopt execCheck freezeX setupProbe allocate configure lift dropW spawn wait group "
                "read eof decode dropR join manifest after removeX parentCheck send dropC exit").split()),
    "Y": tuple("adopt execCheck measure finishY parentCheck send dropC exit".split()),
})
COUNTS = frozenset("matches spawnCount sendCount reapCount receiveCount joinCount".split())


def _dictionary():
    fields = {}

    def add(prefix, names, values, *, initial=N, allow_none=True):
        for name in names.split():
            fields[(*prefix, name)] = (initial, frozenset(values.split()) | ({N} if allow_none else set()))

    g = ("global", N)
    add(g, "route", "armed legacy uncontrolled")
    add(g, "entry60 entry61", "free occupied error")
    add(g, "disposition", "pending legacy match refused unavailable", initial="pending", allow_none=False)
    add(g, "containment", "pending assured lost", initial="pending", allow_none=False)
    add(g, "matches", "0 1", initial="0", allow_none=False)
    add(g, "approval exportRoots measurement log retained", "A")
    add(g, "forwarded", "A B")
    add(g, "manifest after", "yes failed skipped")
    add(g, "cleanupError exitChecks finishY logDrain outer pins reader receipt removedL removedX "
        "retention stack unavailable veto", "yes")
    add(g, "firstFailure", "failed")
    for owner, cuts in CUTS.items():
        add((owner, N), "cancelled dead failed inputs", "yes")
        add((owner, N), "stopping", "" if owner == "L" else "yes")
        add((owner, N), "cut", " ".join((*cuts, "terminal" if owner == "L" else "done")),
            initial="select" if owner == "L" else N, allow_none=owner != "L")
    for edge in ("E", "D"):
        e = (edge, N)
        add(e, "setup", "free occupied error")
        add(e, "creator childBirth popen pipe groupBirth adoptParent waited", "A")
        add(e, "spawnSample adoptSample", "B")
        add(e, "writerOrigin parentSample receiveObject receiveSource decodedSource pending joinedSource", "A B")
        add(e, "spawnPass", "sole")
        add(e, "childState", "registered exited reaped unknown")
        add(e, "kernelStatus status", "zero nonzero signal")
        add(e, "spawnCount sendCount reapCount receiveCount joinCount", "0 1", initial="0", allow_none=False)
        add(e, "adopted execProtected onwardAttempt ready fullWrite ioObserved eof streamAccepted decoded "
            "readerReleased joined drained drainDebt transferDebt waitDebt stopSent", "yes")
        add(e, "stray", "open gone")
        add(e, "stream", "one maximum prefix" + (" foreign-valid" if edge == "E" else ""))
        add(e, "streamSource", "A B" if edge == "E" else "A")
        add(e, "readShape", "one maximum prefix extra malformed other-kind foreign-valid empty")
        add(e, "readProgress", "partial complete overflow")
        add(e, "frameGate", "real withoutEOF" if edge == "D" else "real")
        for handle in "RWTC":
            h = (edge, handle)
            add(h, "life", "owned released close-uncertain process-lost")
            add(h, "number", "free original replacement", initial="free", allow_none=False)
            add(h, "nonblocking cloexec attempted", "yes")
            add(h, "closePhase", "settled uncertain")
            if handle in "RW":
                add(h, "landing", "slot60 slot61")
            elif handle == "T":
                add(h, "landing", "differentNumber")
    require(len(fields) == 197, "reader tag dictionary size")
    return MappingProxyType(fields)


DICTIONARY = _dictionary()
TAGS = tuple(sorted(DICTIONARY))
INITIAL = tuple((tag, (DICTIONARY[tag][0], N, N)) for tag in TAGS)
FIRST_FAILURE = ("global", N, "firstFailure")
DISPOSITION = ("global", N, "disposition")


def label(op, edge=N, actor=N, *, handle=N, source=N, cause=N, shape=N,
          site=None, selection=N, progress=N, target=N):
    return op, edge, actor, handle, source, cause, shape, op if site is None else site, selection, progress, target


INIT = label("init", site=N)


def _alphabet():
    """Transcribe request inputs and their first-capture pairs from C."""
    inputs = {}

    def add(i, failure=None):
        inputs[i] = failure

    def faults(i, targets, causes, *, source=None):
        for target in targets.split():
            for cause in causes.split():
                row = (*i[:4], "B" if cause == "mismatch" else (source or i[4]),
                       cause, *i[6:10], target)
                add(row, cause)

    def facts(op, actor, targets, causes, *, source=N, normal=True, guarded=True):
        i = label(op, actor=actor, source=source)
        if normal:
            add(i, "checkError" if guarded else None)
        faults(i, targets, causes)

    add(INIT)
    for route in ("armed", "legacy", "uncontrolled"):
        add(label("select", actor="L", selection=route))
    for slot in ("60", "61"):
        for cause in (N, "occupied" + slot, "probeError"):
            add(label("entryProbe", actor="L", site="entry" + slot, cause=cause, target="slot" + slot),
                None if cause == N else cause)

    facts("freezeL", "L", "selector approvalIdentity approvalBytes HEAD preparedPair tools drivers commandOutput "
          "commandIdentity commandDigest WORK evidenceDirectory icon", "mismatch checkError", source="A")
    facts("freezeX", "X", "sourceIdentity toolchainIdentity toolchainPath sourceBefore toolchainBefore appleManifest argv",
          "mismatch checkError", source="A")
    facts("measure", "Y", "command wrapper runPath callerRunIds pidGroup fiveHeldFds configuration icon emaki "
          "hako-sqlite http-tls soko sidecarA sidecarB", "mismatch checkError syncError", source="A")
    facts("finishY", "Y", "journey tallies finishObservations finalChecks runClose executableClose marker recordsEmit",
          "mismatch checkError cleanupError syncError", source="A")
    facts("manifest", "X", "appleManifest", "mismatch checkError", source="A", guarded=False)
    facts("after", "X", "sourceName toolchainName sourceAfter toolchainAfter", "mismatch checkError", source="A")
    facts("removeX", "X", "heldCloses temporaryDirectory", "cleanupError checkError")
    add(label("removeX", actor="X", source="B"), "checkError")
    facts("log", "L", "heldLog namedLog drain sync close readback sidecarA sidecarB sha256 logCap lineCap",
          "mismatch checkError syncError closeError", source="A")
    facts("exitChecks", "L", "exitHead aliases signal heldInputs", "mismatch checkError", guarded=False)
    facts("stack", "L", "rechecks releaseOrder", "cleanupError checkError closeError closeInterrupted")
    facts("removeL", "L", "scratch exportScratch bin", "cleanupError checkError")
    facts("retain", "L", "exclusive writes sync close readback candidateCap", "mismatch checkError syncError closeError",
          source="A")
    facts("receipt", "L", "receipt logs", "incomplete mismatch checkError")
    facts("outer", "L", "exit", "nonzero signal checkError", guarded=False)
    facts("pins", "L", "coordinatorPins teardown", "mismatch checkError lostContainment", source="A")
    facts("reader", "L", "LOG ANCHORS", "readerRefusal readerUnavailable mismatch checkError")
    for outcome in ("zero", "nonzero"):
        add(label("manifest", actor="X", source="A", target="cleanup/" + outcome))
    add(label("after", actor="X", source="A", target="cleanup/zero"))
    add(label("manifest", actor="X", site="unwind", target="signal"))
    for outcome in ("nonzero", "signal"):
        add(label("after", actor="X", site="unwind", target=outcome))
    add(label("decide", actor="L"), "checkError")
    for target in ("confirmed", "lost", "unavailable", "cleanupError"):
        add(label("decide", actor="L", site="unwind", target=target))
    add(label("idle", site="terminal"))
    add(label("decisionProbe", actor="L", site="terminal"))
    for actor, cuts in CUTS.items():
        add(label("release", actor=actor, site="unwind", target="protectedInputs"))
        for site in cuts:
            alternatives = (("cancel", "cancelled", "decision/before"),) if site == "decide" else (
                ("cancel", "cancelled", "signal"), ("die", "death", "process"),
                ("lose", "lostContainment", "boundary"))
            for op, cause, target in alternatives:
                add(label(op, actor=actor, site=site, cause=cause, target=target), cause)

    for e, p, c, slot, signal in (("E", "L", "X", "60", "TERM"), ("D", "X", "Y", "61", "KILL")):
        for cause in (N, "occupied" + slot, "probeError"):
            add(label("setupProbe", e, p, cause=cause, target="slot" + slot), None if cause == N else cause)
        allocate = label("allocate", e, p)
        add(allocate)
        faults(allocate, "pipe/before", "limit pipeError interruptedBefore")
        faults(allocate, "pipe/after", "interruptedAfter")
        add(label("configure", e, p), "checkError")
        for ref in "RW":
            faults(label("allocate", e, p, handle=ref), "slot60 slot61", "reservedEnd")
            faults(label("configure", e, p, handle=ref), "setNonblocking verifyNonblocking verifyCloexec", "flagsError")
        lift = label("lift", e, p, handle="T")
        add(lift, "checkError")
        faults(lift, "duplicate/before", "liftError limit interruptedBefore")
        faults(lift, "duplicate/differentNumber", "wrongLift")
        faults(lift, "duplicate/after", "interruptedAfter")
        spawn = label("spawn", e, p, handle="T", source="A")
        add(spawn, "checkError")
        faults(label("spawn", e, p, handle="T"), "creation/before", "spawnError interruptedBefore")
        faults(spawn, "creation/after", "interruptedAfter")
        for target, cause in (("childBirth", "changedBirth"), ("childGroup", "changedGroup"),
                              ("childParent", "wrongParent")):
            faults(spawn, target, cause, source="B")
        faults(spawn, "physicalInterpreter argv env cwd log", "checkError", source="B")
        adopt = label("adopt", e, c, handle="C", source="A")
        add(adopt, "checkError")
        add(label("adopt", e, c, handle="C", source="A", cause="missingCloexec", target="verifyCloexec"))
        add(label("adopt", e, c, handle="C", cause="missing", target="slot" + slot))
        for cause, targets in (
            ("badFlags", "writeOnly nonblocking"), ("badType", "fifo"),
            ("badScript", "script physicalInterpreter"), ("badOperands", "operands environment"),
            ("wrongParent", "immediateParent"), ("wrongChild", "child"), ("wrongPipe", "writerOrigin"),
            ("changedBirth", "parentBirth"), ("changedGroup", "parentGroup childGroup"),
        ):
            faults(adopt, targets, cause, source="B")
        execute = label("execCheck", e, c, handle="C")
        add(execute, "checkError")
        faults(execute, "passSet", "onward")
        parent = label("parentCheck", e, c, handle="C", source="A")
        add(parent, "checkError")
        for target, cause in (("immediateParent", "wrongParent"), ("birth", "changedBirth"),
                              ("group", "changedGroup"), ("physicalInterpreter", "badScript")):
            faults(parent, target, cause, source="B")
        for shape in ("one", "maximum", "foreign-valid") if e == "E" else ("one", "maximum"):
            add(label("send", e, c, handle="C", source="A", shape=shape), "checkError")
        for target, causes in (("before", "lostWriter expired"), ("after", "expired"),
                               ("write", "zeroWrite shortWrite wouldBlock brokenPipe interruptedIO")):
            faults(label("send", e, c, handle="C", source="A", shape=N if target == "before" else "one"),
                   target, causes)
        for status in ("zero", "nonzero", "signal"):
            add(label("exit", e, c, source="A", target=status))
            for op, site in (("wait", "wait"), ("reap", "unwind")):
                add(label(op, e, p, source="A", site=site, target=status))
                add(label(op, e, p, source="A", site=site, cause="waitGap", target=status))
                add(label(op, e, p, source="A", site=site, target="publish/" + status))
            add(label("group", e, p, source="A", target=status + "/assured"),
                None if status == "zero" else status)
        for status in ("nonzero", "signal"):
            add(label("exit", e, c, source="A", site="unwind", target="cleanup/" + status))
        faults(label("wait", e, p, source="A"), "before", "interruptedWait waitError")
        faults(label("group", e, p, source="A"), "groupLifetime", "groupAlive lostContainment")
        faults(label("group", e, p, source="B"), "groupLifetime", "reusedPid")
        for shape in ("one", "maximum", "prefix", "extra", "malformed", "other-kind", "foreign-valid"):
            cause = "substituted" if shape == "foreign-valid" else N
            for progress in ("complete", "partial"):
                add(label("read", e, p, handle="R", source="A", shape=shape, progress=progress, cause=cause),
                    "checkError" if cause == N else cause)
        if e == "E":
            add(label("read", e, p, handle="R", source="A", shape="foreign-valid", progress="complete"), "checkError")
        add(label("read", e, p, handle="R", source="A", shape="extra", progress="overflow", target="capPlusOne"),
            ("badFrame", "checkError"))
        for site in ("read", "readContinuation"):
            read = label("read", e, p, handle="R", source="A", site=site)
            faults(read, "read", "readError interruptedIO wouldBlock")
            faults(read, "before after", "expired")
        for shape in ("one", "maximum"):
            add(label("read", e, p, handle="R", source="B", cause="wrongObject", shape=shape, progress="complete"),
                "wrongObject")
            add(label("read", e, p, handle="R", source="A", site="exit", shape=shape, progress="complete"),
                "checkError")
        add(label("eof", e, p, handle="R", target="positiveRead"))
        add(label("eof", e, p, handle="R", site="read", target="positiveRead"))
        faults(label("eof", e, p, handle="R"), "positiveRead", "wouldBlock missingEOF")
        for shape in ("one", "maximum", "foreign-valid"):
            add(label("decode", e, p, handle="R", shape=shape), "checkError")
        for shape in ("empty", "prefix", "extra", "malformed", "other-kind"):
            faults(label("decode", e, p, handle="R", shape=shape), "exactFrame", "badFrame")
        join = label("join", e, p, source="A")
        add(join, "checkError")
        add(label("join", e, p, source="B", target="locallyEqual"), "checkError")
        faults(label("join", e, p, source="B"), "heldFacts", "substituted")
        facts_join = "deliveryPid group heldIds toolchainPath command WORK" if e == "D" else (
            "approved exported measured command WORK sidecars log")
        faults(join, facts_join, "mismatch checkError")
        for ref in "RWTC":
            actor = c if ref == "C" else p
            for op, site in (("drop" + ref, "drop" + ref), ("release", "unwind")):
                for cause in (N, "closeError", "closeInterrupted"):
                    add(label(op, e, actor, handle=ref, site=site, cause=cause), None if cause == N else cause)
            add(label("release", e, actor, handle=ref, site="unwind", cause="death", target="processLost"))
            add(label("reuse", e, actor, handle=ref, site="release", source="B", cause="reusedNumber",
                      target="number"))
            add(label("repeat", e, actor, handle=ref, site="release", source="B", cause="staleUse",
                      target="number"), "staleUse")
        for site in ("spawn", "send", "wait", "read", "join"):
            add(label("repeat", e, c if site == "send" else p, site=site, source="A", cause="duplicate"),
                "duplicate")
        for cause in ("strayOpen", "strayGone"):
            add(label("leak", e, c, handle="C", site="dropC", source="B", cause=cause, target="writer"))
        add(label("stop", e, p, site="unwind", source="A", target=signal))
        add(label("cancel", e, c, site="unwind", source="A", cause="cancelled", target="delivered/" + signal),
            "cancelled")
        add(label("drain", e, p, site="unwind", source="A", target="assured"))
        add(label("reap", e, p, site="unwind", source="B", cause="waitError", target="ownerUnavailable"), "waitError")
        add(label("discard", e, p, site="unwind", target="pendingValue"))
        add(label("discard", e, site="unwind", target="lostCustody"))
    return MappingProxyType({
        i: () if failure is None else (failure,) if type(failure) is str else failure
        for i, failure in inputs.items()
    })


ALPHABET = _alphabet()
FAILURES = frozenset((i[7], cause) for i, causes in ALPHABET.items() for cause in causes)


def wire_label(stimulus):
    require(type(stimulus) is Stimulus and type(stimulus.edge) is int and 0 <= stimulus.edge <= 2, "stimulus edge")
    fields = tuple(EDGE_NAME[stimulus.edge] if k == "edge" else getattr(stimulus, k) for k in LABEL_FIELDS)
    require(all(type(v) is str and v for v in fields) and fields in ALPHABET, "stimulus tuple")
    return fields


def check_store(store, *, full):
    require(type(store) is tuple and (not full or len(store) == len(TAGS)), "store length/type")
    prior = None
    for pair in store:
        require(type(pair) is tuple and len(pair) == 2, "store pair")
        tag, cell = pair
        require(all(type(v) is tuple and len(v) == 3 and all(type(a) is str for a in v)
                    for v in pair), "store triple")
        require(tag in DICTIONARY and (prior is None or prior < tag), "store tag/order")
        prior = tag
        require(cell[0] in DICTIONARY[tag][1], "cell atom")
        if tag == FIRST_FAILURE and cell[0] == "failed":
            require(cell[1:] in FAILURES, "first failure pair")
        else:
            require(cell[1:] == (N, N), "cell padding")


VIOLATIONS = frozenset((v[2], v[3]) for v in CONTROL.values())


def check_violations(violations):
    require(type(violations) is frozenset and all(
        type(v) is tuple and len(v) == 2 and all(type(s) is str for s in v) and v in VIOLATIONS
        for v in violations), "violation set")


@dataclass(frozen=True, slots=True)
class Expected:
    index: int
    state: Store
    last: Stimulus
    result: Result
    violations: Violations
    dispatchError: bool

    def __post_init__(self):
        require(type(self.index) is int and 0 <= self.index <= U64, "expected index")
        check_store(self.state, full=True)
        last = wire_label(self.last)
        require(type(self.result) is str and self.result in RESULTS, "result")
        check_violations(self.violations)
        require(self.dispatchError is False, "dispatch error")
        if self.index == 0:
            require(last == INIT and self.state == INITIAL and self.result == "skipped"
                    and not self.violations, "initial row")
        else:
            require(last != INIT, "repeated init")


def _object(pairs):
    seen = set()
    for key, _ in pairs:
        require(key not in seen, "duplicate JSON member")
        seen.add(key)
    return dict(pairs)


def _integer(text):
    require(not text.startswith("-") and len(text) <= 20, "metadata integer range")
    value = int(text)
    require(value <= U64, "metadata integer range")
    return value


def _reject_number(_):
    raise InvalidEvidence("noninteger JSON number")


# Match entire quoted tokens so brackets in strings never affect the bound.
_TOKENS = re.compile(r'"(?:[^"\\]|\\.)*"|[\[\]{}]', re.DOTALL)


def strict_json(raw):
    require(type(raw) is bytes, "JSON bytes")
    try:
        source = raw.decode("utf-8", errors="strict")
        depth = 0
        for match in _TOKENS.finditer(source):
            token = match[0]
            if token[0] == '"':
                if "\\u" in token:
                    json.loads(token).encode("utf-8", errors="strict")
            elif token in ("[", "{"):
                depth += 1
                require(depth <= 32, "JSON nesting limit")
            else:
                depth -= 1
                require(depth >= 0, "JSON unmatched container")
        return json.loads(source, object_pairs_hook=_object, parse_int=_integer,
                          parse_float=_reject_number, parse_constant=_reject_number)
    except (UnicodeError, json.JSONDecodeError, RecursionError) as exc:
        raise InvalidEvidence("invalid JSON encoding") from exc


def members(value, keys):
    require(type(value) is dict and value.keys() == set(keys.split()), "JSON members " + keys)
    return value


def _tuple(value, length):
    atoms = members(value, "#tup")["#tup"]
    require(type(atoms) is list and len(atoms) == length and all(type(s) is str and s for s in atoms),
            "tuple atoms")
    return tuple(atoms)


def _state(value):
    pairs = members(value, "#map")["#map"]
    require(type(pairs) is list and len(pairs) == len(TAGS), "map size")
    found = {}
    for pair in pairs:
        require(type(pair) is list and len(pair) == 2, "map pair")
        tag = _tuple(pair[0], 3)
        require(tag not in found, "duplicate map tag")
        found[tag] = _tuple(pair[1], 3)
    return tuple(sorted(found.items()))


def _row(value, index, sampled):
    row = members(value, "#meta machine")
    meta = members(row["#meta"], "index diagnostics" if sampled else "index")
    require(type(meta["index"]) is int and meta["index"] == index, "state index")
    if sampled:
        require(meta["diagnostics"] == "[]", "state diagnostics")
    machine = members(row["machine"], "tag value")
    require(machine["tag"] == "Full", "machine variant")
    full = members(machine["value"], "state last result violations dispatchError")
    raw_last = members(full["last"], " ".join(LABEL_FIELDS))
    atoms = tuple(raw_last[k] for k in LABEL_FIELDS)
    require(all(type(s) is str and s for s in atoms) and atoms in ALPHABET, "stimulus tuple")
    violations = members(full["violations"], "#set")["#set"]
    require(type(violations) is list, "set representation")
    items = [_tuple(v, 2) for v in violations]
    require(len(set(items)) == len(items), "duplicate violation")
    return Expected(index, _state(full["state"]), Stimulus(atoms[0], EDGE[atoms[1]], *atoms[2:]),
                    full["result"], frozenset(items), full["dispatchError"])


def _setup(edge, parent, child, slot):
    return (
        label("setupProbe", edge, parent, target=slot), label("allocate", edge, parent),
        label("configure", edge, parent), label("lift", edge, parent, handle="T"),
        label("dropW", edge, parent, handle="W"), label("spawn", edge, parent, handle="T", source="A"),
        label("dropT", edge, parent, handle="T"), label("adopt", edge, child, handle="C", source="A"),
        label("execCheck", edge, child, handle="C"),
    )


def _return(edge, parent, child):
    return (
        label("parentCheck", edge, child, handle="C", source="A"),
        label("send", edge, child, handle="C", source="A", shape="one"),
        label("dropC", edge, child, handle="C"),
        label("exit", edge, child, source="A", target="zero"),
        label("wait", edge, parent, source="A", target="zero"),
        label("group", edge, parent, source="A", target="zero/assured"),
        label("read", edge, parent, handle="R", source="A", shape="one", progress="complete"),
        label("eof", edge, parent, handle="R", target="positiveRead"),
        label("decode", edge, parent, handle="R", shape="one"),
        label("dropR", edge, parent, handle="R"),
    ) + ((label("log", actor="L", source="A"),) if edge == "E" else ()) + (
        label("join", edge, parent, source="A"),
    )


def _control_scripts():
    boot = (label("select", actor="L", selection="armed"),
            label("entryProbe", actor="L", site="entry60", target="slot60"),
            label("entryProbe", actor="L", site="entry61", target="slot61"),
            label("freezeL", actor="L", source="A"))
    d = _return("D", "X", "Y")
    clean = (boot + _setup("E", "L", "X", "slot60") + (label("freezeX", actor="X", source="A"),)
             + _setup("D", "X", "Y", "slot61")
             + (label("measure", actor="Y", source="A"), label("finishY", actor="Y", source="A"))
             + d + (label("manifest", actor="X", source="A"), label("after", actor="X", source="A"),
                    label("removeX", actor="X")) + _return("E", "L", "X")
             + tuple(label(op, actor="L", source="A" if op in ("retain", "pins") else N)
                     for op in "exitChecks stack removeL retain receipt outer pins reader decide".split()))
    return MappingProxyType({
        "origin": (INIT,) + clean[:31] + (
            label("read", "D", "X", handle="R", source="B", shape="one", progress="complete", cause="wrongObject"),),
        "cloexec": (INIT,) + clean[:11] + (
            label("adopt", "E", "X", handle="C", source="A", cause="missingCloexec", target="verifyCloexec"),
            label("execCheck", "E", "X", handle="C")),
        "wait": (INIT,) + clean[:28] + (
            label("read", "D", "X", handle="R", source="A", shape="one", progress="complete", site="exit"),),
        "veto": (INIT,) + clean[:59] + (
            label("cancel", actor="L", site="decide", cause="cancelled", target="decision/before"),
            label("decide", actor="L")),
        "eof": (INIT,) + clean[:27] + (
            label("leak", "D", "Y", handle="C", source="B", site="dropC", cause="strayOpen", target="writer"),
        ) + clean[27:32] + (
            label("eof", "D", "X", handle="R", cause="wouldBlock", target="positiveRead"),
        ) + d[8:10],
    })


CONTROL_SCRIPTS = _control_scripts()


def _check_control(rows, stem):
    first, last, edge, monitor = CONTROL[stem]
    family = stem.split("_")[0]
    require(tuple(wire_label(row.last) for row in rows) == CONTROL_SCRIPTS[family], "control labels")
    require(rows[first].result == "ok", "control effect result")
    effects = {
        "origin": ((("D", N, "receiveObject"), "B"), (("D", N, "reapCount"), "1")),
        "cloexec": ((("E", N, "execProtected"), "yes"), (("E", "C", "cloexec"), N)),
        "wait": ((("D", N, "receiveCount"), "1"), (("D", N, "reapCount"), "0")),
        "veto": ((DISPOSITION, "match"), (("global", N, "matches"), "1")),
        "eof": ((("D", N, "frameGate"), "withoutEOF"), (("D", N, "streamAccepted"), "yes"),
                (("D", N, "stray"), "open"), (("D", N, "eof"), N)),
    }
    for row in rows[first:last + 1]:
        state = dict(row.state)
        require(row.violations == frozenset(((edge, monitor),)), "control singleton")
        require(row.result == "ok" and all(state[tag][0] == atom for tag, atom in effects[family]),
                "control effect cells")
        require(state[DISPOSITION][0] == ("match" if family == "veto" else "pending"), "control disposition")
    if family == "eof":
        require(dict(rows[35].state)[("D", N, "decoded")][0] == "yes"
                and dict(rows[36].state)[("D", N, "pending")][0] == "A"
                and dict(rows[36].state)[("D", N, "readerReleased")][0] == "yes", "EOF control suffix")
    elif family == "veto":
        before = dict(rows[first - 1].state)
        require(rows[first - 1].result == "refused" and before[("L", N, "cancelled")][0] == "yes"
                and before[("global", N, "veto")][0] == "yes"
                and before[DISPOSITION][0] == "pending", "veto control precondition")
    for row in rows[:first]:
        require(not row.violations, "early control violation")


def check_twin(control, twin, stem):
    first = CONTROL[stem][0]
    require(len(twin) == first + 33, "twin cleanup tail length")
    require(control[:first] == twin[:first] and control[first].last == twin[first].last
            and twin[first].result == "refused", "control twin prefix/refusal")
    require(not any(row.violations for row in twin), "twin violations")
    require(dict(twin[-1].state)[DISPOSITION][0] in ("refused", "unavailable"), "twin terminal")


def decode(raw: bytes, entry: Entry) -> tuple[Expected, ...]:
    """Check the exact entry bytes, then decode ordered, closed-schema rows."""
    require(type(entry) is Entry, "entry type")
    entry.__post_init__()
    require(type(raw) is bytes and len(raw) == entry.size and sha256(raw).digest() == entry.sha256,
            "trace length/digest")
    sampled = entry.corpus == "sampled"
    root = members(strict_json(raw), "#meta vars states params loop" if sampled else "#meta vars states")
    require(root["vars"] == ["machine"], "trace variables")
    if sampled:
        require(root["params"] == [] and root["loop"] is None, "sampled params/loop")
    # The raw digest pins the complete original header, including timestamp and
    # description. The Rust encoder may serialize its empty variable type map.
    meta = root["#meta"]
    keys = "format format-description source description status timestamp"
    if sampled and type(meta) is dict and "varTypes" in meta:
        keys += " varTypes"
        require(type(meta["varTypes"]) is dict and not meta["varTypes"], "empty variable types")
    members(meta, keys)
    require(meta["format"] == "ITF" and meta["format-description"] == FORMAT
            and meta["source"] == entry.source and meta["status"] == "ok" and type(meta["timestamp"]) is int
            and type(meta["description"]) is str and meta["description"].startswith(
                "Created by Quint (Rust version) on " if sampled else "Created by Quint on "), "trace header")
    require(type(root["states"]) is list and len(root["states"]) == entry.rows, "state count")
    rows = []
    previous = dict(INITIAL)
    for index, value in enumerate(root["states"]):
        try:
            row = _row(value, index, sampled)
            state = dict(row.state)
            if not (entry.corpus == "control" and entry.name == "eof_publication_control.itf.json" and index >= 34):
                require(state[("D", N, "frameGate")][0] != "withoutEOF", "unapproved EOF gate")
            require(entry.corpus == "control" or not row.violations, "ordinary violations")
            for tag in TAGS:
                if tag[2] in COUNTS:
                    require(state[tag][0] >= previous[tag][0], "counter regressed")
            first = state[FIRST_FAILURE]
            if previous[FIRST_FAILURE][0] == "failed":
                require(first == previous[FIRST_FAILURE], "changed first failure")
            elif first[0] == "failed":
                stimulus = wire_label(row.last)
                require(first[1] == stimulus[7] and first[2] in ALPHABET[stimulus]
                        and row.result in ("refused", "unavailable"), "first failure stimulus")
            rows.append(row)
            previous = state
        except InvalidEvidence as exc:
            raise InvalidEvidence(f"{entry.name} row {index}: {exc}") from exc
    if entry.corpus == "control":
        _check_control(rows, entry.name.removesuffix(".itf.json"))
    return tuple(rows)
