#!/usr/bin/env python3
"""Gate A replay of Session.qnt through the compiled guarded consumer.

usage: replay.py [--work DIR] [--mode none|speed|both] [--baseline-only]
                 [--seeds N,N] [--traces N] [--steps N]

Runs under `raven builds run` (pinned quint with the Rust backend, pinned odin)
from anywhere inside the checkout. Everything generated stays under the
`--work` directory, which must be a subdirectory of the checkout's `.raven`.
See replay.md for the contract, the mapping and the open repair tasks.

Flow: typecheck the model, generate every deterministic `*Test` witness and
seeded `quint run` traces as ITF, build the consumer in each mode, then send
only `op` and `inp` of each ITF state to the consumer. Every reply is compared
with the model's `res` and each field of `m`. The first mismatching row, input
and field is printed. Finally every named mutant is built from a disposable
copy of the package and must diverge semantically on its witness while the
mutated consumer still builds and exits normally.

Exit status: 0 all agree, 1 a mismatch, invariant breach, build failure,
surviving mutant or harness error, 2 usage. No known failure is accepted.
"""
import argparse
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402
from quint_version import pinned_quint_version  # noqa: E402

sys.dont_write_bytecode = True

ROOT = Path(__file__).resolve().parents[2]
MODEL = ROOT / "tests" / "provider_transport" / "Session.qnt"
MODEL_MAIN = "session"
CONSUMER_REL = "tests/provider_transport/consumer"
PACKAGE_REL = "odin/providertransport"
TRACE_DEFINE = "-define:PROVIDER_TRANSPORT_TRACE=true"

BASELINE_WITNESSES = 42  # the original design list, a retained minimum and not a cap
ADDED_WITNESSES = ("early_seal_family_failedTest", "stalled_dial_write_reentryTest")
EXPECTED_WITNESSES = BASELINE_WITNESSES + len(ADDED_WITNESSES)
WITNESS_SEED = 12345
DEFAULT_SEEDS = (12345, 5162887)
DEFAULT_TRACES = 120
DEFAULT_STEPS = 40
MODES = check_modes.select(("none", "speed"))

QUINT_TIMEOUT = 1800
BUILD_TIMEOUT = 1200
RUN_TIMEOUT = 120
SKEW_RETRIES = 3
REPORT_LIMIT = 8

EXIT_OK = 0
EXIT_FAIL = 1
EXIT_USAGE = 2
CONSUMER_EXIT_CLEAN = 0
CONSUMER_EXIT_LEAK = 1  # the consumer's own end-record report, still a normal exit
CONSUMER_EXIT_PROTOCOL = 2

PUBLIC_IDS = (1, 2, 3)
ADDRESS_IDS = range(1, 9)
MAX_PORT_CANCELS = 2
REQUIRED_OPS = {"init", "dial", "answer", "seal", "connect", "peer", "tls", "handout", "tick", "write", "read",
                "set_deadline", "set_timeout", "close", "release", "reenter", "late", "signal_cancel",
                "signal_revoke"}
REQUIRED_FAULTS = {"Policy", "Resolution", "Connect", "Peer", "Tls_Validation", "Tls_Protocol", "Timeout",
                   "Cancelled", "Revoked"}
REQUIRED_STAGES = {"Bound", "Dialing", "Resolved", "Connected", "PeerVerified", "Secure", "Terminal", "Released"}


class HarnessError(Exception):
    pass


# ------------------------------------------------------------------ plumbing

def need(cond, message):
    if not cond:
        raise HarnessError(message)


def sha256_tree(paths):
    h = hashlib.sha256()
    for p in sorted(paths):
        h.update(str(p.relative_to(ROOT)).encode())
        h.update(p.read_bytes())
    return h.hexdigest()


def guarded_files():
    return list((ROOT / PACKAGE_REL).rglob("*.odin")) + list((ROOT / CONSUMER_REL).rglob("*.odin"))


def run(args, log, cwd, env, stdin=None, timeout=None):
    try:
        done = subprocess.run([str(a) for a in args], cwd=cwd, env=env, input=stdin, stdout=subprocess.PIPE,
                              stderr=subprocess.STDOUT, text=True, errors="backslashreplace", timeout=timeout)
        code, out = done.returncode, done.stdout
    except FileNotFoundError as e:
        code, out = 127, f"{e}\n"
    except subprocess.TimeoutExpired as e:
        code, out = 124, (e.stdout or "") if isinstance(e.stdout, str) else ""
        out += "\ntimeout\n"
    Path(log).write_text(out + f"\nexit status: {code}\n", encoding="utf-8")
    return code, out


def unwrap(v):
    """ITF value to plain Python."""
    if isinstance(v, dict):
        if "#bigint" in v:
            return int(v["#bigint"])
        if "#tup" in v:
            return [unwrap(x) for x in v["#tup"]]
        return {k: unwrap(x) for k, x in v.items() if k != "#meta"}
    if isinstance(v, list):
        return [unwrap(x) for x in v]
    return v


# ------------------------------------------------------------------ traces

class Step:
    def __init__(self, index, op, inp, res, m):
        self.index, self.op, self.inp, self.res, self.m = index, op, inp, res, m


class Trace:
    def __init__(self, name, kind, path):
        self.name, self.kind, self.path = name, kind, path
        data = json.loads(Path(path).read_text())
        self.steps = []
        for i, st in enumerate(data["states"]):
            for var in ("op", "inp", "res", "m"):
                need(var in st, f"{name}: state {i} lacks {var}")
            self.steps.append(Step(i, unwrap(st["op"]), unwrap(st["inp"]), unwrap(st["res"]), unwrap(st["m"])))
        need(self.steps and self.steps[0].op == "init", f"{name}: first state is not init")
        self.plan = make_plan(self)


def mid_dial(m):
    return m["stage"] in ("Dialing", "Resolved", "Connected", "PeerVerified") or (
        m["stage"] == "Secure" and not m["handed"])


def inert(m):
    return m["stage"] in ("Terminal", "Released")


def outstanding_ports(m):
    """Native resolver ports with no delivery, as a bit mask (A is 1, AAAA is 2).

    The model's `resolverLive` is the logical lifetime, from the admitted dial
    to seal or the first teardown. The Darwin API gives one reply per port and
    a delivered port is consumed, so only a family without a delivery is
    outstanding and only that one may be cancelled."""
    if not m["resolverLive"]:
        return 0
    return (0 if m["done4"] else 1) | (0 if m["done6"] else 2)


def popcount(x):
    return bin(x).count("1")


def illegal_step(before, step):
    """Steps that the production dial or the pinned client cannot take, see
    consumer/README.md. Every trace is replayed in full. A trace that holds one
    of these steps FAILS, it is never cut or skipped, so the model's `step`
    action must stay inside production reach."""
    op, inp = step.op, step.inp
    if op in ("write", "read") and mid_dial(before):
        return "L1-connection-call-during-dial"
    if op in ("set_deadline", "set_timeout") and mid_dial(before):
        return "L2-limit-setter-during-dial"
    if op == "close" and not before["handed"]:
        return "L9-close-without-connection"
    if op in ("handout", "peer") and inp.get("peer", 0) not in ADDRESS_IDS:
        return "L3-peer-id-outside-table"
    if op == "handout" and not inert(before) and before["handed"]:
        return "L4-second-handout"
    if op == "handout" and not inert(before) and inp.get("limit", 0) != before["dialLim"]:
        return "L5-handout-limit-differs-from-dial"
    if op == "peer" and not inert(before) and before["stage"] != "Connected":
        return "L6-peer-outside-connected"
    if op == "seal" and not inert(before) and before["stage"] != "Dialing":
        return "L7-seal-outside-dialing"
    if op == "connect" and not inert(before) and before["stage"] != "Resolved":
        return "L8-connect-outside-resolved"
    return None


class Plan:
    def __init__(self, lines, illegal):
        self.lines, self.illegal = lines, illegal


def make_plan(trace):
    steps, illegal = trace.steps, None
    for i, s in enumerate(steps):
        if i > 0 and illegal is None:
            why = illegal_step(steps[i - 1].m, s)
            if why:
                illegal = (i, why)
    # Only op and inp are sent, for every step. Never res, m or an earlier observation.
    lines = [json.dumps({"op": s.op, "inp": s.inp}, sort_keys=True) for s in steps]
    return Plan(lines, illegal)


# ------------------------------------------------------------------ comparison

STAGE_NAMES = {"PeerVerified": "Peer_Verified"}
SAME_RES = {"Ok", "Eof", "Error", "Invalid_Input", "Resolution", "Connect", "Tls_Validation", "Tls_Protocol",
            "Incomplete", "Pending", "Ignored", "Failed", "Refused", "Noop", "True", "False"}
RELEASED_RES = {"signal_cancel": "Ok", "signal_revoke": "Ok", "set_deadline": "Ignored", "set_timeout": "False",
                "close": "Noop", "release": "Noop", "reenter": "Ignored", "late": "Ignored", "answer": "Ignored"}
STOP_RES = ("Timeout", "Cancelled", "Revoked", "Clock")


def expected_res(op, before, model_res):
    """Acceptable (res, prod_op or None) pairs of the consumer README mapping."""
    if op == "init":
        return [("Ok", None)]
    if before["stage"] == "Released":
        return [(RELEASED_RES.get(op, "Released"), None)]
    if model_res in SAME_RES:
        return [(model_res, None)]
    if model_res == "Partial":
        return [("Ok", None)]
    if model_res == "Peer":
        return [("Policy_Denied", None)]
    if model_res == "Policy_Denied":
        return [("Policy_Denied", None)] + ([("Tls_Protocol", None)] if op == "tls" else [])
    if model_res in STOP_RES:
        if op in ("write", "read"):
            return [("Timeout", None)] if model_res == "Timeout" else [("Error", model_res)]
        if op == "tick" and before["handed"]:
            return [(model_res, model_res)]
        if model_res == "Timeout":
            return [("Timeout", None)]
        if model_res == "Cancelled":
            return [("Cancelled", None)]
        if model_res == "Revoked":
            return [("Cancelled", "Revoked")]
        return [("Invalid_Input", "Clock")]
    return []


def expected_view(m, cancel_mask):
    """cancel_mask is the set of ports the model's teardowns cancelled so far,
    each teardown cancelling the ports that were outstanding at that step."""
    released = m["stage"] == "Released"
    v = {
        "stage": STAGE_NAMES.get(m["stage"], m["stage"]), "fault": m["fault"], "dest": m["dest"],
        "dials": m["dials"], "connects": m["connects"], "resolver_starts": m["resolverStarts"],
        "writes": m["writes"], "possible_write": m["possible"], "pin_set": m["pinSet"],
        "pin": m["pin"] if m["pinSet"] else 0,
        "alloc_failed": False, "cleanup_failed": False, "reentry": m["reentry"], "io_failed": m["ioFailed"],
        "fired": m["fired"], "clock_fault": m["clockFault"],
        "start": m["start"], "prev": m["prev"], "turn_end": m["turnEnd"], "phase_end": m["phaseEnd"],
        "op_end": m["opEnd"], "busy": mid_dial(m), "closed": m["closed"], "handed": m["handed"],
        "released": released, "inspect_ok": not released,
        "fd_open": m["fdOpen"], "fd_closes": m["fdCloses"], "stray_close": False,
        "resolver_live": outstanding_ports(m) != 0, "ports_live": popcount(outstanding_ports(m)),
        "port_cancels": popcount(cancel_mask), "cancel_mask": cancel_mask, "double_cancel": False,
        "late": m["late"], "bytes": m["bytes"], "rx": m["rx"], "head_seen": m["headSeen"], "phase": m["phase"],
        "peer_id": m["peerId"], "trust_pending": m["trustPending"] and m["stage"] == "PeerVerified",
        "writes_at_fault": m["writesAtFault"], "writes_at_release": m["writesAtRelease"],
        "frees": m["frees"], "bad_frees": 0,
        "last_write.end": m["lastWrite"]["end"],
    }
    if m["writes"] > 0:
        for k in ("now", "dest", "pin", "peer"):
            v["last_write." + k] = m["lastWrite"][k]
    return v


def observed_view(reply):
    o, lw = reply["obs"], reply["obs"]["last_write"]
    v = {
        "stage": o["stage"], "fault": o["fault"], "dest": o["dest"], "dials": o["dials"],
        "connects": o["connects"], "resolver_starts": o["resolver_starts"], "writes": o["writes"],
        "possible_write": o["possible_write"], "pin_set": o["pin_set"], "pin": o["pin"],
        "alloc_failed": o["alloc_failed"], "cleanup_failed": o["cleanup_failed"], "reentry": o["reentry"],
        "io_failed": o["io_failed"], "fired": o["fired"], "clock_fault": o["clock"] != "None",
        "start": o["start"], "prev": o["prev"], "turn_end": o["turn_end"], "phase_end": o["phase_end"],
        "op_end": o["op_end"], "busy": o["busy"], "closed": o["closed"] or o["released"],
        "handed": o["handed"], "released": o["released"], "inspect_ok": o["inspect_ok"],
        "fd_open": o["fd_open"], "fd_closes": o["fd_closes"], "stray_close": o["stray_close"],
        "resolver_live": o["resolver_live"], "ports_live": o["ports_live"],
        "port_cancels": o["port_cancels"], "cancel_mask": o["cancel_mask"], "double_cancel": o["double_cancel"],
        "late": o["late"], "bytes": o["bytes"], "rx": o["rx"], "head_seen": o["head_seen"], "phase": o["phase"],
        "peer_id": o["peer_id"], "trust_pending": o["trust_pending"],
        "writes_at_fault": o["writes_at_fault"], "writes_at_release": o["writes_at_release"],
        "frees": o["frees"], "bad_frees": o["bad_frees"],
        "last_write.end": lw["end"], "last_write.now": lw["now"], "last_write.dest": lw["dest"],
        "last_write.pin": lw["pin"], "last_write.peer": lw["peer"],
    }
    return v


def compare_step(step, before, reply, cancel_mask):
    """Returns (field, expected, observed) of the first difference, or None."""
    if reply.get("seq") != step.index or reply.get("op") != step.op:
        return "reply identity", f"seq {step.index} op {step.op}", f"seq {reply.get('seq')} op {reply.get('op')}"
    allowed = expected_res(step.op, before or {"stage": "Bound", "handed": False}, step.res)
    if not any(reply["res"] == r and (p is None or reply.get("prod_op") == p) for r, p in allowed):
        want = " or ".join(f"{r}" + (f"/{p}" if p else "") for r, p in allowed) or f"<unmapped model res {step.res}>"
        return "res", f"{want} (model {step.res})", f"{reply['res']}/{reply.get('prod_op')}"
    if reply.get("unmapped"):
        return "unmapped", "", reply["unmapped"]
    if step.op == "write" and step.res in ("Ok", "Partial") and reply["n"] != step.inp["sent"]:
        return "n", step.inp["sent"], reply["n"]
    if step.op == "read" and step.res == "Ok" and reply["n"] != step.inp["amount"]:
        return "n", step.inp["amount"], reply["n"]
    want, seen = expected_view(step.m, cancel_mask), observed_view(reply)
    for key, expected in want.items():
        if seen[key] != expected:
            return key, expected, seen[key]
    return None


def invariants(replies):
    """Properties of the observations alone. They never read the model."""
    prev = None
    for i, r in enumerate(replies):
        o = r["obs"]
        lw = o["last_write"]
        bad = None
        if o["dials"] > 1 or o["connects"] > 1 or o["resolver_starts"] > 1:
            bad = "more than one dial, connect or resolver start"
        elif o["fd_closes"] > 1 or o["stray_close"]:
            bad = "descriptor closed more than once"
        elif o["frees"] > 1 or o["bad_frees"] != 0:
            bad = "storage freed more than once or freed badly"
        elif o["port_cancels"] > MAX_PORT_CANCELS or o["double_cancel"]:
            bad = "a native resolver port was cancelled twice or more often than there are ports"
        elif o["port_cancels"] != bin(o["cancel_mask"]).count("1"):
            bad = "native cancel count differs from the set of cancelled ports"
        elif o["ports_live"] > 0 and o["stage"] != "Dialing":
            bad = "native resolver port outstanding outside Dialing"
        elif o["ports_live"] > 0 and o["cancel_mask"] != 0:
            bad = "a native resolver port is outstanding after a cancel"
        elif o["resolver_live"] != (o["ports_live"] > 0):
            bad = "resolver_live and ports_live disagree"
        elif o["possible_write"] != (o["writes"] > 0):
            bad = "possible_write does not equal writes > 0"
        elif o["fault"] != "None" and o["writes"] != o["writes_at_fault"]:
            bad = "write counted after the first fault"
        elif o["pin_set"] and (o["pin"] not in PUBLIC_IDS or o["connects"] > 1):
            bad = "pin is not a public address id"
        elif not o["released"] and (o["phase_end"] > o["turn_end"] or o["prev"] < o["start"]):
            bad = "phase end beyond turn end or clock regressed"
        elif o["writes"] > 0 and not (lw["now"] < lw["end"] <= o["turn_end"] and lw["pin"] == o["pin"]
                                       and lw["peer"] == o["pin"] and lw["dest"] == o["dest"]):
            bad = "write was not guarded by the pinned peer and a strict deadline"
        elif prev is not None:
            p = prev
            if p["fault"] != "None" and o["fault"] != p["fault"]:
                bad = "fault changed after it latched"
            elif o["writes"] < p["writes"] or (p["released"] and o["writes"] != p["writes"]):
                bad = "write count moved backwards or after release"
            elif p["released"] and not o["released"]:
                bad = "session left Released"
        if bad:
            return i, bad
        prev = o
    return None


# ------------------------------------------------------------------ consumer

class Run:
    def __init__(self, rc, replies, end, error, skew, stderr_note=""):
        self.rc, self.replies, self.end, self.error, self.skew = rc, replies, end, error, skew


def run_consumer(binary, plan, env, cwd):
    need(Path(binary).is_file(), f"consumer binary missing: {binary}")
    stdin = "\n".join(plan.lines + ['{"op":"end"}']) + "\n"
    skew = False
    for _ in range(SKEW_RETRIES):
        try:
            done = subprocess.run([str(binary)], input=stdin, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                  text=True, errors="backslashreplace", env=env, cwd=cwd, timeout=RUN_TIMEOUT)
            rc, out = done.returncode, done.stdout
        except subprocess.TimeoutExpired:
            return Run(124, [], None, "timeout", False)
        replies, end, error = [], None, None
        for line in out.splitlines():
            if not line.strip():
                continue
            try:
                d = json.loads(line)
            except ValueError:
                return Run(rc, replies, end, f"undecodable line: {line[:80]}", False)
            if "error" in d:
                error = d["error"]
            elif d.get("op") == "end" and "leaks" in d:
                end = d
            else:
                replies.append(d)
        skew = any(r.get("obs", {}).get("skew") for r in replies)
        if not skew:
            break
    return Run(rc, replies, end, error, skew)


def judge(trace, rr, allowed_rc):
    """Compares a consumer run with a trace. Returns a dict of findings.

    mismatch: first (row, op, inp, field, expected, observed)
    abnormal: the consumer did not run to a clean end or the trace holds a step production cannot take,
              so nothing here is evidence of agreement
    Every step of every trace is sent and compared. Nothing is cut, skipped or accepted as known.
    """
    steps, plan = trace.steps, trace.plan
    out = {"trace": trace.name, "mismatch": None, "abnormal": None, "invariant": None, "rows": len(rr.replies),
           "steps": len(steps)}
    if len(plan.lines) != len(steps):
        out["abnormal"] = f"plan holds {len(plan.lines)} of {len(steps)} steps"
    elif plan.illegal:
        out["abnormal"] = f"row {plan.illegal[0]} {plan.illegal[1]}: no production meaning"
    if out["abnormal"] is None:
        if len(rr.replies) < len(plan.lines):
            out["abnormal"] = (f"consumer exit {rr.rc} after {len(rr.replies)} of {len(plan.lines)} replies"
                               + (f", error {rr.error!r}" if rr.error else ""))
        elif rr.error:
            out["abnormal"] = f"consumer error {rr.error!r}"
        elif rr.skew:
            out["abnormal"] = "clock skew in every attempt"
        elif rr.end is None:
            out["abnormal"] = "no end record"
        elif rr.rc not in allowed_rc:
            out["abnormal"] = f"consumer exit {rr.rc}"
    cancel_mask = 0
    for i, reply in enumerate(rr.replies):
        before = steps[i - 1].m if i else None
        if before is not None and steps[i].m["resolverCancels"] > before["resolverCancels"]:
            cancel_mask |= outstanding_ports(before)
        bad = compare_step(steps[i], before, reply, cancel_mask)
        if bad:
            out["mismatch"] = {"row": i, "op": steps[i].op, "inp": steps[i].inp, "field": bad[0],
                               "expected": bad[1], "observed": bad[2]}
            break
    if out["mismatch"] is None and rr.end is not None and out["abnormal"] is None:
        if rr.end["leaks"] != 0 or rr.end["bad_frees"] != 0 or rr.end["stray_close"]:
            out["mismatch"] = {"row": len(rr.replies), "op": "end", "inp": {}, "field": "end record",
                               "expected": "no leak, bad free or stray close", "observed": json.dumps(rr.end)}
    inv = invariants(rr.replies)
    if inv:
        out["invariant"] = {"row": inv[0], "text": inv[1]}
    return out


def unexplained(f):
    return bool(f["mismatch"] or f["invariant"] or f["abnormal"])


def divergent(f):
    """A semantic divergence of a normally running consumer. Crashes do not count."""
    return f["abnormal"] is None and bool(f["mismatch"] or f["invariant"])


def show(f, trace):
    if f["mismatch"]:
        m = f["mismatch"]
        return (f"MISMATCH {f['trace']} row {m['row']} op {m['op']} inp {json.dumps(m['inp'], sort_keys=True)} "
                f"field {m['field']}: expected {m['expected']!r} observed {m['observed']!r}")
    if f["invariant"]:
        return f"INVARIANT {f['trace']} row {f['invariant']['row']}: {f['invariant']['text']}"
    if f["abnormal"]:
        return f"ABNORMAL {f['trace']}: {f['abnormal']}"
    return f"OK {f['trace']}"


def retain(work_dir, trace, rr, finding):
    """Keeps a failing trace under the owned work directory."""
    d = work_dir / "failures"
    d.mkdir(parents=True, exist_ok=True)
    base = d / f"{trace.name}"
    base.with_suffix(".requests.jsonl").write_text("\n".join(trace.plan.lines) + "\n")
    base.with_suffix(".replies.jsonl").write_text("\n".join(json.dumps(r) for r in rr.replies) + "\n")
    base.with_suffix(".finding.json").write_text(json.dumps(finding, indent=2, default=str))
    shutil.copyfile(trace.path, base.with_suffix(".itf.json"))


# ------------------------------------------------------------------ tools

class Env:
    def __init__(self, run_dir):
        tmp = run_dir / "tmp"
        tmp.mkdir(exist_ok=True)
        self.run_dir, self.tmp = run_dir, tmp
        self.env = os.environ.copy()
        for k in ("TMPDIR", "TMP", "TEMP"):
            self.env[k] = str(tmp)

    def tool(self, args, log, cwd=ROOT, timeout=QUINT_TIMEOUT):
        return run(args, self.run_dir / log, cwd, self.env, timeout=timeout)


def check_quint(tools):
    code, out = tools.tool(["quint", "--version"], "quint-version.log", timeout=120)
    need(code == 0, "quint is not available (run under raven builds run)")
    want = pinned_quint_version(ROOT)
    need(out.strip() == want, "quint version does not match mise.toml (see quint-version.log)")
    code, _ = tools.tool(["quint", "typecheck", MODEL], "quint-typecheck.log", timeout=600)
    need(code == 0, "Session.qnt does not typecheck, see quint-typecheck.log")
    return want


def discover_witnesses():
    names = re.findall(r"(?m)^\s*run\s+(\w+Test)\s*=", MODEL.read_text())
    need(len(names) == len(set(names)), "duplicate witness names")
    need(set(ADDED_WITNESSES) <= set(names),
         f"model lacks the added witnesses {sorted(set(ADDED_WITNESSES) - set(names))}")
    need(len(names) == EXPECTED_WITNESSES,
         f"model has {len(names)} deterministic Test witnesses, expected {EXPECTED_WITNESSES} "
         f"({BASELINE_WITNESSES} baseline and {len(ADDED_WITNESSES)} added)")
    return names


def generate(tools, names):
    wdir = tools.run_dir / "witness"
    wdir.mkdir()
    code, _ = tools.tool(["quint", "test", MODEL, f"--main={MODEL_MAIN}", "--match=Test$", "--backend=rust",
                          f"--seed={WITNESS_SEED}", f"--out-itf={wdir}/{{test}}.itf.json"], "quint-test.log")
    need(code == 0, "quint test failed, see quint-test.log")
    found = {}
    for p in sorted(wdir.glob("*.itf.json")):
        m = re.match(r"(\w+?Test)(?:-\d+)?\.itf\.json$", p.name)
        need(m, f"unexpected witness file {p.name}")
        need(m.group(1) not in found, f"two traces for witness {m.group(1)}")
        found[m.group(1)] = p
    need(set(found) == set(names), f"witness traces differ from names: missing {sorted(set(names) - set(found))}, "
                                   f"extra {sorted(set(found) - set(names))}")
    return [Trace(n, "directed", found[n]) for n in names]


def check_nonvacuous(traces):
    ops, faults, stages = set(), set(), set()
    for t in traces:
        need(len(t.steps) >= 2, f"witness {t.name} has no step after init")
        for s in t.steps:
            ops.add(s.op)
            faults.add(s.m["fault"])
            stages.add(s.m["stage"])
    need(REQUIRED_OPS <= ops, f"witnesses never exercise {sorted(REQUIRED_OPS - ops)}")
    need(REQUIRED_FAULTS <= faults, f"witnesses never reach faults {sorted(REQUIRED_FAULTS - faults)}")
    need(REQUIRED_STAGES <= stages, f"witnesses never reach stages {sorted(REQUIRED_STAGES - stages)}")
    for t in traces:
        # A witness holding a step production cannot take proves nothing.
        # The message is built only for an illegal plan, a valid plan has no illegal tuple to read.
        if t.plan.illegal is not None:
            raise HarnessError(f"witness {t.name} row {t.plan.illegal[0]} {t.plan.illegal[1]}")


def seeded(tools, seeds, n_traces, max_steps):
    out = []
    for seed in seeds:
        sdir = tools.run_dir / f"seed-{seed}"
        sdir.mkdir()
        code, _ = tools.tool(["quint", "run", MODEL, f"--main={MODEL_MAIN}", "--init=init", "--step=step",
                              "--invariant=safe", f"--max-samples={n_traces}", f"--max-steps={max_steps}",
                              f"--n-traces={n_traces}", f"--seed={seed}", "--backend=rust",
                              f"--out-itf={sdir}/{{seq}}.itf.json"], f"quint-run-{seed}.log")
        need(code == 0, f"quint run (seed {seed}) failed or violated safe, see quint-run-{seed}.log")
        files = sorted(sdir.glob("*.itf.json"))
        need(files, f"quint run (seed {seed}) wrote no traces")
        for p in files:
            out.append(Trace(f"seed{seed}-{p.name[:-len('.itf.json')]}", "seeded", p))
    return out


def build(src_root, out, mode, tools, log):
    out.parent.mkdir(parents=True, exist_ok=True)
    code, _ = tools.tool(["odin", "build", src_root / CONSUMER_REL, "-vet", "-vet-packages:main", f"-o:{mode}",
                          TRACE_DEFINE, f"-out:{out}"], log, cwd=src_root, timeout=BUILD_TIMEOUT)
    return code == 0 and out.is_file()


# ------------------------------------------------------------------ mutants

POLICY = f"{PACKAGE_REL}/policy.odin"
SESSION = f"{PACKAGE_REL}/session.odin"
DIALER = f"{PACKAGE_REL}/dialer.odin"
FD = f"{PACKAGE_REL}/fd_darwin.odin"
ADAPTER = f"{PACKAGE_REL}/trace_adapter.odin"

# name: (witnesses that must diverge, [(file, old, new)]). Each old text occurs exactly once.
MUTANTS = {
    "mixed-set-accepted": (["mixed_answersTest", "mixed_answers_reversedTest"], [
        (POLICY, "if !addr_public(a) { return {}, .Mixed_Answer }",
         "if false && !addr_public(a) { return {}, .Mixed_Answer }")]),
    "peer-ignored": (["peer_port_mismatchTest", "peer_address_mismatchTest"], [
        (SESSION, "if !addr_equal(s.pin, peer, PUBLIC_PORT, peer_port) { return fail(s, .Peer) }",
         "if false && !addr_equal(s.pin, peer, PUBLIC_PORT, peer_port) { return fail(s, .Peer) }")]),
    "trust-result-ignored": (["tls_validationTest", "tls_protocolTest"], [
        (SESSION, "\tcase .Validation:\n\t\treturn fail(s, .Tls_Validation)\n\tcase .Protocol:\n\t\treturn fail(s, .Tls_Protocol)\n",
         "\tcase .Validation, .Protocol:\n\t\tr := s\n\t\tr.stage = .Secure\n\t\treturn r\n")]),
    "expiry-after-equality": (["incomplete_then_stallTest", "op_timeout_equalityTest"], [
        (DIALER, "if now >= st.phase_end || (st.op_end > 0 && now >= st.op_end) {",
         "if now > st.phase_end || (st.op_end > 0 && now > st.op_end) {"),
        (POLICY, "if now >= end { return .Exhausted }", "if now > end { return .Exhausted }"),
        (SESSION, "s.connects == 1 && now < end", "s.connects == 1 && now <= end"),
        (SESSION, "now >= end { return fail(s, .Timeout), false }", "now > end { return fail(s, .Timeout), false }")]),
    "metadata-refreshes-deadline": (["head_timeout_and_trickleTest"], [
        # Edits the adapter stand-in of native_read: production has no metadata notion. See replay.md R3.
        (ADAPTER, "\tst.busy = false\n\treturn done(t, Trace_Out{res = status_name(io_status(op, n)), op = op_name(op), n = n})",
         "\tif kind == .Metadata && op == .Ok { st.phase_end = min(tick_ns() + HEAD_CAP_NS, st.turn_end) }\n"
         "\tst.busy = false\n\treturn done(t, Trace_Out{res = status_name(io_status(op, n)), op = op_name(op), n = n})")]),
    "write-guard-skips-fault": (["partial_then_revokeTest"], [
        # A fault always leaves .Secure, so the stage clause goes too. check()
        # would stop the write first, so the adapter then asks write_guard.
        # See replay.md R5.
        (SESSION, "return s.stage == .Secure && s.fault == .None && s.pin_set",
         "return s.pin_set"),
        (ADAPTER,
         "\top := check(st)\n\tif op == .Ok {\n\t\tout.end = effective_end(st) - t.delta\n"
         "\t\tout.guarded = true\n\t\top = write_guard(st)\n\t}\n",
         "\top := check(st)\n\tif op == .Ok {\n\t\tout.end = effective_end(st) - t.delta\n"
         "\t\tout.guarded = true\n\t\top = write_guard(st)\n"
         "\t} else if st.sess.fault != .None && write_guard(st) == .Ok {\n"
         "\t\tout.end = effective_end(st) - t.delta\n\t\tout.guarded = true\n\t\top = .Ok\n\t}\n")]),
    "second-close-closes-again": (["idempotent_teardownTest"], [
        (FD, "\t\tfd := n.fd\n\t\tn.fd = -1\n", "\t\tfd := n.fd\n")]),
    "release-keeps-owner-handle": (["idempotent_teardownTest", "release_unusedTest"], [
        (DIALER, "\th^ = nil\n\tst.busy = true\n\tnative_close(st)", "\tst.busy = true\n\tnative_close(st)")]),
    "repeated-dial-admitted": (["repeated_dialTest"], [
        (SESSION, "if s.stage != .Bound || s.dials != 0 { return fail(s, .Policy) }",
         "if false && (s.stage != .Bound || s.dials != 0) { return fail(s, .Policy) }")]),
    "revocation-before-expiry": (["turn_beats_revokeTest"], [
        (DIALER, "\tif op := clock_step(st); op != .Ok { return op }\n\tif st.ctl.revoked(st.ctl.ctx) {\n",
         "\tif st.ctl.revoked(st.ctl.ctx) {\n")]),
}


def stage_mutant(run_dir, name, edits):
    """A disposable copy: the package and consumer are real copies, vendor is a link.

    Every relative import of the copies resolves as in the checkout, so the
    consumer source is the unchanged original file."""
    base = run_dir / f"mut-{name}"
    need(base.resolve().is_relative_to(run_dir.resolve()), "mutant directory escaped the run directory")
    if base.exists():
        link = base / "vendor"
        if link.is_symlink():
            link.unlink()
        shutil.rmtree(base)
    for rel in (PACKAGE_REL, CONSUMER_REL):
        shutil.copytree(ROOT / rel, base / rel)
    (base / "vendor").symlink_to(ROOT / "vendor")
    for rel, old, new in edits:
        path = base / rel
        need(path.is_file() and not path.is_symlink(), f"mutant {name}: {rel} is not a copied file")
        text = path.read_text()
        need(text.count(old) == 1, f"mutant {name}: anchor matched {text.count(old)} times in {rel}: {old[:60]!r}")
        path.write_text(text.replace(old, new))
    return base


# ------------------------------------------------------------------ driver

def replay_set(binary, traces, tools, label, allowed_rc, keep=None, stop_after=None):
    results = {}
    for t in traces:
        rr = run_consumer(binary, t.plan, tools.env, tools.tmp)
        f = judge(t, rr, allowed_rc)
        results[t.name] = (f, rr)
        if keep is not None and unexplained(f):
            retain(keep / label, t, rr, f)
        if stop_after and stop_after(f):
            break
    return results


def summarize(label, results, traces, directed_names):
    bad = [f for f, _ in results.values() if unexplained(f)]
    rows = sum(f["rows"] for f, _ in results.values())
    steps = sum(f["steps"] for f, _ in results.values())
    print(f"[{label}] {len(results)} traces, {rows} of {steps} steps replied, {len(bad)} unexplained", flush=True)
    for f in bad[:REPORT_LIMIT]:
        print("  " + show(f, None), flush=True)
    if len(bad) > REPORT_LIMIT:
        print(f"  ... {len(bad) - REPORT_LIMIT} more", flush=True)
    return {"traces": len(results), "steps": steps, "rows": rows, "unexplained": len(bad),
            "failing": [f["trace"] for f in bad]}


def tamper_control(trace, rr):
    """A changed expectation must be reported at exactly its row and field."""
    row = next((s.index for s in trace.steps if s.op == "write" and s.res in ("Ok", "Partial")
                and s.index < len(rr.replies)), None)
    need(row is not None, "tamper control found no counted write")
    copy = Trace.__new__(Trace)
    copy.name, copy.kind, copy.path, copy.plan = trace.name + "+tamper", "tamper", trace.path, trace.plan
    copy.steps = [Step(s.index, s.op, dict(s.inp), s.res, json.loads(json.dumps(s.m))) for s in trace.steps]
    copy.steps[row].m["bytes"] += 1
    f = judge(copy, rr, (CONSUMER_EXIT_CLEAN,))
    m = f["mismatch"]
    need(m and m["row"] == row and m["field"] == "bytes",
         f"tampered expectation was not reported at row {row} field bytes: {m}")
    print(f"tamper control: row {row} field bytes reported as {m['expected']} vs {m['observed']}", flush=True)


def run_mutants(mode, traces, directed, tools, work_run, keep):
    by_name = {t.name: t for t in directed}
    others = [t for t in traces if t.name not in {x for names, _ in MUTANTS.values() for x in names}]
    outcome = {}
    for name, (witnesses, edits) in MUTANTS.items():
        base = stage_mutant(work_run, f"{name}-{mode}", edits)
        binary = work_run / mode / f"mut-{name}" / "consumer"
        if not build(base, binary, mode, tools, f"mut-{name}-{mode}-build.log"):
            outcome[name] = {"status": "BUILD_FAILED", "detail": f"see mut-{name}-{mode}-build.log"}
            print(f"[{mode}] mutant {name}: BUILD FAILED (not a detection)", flush=True)
            continue
        hits, abnormal = [], []
        for w in witnesses:
            t = by_name[w]
            rr = run_consumer(binary, t.plan, tools.env, tools.tmp)
            f = judge(t, rr, (CONSUMER_EXIT_CLEAN, CONSUMER_EXIT_LEAK))
            if divergent(f):
                hits.append(show(f, t))
            else:
                abnormal.append(show(f, t))
                if unexplained(f):
                    retain(keep / f"mut-{name}", t, rr, f)
        if len(hits) == len(witnesses):
            outcome[name] = {"status": "DETECTED", "detail": hits}
            print(f"[{mode}] mutant {name}: detected\n    " + "\n    ".join(hits), flush=True)
            continue
        elsewhere = None
        for t in others:
            rr = run_consumer(binary, t.plan, tools.env, tools.tmp)
            f = judge(t, rr, (CONSUMER_EXIT_CLEAN, CONSUMER_EXIT_LEAK))
            if divergent(f):
                elsewhere = show(f, t)
                break
        outcome[name] = {"status": "SURVIVED", "detail": abnormal, "elsewhere": elsewhere}
        print(f"[{mode}] mutant {name}: NOT DETECTED on its witness\n    " + "\n    ".join(abnormal)
              + (f"\n    diverges elsewhere: {elsewhere}" if elsewhere else ""), flush=True)
    return outcome


def adapter_control(mode, traces, directed_names, tools, work_run):
    """The adapter half of write-guard-skips-fault alone must change nothing.

    With the unmutated guard it has to agree on every trace, so the detection of
    that mutant comes from the session.odin edit and not from the added branch."""
    edits = [e for e in MUTANTS["write-guard-skips-fault"][1] if e[0] == ADAPTER]
    need(len(edits) == 1, "adapter control needs exactly one adapter edit")
    label = f"control-write-guard-{mode}"
    base = stage_mutant(work_run, label, edits)
    binary = work_run / mode / "control-write-guard" / "consumer"
    need(build(base, binary, mode, tools, f"{label}-build.log"), f"{mode} write guard adapter control did not build")
    results = replay_set(binary, traces, tools, label, (CONSUMER_EXIT_CLEAN,), keep=work_run)
    return summarize(f"{mode} write guard adapter control", results, traces, directed_names)


def check_work(arg):
    raven = ROOT / ".raven"
    cand = Path(os.path.abspath(arg if os.path.isabs(arg) else ROOT / arg))
    lexical = Path(os.path.abspath(raven))
    resolved_raven = raven.resolve()
    if not (lexical in cand.parents or resolved_raven in cand.parents):
        raise HarnessError(f"--work must be a subdirectory of {raven}")
    cand.mkdir(parents=True, exist_ok=True)
    real = cand.resolve()
    need(resolved_raven in real.parents, "--work resolves outside .raven")
    return real


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--work", help="subdirectory of the checkout's .raven (new or existing)")
    ap.add_argument("--mode", choices=(*MODES, "both"), default="both")
    ap.add_argument("--baseline-only", action="store_true", help="skip mutants and the restored baseline")
    ap.add_argument("--seeds", default=",".join(map(str, DEFAULT_SEEDS)))
    ap.add_argument("--traces", type=int, default=DEFAULT_TRACES)
    ap.add_argument("--steps", type=int, default=DEFAULT_STEPS)
    args = ap.parse_args()
    try:
        seeds = [int(s) for s in args.seeds.split(",") if s]
    except ValueError:
        print("replay: --seeds takes comma separated integers", file=sys.stderr)
        return EXIT_USAGE
    try:
        return execute(args, seeds)
    except HarnessError as e:
        print(f"replay failed: {e}", file=sys.stderr)
        return EXIT_FAIL


def execute(args, seeds):
    faults = fault_controls.wanted("verify:provider-transport", [
        (f"{name} {index}", source, old)
        for name, (_, edits) in MUTANTS.items()
        for index, (source, old, _) in enumerate(edits)
    ])
    default = os.environ.get("RAVEN_RUN_DIR")
    work = check_work(args.work or (default if default and Path(default).resolve().is_relative_to(
        (ROOT / ".raven").resolve()) else str(ROOT / ".raven" / "provider-transport-replay")))
    run_dir = Path(tempfile.mkdtemp(prefix="run.", dir=work))
    tools = Env(run_dir)
    print(f"Logs and traces: {run_dir}", flush=True)
    before_digest = sha256_tree(guarded_files())
    version = check_quint(tools)
    names = discover_witnesses()
    directed = generate(tools, names)
    check_nonvacuous(directed)
    traces = directed + seeded(tools, seeds, args.traces, args.steps)
    print(f"quint {version}: {len(directed)} witnesses (nonvacuous), {len(traces) - len(directed)} seeded traces",
          flush=True)
    directed_names = {t.name for t in directed}
    modes = MODES if args.mode == "both" else (args.mode,)
    report = {"run": str(run_dir), "quint": version, "witnesses": names, "modes": {}}
    failed = False
    baseline_runs = {}
    for mode in modes:
        binary = run_dir / mode / "baseline" / "consumer"
        if not build(ROOT, binary, mode, tools, f"baseline-{mode}-build.log"):
            print(f"[{mode}] baseline consumer did not build, see baseline-{mode}-build.log", flush=True)
            failed = True
            continue
        results = replay_set(binary, traces, tools, f"baseline-{mode}", (CONSUMER_EXIT_CLEAN,), keep=run_dir)
        s = summarize(f"{mode} baseline", results, traces, directed_names)
        report["modes"][mode] = {"baseline": s}
        failed |= s["unexplained"] > 0
        baseline_runs[mode] = (binary, s)
        success = next((v for n, v in results.items() if n == "successTest"), None)
        if success and mode == modes[0]:
            tamper_control(next(t for t in directed if t.name == "successTest"), success[1])
    survivors = []
    if faults and not args.baseline_only and not failed:
        for mode in modes:
            outcome = run_mutants(mode, traces, directed, tools, run_dir, run_dir)
            report["modes"][mode]["mutants"] = outcome
            survivors += [f"{mode}:{n}" for n, o in outcome.items() if o["status"] != "DETECTED"]
            control = adapter_control(mode, traces, directed_names, tools, run_dir)
            failed |= control["unexplained"] > 0
            report["modes"][mode]["adapter_control"] = control
        after_digest = sha256_tree(guarded_files())
        need(before_digest == after_digest, "sources of the package or consumer changed during the run")
        for mode in modes:
            binary = run_dir / mode / "restored" / "consumer"
            need(build(ROOT, binary, mode, tools, f"restored-{mode}-build.log"), f"restored {mode} baseline did not build")
            results = replay_set(binary, traces, tools, f"restored-{mode}", (CONSUMER_EXIT_CLEAN,), keep=run_dir)
            s = summarize(f"{mode} restored baseline", results, traces, directed_names)
            failed |= s["unexplained"] > 0 or s["failing"] != baseline_runs[mode][1]["failing"]
            report["modes"][mode]["restored"] = s
    elif faults and not args.baseline_only:
        print("mutants skipped: the baseline must agree first", flush=True)
        failed = True
    need(before_digest == sha256_tree(guarded_files()), "sources of the package or consumer changed during the run")
    report["survivors"] = survivors
    (run_dir / "report.json").write_text(json.dumps(report, indent=2, default=str))
    if survivors:
        print(f"surviving or unbuilt mutants: {survivors}", flush=True)
        failed = True
    if failed:
        print("replay: FAILED, see report.json and failures/", flush=True)
        return EXIT_FAIL
    print("replay: passed", flush=True)
    return EXIT_OK


if __name__ == "__main__":
    sys.exit(main())
