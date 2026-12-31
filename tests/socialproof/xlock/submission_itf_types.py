"""Closed ITF schema for the approved one-approval X submission model."""

from dataclasses import dataclass, fields
import json
import re


class TraceError(ValueError):
    """A retained input failed validation. Messages contain schema labels only."""


def require(condition, label):
    if not condition:
        raise TraceError(label)


def read_json(data):
    def object_pairs(pairs):
        result = {}
        for key, value in pairs:
            require(key not in result, "duplicate JSON member")
            result[key] = value
        return result

    def invalid_constant(_):
        raise TraceError("nonfinite JSON number")

    try:
        return json.loads(data.decode("utf-8"), object_pairs_hook=object_pairs,
                          parse_constant=invalid_constant)
    except TraceError:
        raise
    except (ValueError, RecursionError):
        raise TraceError("invalid ITF JSON") from None


def members(value, keys, label):
    require(type(value) is dict and value.keys() == set(keys.split()), label)
    return value


def boolean(value, label):
    require(type(value) is bool, label)
    return value


def integer(value, low, high, label):
    require(type(value) is int and low <= value <= high, label)
    return value


def bigint(value, low, high, label):
    encoded = members(value, "#bigint", label)["#bigint"]
    require(type(encoded) is str and re.fullmatch(r"0|-?[1-9][0-9]{0,2}", encoded),
            label)
    return integer(int(encoded), low, high, label)


def choice(value, options, label):
    require(type(value) is str and value in options, label)
    return value


def items(value, length, label):
    require(type(value) is list and len(value) == length, label)
    return value


FIXTURES = frozenset("absent safe unsafe symlink disposable".split())
CUTS = ("beforeConsume", "afterConsume", "afterAction", "afterClaim",
        "beforeWire", "afterWire", "beforeReceipt", "afterReceipt")
CLOCKS = ("fresh", "phaseAuth", "wireAuth", "send")
READ_SLOTS = {"readApply": 0, "readStatus": 0, "readUnusedAction": 1,
              "readAction": 1, "readClaim": 2, "readReceipt": 3}
WRITE_STAGES = ("consume", "writeAction", "writeClaim", "writeReceipt")
SYNC_STAGES = ("syncConsumed", "syncAction", "syncClaim", "syncReceipt")
AUTH_SITES = ("actionAuth", "publishAuth", "returnAuth")
FD_STAGES = frozenset((*WRITE_STAGES, *SYNC_STAGES, *CUTS, *CLOCKS, *AUTH_SITES,
                       *"""validate flock cleanup files resource resourceClose awaitReply
                           release done""".split()))
STAGES = FD_STAGES | frozenset(READ_SLOTS) | frozenset("""
    idle crashed applyPreview statusPreview readReturn scanLive directory exclusive lookup
""".split())
REJECTION_CAUSES = frozenset("unsafe metadataIO EIO EWOULDBLOCK unprovedConflict".split())
CAUSES = REJECTION_CAUSES | frozenset((*CLOCKS, *CUTS, *AUTH_SITES, *"""
    applyPreview statusPreview wrongConfirmation consumed:invalid consumed:uncertain missing
    verified invalid io unrelated readReceipt:verified readReceipt:unrelated readClaim:unrelated
    statusLiveness statusRight directoryUnsafe exclusive:ENOENT exclusive:EIO lookup:EIO
    lookup:ELOOP lookup:ENOENT Busy cleanupCloseIO files resource resourceClose staleMissing
    exists partial openIO payloadSyncIO recordCloseIO directorySyncIO releaseIO
""".split(), ""))
CATEGORY = ("Unknown", "Denied", "Unsent", "Complete")
RECORD = ("missing", "partial", "full", "durable")


@dataclass(frozen=True)
class Input:
    op: str
    actor: int
    value: str
    slot: int
    wall: int
    tick: int
    ok: bool


@dataclass(frozen=True)
class Result:
    category: str
    phase: int
    durable: bool
    selected: bool


@dataclass(frozen=True)
class Caller:
    stage: str
    dir: int
    fd: int
    hold: str
    cause: str
    result: Result
    again: bool


@dataclass(frozen=True)
class State:
    attempts: int
    callers: tuple[Caller, ...]
    consumer: int
    creator: int
    host: bool
    hostPublished: bool
    leaf: str
    nestedParent: int
    peer: str
    records: tuple[str, ...]
    reply: str
    sender: int


INITIAL_INPUT = Input("init", 0, "", -1, 0, 0, False)
IDLE = Caller("idle", 0, 0, "none", "", Result("Unknown", 0, False, False), False)
INITIAL_STATE = State(0, (IDLE,) * 3, 0, 0, False, False, "unconfigured", 0, "",
                      ("missing",) * 4, "", 0)

INPUT_VALUES = {
    "init": ("",),
    "fixture": FIXTURES,
    "enter": ("apply", "status"),
    "nest": ("apply",),
    "preview": ("apply", "status", "wrongConfirmation"),
    "scanLive": ("",),
    "statusReturn": ("allowed", "denied"),
    "directory": ("pinned", "unsafe"),
    "exclusive": ("created", "EEXIST", "ENOENT", "EIO"),
    "disappear": ("fixture",),
    "lookup": ("opened", "ELOOP", "ENOENT", "EIO"),
    "validate": ("verified", "unsafe", "metadataIO"),
    "flock": ("held", "EWOULDBLOCK", "unprovedConflict", "EIO"),
    "closeRejected": REJECTION_CAUSES,
    "files": ("ready", "unready"),
    "observe": ("matched", "lost", "ambiguous"),
    "resource": ("ok", "io"),
    "resourceClose": ("ok", "io"),
    "write": ("full", "partial", "openIO", "exists"),
    "sync": ("durable", "payloadSyncIO", "recordCloseIO", "directorySyncIO"),
    "release": ("ok", "ioClosed", "ioUncertain"),
    "crash": FD_STAGES,
    "hostCommit": ("published",),
    **dict.fromkeys(READ_SLOTS, ("missing", "invalid", "verified", "io", "unrelated")),
    **dict.fromkeys(CUTS, ("continue", "stop")),
    **dict.fromkeys((*CLOCKS, *AUTH_SITES), ("allowed", "denied")),
}

CLOCK_SAMPLES = frozenset(((299, 299), (300, 299), (301, 301), (-1, 299),
                           (299, -1), (299, 300)))


def decode_input(value):
    row = members(value, "op actor value slot wall tick ok", "Input members")
    op = choice(row["op"], INPUT_VALUES, "Input.op")
    text = choice(row["value"], INPUT_VALUES[op], "Input.value")
    actor = bigint(row["actor"], 0, 3, "Input.actor")
    slot = bigint(row["slot"], -1, 3, "Input.slot")
    wall = bigint(row["wall"], -1, 301, "Input.wall")
    tick = bigint(row["tick"], -1, 301, "Input.tick")
    ok = boolean(row["ok"], "Input.ok")
    if op in ("init", "fixture"):
        require(actor == 0, "Input global actor")
    elif op in ("enter", "nest", "crash", "hostCommit"):
        require(actor in (1, 2), "Input independent actor")
    else:
        require(actor != 0, "Input caller actor")

    if op in ("write", "sync"):
        require(slot in range(4), "Input publication slot")
    else:
        expected_slot = 1 if op in ("resource", "resourceClose") else READ_SLOTS.get(op, -1)
        require(slot == expected_slot, "Input operation slot")

    if op in CLOCKS:
        require((wall, tick) in CLOCK_SAMPLES, "Input clock sample")
        require(text == "allowed" or (op != "fresh" and (wall, tick) == (299, 299)),
                "Input clock authorization sample")
    elif op == "enter":
        require(wall == tick and wall in (299, 301), "Input entry clock")
    elif op == "nest":
        require(wall == tick == 299, "Input nested clock")
    else:
        require(wall == tick == 0, "Input unused clock")
    require(not ok or (op in ("preview", "closeRejected", "scanLive")
                       and text != "wrongConfirmation"), "Input unexpected ok")
    return Input(op, actor, text, slot, wall, tick, ok)


def decode_caller(value):
    row = members(value, "stage dir fd hold cause result again", "Caller members")
    result = members(row["result"], "category phase durable selected", "Result members")
    return Caller(
        choice(row["stage"], STAGES, "Caller.stage"),
        bigint(row["dir"], 0, 1, "Caller.dir"),
        bigint(row["fd"], 0, 1, "Caller.fd"),
        choice(row["hold"], ("none", "live", "uncertain"), "Caller.hold"),
        choice(row["cause"], CAUSES, "Caller.cause"),
        Result(choice(result["category"], CATEGORY, "Result.category"),
               bigint(result["phase"], 0, 1, "Result.phase"),
               boolean(result["durable"], "Result.durable"),
               boolean(result["selected"], "Result.selected")),
        boolean(row["again"], "Caller.again"),
    )


def decode_state(value):
    row = members(value, """attempts callers consumer creator host hostPublished leaf
                            nestedParent peer records reply sender""", "State members")
    return State(
        bigint(row["attempts"], 0, 1, "State.attempts"),
        tuple(decode_caller(c) for c in items(row["callers"], 3, "State.callers")),
        bigint(row["consumer"], 0, 2, "State.consumer"),
        bigint(row["creator"], 0, 2, "State.creator"),
        boolean(row["host"], "State.host"),
        boolean(row["hostPublished"], "State.hostPublished"),
        choice(row["leaf"], FIXTURES | {"unconfigured", "vanished"}, "State.leaf"),
        bigint(row["nestedParent"], 0, 2, "State.nestedParent"),
        choice(row["peer"], ("", "noEntry", "matched", "lost", "ambiguous"), "State.peer"),
        tuple(choice(r, RECORD, "State record")
              for r in items(row["records"], 4, "State.records")),
        choice(row["reply"], ("", "Unsent", "Complete", "Unknown"), "State.reply"),
        bigint(row["sender"], 0, 2, "State.sender"),
    )


# Only validate ordering and the locations an action may touch. Committed
# bytes bind the actual values; this does not predict model or native output.
GLOBAL_CHANGES = {
    "fixture": ("leaf",), "exclusive": ("leaf", "creator"), "disappear": ("leaf",),
    "nest": ("nestedParent",), "write": ("consumer",),
    "send": ("attempts", "sender", "reply", "peer"), "observe": ("reply", "peer"),
    "hostCommit": ("host", "hostPublished"),
}
GLOBAL_FIELDS = tuple(f.name for f in fields(State) if f.name not in ("callers", "records"))


def check_row(previous, event, state, index):
    op, actor, value, slot = event.op, event.actor, event.value, event.slot
    if index == 0:
        require(event == INITIAL_INPUT and state == INITIAL_STATE, "initial Input or State")
        return
    require(op != "init" and (op == "fixture") == (index == 1), "operation order")
    changes = GLOBAL_CHANGES.get(op, ())
    if op == "write" and slot != 0:
        changes = ()
    for field in GLOBAL_FIELDS:
        require(field in changes or getattr(previous, field) == getattr(state, field),
                "unrelated State field changed")

    caller = 3 if op == "nest" else actor
    if op in ("disappear", "hostCommit"):
        caller = 0
    for role in (1, 2, 3):
        require(role == caller or previous.callers[role - 1] == state.callers[role - 1],
                "unrelated Caller changed")
    changed_slot = slot if op in (*READ_SLOTS, "write", "sync") else -1
    for record in range(4):
        require(record == changed_slot or previous.records[record] == state.records[record],
                "unrelated record changed")

    if op == "fixture":
        return
    who = previous.callers[actor - 1]
    if op == "enter":
        require(who.hold == "none" and (who.stage == "idle"
                or (not who.again and who.stage in ("done", "crashed"))), "entry order")
        return
    if op == "crash":
        require(who.stage == value and who.fd != 0, "crash checkpoint")
        return
    stage = op
    if op == "preview":
        stage = "statusPreview" if value == "status" else "applyPreview"
    elif op == "write":
        stage = WRITE_STAGES[slot]
    elif op == "sync":
        stage = SYNC_STAGES[slot]
    else:
        stage = {"disappear": "lookup", "closeRejected": "cleanup", "statusReturn": "readReturn",
                 "observe": "awaitReply", "nest": "beforeConsume", "hostCommit": "done"}.get(op, op)
    require(who.stage == stage, "operation at wrong Caller stage")
