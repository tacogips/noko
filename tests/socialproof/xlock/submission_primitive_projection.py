"""Predeclared native lock projections and the ITF comparison boundary."""

from dataclasses import asdict, dataclass
from enum import Enum

from submission_itf_schedule import plan_trace
from submission_itf_types import require


# Native roles are fixed before capture. In single-caller traces the other
# native child is a control participant with no model invocation.
@dataclass(frozen=True)
class Projection:
    trial: tuple
    roles: tuple
    steps: tuple


PROJECTIONS = {
    "reversed_creator_holder": Projection(
        (2, True, "absent", "reverse", 1), (1, 2),
        (0, 1, 5, 10, 11, 12, 13, 14, 15, 16, 17)),
    "disappearance": Projection(
        (2, True, "existing", "disappear", 2), (None, 2), (0, 1, 5, 6, 7, 8)),
    "symlink_refusal": Projection(
        (2, True, "symlink", "pair", 0), (1, None), (0, 1, 5, 6, 7)),
    "unsafe_refusal": Projection(
        (2, True, "mode", "pair", 0), (1, None), (0, 1, 5, 6, 7, 8, 9)),
}

CODES = {"init": None, "fixture": None, "directory": 6, "exclusive": 8,
         "disappear": None, "lookup": 8, "validate": 7, "flock": 13, "closeRejected": 18}
FIXTURES = {"absent": "absent", "existing": "disposable", "symlink": "symlink", "mode": "unsafe"}


def declaration(trace):
    name = trace.commitment.name.removeprefix("named/").removesuffix("_run.itf.json")
    require(name in PROJECTIONS, "unsupported primitive projection")
    spec = PROJECTIONS[name]
    schedule = plan_trace(trace).schedule
    require(schedule.fixture == FIXTURES[spec.trial[2]], "primitive fixture schedule")
    actor_map = tuple(launch.invocation.actor for launch in schedule.launches)
    require(actor_map == tuple(role for role in spec.roles if role is not None)
            and all(launch.invocation.generation == 1 and launch.verb == "apply"
                    for launch in schedule.launches), "primitive invocation schedule")
    targets = []
    for index in spec.steps:
        target = schedule.targets[index]
        require(target.op in CODES and target.slot == -1 and target.occurrence == 1
                and target.site.code == CODES[target.op], "primitive operation schedule")
        actor = target.invocation.actor if target.invocation else None
        role = spec.roles.index(actor) + 1 if actor is not None else 0
        scope = {None: "parent", 18: "primitive/5/refusal"}.get(CODES[target.op], "primitive/5")
        targets.append({"step": index, "op": target.op, "role": role,
                        "generation": target.invocation.generation if role else None,
                        "scope": scope, "code": CODES[target.op],
                        "slot": target.slot, "occurrence": target.occurrence,
                        "selector": target.site.selector})
    return {"trace": asdict(trace.commitment), "trial": list(spec.trial),
            "roles": list(spec.roles), "targets": targets}


class Op(str, Enum):
    INIT = "init"
    FIXTURE = "fixture"
    DIRECTORY = "directory"
    EXCLUSIVE = "exclusive"
    DISAPPEAR = "disappear"
    LOOKUP = "lookup"
    VALIDATE = "validate"
    FLOCK = "flock"
    CLOSE = "closeRejected"


@dataclass(frozen=True)
class Observation:
    op: Op
    role: int
    value: str
    ok: bool
    sources: tuple[str, ...]
    point: int
    lower: int
    upper: int
    directory_proved: bool = False


@dataclass
class LockState:
    directory: int = 0
    fd: int = 0
    hold: str = "none"
    cause: str = ""


# These are lock facts only. The native descriptor is translated to token 1
# after the reader has matched the inode, directory and descriptor lifetime.
def compare(trace, plan, observations, evidence_id, teardown):
    require(all(plan[key] == value for key, value in declaration(trace).items()),
            "primitive projection plan differs from committed schedule")
    roles = plan["roles"]
    targets = plan["targets"]
    require(len(observations) == len(targets), "primitive observation count")
    callers = {actor: LockState() for actor in (1, 2, 3)}
    provenance = {actor: [] for actor in callers}
    inventory_sources = []
    leaf, creator, previous = "unconfigured", 0, -1
    used = set()
    steps = []
    divergence = None
    missing = []
    schedule = plan["trial"][3]
    joined = {target["step"]: (target, fact) for target, fact in zip(targets, observations)}
    for row in trace.rows:
        index = row.index
        if index not in joined:
            reason = "X operation outside primitive capture"
            if schedule == "reverse" and row.input.op == "directory":
                reason = "peer directory check follows creation in the native trial"
            elif schedule == "reverse" and row.input.op == "release":
                reason = "primitive teardown has no intervening X work or return authorization"
            missing.append({"step": index, "reason": reason})
            continue
        target, fact = joined[index]
        require(fact.op.value == target["op"] and fact.role == target["role"]
                and fact.sources and len(set(fact.sources)) == len(fact.sources)
                and not used.intersection(fact.sources), "primitive target or reused source")
        require(fact.lower <= fact.point <= fact.upper and previous < fact.point,
                "primitive checkpoint causal order")
        used.update(fact.sources)
        previous = fact.point
        actor = roles[fact.role - 1] if fact.role else 0
        if actor:
            lock = callers[actor]
            provenance[actor].extend(fact.sources)
        else:
            inventory_sources.extend(fact.sources)
        value = fact.value
        if fact.op == Op.FIXTURE:
            leaf = value
        elif fact.op == Op.DIRECTORY:
            lock.directory = 1
        elif fact.op == Op.EXCLUSIVE:
            if fact.directory_proved:
                lock.directory = 1
            if value == "created":
                leaf, creator, lock.fd = "safe", actor, 1
                inventory_sources.extend(fact.sources)
        elif fact.op == Op.DISAPPEAR:
            leaf = "vanished"
        elif fact.op == Op.LOOKUP:
            if value == "opened":
                lock.fd = 1
            else:
                lock.directory, lock.cause = 0, "lookup:" + value
        elif fact.op == Op.VALIDATE and value == "unsafe":
            lock.cause = "unsafe"
        elif fact.op == Op.FLOCK:
            if value == "held":
                lock.hold = "live"
            else:
                lock.cause = value
        elif fact.op == Op.CLOSE:
            lock.directory, lock.fd = 0, 0
            lock.cause = "Busy" if value == "EWOULDBLOCK" else value

        observed = {"input.op": fact.op.value, "input.actor": actor, "input.value": value,
                    "input.ok": fact.ok, "input.slot": -1, "leaf": leaf, "creator": creator,
                    "records": ["missing"] * 4}
        expected = {"input.op": row.input.op, "input.actor": row.input.actor,
                    "input.value": row.input.value, "input.ok": row.input.ok,
                    "input.slot": row.input.slot, "leaf": row.state.leaf,
                    "creator": row.state.creator, "records": list(row.state.records)}
        omitted = []
        for other, lock in callers.items():
            for field in ("dir", "fd", "hold", "cause"):
                key = f"callers.{other}.{field}"
                if schedule == "reverse" and index == 10 and key == "callers.2.dir":
                    omitted.append(key)
                    continue
                observed[key] = getattr(lock, "directory" if field == "dir" else field)
                expected[key] = getattr(row.state.callers[other - 1], field)
        if omitted:
            missing.append({"step": index, "fields": omitted,
                            "reason": "peer directory not yet validated at creator gap"})
        differences = [field for field in observed if observed[field] != expected[field]]
        steps.append({"step": index, "sources": list(fact.sources),
                      "priorSources": sorted(set(inventory_sources + [
                          source for refs in provenance.values() for source in refs
                      ]) - set(fact.sources)),
                      "compared": list(observed), "observed": observed,
                      "differences": differences})
        if differences and divergence is None:
            divergence = {"step": index, "fields": differences,
                          "expected": {field: expected[field] for field in differences}}

    return {"status": "diverged" if divergence else "partial", "accepted": False,
            "evidence": evidence_id, "steps": steps, "firstDivergence": divergence,
            "missing": missing, "unobservedFields": ["callers.stage", "callers.result",
                "callers.again", "input.wall", "input.tick", "consumer", "sender",
                "attempts", "peer", "reply", "host", "hostPublished", "nestedParent"],
            "teardown": teardown}


def observe(ledgers, protocol, calls, trial, roles):
    """Linearize only at fixed control points or proven completed intervals."""
    def ref(role, operation):
        slot = operation.begin
        end = operation.end
        invocation = ledgers[role].binding.invocation.hex()
        return (f"{role}/{invocation}/op/{slot.parent}/{slot.operation}/{slot.code}"
                f"/{slot.ticket}-{end.ticket}/fd/{end.lifetime}")

    def frame(role, stage):
        return f"{role}/{ledgers[role].binding.invocation.hex()}/frame/{stage}/{ticket(role, stage)}"

    def ticket(role, stage):
        return protocol[role, stage]["ticket"]

    def call(name):
        data = calls[name]
        return f"parent/call/{name}/{data['begin']}-{data['end']}"

    def operation(role, code):
        found = [item for item in ledgers[role].operations if item.code == code]
        require(len(found) == 1, "ambiguous primitive operation")
        return found[0]

    def fact(op, role, value, item, *, cut=None, more=(), ok=False,
             directory_proved=False):
        start, end = item.begin.ticket, item.end.ticket
        if cut == "gap":
            point = ticket(role, "gap")
            require(start < point < end, "primitive open gap is outside syscall interval")
            more = (*more, frame(role, "gap"))
        elif cut == "outcome":
            point = ticket(role, "outcome")
            root = ledgers[role].root
            require(end < root.end.ticket < point, "primitive outcome precedes lock summary")
            end = point
            more = (*more, ref(role, root), frame(role, "outcome"))
        else:
            point = end
        return Observation(op, role, value, ok, (ref(role, item), *more),
                           point, start, end, directory_proved)

    def directory(role):
        item = operation(role, 6)
        require(item.end.result == 1, "primitive directory not pinned")
        return fact(Op.DIRECTORY, role, "pinned", item)

    def exclusive(role, gap=False, include_directory=False):
        item = ledgers[role].attempts[0]
        value = "created" if item.end.result >= 3 else "EEXIST"
        require(value == "created" or item.end.error == 17, "primitive exclusive outcome")
        more = ("parent/inventory/checkpoint",) if value == "created" else ()
        if include_directory:
            more = (*more, *directory(role).sources)
        return fact(Op.EXCLUSIVE, role, value, item, cut="gap" if gap else None,
                    more=more, directory_proved=include_directory)

    def lookup(role):
        require(len(ledgers[role].attempts) == 2, "primitive lookup occurrence")
        item = ledgers[role].attempts[1]
        if item.end.result >= 3:
            return fact(Op.LOOKUP, role, "opened", item)
        errors = {2: "ENOENT", 62: "ELOOP"}
        require(item.end.error in errors, "primitive lookup refusal")
        return fact(Op.LOOKUP, role, errors[item.end.error], item, cut="outcome")

    def validate(role):
        item = operation(role, 7)
        if item.end.result == 1:
            return fact(Op.VALIDATE, role, "verified", item)
        require(ledgers[role].cause == "file-metadata-4", "primitive metadata refusal")
        return fact(Op.VALIDATE, role, "unsafe", item)

    def flock(role):
        item = operation(role, 13)
        if item.end.result == 0:
            return fact(Op.FLOCK, role, "held", item)
        require(item.end.error == 35, "primitive flock refusal")
        return fact(Op.FLOCK, role, "EWOULDBLOCK", item)

    def close(role):
        item = operation(role, 18)
        require(item.begin.parent == ledgers[role].root.begin.operation
                and (item.end.result, item.end.error) == (0, 0), "primitive refusal close")
        cause = {"file-metadata-4": "unsafe", "flock": "EWOULDBLOCK"}
        require(ledgers[role].cause in cause, "primitive rejection cause")
        return fact(Op.CLOSE, role, cause[ledgers[role].cause], item, cut="outcome", ok=True)

    fixture, schedule, actor = trial[2:]
    facts = [Observation(Op.INIT, 0, "", False, ("parent/preflight",), 0, 0, 0),
             Observation(Op.FIXTURE, 0, FIXTURES[fixture], False,
                         ("parent/inventory/initial",), 1, 1, 1)]
    teardown = {"componentExits": {"1": 0, "2": 0}, "finalInventory": "parent/inventory/final",
                "projection": "separate primitive teardown"}
    if schedule == "reverse":
        peer = 3 - actor
        facts += [directory(actor), exclusive(actor, gap=True),
                  exclusive(peer, include_directory=True), lookup(peer), validate(peer), flock(peer),
                  validate(actor), flock(actor), close(actor)]
        release = ledgers[peer].release
        checkpoint = calls["conflict"]
        require(facts[-1].point < checkpoint["begin"] < checkpoint["end"] < release.begin.ticket
                and (release.end.result, release.end.error) == (0, 0), "missing real held prefix")
        teardown.update(heldCheckpoint=[frame(peer, "outcome"), call("inspect-stat"),
                                        "parent/inventory/held_inventory", call("conflict")],
                        release=ref(peer, release), reacquire=call("reacquire"))
    else:
        role = next(i for i, actor in enumerate(roles, 1) if actor is not None)
        disappearing = schedule == "disappear"
        facts += [directory(role), exclusive(role, gap=disappearing)]
        if disappearing:
            unlink = calls["unlink"]
            facts.append(Observation(Op.DISAPPEAR, role, "fixture", False, (
                call("unlink"), call("inspect-open"), call("inspect-stat"), call("unheld"),
                call("inspect-close"), frame(3 - role, "gap"), "parent/inventory/checkpoint"),
                unlink["end"], unlink["begin"], unlink["end"]))
        facts.append(lookup(role))
        if fixture == "mode":
            facts += [validate(role), close(role)]
    return tuple(facts), teardown
