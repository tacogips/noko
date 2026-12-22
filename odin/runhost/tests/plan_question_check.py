#!/usr/bin/env python3
"""Process suite for typed boolean questions on pinned plans (RC2).

Usage: python plan_question_check.py ABSOLUTE_NOKO ABSOLUTE_DRIVER_NOKO

The wait_check harness and its answer, race, cancel and crash cases run here
unchanged against a `noko-plan-1` source. This file adds the pin, drift,
substitution, refusal and compatibility cases. Offline synthetic fixtures only.
"""
import hashlib
import json
import sys

import wait_check as w

check = w.check
MAGIC_PLAN, MAGIC_OLD = b"NOKOPLN1", b"NOKOHST1"


def typed_wf(decl=None, worker="agent", items=("left", "right"), conc=1):
    if decl is None:
        decl = {"id": "publish", "item": 1, "prompt": w.PROMPT, "response": "boolean", "required": True}
    wf = w.wait_wf(False, worker, items, conc)
    wf["format"] = "noko-plan-1"
    if decl is not False:
        wf["transitions"][0]["target"]["fanoutDecl"]["question"] = decl
    return wf


def host(c, rid):
    return c.store / ("h-%016x" % rid)


def snapshot(c):
    return {str(p.relative_to(c.store)): p.read_bytes() for p in sorted(c.store.rglob("*"))
            if p.is_file() and p.name != "lock"}


def pins(r):
    v = w.view(r)
    return v.get("planRevision"), v.get("planInstance")


def vectors(c):
    """Validate and inspect agree. The revision is checked against an independent SHA-256."""
    got = []
    for verb in ("validate", "inspect"):
        r = w.run(["workflow", verb, "--check-agent", "--file", str(c.file)])
        check(r.returncode == 0, f"vectors: {verb} accepts: {r.returncode} {r.stderr!r}")
        v = w.view(r)
        got.append((v.get("revision"), v.get("instance")))
    revision, instance = got[0]
    check(got[0] == got[1], f"vectors: inspect agrees with validate: {got}")
    check(revision == hashlib.sha256(c.file.read_bytes()).hexdigest(), "vectors: revision is the source SHA-256")
    check(isinstance(instance, str) and len(instance) == 64, f"vectors: instance digest: {instance!r}")
    return revision, instance


def forged(q, sibling_key):
    """Well formed IDs that name another occurrence than the pending one.

    The 112 bytes hold run, definition, policy and ticket run first. Then serial
    at 80, step at 84, wave at 88, item at 92, attempt at 96 and revision at 104.
    """
    raw = bytes.fromhex(q["id"])
    spans = ((80, 4), (84, 4), (88, 4), (92, 4), (96, 8))

    def put(data, span, value):
        at, size = span
        return data[:at] + value.to_bytes(size, "little") + data[at + size:]

    fields = [int.from_bytes(raw[at:at + size], "little") for at, size in spans]
    check(fields == [int(x) for x in q["key"]] and int.from_bytes(raw[104:], "little") == int(q["revision"]),
          f"forged: layout matches the public key and revision: {fields} {q['key']}")
    sibling = raw
    for span, value in zip(spans, sibling_key):
        sibling = put(sibling, span, int(value))
    out = {
        "completed sibling": sibling,
        "expired attempt": put(raw, spans[4], fields[4] - 1),
        "prior wave": put(raw, spans[2], fields[2] - 1),
    }
    return {name: dict(q, id=data.hex()) for name, data in out.items() if data != raw}


def case_stale_occurrences():
    c = w.Case(wf=typed_wf())
    want = vectors(c)
    r = c.run(131)
    q = w.pending(r)
    check(q is not None, f"occurrences: parks: {r.returncode} {r.stderr!r}")
    if q is None:
        return
    st = c.status(131)
    check(pins(r) == want and pins(st) == want, f"occurrences: run and status show the validated digests: {pins(r)}")
    check((host(c, 131) / "instance").read_bytes().hex() == want[1], "occurrences: stored pin is the validated instance")
    receipts = w.view(r).get("receipts", [])
    check(len(receipts) == 2, f"occurrences: seed and left sibling receipts: {receipts}")
    if len(receipts) != 2:
        return
    again = c.resume(131)
    check(w.view(again).get("receipts") == receipts and pins(again) == want,
          "occurrences: a new process keeps the sibling receipt and pins")
    sibling = max(receipts, key=lambda x: int(x["key"][0]))
    ids = forged(q, sibling["key"])
    check(set(ids) == {"completed sibling", "expired attempt", "prior wave"}, f"occurrences: distinct ids: {sorted(ids)}")
    before = c.journal_bytes()
    for name, other in ids.items():
        r = c.cont(131, other, "true")
        check((r.returncode, r.stdout, r.stderr) == (1, "", w.err("continue", "stale_question")),
              f"occurrences: {name} is stale: {r.returncode} {r.stderr!r}")
        check(c.journal_bytes() == before and c.prompts() == ["left"], f"occurrences: {name} changes nothing")
    ok = c.cont(131, q, "true")
    check(ok.returncode == 0 and c.prompts() == ["left", "true"] and pins(ok) == want
          and all(x in w.view(ok).get("receipts", []) for x in receipts),
          f"occurrences: the real id answers once and keeps the sibling: {ok.returncode} {ok.stderr!r}")


def case_pins_and_drift():
    c = w.Case(wf=typed_wf())
    r = c.run(101)
    q = w.pending(r)
    check(r.returncode == 0 and q is not None and c.prompts() == ["left"], f"typed: parks: {r.returncode} {r.stderr!r}")
    if q is None:
        return
    h = host(c, 101)
    binding, pin, source = (h / "binding").read_bytes(), (h / "instance").read_bytes(), (h / "source").read_bytes()
    check(binding[:8] == MAGIC_PLAN and len(pin) == 32, f"typed: plan binding and pin: {binding[:8]!r}")
    check(source == c.file.read_bytes(), "typed: frozen source is the exact file")
    check(hashlib.sha256(source).digest() in binding, "typed: the sealed header commits the source digest")
    c.file.write_text(json.dumps(typed_wf(False)))
    a = c.resume(101)
    c.file.unlink()
    b = c.resume(101)
    check(w.pending(a) == q and w.pending(b) == q and c.prompts() == ["left"],
          "typed: edited then removed FILE keeps the same question")
    for answer in ("TRUE", "yes", "1", ""):
        r = c.cont(101, q, answer)
        check(r.returncode == 2 and r.stdout == "", f"typed: answer {answer!r} is usage: {r.returncode} {r.stderr!r}")

    def flip(data, at=0):
        out = bytearray(data)
        out[at] ^= 1
        return bytes(out)

    def seal(data):
        return data[:200] + hashlib.sha256(data[:200]).digest()

    changes = [
        ("source", "source", flip(source, len(source) - 2)),
        ("older question source", "source", json.dumps(w.wait_wf()).encode()),
        ("instance", "instance", flip(pin)),
        ("short instance", "instance", pin[:31]),
        ("older magic resealed", "binding", seal(MAGIC_OLD + binding[8:])),
        # The policy commitment sits inside the sealed run header.
        ("header bit resealed", "binding", seal(flip(binding, 100))),
    ]
    before = c.journal_bytes()
    for what, name, data in changes:
        path = h / name
        saved = path.read_bytes()
        path.write_bytes(data)
        changed = snapshot(c)
        for r in (c.status(101), c.cont(101, q, "true")):
            check(r.returncode != 0 and w.pending(r) is None, f"substituted {what}: refused: {r.returncode} {r.stderr!r}")
        check(snapshot(c) == changed and c.prompts() == ["left"], f"substituted {what}: no write or launch")
        path.write_bytes(saved)
    (h / "instance").rename(h / "instance.away")
    r = c.cont(101, q, "true")
    check(r.returncode != 0 and c.journal_bytes() == before and c.prompts() == ["left"], "missing pin is never legacy")
    (h / "instance.away").rename(h / "instance")
    ok = c.cont(101, q, "true")
    check(ok.returncode == 0 and c.prompts() == ["left", "true"] and w.view(ok)["terminal"]["sink"] == w.sink_of("true"),
          f"typed: restored material answers once: {ok.returncode} {ok.stderr!r}")


def case_refusals():
    good = {"id": "publish", "item": 1, "prompt": w.PROMPT, "response": "boolean", "required": True}
    without = {k: v for k, v in good.items() if k != "id"}
    lookalike = w.wait_wf({"id": "publish", "item": 1, "prompt": w.PROMPT, "response": "boolean"})
    bad = {
        "missing-id": typed_wf(without),
        "not-required": typed_wf(dict(good, required=False)),
        "absent-required": typed_wf({k: v for k, v in good.items() if k != "required"}),
        "string-response": typed_wf(dict(good, response="string")),
        "item-range": typed_wf(dict(good, item=2)),
        "parallel": typed_wf(conc=2),
        "pass-worker": typed_wf(worker="pass"),
        "local-lookalike": lookalike,
        "local-typed": w.wait_wf(good),
    }
    for name, wf in bad.items():
        c = w.Case(wf=wf)
        r = c.run(111)
        check((r.returncode, r.stdout, r.stderr) == (1, "", w.err("run", "invalid_plan")),
              f"refused {name}: {r.returncode} {r.stderr!r}")
        check(not c.launches() and not any(c.store.iterdir()), f"refused {name}: no launch or store")
    c = w.Case(wf=typed_wf())
    r = w.run(["workflow", "run", "--store", str(c.store), "--run-id", "112", str(c.file)])
    check(r.returncode != 0 and not c.launches() and not any(c.store.iterdir()), f"no grant: refused: {r.stderr!r}")
    r = w.run(["workflow", "run", *c.grant(), str(c.file)])
    check(r.returncode != 0 and r.stdout == "" and not c.launches(), f"standalone run refused: {r.returncode} {r.stderr!r}")
    r = w.run(["workflow", "validate", "--check-agent", "--file", str(c.file)])
    check(r.returncode == 0, f"validate with agent permission: {r.returncode} {r.stderr!r}")
    r = w.run(["workflow", "validate", "--file", str(c.file)])
    check(r.returncode != 0, f"validate without agent permission is denied: {r.returncode}")


def case_old_wait_stays_unpinned():
    c = w.Case(wf=w.wait_wf({"item": 1, "prompt": w.PROMPT, "response": "boolean"}))
    q = w.pending(c.run(121))
    h = host(c, 121)
    check(q is not None and (h / "binding").read_bytes()[:8] == MAGIC_OLD and not (h / "instance").exists(),
          "older local wait keeps NOKOHST1 without a pin")
    if q is None:
        return
    ok = c.cont(121, q, "false")
    check(ok.returncode == 0 and c.prompts() == ["left", "false"], f"older wait continues: {ok.returncode} {ok.stderr!r}")


def main():
    try:
        case_pins_and_drift()
        case_stale_occurrences()
        case_refusals()
        case_old_wait_stays_unpinned()
        # The shared answer, race, cancel and crash cases on the typed source.
        build = w.Case.__init__

        def typed_case(self, rules=None, wf=None):
            build(self, rules, wf if wf is not None else typed_wf())

        w.Case.__init__ = typed_case
        try:
            w.case_answer("true", 11)
            w.case_answer("false", 12)
            w.case_race("true", "false", 21)
            w.case_race("true", "true", 22)
            w.case_cancel()
            w.case_crash_cuts()
        finally:
            w.Case.__init__ = build
    finally:
        w.cleanup()
    print(f"checked={w.checked} failures={len(w.failures)}")
    for f in w.failures:
        print(f"FAIL: {f}")
    return 1 if w.failures or w.checked == 0 else 0


if __name__ == "__main__":
    sys.exit(main())
