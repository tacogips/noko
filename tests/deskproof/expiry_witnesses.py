"""Read-only audit of the retained handoff_loss Rust refutation exhibits."""

import argparse
from dataclasses import dataclass
import hashlib
import json
import math
from pathlib import Path, PurePosixPath
import re
import sys


MODEL = "tests/deskproof/handoff_loss.qnt"
REVISION = "cd878132b7609ec639c29045cc21d76eef4784e4"
RAVEN = "9fb5bc05a5e8e5299daec843e15e59b1f72c0258"
MODEL_SHA = "ead4d0510416735e2b46defb1f4fc096089c1eef0a1e15c66827dff62415a81f"
HEADER = "raven: engine simulator (refute): seed 42, 20000 samples, 140 steps, 4 threads"
STARTS = {"normal": "init", "serial": "serialInit"}
SERIAL_MAX = 72057594037927935
FAILURE = "AdmissionInterrupted"


@dataclass(frozen=True)
class Case:
    predicate: str
    mutation: str
    last: int
    kind: str
    row: int

    @property
    def step(self):
        return "step" + self.mutation

    @property
    def result(self):
        return f"violated {self.predicate}: simulator, {self.last + 1} states, seed 42"

    def filename(self, start):
        return f"loss{start}-full1-{self.predicate}-{self.step}.log"

    def argv(self, start):
        return ["raven", "quint", "refute", MODEL, self.predicate, "--main", "handoff_loss",
                "--init", STARTS[start], "--step", self.step, "--sim-samples", "20000",
                "--sim-steps", "140", "--seed", "42"]


CASES = (
    Case("exclusionThroughDecision", "ReleaseLive", 72, "beginPrepare", 8),
    Case("freeAfterRelease", "RetainLock", 85, "release", 8),
    Case("reportOrdering", "EarlyReport", 81, "writeResult", 8),
    Case("noGrant", "GrantAfterExpiry", 93, "reply", 9),
    Case("noPrematurePublicUpdate", "PublishWhileParked", 93, "reply", 9),
    Case("classificationStable", "ChangePair", 125, "reply", 11),
    Case("noFailedReuse", "FailedReuse", 131, "recover", 12),
)


class AuditError(ValueError):
    def __init__(self, source, detail, index=None, preimage=None):
        super().__init__(detail)
        self.source = str(source)
        self.detail = detail
        self.index = index
        self.preimage = preimage

    def diagnostic(self):
        return {"source": self.source, "detail": self.detail,
                "index": self.index, "goodPreimage": self.preimage}


# Shape comes from the reviewed model. Set elements are kept in printed order
# for the occurrence table, and compared by their exact Edge identities.
def fields(*groups, **nested):
    return {name: kind for kind, names in groups for name in names.split()} | nested


class EdgeSet(tuple):
    pass


BINDING = fields((int, "session plan instance grant stamp access bytes route level"), consent=bool)
EDGE = dict(kind=str, row=int, site=str)
EVENT = fields((str, "op arg result"), key=int, input=BINDING)
HISTORY = fields((str, "prevFailure prevResult exchange expected"))
PROBE = fields((str, "requestAt sampleAt returnAt outcome"))
REPORT = fields((str, "prepared phase classification"), (int, "session pid birth ticket generation"))
PRIOR = fields((str, "writer failure observed"), (bool, "held failed freeSeen"),
               row=int, spent=EdgeSet, last=EVENT)
STATE = fields(
    (str, "start mode child process writer clock callback failure observed logicalStatus parent "
          "named saved temp pending sync syncError fault channel internalStatus publicStatus recovery "
          "selection image probePhase lossSample reportSample"),
    (int, "row serial offer offerKey takenSerial takenKey hub ticket acceptedTicket slot generation "
          "pid birth ackCount exitCode waitStatus nextSession rows dispatchCount issued probeRow cursor"),
    (bool, "dispatched owner actualHeld referenceHeld refused resultWritten completionWritten "
           "reportConsumed logicalStop fileSynced renamed directorySynced stopAt failed busy blocked reaped "
           "reserved runDirectory started journal freeSeen completeAtLossSample completeAtLossRow"),
    op=EDGE, operand=EVENT, last=EVENT, history=HISTORY, prior=PRIOR, binding=BINDING,
    report=REPORT, probe=PROBE, spent=EdgeSet,
)

DECODER = json.JSONDecoder()
INTEGER = re.compile(r"-?(?:0|[1-9][0-9]*)")


def edge_id(edge):
    return edge["kind"], edge["row"], edge["site"]


class Valuation:
    """Decode the retained Rec/Set syntax using the expected type at each path."""

    def __init__(self, line):
        self.line = line
        self.pos = 0

    def skip_spaces(self):
        while self.line.startswith(" ", self.pos):
            self.pos += 1

    def take(self, token):
        self.skip_spaces()
        if not self.line.startswith(token, self.pos):
            return False
        self.pos += len(token)
        return True

    def expect(self, token, path):
        if not self.take(token):
            raise ValueError(f"{path}: expected {token!r} at column {self.pos + 1}")

    def string(self, path):
        self.skip_spaces()
        if not self.line.startswith('"', self.pos):
            raise ValueError(f"{path}: expected string at column {self.pos + 1}")
        value, self.pos = DECODER.raw_decode(self.line, self.pos)
        return value

    def value(self, kind, path):
        if kind is str:
            return self.string(path)
        if kind is bool:
            if self.take("true"):
                return True
            if self.take("false"):
                return False
            raise ValueError(f"{path}: expected boolean at column {self.pos + 1}")
        if kind is int:
            self.skip_spaces()
            match = INTEGER.match(self.line, self.pos)
            if match is None:
                raise ValueError(f"{path}: expected integer at column {self.pos + 1}")
            self.pos = match.end()
            return int(match[0])
        if kind is EdgeSet:
            return self.edge_set(path)
        return self.record(kind, path)

    def record(self, shape, path):
        self.expect("Rec(", path)
        record = {}
        while not self.take(")"):
            if record:
                self.expect(",", path)
            key = self.string(path)
            field = f"{path}.{key}"
            if key not in shape or key in record:
                raise ValueError(f"{field}: unknown or duplicate record field")
            self.expect(",", field)
            record[key] = self.value(shape[key], field)
        missing = shape.keys() - record.keys()
        if missing:
            raise ValueError(f"{path}: missing fields {', '.join(sorted(missing))}")
        return record

    def edge_set(self, path):
        self.expect("Set(", path)
        entries = []
        identities = set()
        while not self.take(")"):
            if entries:
                self.expect(",", path)
            entry_path = f"{path}[{len(entries)}]"
            entry = self.record(EDGE, entry_path)
            identity = edge_id(entry)
            if identity in identities:
                raise ValueError(f"{entry_path}: duplicate set member {identity!r}")
            identities.add(identity)
            entries.append(entry)
        return EdgeSet(entries)

    def read(self):
        self.expect("x = ", "x")
        state = self.record(STATE, "x")
        self.skip_spaces()
        if self.pos != len(self.line):
            raise ValueError(f"x: trailing input at column {self.pos + 1}")
        return state


def compare(expected, actual, path):
    if isinstance(expected, dict):
        if expected.keys() != actual.keys():
            raise ValueError(f"{path}: missing {sorted(expected.keys() - actual.keys())!r}, "
                             f"extra {sorted(actual.keys() - expected.keys())!r}")
        for key, value in expected.items():
            compare(value, actual[key], f"{path}.{key}")
    elif isinstance(expected, EdgeSet):
        wanted = {edge_id(edge) for edge in expected}
        found = {edge_id(edge) for edge in actual}
        if wanted != found:
            raise ValueError(f"{path}: missing {sorted(wanted - found)!r}, extra {sorted(found - wanted)!r}")
    elif expected != actual:
        raise ValueError(f"{path}: expected {expected!r}, got {actual!r}")


def seed(start):
    return SERIAL_MAX - 1 if start == "serialInit" else 0


A = dict(session=1, plan=1, instance=11, grant=21, stamp=1,
         access=1, bytes=1, route=1, level=1, consent=True)
B = dict(A, plan=2, instance=12, grant=22)
EMPTY_PROBE = dict(requestAt="None", sampleAt="None", returnAt="None", outcome="None")
NO_REPORT = dict(prepared="Absent", phase="None", session=-1, classification="None",
                 pid=0, birth=0, ticket=0, generation=0)


def refused_report(pid, birth, ticket, generation):
    return dict(prepared="False", phase="Starting", session=0, classification=FAILURE,
                pid=pid, birth=birth, ticket=ticket, generation=generation)


def event(op, arg, key, binding, result):
    return dict(op=op, arg=arg, key=key, input=binding, result=result)


def projection(pre):
    return dict(writer=pre["writer"], held=pre["actualHeld"], failure=pre["failure"],
                observed=pre["observed"], failed=pre["failed"], freeSeen=pre["freeSeen"],
                row=pre["row"], spent=pre["spent"], last=pre["last"])


def initial(start):
    first = event("init", "physical", seed(start), A, "Idle")
    state = dict(
        start=start, row=0, op=dict(kind="init", row=0, site=""), operand=first,
        dispatched=True, last=first,
        history=dict(prevFailure="None", prevResult="None", exchange="None", expected="None"),
        serial=seed(start), offer=0, offerKey=0, takenSerial=0, takenKey=0, hub=0, ticket=0,
        acceptedTicket=0, mode="Instance", binding=A, owner=True, slot=0, generation=0,
        pid=0, birth=0, child="None", process="Absent", writer="Absent", actualHeld=False,
        referenceHeld=False, refused=False, clock="Unarmed", callback="Absent", resultWritten=False,
        completionWritten=False, report=NO_REPORT, reportConsumed=False, failure="None",
        observed="None", logicalStop=False, logicalStatus="Idle", parent="Idle", named="Idle",
        saved="Idle", temp="None", pending="None", sync="None", syncError="None", fault="None",
        fileSynced=False, renamed=False, directorySynced=False, ackCount=0, stopAt=False,
        channel="Absent", failed=False, internalStatus="Idle", publicStatus="Idle", busy=False,
        blocked=False, reaped=False, exitCode=-1, waitStatus=-1, recovery="None", selection="Pinned",
        image="Original", nextSession=1, rows=0, reserved=False, runDirectory=False, started=False,
        dispatchCount=0, issued=0, journal=False, probeRow=0, cursor=0, probePhase="Idle",
        probe=EMPTY_PROBE, freeSeen=False, lossSample="None", reportSample="None",
        completeAtLossSample=False, completeAtLossRow=False, spent=EdgeSet(),
    )
    return dict(state, prior=projection(state))


INTENT_SITES = ("intentBeforeFile", "intentAfterFile", "intentBeforeDirectory", "intentAfterDirectory")
PRE_POST = ("pre", "post")
SITES = (
    ("post",), PRE_POST, PRE_POST, PRE_POST, PRE_POST, PRE_POST,
    ("pre", *INTENT_SITES, "post"), ("pre", "enterKey", "post"),
    ("pre", "beforeFile", "post"), ("pre", "loss", "post"), ("pre", "report", "post"),
    ("pre", "afterFile", "postWrite", "storeReadback", "post"),
)
PROBE_EDGES = {"probeRequest", "probeSample", "probeReturn"}
EDGE_ROWS = {
    "acquire": 7, "beginPrepare": 8, "deadline": 8, "callbackFalse": 8,
    "refuse": 8, "release": 8, "writeResult": 8, "writeCompletion": 8, "childExit": 8,
    "brokenInput": 11, "installFault": 11, "afterFileSync": 11, "restoreFault": 11,
    "writeFailure": 11, "stop": 11, "exactWait": 12, "publishBlocked": 12,
    "recover": 12, "stutter": 12,
}


def probe_site(pre):
    row, cursor = pre["probeRow"], pre["cursor"]
    sites = SITES[row] if 0 <= row < len(SITES) else ()
    return sites[cursor] if 0 <= cursor < len(sites) else ""


def request_guard(x, site):
    if site == "post":
        return x["row"] == x["probeRow"]
    if site == "pre":
        return x["row"] + 1 == x["probeRow"]
    if site in INTENT_SITES:
        return x["parent"] == "Enqueued" and x["row"] == 5
    if site == "enterKey":
        return x["writer"] == "Validating"
    if site == "beforeFile":
        return x["parent"] == "BeforeFileSync"
    if site == "loss":
        return x["parent"] == "Parked" and x["clock"] == "Expired"
    if site == "report":
        return x["parent"] == "Parked" and x["completionWritten"]
    if site == "afterFile":
        return x["sync"] == "AfterFileSync" and x["fault"] == "Restored"
    return site in {"postWrite", "storeReadback"} and x["parent"] == "Stopped"


def reply(x, site, mutation):
    row = x["probeRow"]
    successor = seed(x["start"]) + 1
    history = dict(x["history"], prevFailure=x["failure"], prevResult=x["observed"])
    permit = site == "post" and x["probePhase"] == "Idle" and x["row"] + 1 == row
    if not permit:
        raise ValueError("x.op: reply guard failed (post cut)")
    if row == 1:
        allowed = x["parent"] == "Idle" and x["serial"] == successor - 1 and x["offer"] == 0
        operand = event("offerSuccessor", "", 1, A, "Published")
        update = dict(serial=successor, offer=successor, offerKey=1)
    elif row == 2:
        allowed = x["offer"] == successor and x["offerKey"] == A["stamp"]
        operand = event("offerTakeExact", "", successor, A, "Taken")
        update = dict(offer=0, offerKey=0, takenSerial=successor, takenKey=A["stamp"])
    elif row == 3:
        allowed = x["takenSerial"] == successor and x["takenKey"] == 1 and x["hub"] == 0
        operand = event("allocateTicket", "", 1, A, "Allocated")
        update = dict(ticket=x["hub"] + 1, hub=x["hub"] + 1)
    elif row == 4:
        allowed = x["ticket"] == 1 and x["parent"] == "Idle" and x["mode"] == "Instance"
        operand = event("review", "Concurrent", 1, B, "Affirmative")
        update = dict(binding=B, mode="Concurrent")
    elif row == 5:
        allowed = x["ticket"] == 1 and x["mode"] == "Concurrent" and x["binding"] == B
        operand = event("launch", "Concurrent", 1, B, "Pending")
        update = dict(acceptedTicket=1, parent="Enqueued", logicalStatus="Pending",
                      internalStatus="Pending", publicStatus="Pending", busy=True)
    elif row == 6:
        allowed = x["parent"] == "Enqueued" and x["generation"] == 0
        operand = event("spawn", "Concurrent", 1, B, "Pending")
        update = dict(generation=1, pid=1, birth=1, process="Running", clock="Live",
                      parent="Active", child="Intent", named="Intent", saved="Intent", channel="Open")
    elif row == 7:
        allowed = x["writer"] == "Validating"
        operand = event("enterKey", "", 1, B, "Locked")
        update = dict(referenceHeld=True)
    elif row == 8:
        allowed = x["parent"] == "BeforeFileSync" and x["callback"] == "Waiting"
        operand = event("frame", "Prepare", 1, B, "Prepared")
        update = dict(parent="Parked")
        history["exchange"] = "Prepare"
    elif row == 9:
        allowed = x["parent"] == "Parked" and x["clock"] == "Expired" and x["lossSample"] != "None"
        operand = event("loss", "expiry", 1, B, "Interrupted")
        update = dict(logicalStop=True, logicalStatus="Requested", failure=FAILURE,
                      completeAtLossRow=x["completionWritten"])
        history["expected"] = FAILURE
        if mutation == "GrantAfterExpiry":
            update["ackCount"] = 1
        if mutation == "PublishWhileParked":
            update["publicStatus"] = "Requested"
    elif row == 10:
        allowed = x["parent"] == "Parked" and x["completionWritten"] and not x["reportConsumed"]
        operand = event("childFailure", "", 1, B, FAILURE)
        update = dict(reportConsumed=True, observed=x["report"]["classification"],
                      last=dict(operand, result=x["report"]["classification"]))
    elif row == 11:
        allowed = x["parent"] == "Stopped" and x["fault"] == "Restored"
        operand = event("persist", "broken", 1, B, "Requested")
        update = dict(failure="Indeterminate", observed="Indeterminate") if mutation == "ChangePair" else {}
    else:
        raise ValueError("x.op: reply guard failed (no event for cut)")
    if not allowed:
        raise ValueError(f"x.op: reply guard failed ({operand['op']})")
    return operand, dict({"row": row, "history": history, "last": operand}, **update)


def physical_update(x, kind, site, mutation):
    """Validate only the observed branch of ready/update."""
    row, phase = x["probeRow"], x["probePhase"]
    writer, parent, clock, fault = x["writer"], x["parent"], x["clock"], x["fault"]

    def at(target_row, target_site):
        return (row, site, phase) == (target_row, target_site, "Idle")

    if kind == "probeRequest":
        allowed = phase == "Idle" and request_guard(x, site)
        update = dict(probePhase="Requested", probe=dict(EMPTY_PROBE, requestAt=clock))
    elif kind == "probeSample":
        allowed = phase == "Requested"
        sample = "Held" if x["actualHeld"] else "Free"
        update = dict(probePhase="Sampled", probe=dict(x["probe"], sampleAt=clock, outcome=sample),
                      freeSeen=x["freeSeen"] or (x["referenceHeld"] and sample == "Free"))
        if site == "loss":
            update.update(lossSample=sample, completeAtLossSample=x["completionWritten"])
        if site == "report":
            update["reportSample"] = sample
    elif kind == "probeReturn":
        allowed = phase == "Sampled"
        update = dict(probePhase="Idle", probe=dict(x["probe"], returnAt=clock),
                      probeRow=row + int(site == "post"), cursor=0 if site == "post" else x["cursor"] + 1)
    elif kind == "acquire":
        allowed = (at(7, "enterKey") and writer == "Absent" and x["named"] == x["saved"] == "Intent"
                   and x["channel"] == "Open" and x["nextSession"] == x["binding"]["session"])
        update = dict(writer="Validating", actualHeld=True)
    elif kind == "beginPrepare":
        allowed = (at(8, "beforeFile") and writer == "Validating" and x["referenceHeld"]
                   and parent == "Active" and clock == "Live")
        update = dict(writer="Waiting", callback="Waiting", parent="BeforeFileSync",
                      temp="Prepared", pending="Prepared", sync="BeforeFileSync",
                      actualHeld=False if mutation == "ReleaseLive" else x["actualHeld"])
    elif kind == "deadline":
        allowed = x["row"] >= 8 and parent == "Parked" and clock == "Live"
        update = dict(clock="Expired")
    elif kind == "callbackFalse":
        allowed = clock == "Expired" and writer == "Waiting"
        update = dict(writer="ReturnedFalse", callback="False")
    elif kind == "refuse":
        allowed = writer == "ReturnedFalse"
        update = dict(writer="RefusedUnderLock", refused=True)
    elif kind == "release":
        allowed = writer == "RefusedUnderLock"
        update = dict(writer="Released", actualHeld=mutation == "RetainLock")
    elif kind == "writeResult":
        allowed = not x["resultWritten"] and (
            writer == "Released" or (mutation == "EarlyReport" and writer == "ReturnedFalse")
        )
        update = dict(writer="ResultWritten", resultWritten=True,
                      report=refused_report(x["pid"], x["birth"], x["ticket"], x["generation"]))
    elif kind == "writeCompletion":
        allowed = writer == "ResultWritten"
        update = dict(writer="CompletionWritten", completionWritten=True)
    elif kind == "childExit":
        allowed = x["completionWritten"] and x["process"] == "Running"
        update = dict(process="Exited", exitCode=1)
    elif kind == "brokenInput":
        allowed = at(11, "afterFile") and x["row"] == 10 and x["reportConsumed"] and parent == "Parked"
        update = dict(parent="LeavingHook")
    elif kind == "installFault":
        allowed = parent == "LeavingHook" and fault == "None"
        update = dict(fault="Installed")
    elif kind == "afterFileSync":
        allowed = fault == "Installed" and x["sync"] == "BeforeFileSync"
        update = dict(sync="AfterFileSync", syncError="EINVAL")
    elif kind == "restoreFault":
        allowed = fault == "Installed" and x["sync"] == "AfterFileSync"
        update = dict(fault="Restored")
    elif kind == "writeFailure":
        allowed = at(11, "postWrite") and parent == "LeavingHook" and fault == "Restored"
        update = dict(parent="WriteFailed", failed=True, pending="None")
    elif kind == "stop":
        allowed = parent == "WriteFailed"
        update = dict(parent="Stopped", stopAt=True, channel="Closed", internalStatus="Requested")
    elif kind == "exactWait":
        allowed = (row == 12 and x["process"] == "Exited" and parent == "Stopped"
                   and x["exitCode"] == 1 and x["pid"] == x["report"]["pid"] and x["birth"] == x["report"]["birth"])
        update = dict(parent="Waited", process="Reaped", reaped=True, waitStatus=256, pid=0, birth=0)
    elif kind == "publishBlocked":
        allowed = parent == "Waited"
        update = dict(parent="Blocked", blocked=True, internalStatus="Indeterminate",
                      publicStatus="Indeterminate", busy=False)
    elif kind == "recover":
        allowed = parent == "Blocked" and x["failed"]
        update = dict(parent="Terminal", recovery="Refused")
        if mutation == "FailedReuse":
            update.update(recovery="Reused", publicStatus="Idle", blocked=False)
    else:  # stutter, the only remaining member of EDGE_ROWS
        allowed = parent == "Terminal"
        update = {}
    if not allowed:
        raise ValueError(f"x.op: {kind} guard failed at ({row}, {site!r}, {phase})")
    return update


def successor(pre, post, mutation):
    compare(projection(pre), post["prior"], "x.prior")
    kind = post["op"]["kind"]
    site = probe_site(pre)
    if kind == "reply" or kind in PROBE_EDGES:
        row = pre["probeRow"]
    elif kind in EDGE_ROWS:
        row = EDGE_ROWS[kind]
    else:
        raise ValueError(f"x.op.kind: unknown scheduled edge {kind!r}")
    bit = dict(kind=kind, row=row,
               site=site if kind in PROBE_EDGES else "broken" if kind == "brokenInput" else "")
    compare(bit, post["op"], "x.op")
    if edge_id(bit) in {edge_id(edge) for edge in pre["spent"]}:
        raise ValueError(f"x.op: spent edge {edge_id(bit)!r}")
    if kind == "reply":
        operand, update = reply(pre, site, mutation)
    else:
        update = physical_update(pre, kind, site, mutation)
        operand = event("persist" if kind == "brokenInput" else kind, bit["site"],
                        pre["ticket"], pre["binding"], "None")
    spent = pre["spent"] if kind == "stutter" else EdgeSet((*pre["spent"], bit))
    return dict(pre, **update) | dict(op=bit, operand=operand, dispatched=kind == "reply",
                                      prior=projection(pre), spent=spent)


def clauses(name, x):
    """Full named predicate, with each conjunct available for diagnostics."""
    prior = x["prior"]
    if name == "exclusionThroughDecision":
        return {"lockStage": x["writer"] not in {"Validating", "Waiting", "ReturnedFalse", "RefusedUnderLock"}
                or x["actualHeld"]}
    if name == "freeAfterRelease":
        return {
            "releasedFree": x["writer"] not in {"Released", "ResultWritten", "CompletionWritten"} or not x["actualHeld"],
            "heldToFree": not (prior["held"] and not x["actualHeld"]) or x["op"]["kind"] == "release",
            "freeToHeld": not (not prior["held"] and x["actualHeld"]) or x["op"]["kind"] == "acquire",
        }
    if name == "reportOrdering":
        return {
            "refusal": not x["refused"] or x["callback"] == "False",
            "expiry": x["callback"] != "False" or x["clock"] == "Expired",
            "result": not x["resultWritten"] or (
                x["refused"] and x["report"] == refused_report(1, 1, x["ticket"], x["generation"])),
            "noResult": x["resultWritten"] or x["report"] == NO_REPORT,
            "completion": not x["completionWritten"] or (x["resultWritten"] and not x["actualHeld"]),
            "consumption": not x["reportConsumed"] or (
                x["completionWritten"] and x["reportSample"] == "Free" and x["row"] >= 10),
        }
    if name == "classificationStable":
        return {
            "failureAtRow": x["failure"] == ("None" if x["row"] < 9 else FAILURE),
            "observedAtRow": x["observed"] == ("None" if x["row"] < 10 else FAILURE),
            "consumedClassification": not x["reportConsumed"] or x["observed"] == x["report"]["classification"],
            "priorFailure": prior["failure"] == "None" or x["failure"] == prior["failure"],
            "priorObserved": prior["observed"] == "None" or x["observed"] == prior["observed"],
        }
    if name == "noGrant":
        return dict(ackCount=x["ackCount"] == 0, reserved=not x["reserved"],
                    runDirectory=not x["runDirectory"], started=not x["started"],
                    dispatchCount=x["dispatchCount"] == 0, issued=x["issued"] == 0, journal=not x["journal"])
    if name == "noPrematurePublicUpdate":
        inactive = x["row"] < 5 or x["parent"] in {"Blocked", "Terminal"}
        return dict(publicStatus=inactive or x["publicStatus"] == "Pending",
                    busy=inactive or x["busy"], blocked=inactive or not x["blocked"])
    if name == "noFailedReuse":
        inactive = x["parent"] not in {"Blocked", "Terminal"}
        return dict(failed=inactive or x["failed"], reaped=inactive or x["reaped"],
                    blocked=inactive or x["blocked"], busy=inactive or not x["busy"],
                    publicStatus=inactive or x["publicStatus"] == "Indeterminate",
                    internalStatus=inactive or x["internalStatus"] == "Indeterminate",
                    recovery=x["parent"] != "Terminal" or x["recovery"] == "Refused")
    raise ValueError(f"unknown predicate {name!r}")


def unique_object(pairs):
    obj = {}
    for key, value in pairs:
        if key in obj:
            raise ValueError(f"duplicate summary key {key!r}")
        obj[key] = value
    return obj


def invalid_constant(token):
    raise ValueError(f"invalid JSON constant {token!r}")


def load_summary(path):
    try:
        data = json.loads(path.read_bytes(), object_pairs_hook=unique_object, parse_constant=invalid_constant)
    except (OSError, ValueError) as error:
        raise AuditError(path, f"unreadable summary: {error}") from error
    if not isinstance(data, list) or len(data) != len(CASES):
        raise AuditError(path, f"expected {len(CASES)} summary entries")
    return data


def check_request(path, entry, start, case):
    expected = dict(revision=REVISION, raven=RAVEN, modelSha256=MODEL_SHA, imports=[],
                    args=case.argv(start), seconds=180, results=[case.result], exit=0, verdict="pass")
    if type(entry) is not dict or entry.keys() != expected.keys() | {"log", "logSha256", "duration"}:
        raise AuditError(path, f"{case.step}: wrong summary fields")
    for key, value in expected.items():
        if type(entry[key]) is not type(value) or entry[key] != value:
            raise AuditError(path, f"{case.step}: unexpected summary {key}")
    log, digest, duration = entry["log"], entry["logSha256"], entry["duration"]
    if (type(log) is not str or not PurePosixPath(log).is_absolute()
            or PurePosixPath(log).name != case.filename(start)):
        raise AuditError(path, f"{case.step}: wrong summary log identity")
    if type(digest) is not str or not re.fullmatch(r"[0-9a-f]{64}", digest):
        raise AuditError(path, f"{case.step}: invalid log SHA-256")
    if type(duration) not in (int, float) or not 0 < duration <= 180 or not math.isfinite(duration):
        raise AuditError(path, f"{case.step}: invalid duration")


def audit_prefix(source, raw, start, case, digest):
    """Audit one prefix, keeping original row positions and all printed values."""
    # Split bytes first so a damaged encoding is located at its own occurrence.
    lines = raw.split(b"\n")
    if lines[0] != HEADER.encode():
        raise AuditError(source, "unexpected Rust simulator header")
    prefix = []
    pre = None
    for index in range(case.last + 1):
        marker = 1 + 2 * index
        try:
            found = lines[marker] if marker < len(lines) else b""
            if found != f"[State {index}]".encode():
                raise ValueError(f"expected [State {index}], got {found[:100]!r}")
            if marker + 1 >= len(lines):
                raise ValueError("missing valuation")
            post = Valuation(lines[marker + 1].decode("utf-8")).read()
            expected = initial(STARTS[start]) if pre is None else successor(pre, post, case.mutation)
            observed = clauses(case.predicate, post)
            failed = [name for name, passed in observed.items() if not passed]
            if failed and index < case.last:
                raise ValueError(f"earliest {case.predicate} failure before reviewed cut: {', '.join(failed)}")
            compare(expected, post, "x")
            if index == case.last:
                if not failed:
                    raise ValueError(f"{case.predicate} still holds at reviewed cut")
                if edge_id(post["op"]) != (case.kind, case.row, ""):
                    raise ValueError(f"wrong reviewed failure edge: {edge_id(post['op'])!r}")
                if case.mutation == "ReleaseLive" and not (
                    pre["writer"] == "Validating" and pre["actualHeld"] and pre["clock"] == "Live"
                    and post["writer"] == "Waiting" and post["callback"] == "Waiting"
                    and post["clock"] == "Live" and not post["actualHeld"]
                ):
                    raise ValueError("release-live cut lacks the held and live Waiting images")
        except ValueError as error:
            raise AuditError(source, str(error), index, pre) from error
        prefix.append({"index": index, "markerLine": marker + 1, "valuationLine": marker + 2, "x": post})
        pre = post

    tail = lines[1 + 2 * len(prefix):]
    if tail != [case.result.encode(), b""]:
        raise AuditError(source, f"expected one final result {case.result!r} and end of file", case.last + 1, pre)
    if hashlib.sha256(raw).hexdigest() != digest:
        raise AuditError(source, "log SHA-256 differs from supplied summary")
    return {"firstFailure": case.last, "failedClauses": failed, "result": case.result,
            "preimageIndex": case.last - 1, "prefix": prefix}


def audit_directory(input_dir):
    exhibits = []
    for start in STARTS:
        stem = f"loss{start}-full1"
        summary = input_dir / f"{stem}.summary.json"
        entries = load_summary(summary)
        aggregate_lines = []
        for ordinal, (case, entry) in enumerate(zip(CASES, entries)):
            check_request(summary, entry, start, case)
            log = input_dir / case.filename(start)
            try:
                raw = log.read_bytes()
            except OSError as error:
                raise AuditError(log, f"unreadable witness: {error}") from error
            witness = audit_prefix(log, raw, start, case, entry["logSha256"])
            exhibits.append(dict(witness, start=STARTS[start], predicate=case.predicate,
                                 step=case.step, source=str(log), summarySource=str(summary),
                                 summaryIndex=ordinal, request=entry, header=HEADER))
            aggregate_lines.append(f"{case.predicate} {case.step} {entry['duration']} "
                                   f"{entry['exit']} {entry['verdict']} {entry['results']!r}\n")
        aggregate = input_dir / f"{stem}.log"
        try:
            raw = aggregate.read_bytes()
        except OSError as error:
            raise AuditError(aggregate, f"unreadable batch log: {error}") from error
        if raw != "".join(aggregate_lines).encode():
            raise AuditError(aggregate, "batch log differs from the seven summary results")
    return {"exhibits": exhibits, "open": [
        "The text exhibits do not expose simulator draw order or hidden RNG choices.",
        "Original ITF inventory, exact native replay and formal acceptance remain outside this audit.",
    ]}


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--input-dir", required=True, type=Path)
    options = parser.parse_args(argv)
    try:
        result = audit_directory(options.input_dir)
    except AuditError as error:
        print(json.dumps(error.diagnostic()), file=sys.stderr)
        return 1
    json.dump(result, sys.stdout, separators=(",", ":"))
    print()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
