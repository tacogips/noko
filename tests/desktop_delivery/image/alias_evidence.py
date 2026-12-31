"""Read retained desktopimage ITF and report source-level alias discriminators.

The oracle implements ordinary transitions only. Operation and callback arguments
are external inputs to that oracle. Named anchors and discriminator-specific
input reconstructions additionally test the event coordinates themselves.
"""

import argparse
from collections import Counter
from copy import deepcopy
from hashlib import sha256
import json
from pathlib import Path
import re


EMPTY = dict(attempt=0, effect=0, outcome="none", observed=0, binding=0, explicitKeychain=False)
NO_TICKET = dict(id=0, submitted=0, validated=False)
INITIAL = dict(
    phase="idle", attempt=0,
    progress=dict(count=0, last=0, stoppedAt=0, cut=0, custody=False, consumed=0),
    content=dict.fromkeys("app frozen zip image measured checksumRevision caskRevision manifestAttempt manifestRevision".split(), 0),
    appResult=dict(NO_TICKET), dmgResult=dict(NO_TICKET),
    mounted=dict(status="none", observed=0, detaches=0),
    publication=dict(destination="absent", moves=0, approvedAttempt=0, approvedDestination=0, receiptAttempt=0),
    cleanup="none", reconciliation=dict(submission=0, id=0, drift=0),
    origStage=4, origInstall=1,
)
VARS = ["input", "op", "reply", "requested", "s"]
OPS = "init begin complete crash lostAcknowledgement cancel custodyLost expired restart contain observe".split()
OUTCOMES = ("clean", "failed", "unknown")
ATTACH = (33, 43, 51)
OBSERVE = (34, 44, 52)
DETACH = (35, 45, 53)
KEYCHAIN = (9, 10, 11, 12, 18, 25, 27)
IMAGE_READ = (29, 30, 31, 32, 42, 50, 58)


def frozen(attempt):
    return 19 if attempt == 1 else 20


def image(attempt):
    return 9 if attempt == 1 else 21


def grant(count):
    return sum(count >= threshold for threshold in (1, 40, 48))


def request(state):
    if state["phase"] == "active" and state["progress"]["custody"]:
        return state["progress"]["count"] + 1
    return 0


def row(op, args, state, reply):
    return dict(op=op, input=args, s=state, reply=reply, requested=request(state))


INIT = row("init", EMPTY, INITIAL, "ready")


def eligible(state, args):
    p = state["progress"]
    e = args["effect"]
    return (state["phase"] == "active" and p["custody"] and args["attempt"] == state["attempt"]
            and e == p["count"] + 1 and p["consumed"] == grant(e - 1))


def valid_observation(state, args):
    e, value, binding = (args[key] for key in ("effect", "observed", "binding"))
    a, c, m, pub = (state[key] for key in ("attempt", "content", "mounted", "publication"))
    if e in KEYCHAIN and not args["explicitKeychain"]:
        return False
    source_bindings = {1: 12, 2: 15, 3: 4, 4: 16, 5: 17, 6: 18, 7: 4, 8: 4}
    if e in source_bindings:
        return value == a and binding == source_bindings[e]
    if e in (40, 62):
        return value == a and binding == c["manifestRevision"]
    if e == 48:
        return value == a == pub["approvedAttempt"] and binding == pub["approvedDestination"]
    if e == 17:
        return value == 14 and binding == 5 == c["app"]
    if e == 18:
        return value in (1, 2) and binding == 14 == c["zip"]
    if e == 19:
        return state["appResult"]["id"] != 0 and value == 6 and binding == 5 == c["app"]
    if e == 23:
        return value == frozen(a) and binding == 6 == c["app"]
    if e in (20, 21, 22):
        return value == 6 == c["app"]
    if e == 26:
        return value == 8 == c["image"]
    if e == 27:
        return value in (1, 2) and value != state["appResult"]["id"] and binding == 8 == c["image"]
    if e == 28:
        return state["dmgResult"]["id"] != 0 and value == image(a) and binding == 8 == c["image"]
    if e in (46, 54):
        return value == image(a) == c["image"] and binding == c["manifestAttempt"]
    if e in (59, 61):
        return (value == image(a) == c["image"] == c["caskRevision"]
                and binding == pub["approvedAttempt"] == c["manifestAttempt"])
    if e in IMAGE_READ or e == 36:
        return value == image(a) == c["image"]
    if e in ATTACH:
        return value == image(a) == c["image"] and binding == 3 and m["status"] in ("none", "detached")
    if e in OBSERVE:
        return m["status"] == "open" and value == c["frozen"] == frozen(a) and binding == c["image"]
    if e in DETACH:
        return m["status"] == "checked" and value == 3
    if e in (37, 38, 55, 56):
        return value == c["measured"] == c["image"] and binding == a
    if e in (41, 49):
        return value == c["manifestAttempt"] and binding == c["manifestRevision"] == c["image"]
    if e == 47:
        return value in (1, 2) and value == c["manifestAttempt"] and binding == 13
    if e == 57:
        return (value == 0 and binding == pub["approvedDestination"]
                and pub["destination"] == "absent" and pub["approvedAttempt"] == a)
    return value == 3


def advance(state, args):
    e, value, binding = (args[key] for key in ("effect", "observed", "binding"))
    p, c, m, pub = (state[key] for key in ("progress", "content", "mounted", "publication"))
    p.update(count=p["count"] + 1, last=e, consumed=grant(e))
    content_updates = {
        8: ("app", 4), 12: ("app", 5), 19: ("app", value), 23: ("frozen", value),
        17: ("zip", value), 24: ("image", 7), 25: ("image", 8), 28: ("image", value),
        36: ("measured", value), 37: ("checksumRevision", value), 55: ("caskRevision", value),
    }
    if e in content_updates:
        field, update = content_updates[e]
        c[field] = update
    if e == 38:
        c.update(manifestAttempt=binding, manifestRevision=value)
    if e in (18, 27):
        state["appResult" if e == 18 else "dmgResult"] = dict(id=value, submitted=binding, validated=False)
    if e in (20, 29):
        state["appResult" if e == 20 else "dmgResult"]["validated"] = True
    if e in ATTACH:
        m.update(status="open", observed=0)
    elif e in OBSERVE:
        m.update(status="checked", observed=value)
    elif e in DETACH:
        m.update(status="detached", detaches=m["detaches"] + 1)
    if e == 47:
        pub.update(approvedAttempt=value, approvedDestination=binding)
    elif e == 57:
        pub.update(destination="moved", moves=pub["moves"] + 1)
    elif e == 62:
        pub["receiptAttempt"] = value
        state["phase"] = "received"


def interrupt(state, effect, observed, reason, invoked):
    p, m, pub = (state[key] for key in ("progress", "mounted", "publication"))
    unknown = reason == "unknown"
    attach_risk = invoked and effect in ATTACH and (unknown or reason == "refused")
    recovery = unknown or attach_risk or m["status"] in ("open", "checked") or pub["moves"] == 1
    p.update(stoppedAt=effect, cut=p["count"])
    state.update(phase="recovery" if recovery else reason, cleanup="pending" if recovery else "none")
    if attach_risk or (invoked and effect in DETACH and unknown):
        m["status"] = "unknown"
    if effect == 57:
        if invoked and unknown:
            pub["destination"] = "unknown"
        elif reason == "refused" and observed == 11:
            pub["destination"] = "occupied"
    if invoked and unknown and effect in (18, 27):
        state["reconciliation"]["submission"] = effect
        if observed in (1, 2):
            state["reconciliation"]["id"] = observed
    if invoked and reason == "refused" and observed == 10:
        state["reconciliation"]["drift"] = effect


def successor(before, op, supplied):
    old = before["s"]
    state = deepcopy(old)
    predicates = {}
    args, reply = EMPTY, "refused"
    if op == "complete":
        args = supplied
        allowed = eligible(old, args)
        valid = valid_observation(old, args)
        clean = args["outcome"] == "clean"
        predicates = dict(eligible=allowed, clean=clean, validObservation=valid,
                          observationUsed=allowed and clean)
        if allowed and clean and valid:
            advance(state, args)
            reply = "accepted"
        elif allowed:
            reply = "refused" if clean else args["outcome"]
            interrupt(state, args["effect"], args["observed"], reply, True)
    elif op == "begin":
        args = dict(EMPTY, attempt=supplied["attempt"])
        if old["phase"] == "idle":
            state.update(phase="active", attempt=args["attempt"])
            state["progress"]["custody"] = True
            reply = "started"
    elif op == "contain":
        args = dict(EMPTY, outcome=supplied["outcome"])
        pending = old["phase"] == "recovery" and old["cleanup"] == "pending"
        predicates["pendingRecovery"] = pending
        if pending:
            reply = args["outcome"]
            if reply == "clean":
                reply = "contained"
                state["cleanup"] = "contained"
                if old["mounted"]["status"] != "none":
                    state["mounted"]["status"] = "detached"
    elif op == "observe":
        reply = "observed"
    else:
        active = old["phase"] == "active"
        predicates["active"] = active
        if op == "restart" and not active:
            state["progress"]["custody"] = False
            reply = "observed"
        elif active:
            if op == "restart":
                op = "crash"
            reason = "unknown" if op in ("crash", "lostAcknowledgement") else "failed"
            interrupt(state, request(old), 0, reason, False)
            if op in ("crash", "custodyLost"):
                state["progress"]["custody"] = False
            reply = state["phase"]
    return row(op, args, state, reply), predicates


def audits(record):
    s = record["s"]
    p, c, pub, m = (s[key] for key in ("progress", "content", "publication", "mounted"))
    app, dmg, rec = s["appResult"], s["dmgResult"], s["reconciliation"]
    n, a, phase = p["count"], s["attempt"], s["phase"]
    req, stop, receipt = record["requested"], p["stoppedAt"], pub["receiptAttempt"]

    def implies(condition, claim):
        return not condition or claim

    ordered = all((
        0 <= n <= 62, p["last"] == n,
        req == n + 1 and p["custody"] and n < 62 if phase == "active" else req == 0,
        implies(n >= 9, a in (1, 2)), p["consumed"] == grant(n),
        implies(stop != 0, n == p["cut"] and receipt == 0),
    ))
    nested = all((
        implies(12 <= n < 19, c["app"] == 5),
        implies(c["app"] in (5, 6), n >= 12),
        implies(n >= 17, c["zip"] == 14),
        implies(n >= 18, app["id"] != 0 and app["submitted"] == 14 == c["zip"]),
        app["validated"] == (n >= 20),
        implies(c["image"] != 0, app["validated"] and c["frozen"] == frozen(a)),
        implies(n >= 19, c["app"] == 6),
        implies(n >= 27, dmg["id"] not in (0, app["id"]) and dmg["submitted"] == 8),
        dmg["validated"] == (n >= 29),
        implies(25 <= n < 28, c["image"] == 8),
        implies(n >= 28, c["image"] == image(a)),
        implies(34 <= n < 43 or 44 <= n < 51 or n >= 52, m["observed"] == c["frozen"] == frozen(a)),
        m["detaches"] == sum(n >= effect for effect in DETACH),
        implies(n >= 36, c["measured"] == image(a) == c["image"]),
        implies(n >= 37, c["checksumRevision"] == c["image"]),
        implies(n >= 38, c["manifestAttempt"] == a and c["manifestRevision"] == c["image"]),
        implies(n >= 55, c["caskRevision"] == c["image"]),
    ))
    handoff = all((
        implies(n >= 47, pub["approvedAttempt"] == c["manifestAttempt"] == a and pub["approvedDestination"] == 13),
        pub["moves"] == int(n >= 57),
        (pub["destination"] == "moved") == (pub["moves"] == 1),
        implies(pub["destination"] == "unknown", pub["moves"] == 0 and phase == "recovery"),
        (receipt != 0) == (n == 62),
        implies(n == 62, phase == "received" and receipt == a == pub["approvedAttempt"]
                and pub["moves"] == 1 and p["consumed"] == 3 and m["status"] == "detached"
                and m["detaches"] == 3 and stop == 0 and s["cleanup"] == "none"
                and c["checksumRevision"] == c["caskRevision"] == c["image"]),
        implies(phase in ("recovery", "failed", "refused"), stop != 0 and receipt == 0),
        implies(rec["submission"] != 0, phase == "recovery" and receipt == 0 and rec["submission"] == stop),
        implies(rec["drift"] != 0, rec["drift"] == stop),
        s["origStage"] == 4 and s["origInstall"] == 1,
    ))
    safe = ordered and nested and handoff
    return dict(orderedPrefix=ordered, nestedEvidence=nested, handoffEvidence=handoff,
                safe=safe, noReceipt=receipt == 0 and safe)


class EvidenceError(ValueError):
    pass


def unique_object(pairs):
    obj = {}
    for key, value in pairs:
        if key in obj:
            raise EvidenceError(f"duplicate JSON key {key!r}")
        obj[key] = value
    return obj


def invalid_number(token):
    raise EvidenceError(f"unexpected JSON number {token!r}")


def fields(value, keys, path):
    if not isinstance(value, dict) or set(value) != set(keys):
        raise EvidenceError(f"{path}: expected exactly {', '.join(sorted(keys))}")


STRINGS = {
    "op": OPS,
    "reply": ("ready", "started", "accepted", "refused", "observed", "recovery", "contained", "failed", "unknown"),
    "outcome": (*OUTCOMES, "none"),
    "phase": ("idle", "active", "failed", "refused", "recovery", "received"),
    "status": ("none", "open", "checked", "detached", "unknown"),
    "cleanup": ("none", "pending", "contained"),
    "destination": ("absent", "occupied", "moved", "unknown"),
}
BOUNDS = dict(effect=62, requested=62, count=62, last=62, stoppedAt=62, cut=62,
              consumed=3, detaches=3, moves=1, attempt=2, id=2, approvedAttempt=2,
              receiptAttempt=2, manifestAttempt=2, submission=62, drift=62)


def decode(value, template, path):
    if isinstance(template, dict):
        fields(value, template, path)
        return {key: decode(value[key], child, f"{path}.{key}") for key, child in template.items()}
    name = path.rsplit(".", 1)[-1]
    if type(template) is int:
        fields(value, ("#bigint",), path)
        token = value["#bigint"]
        if not isinstance(token, str) or not re.fullmatch(r"0|[1-9][0-9]?", token):
            raise EvidenceError(f"{path}: expected a canonical nonnegative ITF bigint")
        number = int(token)
        if number > BOUNDS.get(name, 21):
            raise EvidenceError(f"{path}: bigint outside the desktop image domain")
        return number
    if type(value) is not type(template) or (isinstance(value, str) and value not in STRINGS[name]):
        raise EvidenceError(f"{path}: invalid {name} value {value!r}")
    return value


def read_trace(raw):
    doc = json.loads(raw.decode("utf-8"), object_pairs_hook=unique_object,
                     parse_float=invalid_number, parse_constant=invalid_number)
    fields(doc, ("#meta", "vars", "states"), "trace")
    meta = doc["#meta"]
    if not isinstance(meta, dict) or meta.get("format") != "ITF" or meta.get("status") != "ok":
        raise EvidenceError("trace.#meta: expected successful ITF")
    if doc["vars"] != VARS:
        raise EvidenceError(f"trace.vars: expected {VARS!r} in order")
    if not isinstance(doc["states"], list) or not doc["states"]:
        raise EvidenceError("trace.states: expected a nonempty array")
    decoded = []
    for index, entry in enumerate(doc["states"]):
        path = f"states[{index}]"
        fields(entry, (*VARS, "#meta"), path)
        meta = entry["#meta"]
        fields(meta, ("index",), f"{path}.#meta")
        if type(meta["index"]) is not int or meta["index"] != index:
            raise EvidenceError(f"{path}.#meta.index: expected {index}")
        decoded.append({key: decode(entry[key], INIT[key], f"{path}.{key}") for key in VARS})
    return decoded


def first_difference(expected, actual, path):
    if isinstance(expected, dict):
        for key, child in expected.items():
            mismatch = first_difference(child, actual[key], f"{path}.{key}")
            if mismatch:
                return mismatch
    elif expected != actual:
        return dict(path=path, expected=expected, actual=actual)
    return None


def require_equal(expected, actual, path):
    mismatch = first_difference(expected, actual, path)
    if mismatch:
        raise EvidenceError(f"{mismatch['path']}: expected {mismatch['expected']!r}, got {mismatch['actual']!r}")


def completion(a, effect, observed, binding=0, *, outcome="clean"):
    return dict(attempt=a, effect=effect, outcome=outcome, observed=observed, binding=binding,
                explicitKeychain=effect in KEYCHAIN)


# Fixed fixture edges that discriminate the event label itself. Use ITF indices
# and literal fixture operands, never a post-state projection or rendered reply.
ANCHORS = {
    "failed_produce_grant": {2: ("complete", completion(1, 1, 1, 12, outcome="failed"))},
    "duplicate_completion": {14: ("complete", completion(1, 12, 3))},
    "failed_detach": {36: ("complete", completion(1, 35, 3, outcome="failed")),
                      37: ("contain", dict(EMPTY, outcome="clean"))},
    "crash_after_move": {59: ("restart", EMPTY), 60: ("begin", dict(EMPTY, attempt=2))},
    "lost_acknowledgement": {63: ("lostAcknowledgement", EMPTY), 64: ("complete", completion(1, 62, 1, 9))},
}
for attempt, name in ((1, "release_a"), (2, "release_b")):
    ANCHORS[name] = {
        1: ("begin", dict(EMPTY, attempt=attempt)),
        2: ("complete", completion(attempt, 1, attempt, 12)),
        19: ("complete", completion(attempt, 18, attempt, 14)),
        28: ("complete", completion(attempt, 27, 3 - attempt, 8)),
        63: ("complete", completion(attempt, 62, attempt, image(attempt))),
    }
    for effect in ATTACH:
        ANCHORS[name][effect + 1] = ("complete", completion(attempt, effect, image(attempt), 3))
    for effect in OBSERVE:
        ANCHORS[name][effect + 1] = ("complete", completion(attempt, effect, frozen(attempt), image(attempt)))


def gap_descriptions():
    gaps = {
        "first_grant_clean": "A active at request 1 takes a clean produce grant, advancing only to request 2.",
        "first_grant_failed": "A active at request 1 receives failed produceGrant, cutting at 0 and stopping at 1.",
        "crash_at_first_grant": "A active at request 1 takes restart/stop(crash) before the first completion.",
        "absent_app_id_default": "Complete appAccept with default ID A while the entering app ticket ID is absent.",
        "duplicate_sign_outer": "At request 13 after signOuter, record refused completion of effect 12 with request still 13.",
        "foreign_completion_at_13": "At request 13 for A, record B's refused effect 13 with request still 13.",
        "contain_failed_detach": "After failed production detach, confirm containment with a detached mount, unchanged detaches and stop.",
        "crash_after_move": "Restart active A after move, rendering crash and preserving its moved publication.",
        "restart_after_move": "Restart non-active A after move with custody still held, clearing custody and preserving publication.",
        "late_completion_after_move": "Complete the old stop boundary after A has moved and stopped, retaining its publication.",
        "foreign_begin_after_move": "Refuse a begin for B after A has moved and stopped, retaining A's publication.",
    }
    for attempt in (1, 2):
        a, other = "AB"[attempt - 1], "BA"[attempt - 1]
        gaps[f"receipt_{a}"] = f"Attempt {a} takes effect 62 and retains exactly one move with request 0."
        for effect in (*ATTACH, *OBSERVE):
            gaps[f"mount_{a}_{effect}"] = f"Attempt {a} takes effect {effect} with independent image and frozen-app classes."
        for app in ("A", "B"):
            dmg = "B" if app == "A" else "A"
            gaps[f"tickets_{a}_app_{app}_dmg_{dmg}"] = (
                f"Attempt {a} submits archivedZip with app ID {app}, then signedImage with opposite DMG ID {dmg}."
            )
    return gaps


REQUIRED = gap_descriptions()


def discriminate(before, after):
    op, args, reply = (after[key] for key in ("op", "input", "reply"))
    old, new = before["s"], after["s"]
    a, e = old["attempt"], args["effect"]
    req = before["requested"]
    if a not in (1, 2):
        return
    name = "AB"[a - 1]
    if op == "complete":
        if a == 1 and req == 1:
            for outcome, label in (("clean", "clean"), ("failed", "failed")):
                if args == completion(1, 1, 1, 12, outcome=outcome):
                    yield f"first_grant_{label}"
        if a == 1 and req == 13 and reply == "refused":
            if args == completion(1, 12, 3) and new == old:
                yield "duplicate_sign_outer"
            if args == completion(2, 13, 3) and new == old:
                yield "foreign_completion_at_13"
        # Terminal late uses the old stop boundary even though requested is zero.
        late_inputs = {
            58: completion(a, 58, image(a)),
            59: completion(a, 59, image(a), a),
            60: completion(a, 60, 3),
            61: completion(a, 61, image(a), a),
            62: completion(a, 62, a, image(a)),
        }
        if (a == 1 and old["publication"]["moves"] == 1 and req == 0 and reply == "refused"
                and args == late_inputs.get(old["progress"]["stoppedAt"]) and new == old):
            yield "late_completion_after_move"
        if reply != "accepted":
            return
        if req == 18 and old["appResult"]["id"] == 0 and args == completion(a, 18, 1, 14):
            yield "absent_app_id_default"
        app = old["appResult"]["id"]
        if req == 27 and app in (1, 2) and args == completion(a, 27, 3 - app, 8):
            yield f"tickets_{name}_app_{'AB'[app - 1]}_dmg_{'BA'[app - 1]}"
        if req in ATTACH and args == completion(a, req, image(a), 3):
            yield f"mount_{name}_{req}"
        if req in OBSERVE and args == completion(a, req, frozen(a), image(a)):
            yield f"mount_{name}_{req}"
        if req == 62 and args == completion(a, 62, a, image(a)):
            yield f"receipt_{name}"
    elif op == "crash" and a == 1:
        if req == 1:
            yield "crash_at_first_grant"
        if req == 58 and old["publication"]["moves"] == 1:
            yield "crash_after_move"
    elif op == "restart" and a == 1 and req == 0 and old["publication"]["moves"] == 1:
        if old["progress"]["custody"]:
            yield "restart_after_move"
    elif op == "begin" and a == 1 and req == 0 and old["publication"]["moves"] == 1:
        if args == dict(EMPTY, attempt=2) and reply == "refused":
            yield "foreign_begin_after_move"
    elif op == "contain" and reply == "contained" and old["mounted"]["status"] == "checked":
        if old["progress"]["stoppedAt"] == 35:
            yield "contain_failed_detach"


def inspect_trace(rows, anchors=None):
    """Yield witnessed edges only after validating the entire trace."""
    anchors = anchors or {}
    require_equal(INIT, rows[0], "states[0]")
    if anchors and max(anchors) >= len(rows):
        raise EvidenceError(f"missing fixed fixture edge at states[{max(anchors)}]")
    witnesses = []
    app_submission = None
    for index, after in enumerate(rows[1:], 1):
        before = rows[index - 1]
        path = f"states[{index}]"
        op, args = anchors.get(index, (after["op"], after["input"]))
        if op == "init":
            raise EvidenceError(f"{path}.op: init is only permitted at index 0")
        if ((op == "complete" or op == "contain") and args["outcome"] not in OUTCOMES
                or op == "begin" and args["attempt"] == 0
                or op == "complete" and args["attempt"] == 0):
            raise EvidenceError(f"{path}.input: invalid operands for {op}")
        expected, predicates = successor(before, op, args)
        require_equal(expected, after, path)
        before_audit, after_audit = audits(before), audits(expected)
        if not before_audit["safe"] or not after_audit["safe"]:
            raise EvidenceError(f"{path}: ordinary audit violation {before_audit!r} -> {after_audit!r}")
        if op == "complete" and args["effect"] == 18 and expected["reply"] == "accepted":
            app_submission = (index - 1, index, before, after, expected, predicates)
        for label in discriminate(before, expected):
            edge = (index - 1, index, before, after, expected, predicates)
            companion = app_submission if label.startswith("tickets_") else None
            if label.startswith("tickets_") and companion is None:
                raise EvidenceError(f"{path}: missing app submission for ticket pair")
            witnesses.append((label, edge, companion))
    return witnesses


def digest(data):
    return sha256(data).hexdigest()


def canonical(value):
    return json.dumps(value, sort_keys=True, separators=(",", ":")).encode("utf-8")


def evidence(edge):
    previous, index, before, after, expected, predicates = edge
    return dict(predecessorIndex=previous, successorIndex=index, predecessor=before, successor=after,
                expectedSuccessor=expected, predicates=dict(edge=predicates, predecessor=audits(before),
                                                            successor=audits(expected)))


def record_corpus(path, report, directed):
    if not path.is_dir():
        raise EvidenceError(f"{path}: expected an ITF directory")
    paths = sorted(path.glob("*.itf.json"))
    if not paths:
        raise EvidenceError(f"{path}: no ITF files")
    if directed and len(paths) != 107:
        report["errors"].append(f"{path}: expected 107 directed traces, found {len(paths)}")
    corpus = dict(directory=str(path), traceCount=len(paths), validatedTraces=0, rows=0, edges=0,
                  counts=Counter(), files={}, witnesses={})
    report["corpora"]["directed" if directed else "sim"] = corpus
    missing = ANCHORS.keys() - {file.name.removesuffix("_run.itf.json") for file in paths}
    if directed and missing:
        report["errors"].append(f"{path}: missing directed anchors {', '.join(sorted(missing))}")
    for file in paths:
        try:
            if file.is_symlink() or not file.is_file():
                raise EvidenceError("expected a regular trace file")
            raw = file.read_bytes()
            trace = dict(fileSha256=digest(raw))
            corpus["files"][file.name] = trace
            rows = read_trace(raw)
            name = file.name.removesuffix("_run.itf.json")
            observed = inspect_trace(rows, ANCHORS.get(name) if directed else None)
            trace.update(rows=len(rows), rowsSha256=digest(canonical(rows)))
            corpus["validatedTraces"] += 1
            corpus["rows"] += len(rows)
            corpus["edges"] += len(rows) - 1
            for label, edge, companion in observed:
                corpus["counts"][label] += 1
                if label not in corpus["witnesses"]:
                    witness = dict(file=file.name, **evidence(edge))
                    if companion:
                        witness["appSubmission"] = evidence(companion)
                    corpus["witnesses"][label] = witness
        except (ValueError, OSError, RecursionError) as exc:
            report["errors"].append(f"{file}: {exc}")
    for key in ("fileSha256", "rowsSha256"):
        members = {name: info[key] for name, info in corpus["files"].items() if key in info}
        corpus[key] = digest(canonical(members)) if len(members) == len(paths) else None


def analyze(root, include_sim=False):
    report = dict(
        scope="Retained Rust ITF source-level comparison",
        limitations=[
            "Run the same diagnostic on each retained corpus to compare rowsSha256 by filename.",
            "Sampled action choices are not recorded in ITF. Witnesses identify compatible rendered edges.",
            "Compiled Lean successors, predicate evaluations and lowering fidelity require coordinator comparison.",
        ],
        corpora={}, errors=[],
    )
    corpora = [(root, True)]
    if include_sim:
        corpora.append((root.parent / "sim", False))
    for path, directed in corpora:
        try:
            record_corpus(path, report, directed)
        except EvidenceError as exc:
            report["errors"].append(str(exc))
    counts = Counter()
    for corpus in report["corpora"].values():
        counts.update(corpus["counts"])
        corpus["gaps"] = sorted(REQUIRED.keys() - corpus["counts"].keys())
        corpus["counts"] = {name: corpus["counts"][name] for name in REQUIRED}
    report["counts"] = {name: counts[name] for name in REQUIRED}
    report["gaps"] = [dict(discriminator=name, requiredEdge=description)
                      for name, description in REQUIRED.items() if counts[name] == 0]
    return report


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, required=True, help="directory containing the 107 directed traces")
    parser.add_argument("--sim", action="store_true", help="also read .itf.json files in the sibling sim directory")
    args = parser.parse_args()
    report = analyze(args.root, args.sim)
    print(json.dumps(report, indent=2, sort_keys=True))
    if report["errors"]:
        return 2
    return int(bool(report["gaps"]))


if __name__ == "__main__":
    raise SystemExit(main())
