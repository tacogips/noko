#!/usr/bin/env python3
"""Replay the reviewed generation ITF inventory against an external Odin guard consumer."""

import argparse
from dataclasses import dataclass
import hashlib
import json
from pathlib import Path
import re
import stat
import subprocess
import sys


MODEL = "tests/desktop_delivery/managed/generation.qnt"
MODEL_SHA = "713e74aad17b30892c5642ecaa0f30fe05fb0fbf08afe246eeed687fa08eaf3b"
LEDGER_SHA = "a4ca7da865dc48ccf76d6abe5241ca14f7932c9a27850d883eada18a2b0722bd"
NAMED = tuple("""
approved_start_run mixed_first_refusal_run app_only_replacement_refusal_run
restored_cli_name_refusal_run queued_cli_replacement_refusal_run drift_before_enqueue_run
loss_before_enqueue_run stale_rollback_refusal_run lost_owner_fence_run fresh_restart_run
idle_reconcile_is_not_restart_run attached_denies_jobs_run unconfirmed_join_run
delivered_before_loss_run interruption_before_exec_run equal_pin_sequence_refusal_run
interrupted_upgrade_old_receipt_run interrupted_upgrade_new_receipt_run no_handoff_run
""".split())
INVENTORY = tuple(f"named/{name}.itf.json" for name in NAMED) + tuple(
    f"sim/{i}.itf.json" for i in range(1000)
)

# Wire ordinals shared with replay/driver_darwin.odin. Only op, arg and input
# cross into the native process. Native observations use a separate wire.
OPS = tuple("""
init install inputWrite approve approveUnreviewed disturb restoreNames untrustedEntry
loseOwner drain join reconcile observeStart exec challenge elect firstSibling beforeSelection
catalogBeforeReserve enqueue beforeSlot beforeSpawn queueIntent flushIntent queuePreparedAck
flushPreparedAck queueStartAck flushStartAck
""".split())
PHASES = (
    "", "exec", "challenge", "elect", "firstSibling", "beforeSelection", "catalogBeforeReserve",
    "enqueue", "beforeSlot", "beforeSpawn", "queueIntent", "flushIntent", "flushIntent",
    "queuePreparedAck", "flushPreparedAck", "flushPreparedAck", "queueStartAck", "flushStartAck",
    "flushStartAck",
)
FLUSHES = {"flushIntent", "flushPreparedAck", "flushStartAck"}
PHYSICAL = frozenset({
    2, 3, 4, 5, 6, 7, 8, 9, 10, 18, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29,
    31, 34, 37, 40, 41, 42, 43,
})
FULL_FAULTS = (PHYSICAL - {31, 34, 37}) | {30}
PHASE_FAULTS = {
    1: FULL_FAULTS,
    2: {7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 30, 31, 34, 38, 39},
    3: FULL_FAULTS | {34},
    4: FULL_FAULTS | {32, 33, 34, 37},
    5: FULL_FAULTS | {34, 37},
    6: FULL_FAULTS | {34, 37},
    7: {35},
    8: FULL_FAULTS | {34, 37},
    9: FULL_FAULTS | {34, 36, 37},
    **{phase: {25, 28, 36} for phase in range(10, 19)},
}
FAULTS = tuple("""
None History Status Current Previous State Receipt Run Workspace Install Home Caller
Parent Child Frame Nonce Deadline Clock Lease Channel Tree Contents MacOS App_Inode App_Bytes
App_Metadata CLI_Inode CLI_Bytes CLI_Metadata Members Cleanup App_Path CLI_Path Seal Original_App
Stamp Job_Time Original_CLI Classification Handoff Sidecar Storage Icon Plist Custody Fence
Recovery_Review Incumbent Recovery_Needed
""".split())
DECISIONS = frozenset("""
None Accepted Refused Approved Attached Partial WouldBlock Indeterminate Changed Fenced
Stopping Started NotStopped Joined ReconcileRequired Reconciled
""".split())
DECISION_SPELLING = {
    "Would_Block": "WouldBlock", "Not_Stopped": "NotStopped", "Reconcile_Required": "ReconcileRequired",
}
INT_FIELDS = {"installed": 4, "pin": 4, "owner": 2, "phase": 19, "life": 3, "route": 2, "drift": 43}
BOOL_FIELDS = ("lost", "fenced", "reconciled", "fresh", "attached", "childStarted")
STATE_FIELDS = (*INT_FIELDS, *BOOL_FIELDS)
EFFECT_CUTS = (2, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19)


class Invalid(ValueError):
    """A trace, ledger or native transcript is outside the reviewed interface."""


def require(condition, message):
    if not condition:
        raise Invalid(message)


def fields(obj, names):
    require(type(obj) is dict and obj.keys() == set(names), f"expected fields {', '.join(sorted(names))}")
    return obj


def unique_object(pairs):
    result = {}
    for key, value in pairs:
        require(key not in result, f"duplicate JSON field {key!r}")
        result[key] = value
    return result


def reject_constant(value):
    raise Invalid(f"invalid JSON constant {value!r}")


def decode(data):
    return json.loads(data.decode("utf-8"), object_pairs_hook=unique_object, parse_constant=reject_constant)


def bounded_file(path, limit):
    info = path.lstat()
    require(stat.S_ISREG(info.st_mode) and 0 < info.st_size <= limit, f"invalid file {path}")
    with path.open("rb") as source:
        data = source.read(limit + 1)
    require(len(data) == info.st_size, f"changed file {path}")
    return data


def decimal(text, upper):
    require(type(text) is str and re.fullmatch(r"0|[1-9][0-9]{0,8}", text), f"invalid decimal {text!r}")
    value = int(text)
    require(value <= upper, f"out-of-range decimal {value}")
    return value


def bigint(obj, upper):
    return decimal(fields(obj, ("#bigint",))["#bigint"], upper)


def digest(data):
    return hashlib.sha256(data).hexdigest()


def ledger_outputs(data):
    require(digest(data) == LEDGER_SHA, "ledger SHA-256 differs from the reviewed generation3a ledger")
    ledger = fields(decode(data), ("commit", "raven", "path", "inputs", "commands", "steps", "primary", "outputs"))
    require(ledger["path"] == MODEL and ledger["inputs"] == {MODEL: MODEL_SHA}, "wrong model input")
    require(ledger["primary"] == list(NAMED), "wrong directed run inventory")
    outputs = fields(ledger["outputs"], INVENTORY)
    for name, sha in outputs.items():
        require(type(sha) is str and re.fullmatch(r"[0-9a-f]{64}", sha), f"invalid digest for {name}")
    return outputs


@dataclass(frozen=True)
class Action:
    op: str
    arg: int = 0
    input: int = 0


@dataclass(frozen=True)
class Row:
    action: Action
    observed: int
    decision: str
    contract: bool
    state: dict


def validate_action(action, previous, index):
    op, arg, fault = action.op, action.arg, action.input
    require((op == "init") == (index == 0), "init must occur exactly once at index zero")
    if op in ("install", "inputWrite"):
        require(arg == previous["installed"] and fault == 0, "invalid pre-delivery receipt")
    elif op in ("approve", "approveUnreviewed"):
        require(arg in (1, 2) and fault <= (4 if op == "approveUnreviewed" else 3),
                "invalid approval arguments")
        if op == "approveUnreviewed":
            require(previous["life"] == 0 and fault == previous["installed"], "invalid unreviewed receipt")
    elif op == "disturb":
        require(fault == 0 and arg in PHYSICAL and previous["drift"] == 0 and previous["life"] != 3,
                "invalid persistent observation")
        require((arg != 34 or previous["phase"] >= 2) and (arg != 37 or previous["phase"] >= 4),
                "original descriptor observation before its cut")
    elif op == "restoreNames":
        require(fault == 0 and arg == previous["drift"] and arg in (23, 24, 26, 27)
                and previous["life"] != 3, "invalid name restoration")
    elif op == "join":
        require(arg <= 3 and fault == 0 and previous["life"] == 2, "invalid join")
    elif op == "reconcile":
        require((arg, fault) in ((0, 0), (1, 1)) or (arg, fault) == (1, 0) and previous["attached"],
                "invalid reconciliation inputs")
    elif op in OPS[OPS.index("exec"):]:
        phase = previous["phase"]
        require(phase in PHASE_FAULTS and op == PHASES[phase] and previous["life"] in (1, 2),
                "forward action outside its cut")
        require(fault == 0 or fault in PHASE_FAULTS[phase] and previous["life"] == 1
                and previous["drift"] == 0, "observation outside its cut")
        args = range(4) if op in FLUSHES else (0, 1, 2) if op == "elect" else (1, 2) if op == "beforeSelection" else (0,)
        require(arg in args, "invalid forward argument")
    else:
        require(arg == 0 and fault == 0, "unexpected action arguments")
        if op == "drain":
            require(previous["life"] == 1, "drain without custody")
        if op == "loseOwner":
            require(previous["life"] in (1, 2) and not previous["lost"], "invalid loss event")
        if op == "observeStart":
            require(previous["phase"] >= 10 and previous["life"] in (1, 2)
                    and not previous["childStarted"], "invalid child observation")


def parse_trace(data):
    trace = fields(decode(data), ("#meta", "vars", "states"))
    meta = fields(trace["#meta"], ("format", "format-description", "source", "status", "description", "timestamp"))
    require(meta["format"] == "ITF" and meta["status"] == "ok" and meta["source"] == MODEL
            and meta["format-description"] == "https://apalache-mc.org/docs/adr/015adr-trace.html"
            and type(meta["description"]) is str and meta["description"].startswith("Created by Quint on ")
            and type(meta["timestamp"]) is int and meta["timestamp"] > 0, "invalid ITF metadata")
    require(trace["vars"] == ["last", "s"], "wrong ITF variables")
    require(type(trace["states"]) is list and 2 <= len(trace["states"]) <= 61, "invalid trace length")
    rows = []
    for index, raw in enumerate(trace["states"]):
        try:
            raw = fields(raw, ("#meta", "last", "s"))
            row_index = fields(raw["#meta"], ("index",))["index"]
            require(type(row_index) is int and row_index == index, "invalid ITF row index")
            last = fields(raw["last"], ("op", "arg", "input", "observed", "decision", "contract"))
            require(type(last["op"]) is str and last["op"] in OPS, "unknown action")
            require(type(last["decision"]) is str and last["decision"] in DECISIONS, "unknown decision")
            require(last["contract"] is True, "expected a safe trace")
            action = Action(last["op"], bigint(last["arg"], 43), bigint(last["input"], 43))
            validate_action(action, rows[-1].state if rows else None, index)
            source = fields(raw["s"], STATE_FIELDS)
            state = {key: bigint(source[key], upper) for key, upper in INT_FIELDS.items()}
            require(state["pin"] <= 3 and (state["drift"] == 0 or state["drift"] in PHYSICAL),
                    "invalid frozen pin or persistent observation")
            for key in BOOL_FIELDS:
                require(type(source[key]) is bool, f"invalid boolean {key}")
                state[key] = source[key]
            rows.append(Row(action, bigint(last["observed"], 45), last["decision"], last["contract"], state))
        except Invalid as exc:
            raise Invalid(f"row {index}: {exc}") from exc
    return rows


def preflight(root, ledger):
    outputs = ledger_outputs(bounded_file(ledger, 128 * 1024))
    model = Path(__file__).resolve().parents[3] / MODEL
    require(digest(bounded_file(model, 64 * 1024)) == MODEL_SHA, "checkout model differs from reviewed input")
    for group in ("named", "sim"):
        directory = root / group
        require(stat.S_ISDIR(directory.lstat().st_mode), f"invalid trace directory {directory}")
        expected = {name.split("/")[1] for name in INVENTORY if name.startswith(group + "/")}
        actual = {child.name for child in directory.iterdir()}
        require(expected == actual, f"{group} inventory mismatch: missing {sorted(expected-actual)[:8]}, "
                f"extra {sorted(actual-expected)[:8]} (expected {len(expected)}, got {len(actual)})")
    traces = {}
    for name in INVENTORY:
        data = bounded_file(root / name, 64 * 1024)
        require(digest(data) == outputs[name], f"{name}: hash differs from reviewed ledger")
        try:
            traces[name] = parse_trace(data)
        except (ValueError, RecursionError) as exc:
            raise Invalid(f"{name}: {exc}") from exc
    return traces


@dataclass(frozen=True)
class Native:
    index: int
    op: str
    decision: str
    fault: str
    observed: int
    state: dict
    effects: int
    frozen: bool
    unsupported: bool


def decode_native(output):
    def boolean(token):
        require(token in ("true", "false"), f"invalid native boolean {token!r}")
        return token == "true"

    require(output.endswith("\n"), "truncated native transcript")
    rows = []
    for line in output.splitlines():
        cells = line.split(",")
        require(len(cells) == 21, "invalid native transcript columns")
        index, op, decision, fault, observed = cells[:5]
        decision = DECISION_SPELLING.get(decision, decision)
        require(decision in DECISIONS and fault in (*FAULTS, "Order"), "unknown native result")
        state = {key: decimal(value, upper) for (key, upper), value in zip(INT_FIELDS.items(), cells[5:12])}
        state.update({key: boolean(value) for key, value in zip(BOOL_FIELDS, cells[12:18])})
        rows.append(Native(decimal(index, 60), OPS[decimal(op, len(OPS) - 1)], decision, fault,
                           decimal(observed, 45), state, decimal(cells[18], (1 << 18) - 1),
                           boolean(cells[19]), boolean(cells[20])))
    return rows


def packet(actions):
    return bytes(value for a in actions for value in (OPS.index(a.op), a.arg, a.input)).hex()


def run_native(consumer, actions):
    result = subprocess.run([str(consumer), packet(actions)], stdin=subprocess.DEVNULL,
                            capture_output=True, env={"PATH": "", "LC_ALL": "C"}, timeout=15, check=False)
    require(result.returncode == 0 and not result.stderr,
            f"native exit {result.returncode}, stderr {result.stderr[:1024]!r}")
    require(len(result.stdout) <= 32 * 1024, "oversized native transcript")
    rows = decode_native(result.stdout.decode("ascii"))
    require(len(rows) == len(actions), "incomplete or oversized native transcript")
    for index, row in enumerate(rows):
        require(row.index == index and row.op == actions[index].op, "native row out of sequence")
    return rows


def effect_mask(state):
    mask = 0
    for bit, cut in enumerate(EFFECT_CUTS):
        if state["phase"] >= cut and (bit != 4 or state["route"] == 1):
            mask |= 1 << bit
    if state["childStarted"]:
        mask |= 1 << 17
    return mask


def edge_contract(previous, actual, action):
    """Check the model's relational safety obligations on native pre/post evidence."""
    if previous is None:
        return actual.effects == 0 and not any(actual.state.values()) and actual.decision == "None"
    pre, post = previous.state, actual.state
    if (post["life"] in (1, 2) and post["phase"] == 0
            or post["life"] == 3 and not post["fenced"]
            or post["lost"] and not post["fenced"]
            or post["reconciled"] and (post["life"] != 0 or not post["fenced"] or not post["pin"])
            or post["attached"] and (post["phase"] != 3 or post["life"] == 1)
            or post["childStarted"] and post["phase"] != 19
            or post["phase"] == 19 and not actual.effects & (1 << 10)):
        return False
    op = action.op
    freeze = op in ("approve", "approveUnreviewed") and actual.decision == "Approved"
    release = pre["life"] == 0 and (not (pre["lost"] or pre["fenced"]) or pre["reconciled"])
    if freeze:
        return (op == "approve" and release and pre["drift"] == 0 and pre["installed"] in (1, 2, 3)
                and action.input == pre["installed"] == post["installed"] == post["pin"]
                and action.arg == post["owner"] and actual.effects == 0
                and post["fresh"] == bool(pre["fenced"] and pre["reconciled"] and pre["owner"]
                                          and pre["owner"] != post["owner"]))
    if (pre["pin"], pre["owner"], pre["fresh"]) != (post["pin"], post["owner"], post["fresh"]):
        return False
    if (previous.effects & actual.effects != previous.effects or post["phase"] < pre["phase"]
            or pre["route"] and pre["route"] != post["route"]
            or pre["fenced"] and not post["fenced"] or pre["lost"] and not post["lost"]
            or pre["life"] and pre["installed"] != post["installed"]):
        return False
    if actual.decision in ("Refused", "Indeterminate"):
        return previous.effects == actual.effects and all(pre[k] == post[k] for k in ("phase", "route", "childStarted"))
    if op in PHASES[1:]:
        return (pre["life"] == 1 and not pre["lost"] and not pre["fenced"]
                and action.input == actual.observed == 0 and pre["pin"] == pre["installed"] != 0
                and pre["owner"] != 0 and (op == "enqueue" or not pre["drift"]))
    if op in ("install", "inputWrite"):
        return release and pre["drift"] == 0 and (op == "inputWrite" or pre["installed"] < 4)
    if actual.decision == "Joined":
        return (pre["life"] == 2 and action.arg == 1 and not
                (pre["fenced"] or pre["attached"] or pre["lost"] or pre["drift"]))
    if actual.decision == "Reconciled":
        return (action.arg == 1 and (not pre["attached"] or action.input == 1)
                and (pre["life"] == 3 or pre["life"] == 0 and pre["drift"] != 0))
    if actual.decision == "Started":
        return pre["phase"] == 19 and bool(previous.effects & (1 << 16))
    return True


def compare(expected, actual, previous):
    differences = {}
    for key, want in expected.state.items():
        if actual.state[key] != want:
            differences[key] = [want, actual.state[key]]
    wanted = {"decision": expected.decision, "observed": expected.observed, "effects": effect_mask(expected.state),
              "contract": expected.contract, "frozen": True}
    got = {"decision": actual.decision, "observed": actual.observed, "effects": actual.effects,
           "contract": edge_contract(previous, actual, expected.action), "frozen": actual.frozen}
    for key, want in wanted.items():
        if got[key] != want:
            differences[key] = [want, got[key]]
    join_without_loss = actual.op == "join" and previous is not None and not previous.state["lost"]
    if actual.op in PHASES[1:] or join_without_loss or actual.op in ("untrustedEntry", "loseOwner"):
        # These operations report the consuming comparison verbatim. Approval
        # summarizes receipt mismatch as Current or exact state while the guard
        # can return Previous first. Delivery/reconcile report their own veto
        # even when the model records a separate physical observation.
        # A lost join's full observation can independently fail the channel
        # check while ITF records its separate persistent drift observation.
        fault = FAULTS[expected.observed]
        if actual.fault != fault:
            differences["fault"] = [fault, actual.fault]
    return differences


@dataclass(frozen=True)
class Control:
    name: str
    actions: tuple
    phase: int
    life: int
    decision: str
    fault: str
    target_life: int | None = None
    fenced: bool | None = None


def prefix(phase):
    actions = [Action("init"), Action("install")]
    if phase == 0:
        return actions
    actions.append(Action("approve", 1, 1))
    cursor = 1
    partial = {11, 14, 17}
    while cursor < phase:
        op = PHASES[cursor]
        arg = (0 if cursor + 1 == phase else 1) if op in FLUSHES else int(op == "beforeSelection")
        actions.append(Action(op, arg))
        cursor += 2 if cursor in partial and arg == 1 else 1
    return actions


def control_inventory():
    # Same independent consuming cuts as the reviewed omissions. Every
    # control feeds the failed comparison to the unmodified native guard.
    names = """history clean current previous state receipt run workspace install home caller parent
    child frame nonce deadline clock lease channel tree contents macos app_inode app_bytes app_metadata
    cli_inode cli_bytes cli_metadata members cleanup app_path cli_path seal original_app stamp job_time
    original_cli classification handoff sidecar storage icon plist""".split()
    by_phase = {
        2: {11, 12, 13, 14, 15, 16, 17, 19, 31, 34, 38, 39},
        4: {23, 27, 32, 33, 37}, 8: {26}, 7: {35}, 9: {36},
    }

    def at(name, actions, phase, life, target, decision, fault, target_life=None, fenced=None):
        return Control("omit_" + name, (*actions, target), phase, life, decision, fault, target_life, fenced)

    controls = [at("history", prefix(0), 0, 0, Action("approveUnreviewed", 1, 1), "Refused", "History", 0, False)]
    for code, name in enumerate(names[1:], 2):
        cut = next((p for p, codes in by_phase.items() if code in codes), 1)
        controls.append(at(name, prefix(cut), cut, 1, Action(PHASES[cut], 0, code),
                           "Refused", FAULTS[code], 2, True))
    for code, name in ((23, "app_inode"), (26, "cli_inode"), (25, "app_metadata"), (28, "cli_metadata"),
                       (36, "job_time")):
        actions = prefix(18)
        injected = code
        if code in (23, 26):
            actions.append(Action("disturb", code))
            injected = 0
        controls.append(at("pending_" + name, actions, 18, 1, Action("flushStartAck", 1, injected),
                           "Indeterminate", FAULTS[code], 2, True))

    draining = [*prefix(4), Action("drain")]
    unjoined = [*draining, Action("join", 0)]
    lost_joined = [*prefix(4), Action("loseOwner"), Action("join", 2)]
    attached = [*prefix(3), Action("elect", 1), Action("join", 1)]
    rolled_back = [*prefix(0), Action("install", 1), Action("install", 2)]
    controls += [
        at("rollback_state", rolled_back, 0, 0, Action("approve", 1, 1), "Refused", "Previous", 0, False),
        at("lost_owner", [*prefix(7), Action("loseOwner")], 7, 2, Action("enqueue"), "Refused", "Channel", 2, True),
        at("fenced_advance", unjoined, 4, 2, Action("firstSibling"), "Refused", "Fence", 2, True),
        at("fenced_approval", lost_joined, 4, 3, Action("approve", 2, 1), "Refused", "Fence", 3, True),
        at("unjoined_approval", unjoined, 4, 2, Action("approve", 2, 1), "Refused", "Custody", 2, True),
        at("unjoined_delivery", unjoined, 4, 2, Action("install", 1), "Refused", "Custody", 2, True),
        at("delivery_drift", [*prefix(0), Action("disturb", 2)], 0, 0, Action("install", 1), "Refused", "Status", 0, False),
        at("join_fence", unjoined, 4, 2, Action("join", 1), "ReconcileRequired", "None", 3, True),
        at("join_drift", [*draining, Action("disturb", 23)], 4, 2, Action("join", 1), "ReconcileRequired", "App_Inode", 3, True),
        at("reconcile_review", lost_joined, 4, 3, Action("reconcile"), "Refused", "Recovery_Review", 3, True),
        at("reconcile_incumbent", attached, 3, 3, Action("reconcile", 1, 0), "Refused", "Incumbent", 3, True),
        at("reconcile_clean_idle", prefix(0), 0, 0, Action("reconcile", 1, 1), "Refused", "Recovery_Needed", 0, False),
        at("reconcile_unjoined", [*unjoined, Action("disturb", 23)], 4, 2, Action("reconcile", 1, 1), "Refused", "Custody", 2, True),
    ]
    return controls


def check_control(control, rows):
    require(len(rows) == len(control.actions) and not any(row.unsupported for row in rows),
            "incomplete control")
    require(all(row.frozen and row.effects == effect_mask(row.state) for row in rows),
            "inconsistent production cursor, frozen approval or effects")
    for earlier, later, action in zip([None, *rows], rows[:-1], control.actions):
        require(edge_contract(earlier, later, action), "unsafe control prefix")
        if action.op in (*PHASES[1:], "approve", "install"):
            expected = ("Approved" if action.op == "approve" else "Attached" if action.op == "elect" and action.arg == 1
                        else "Partial" if action.op in FLUSHES and action.arg == 0 else "Accepted")
            require(later.decision == expected, f"control prefix {action.op}: expected {expected}, got {later.decision}")
    pre, got = rows[-2:]
    require((pre.state["phase"], pre.state["life"]) == (control.phase, control.life), "wrong pre-cut cursor")
    require((got.decision, got.fault) == (control.decision, control.fault),
            f"expected {control.decision}/{control.fault}, got {got.decision}/{got.fault}")
    require((got.state["life"], got.state["fenced"]) == (control.target_life, control.fenced),
            "wrong custody after denial")
    require(edge_contract(pre, got, control.actions[-1]) and not got.state["reconciled"],
            "target released authority or failed edge contract")
    for key in ("installed", "phase", "route", "pin", "owner", "fresh", "attached", "lost", "drift", "childStarted"):
        require(pre.state[key] == got.state[key], f"target changed {key}")
    require(pre.effects == got.effects, "target published a forbidden effect")


def replay_report(consumer, traces):
    matched = 0
    total = sum(len(rows) for rows in traces.values())
    failures, unsupported = [], []
    matched_traces = 0
    for name, expected in traces.items():
        try:
            rows = run_native(consumer, [row.action for row in expected])
        except (OSError, ValueError, subprocess.TimeoutExpired) as exc:
            failures.append({"trace": name, "error": str(exc), "notComparedRows": len(expected)})
            continue
        previous = None
        first_issue = None
        later_mismatches = 0
        for want, got in zip(expected, rows):
            differences = compare(want, got, previous)
            if got.unsupported or differences:
                detail = {"trace": name, "index": got.index, "op": got.op, "nativeFault": got.fault,
                          "differences": differences}
                if got.unsupported:
                    detail["reason"] = "public idle status input cannot express this isolated observation"
                    detail["observation"] = got.observed
                    unsupported.append(detail)
                elif first_issue is None:
                    failures.append(detail)
                else:
                    later_mismatches += 1
                if first_issue is None:
                    first_issue = detail
            else:
                matched += 1
            previous = got
        if first_issue is None:
            matched_traces += 1
        else:
            first_issue["laterMismatches"] = later_mismatches
    return {"traces": len(traces), "matchedTraces": matched_traces, "rows": total, "matchedRows": matched,
            "failures": failures, "unsupported": unsupported,
            "ok": matched == total and not (failures or unsupported)}


def controls_report(consumer):
    controls = control_inventory()
    require(len(controls) == len({control.name for control in controls}) == 61, "wrong native control inventory")
    failures = []
    for control in controls:
        try:
            check_control(control, run_native(consumer, control.actions))
        except (OSError, ValueError, subprocess.TimeoutExpired) as exc:
            failures.append({"control": control.name, "error": str(exc)})
    return {"controls": len(controls), "passed": len(controls) - len(failures), "failures": failures, "ok": not failures}


def main(argv=None):
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--consumer", required=True, type=Path, help="coordinator-built Darwin replay executable")
    cli.add_argument("--controls-only", action="store_true")
    cli.add_argument("--ledger", type=Path)
    cli.add_argument("--trace-root", type=Path, help="directory containing the exact named/ and sim/ inventories")
    args = cli.parse_args(argv)
    if args.controls_only:
        if args.ledger or args.trace_root:
            cli.error("--controls-only takes no trace inputs")
    elif not args.ledger or not args.trace_root:
        cli.error("--ledger and --trace-root are required for replay")
    try:
        consumer = args.consumer.resolve(strict=True)
        require(consumer.is_file(), "missing native consumer")
        traces = None if args.controls_only else preflight(args.trace_root, args.ledger)
        report = {"controls": controls_report(consumer)}
        if traces is not None:
            report["ledgerSha256"] = LEDGER_SHA
            report["modelSha256"] = MODEL_SHA
            report["replay"] = replay_report(consumer, traces)
        report["ok"] = report["controls"]["ok"] and (traces is None or report["replay"]["ok"])
    except (OSError, ValueError, RecursionError) as exc:
        report = {"ok": False, "error": str(exc)}
    print(json.dumps(report, indent=2, sort_keys=True))
    return 0 if report["ok"] else 1


if __name__ == "__main__":
    sys.exit(main())
