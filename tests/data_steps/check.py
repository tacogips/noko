#!/usr/bin/env python3
"""Black box checks of sleep and data steps (docs/migration/noko-data-steps.md
section 15).

    check.py pure CONSUMER SCRATCH      operations and the batch split against a
                                        separate reference written here
    check.py records DRIVER SCRATCH     what older binaries do with a new store
    check.py process BINARY SCRATCH     real runs: BINARY is the runhost driver
                                        or noko; crash cuts need the driver
    check.py noko NOKO DRIVER SCRATCH   validate, node run and other surfaces
    check.py case NAME BINARY SCRATCH   one group, for mutations.py

The expected values are written here or computed by code that shares nothing
with the product. Everything runs below SCRATCH with its own HOME. No provider,
network or user file is touched."""
import hashlib
import importlib.util
import io
import json
from pathlib import Path
import random
import signal
import subprocess
import sys
import tarfile
import tempfile
import time
import traceback
from types import SimpleNamespace

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
# State-step and combination checks also load this file by path.
sys.path.insert(0, str(HERE))
import control_vectors as cv  # noqa: E402
import control_tables  # noqa: E402
import control_workflows as cw  # noqa: E402

# The harness of the command checks: private HOME, store and binary.
_spec = importlib.util.spec_from_file_location("command_checks", ROOT / "tests" / "command_steps" / "check.py")
cs = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(cs)
expect, view, cause, describe = cs.expect, cs.view, cs.cause, cs.describe
TIMEOUT = cs.TIMEOUT

# The commit this slice starts from, and the one before command steps.
BASE_COMMIT = "eb1e6b29315e051afce3d61a06a68795df273aed"
OLD_COMMIT = cs.BASE_COMMIT


def canonical(value):
    """serde_json's compact form of a map with sorted keys."""
    return json.dumps(value, sort_keys=True, separators=(",", ":"), ensure_ascii=False)


# ---------------------------------------------------------------- pure

def split(sizes, size, limit):
    """The greedy rule, written again: the end index of every batch."""
    ends, batch = [], []
    for i, item in enumerate(sizes):
        if item + 2 > limit:
            return None
        if batch and (len(batch) == size or 2 + sum(batch) + item + len(batch) > limit):
            ends.append(i)
            batch = []
        batch.append(item)
    if batch:
        ends.append(len(sizes))
    return ends


def transform(rows):
    """filter active, map two members, unique by id, take three."""
    out, seen = [], set()
    for row in rows:
        if row.get("active") is not True:
            continue
        mapped = {"id": row["id"], "note": row.get("note", "none")}
        if mapped["id"] in seen:
            continue
        seen.add(mapped["id"])
        if len(out) < 3:
            out.append(mapped)
    return {"value": out}


def select(rows, wanted, ranking, limit):
    matched = [r for r in rows if r["state"] in wanted]
    matched.sort(key=lambda r: (ranking.index(r["prio"]) if r["prio"] in ranking else len(ranking), r["name"].encode()))
    return {"inputCount": len(rows), "items": matched[:limit], "matchedCount": len(matched)}


def pure(consumer, scratch):
    work = Path(tempfile.mkdtemp(prefix="pure.", dir=scratch))
    rng = random.Random(20261226)

    def run(mode, spec, index):
        path = work / ("%s%d.json" % (mode, index))
        path.write_text(json.dumps(spec))
        return subprocess.run([consumer, mode, str(path)], capture_output=True, text=True, timeout=TIMEOUT)

    splits = [([1, 1, 1], 3, 5), ([1, 1, 1], 3, 4), ([4], 1, 5), ([], 1, 2), ([3, 3], 2, 9), ([3, 3], 2, 8)]
    for _ in range(200):
        splits.append(([rng.randrange(1, 12) for _ in range(rng.randrange(0, 9))], rng.randrange(1, 4), rng.randrange(2, 20)))

    def one_split(item):
        index, (sizes, size, limit) = item
        got = run("split", {"sizes": sizes, "size": size, "limit": limit}, index)
        ends = split(sizes, size, limit)
        want = "refused" if ends is None else ",".join(map(str, ends))
        expect(got.returncode == 0 and got.stdout == want,
               "split %r %d %d: got %r want %r" % (sizes, size, limit, got.stdout, want))

    cases = []
    words = ["a", "b", "é", "z\n\"", "\u0001", "漢"]
    for _ in range(60):
        value = {rng.choice(words) + str(i): rng.choice([1, -7, "x", words[rng.randrange(6)], None, True, [1, {"k": 2}]])
                 for i in range(rng.randrange(0, 6))}
        cases.append(("noko/json-compose", {"payload": value}, value))
    for _ in range(40):
        rows = [{"active": rng.random() < 0.7, "id": rng.randrange(0, 6),
                 **({"note": rng.choice(words)} if rng.random() < 0.6 else {})} for _ in range(rng.randrange(0, 9))]
        steps = [{"filter": {"path": "/active", "equals": True}},
                 {"map": {"id": "/id", "note": {"path": "/note", "default": "none"}}},
                 {"unique": "/id"}, {"take": 3}]
        cases.append(("noko/json-transform", {"input": rows, "steps": steps}, transform(rows)))
    for _ in range(40):
        rows = [{"name": rng.choice(words) + str(rng.randrange(30)), "state": rng.choice(["open", "shut", "held"]),
                 "prio": rng.choice(["hi", "lo", "odd"])} for _ in range(rng.randrange(0, 9))]
        limit = rng.randrange(0, 5)
        config = {"items": rows, "whereAll": [{"path": "/state", "in": ["open", "held"]}],
                  "sortBy": [{"path": "/prio", "rank": ["hi", "lo"]}, {"path": "/name"}], "limit": limit}
        cases.append(("noko/array-select", config, select(rows, ["open", "held"], ["hi", "lo"], limit)))
    for count in (0, 1, 5):
        rows = [{"id": "i%d" % i, "n": i} for i in range(count)]
        batches = [rows[i:i + 2] for i in range(0, count, 2)]
        receipt = {"batchDigests": [hashlib.sha256(canonical(b).encode()).hexdigest() for b in batches],
                   "context": {"r": 1}, "identityKey": "id", "version": 1}
        want = {"batchCount": len(batches), "itemCount": count, "items": batches, "receipt": receipt}
        cases.append(("noko/array-batch", {"items": rows, "size": 2, "bindItems": True, "uniqueBy": "id",
                                           "context": {"r": 1}}, want))

    def one_case(item):
        index, (op, config, want) = item
        got = run("eval", {"op": op, "config": json.dumps(config), "input": "null", "input_as": "json"}, index)
        expect(got.returncode == 0 and got.stdout == canonical(want),
               "%s %d: rc=%d got %r want %r" % (op, index, got.returncode, got.stdout[:200], canonical(want)[:200]))

    cs.collected_jobs(one_split, enumerate(splits))
    cs.collected_jobs(one_case, enumerate(cases))
    pure_control(consumer, scratch)


def pure_control(consumer, scratch):
    expected_table = ROOT / "odin" / "datastep" / "utterance_tables.odin"
    expect(expected_table.read_text() == control_tables.unicode_source(), "Unicode table regenerates exactly")
    h = cs.Home(consumer, scratch, "control-consumer")
    for index, (op, config, inputs, want) in enumerate(cv.vectors()):
        spec = h.root / f"vector-{index}.json"
        spec.write_text(canonical({"op": op, "config": canonical(config), "input": canonical(inputs)}))
        got = subprocess.run([h.binary, "eval", str(spec)], env=h.env(None), cwd=h.root,
                             capture_output=True, text=True, timeout=TIMEOUT)
        status = 10 if isinstance(want, str) else 0
        encoded = (json.dumps({"status": "failed", "op": op, "reason": want}, separators=(",", ":"))
                   if status else canonical(want))
        expect(got.returncode == status and got.stdout == encoded and not got.stderr,
               f"control vector {index} {op}: got {describe(got)}, expected {status} {encoded[:300]}")


# ---------------------------------------------------------------- plans

def literal(identity, text):
    return {"id": identity, "kind": "literal", "text": text}


def data(identity, op, config, **more):
    return {"id": identity, "kind": "data", "data": {"op": op, "config": config}, **more}


def sleep(identity, ms):
    return {"id": identity, "kind": "sleep", "sleep": {"durationMs": ms}}


def chain(nodes):
    return [{"fromStepId": a["id"], "target": {"kind": "local", "toStepId": b["id"]}}
            for a, b in zip(nodes, nodes[1:])]


def write_plan(h, nodes, transitions=None, name="plan.json"):
    path = h.root / name
    path.write_text(json.dumps({"format": "noko-plan-2", "id": "t", "entryStepId": nodes[0]["id"], "nodes": nodes,
                                "steps": [{"id": n["id"], "nodeId": n["id"]} for n in nodes],
                                "transitions": chain(nodes) if transitions is None else transitions}))
    return str(path)


def run_plan(h, plan, *flags, env=None):
    return h.call("run", *flags, plan, env=env)


ITEMS = canonical({"items": [{"n": "c", "s": "closed"}, {"n": "b", "s": "open"}, {"n": "a", "s": "open"}]})
SELECT = {"items": "{{items}}", "whereAll": [{"path": "/s", "equals": "open"}], "sortBy": [{"path": "/n"}]}
SELECTED = '{"inputCount":3,"items":[{"n":"a","s":"open"},{"n":"b","s":"open"}],"matchedCount":2}'


def case_values(binary, scratch):
    h = cs.Home(binary, scratch, "values")
    nodes = [literal("s", ITEMS), data("pick", "noko/array-select", SELECT), {"id": "after", "kind": "pass"}]
    done = run_plan(h, write_plan(h, nodes))
    expect(done.returncode == 0 and cause(done) == "succeeded", "select then pass " + describe(done))
    expect(SELECTED.encode() in cs.results(h), "the stored result is exact %r" % cs.results(h))
    status = h.call("status")
    expect(status.stdout == done.stdout, "status repeats the run " + describe(status))


def case_branch(binary, scratch):
    h = cs.Home(binary, scratch, "branch")
    nodes = [literal("s", '{"x":1}'), data("c", "noko/json-compose", {"payload": {"a": "{{x}}"}}),
             sleep("yes", 1), sleep("no", 2)]
    transitions = [{"fromStepId": "s", "target": {"kind": "local", "toStepId": "c"}},
                   {"fromStepId": "c", "target": {"kind": "local", "toStepId": "yes", "equals": '{"a":1}'}},
                   {"fromStepId": "c", "target": {"kind": "local", "toStepId": "no", "otherwise": True}}]
    done = run_plan(h, write_plan(h, nodes, transitions))
    # Both arms sleep; the receipt names the step that ran. "yes" is step 2.
    # A key is [serial, step, wave, item, attempt] in decimal strings.
    steps = [r["key"][1] for r in view(done).get("receipts", [])]
    expect(cause(done) == "succeeded" and steps == ["0", "1", "2"],
           "the branch follows the exact compose text " + describe(done))


BATCH = {"items": [{"id": "a"}, {"id": "b"}, {"id": "c"}], "size": 2, "bindItems": True, "uniqueBy": "id"}


def gather_plan(h, second, seed="{}"):
    nodes = [literal("s", seed), data("batch", "noko/array-batch", BATCH), {"id": "each", "kind": "pass"},
             data("join", "noko/array-gather", {"groupId": "batch"})]
    transitions = [{"fromStepId": "s", "target": {"kind": "local", "toStepId": "batch"}},
                   {"fromStepId": "batch", "target": {"kind": "fanout", "targetStepId": "each", "joinStepId": "join",
                                                      "fanoutDecl": {"items": ['[{"id":"a"},{"id":"b"}]', second],
                                                                     "concurrency": 2}}}]
    return write_plan(h, nodes, transitions)


def case_gather(binary, scratch):
    h = cs.Home(binary, scratch, "gather")
    done = run_plan(h, gather_plan(h, '[{"id":"c"}]'))
    results = [json.loads(value) for value in cs.results(h) if value.startswith(b'{"batchCount":')]
    expect(len(results) == 1 and results[0]["batchCount"] == 2 and results[0]["itemCount"] == 3,
           "array-batch produced two groups with three items " + describe(done))
    want = '{"context":null,"itemCount":3,"items":[{"id":"a"},{"id":"b"},{"id":"c"}],"selectedCount":3}'
    expect(cause(done) == "succeeded" and want.encode() in cs.results(h),
           "gather returns the items in batch order " + describe(done) + repr(cs.results(h)))
    other = cs.Home(binary, scratch, "forged")
    done = run_plan(other, gather_plan(other, '[{"id":"d"}]'))
    result = (view(done).get("stepFailures") or [{}])[0].get("result")
    expect(cause(done) == "failed" and result == {"status": "failed", "op": "noko/array-gather", "reason": "receipt"},
           "a changed item fails the receipt " + describe(done))

    invalid = cs.Home(binary, scratch, "non-json-seed")
    done = run_plan(invalid, gather_plan(invalid, '[{"id":"c"}]', seed="x"))
    failed = (view(done).get("stepFailures") or [{}])[0].get("result")
    expect(cause(done) == "failed" and failed == {"status": "failed", "op": "noko/array-batch", "reason": "input"},
           "the non-JSON seed fails before batch or gather output " + describe(done))


MARKER = "canary-4be2-input"


def case_failure(binary, scratch):
    h = cs.Home(binary, scratch, "failure")
    nodes = [literal("s", json.dumps({"items": [{"secret": MARKER}]})),
             data("pick", "noko/array-select", {"items": "{{items}}", "whereAll": [{"path": "/zz", "equals": "q"}]})]
    done = run_plan(h, write_plan(h, nodes))
    want = {"status": "failed", "op": "noko/array-select", "reason": "missing"}
    for verb, answer in (("run", done), ("status", h.call("status")), ("resume", h.call("resume"))):
        rows = view(answer).get("stepFailures") or [{}]
        expect(rows[0].get("result") == want, "%s shows the failure %s" % (verb, describe(answer)))
        expect(MARKER not in answer.stdout + answer.stderr, verb + " holds no input")
        expect("commandFailures" not in view(answer), verb + " has no command member")
    expect(cause(done) == "failed" and done.returncode == 1, "the run fails " + describe(done))


def case_sleep(binary, scratch):
    h = cs.Home(binary, scratch, "sleep")
    plan = write_plan(h, [literal("s", "x"), sleep("wait", 300)])
    start = time.monotonic()
    done = run_plan(h, plan)
    elapsed = time.monotonic() - start
    expect(cause(done) == "succeeded" and elapsed >= 0.3, "a sleep of 300 ms %.3f %s" % (elapsed, describe(done)))
    expect(b"{}" in cs.results(h), "a sleep stores an empty object")


# The one sleep of the two cases below: serial 2, step 1, outside a wave.
SLEEPING = {(7, 2, 1, 0, 0)}


def started(h, plan, *flags):
    return subprocess.Popen(h.argv("run", [*flags, plan]), env=h.env(None), cwd=h.root,
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)


def case_cancel(binary, scratch):
    h = cs.Home(binary, scratch, "cancel")
    child = started(h, write_plan(h, [literal("s", "x"), sleep("wait", 60000)]))
    try:
        if not cs.observe_dispatched(h, child, SLEEPING):
            expect(False, "the sleep is dispatched")
            return
        start = time.monotonic()
        expect(h.call("cancel").returncode in (0, 1), "cancel is accepted")
        out, err = child.communicate(timeout=TIMEOUT)
    finally:
        expect(cs.reap(child), "the cancelled driver is reaped")
    done = subprocess.CompletedProcess([], child.returncode, out, err)
    expect(cause(done) == "cancelled" and time.monotonic() - start < 30, "cancel ends a sleep " + describe(done))


def case_deadline(binary, scratch):
    h = cs.Home(binary, scratch, "deadline")
    done = run_plan(h, write_plan(h, [literal("s", "x"), sleep("wait", 60000)]), "--deadline-ms", "5000")
    expect(cause(done) == "timeout", "the run deadline ends a sleep " + describe(done))


def case_killed(binary, scratch):
    """A real SIGKILL during a sleep, then a resume without any option."""
    h = cs.Home(binary, scratch, "killed")
    child = started(h, write_plan(h, [literal("s", "x"), sleep("wait", 15000)]))
    try:
        if not cs.observe_dispatched(h, child, SLEEPING):
            expect(False, "the sleep is dispatched")
            return
        child.kill()
        child.wait(timeout=TIMEOUT)
    finally:
        expect(cs.reap(child), "the killed driver is reaped")
    if child.returncode != -signal.SIGKILL:
        expect(False, "the driver is killed by SIGKILL: %r" % child.returncode)
        return
    done = h.call("resume")
    expect(cause(done) == "succeeded" and view(done).get("highest_attempt") == "3",
           "the sleep runs again " + describe(done))


def case_refusals(binary, scratch):
    h = cs.Home(binary, scratch, "refusals")
    plan = write_plan(h, [literal("s", "{}"), data("c", "noko/json-compose", {"payload": {}})])
    (h.work / "agent").mkdir(mode=0o700)
    agent = ["--authorize-launch", "--claude", "/usr/bin/true", "--workdir", str(h.work), "--home", str(h.work / "agent"),
             "--model", "fixture-model"]
    for name, flags, word in (("--commands", h.grant(), "denied"), ("an agent grant", agent, "denied"),
                              ("--pause-uncertain", ["--pause-uncertain"], "unsupported"),
                              ("--durable-window", ["--durable-window"], ""),
                              ("a monitored run", ["--stall-seconds", "60", "--max-replacements", "1"], "")):
        done = run_plan(h, plan, *flags)
        expect(done.returncode != 0 and word in done.stderr + done.stdout, name + " is refused " + describe(done))
        expect(not any(p.name != "owner.lock" for p in h.store.iterdir()), name + " creates nothing")


def case_crash(driver, scratch, point):
    h = cs.Home(driver, scratch, "crash_" + point.replace(":", "_"))
    plan = write_plan(h, [literal("s", '{"x":1}'), data("c", "noko/json-compose", {"payload": {"a": "{{x}}"}})])
    cs.crashed(h, point, plan, grant=[], result=b'{"a":1}')
    done = h.call("resume")
    expect(cause(done) == "succeeded" and b'{"a":1}' in cs.results(h), point + " resumes without options " + describe(done))


def gather_output(data):
    return {"size": str(len(data)), "hash": hashlib.sha256(data).hexdigest()}


def gather_receipts(journal, records, status, expected):
    """Match each status receipt to a single successful journal completion."""
    operations = ["reserve", "dispatch", "complete"] * len(expected)
    receipts = status.get("receipts")
    complete = records[2::3]
    actual_keys = [row["key"][1:] for row in complete]
    expected_keys = [key for key, _ in expected]
    shape = ([row["op"] for row in records] == operations and actual_keys == expected_keys
             and isinstance(receipts, list) and len(receipts) == len(expected))
    expect(shape, f"Gather journal and status must cover exactly {expected_keys}, got {actual_keys}")
    if not shape:
        return False

    valid = True
    for reserve, dispatch, row, receipt, (_, data) in zip(records[::3], records[1::3], complete, receipts, expected):
        key, revision = row["key"], row["revision"]
        output = gather_output(data)
        closed = {"ticket": key.raw[72:96], "attempt": key.attempt, "revision": revision,
                  "disposition": journal.SUCCESS, "failure": 0,
                  "output": (len(data), bytes.fromhex(output["hash"]))}
        matching = (reserve["issued"] == [key] and dispatch["key"] == key
                    and not reserve["closed"] and not dispatch["closed"] and row["closed"] == [closed]
                    and receipt == {"key": list(map(str, key[1:])), "revision": str(revision),
                                    "disposition": "success", "failure": "none", "output": output})
        expect(matching, f"Gather completion {key[1:]} must close its own ticket with matching receipt {receipt!r}")
        valid &= matching
    return valid


def case_gather_reopen(driver, scratch):
    h = cs.Home(driver, scratch, "gather-reopen")
    batches = [b'[{"id":"a"},{"id":"b"}]', b'[{"id":"c"}]']
    want = b'{"context":null,"itemCount":3,"items":[{"id":"a"},{"id":"b"},{"id":"c"}],"selectedCount":3}'
    plan = gather_plan(h, batches[1].decode())
    cut = run_plan(h, plan, env={"RH_CRASH_POINT": "after_receipt_commit:3"})
    cut_ok = cut.returncode == 42 and not cut.stdout and not cut.stderr
    expect(cut_ok, "Gather cuts after the first child commits " + describe(cut))
    if not cut_ok:
        return

    journal = cs.journal_decoder()
    sealed = h.snapshot()
    prefix = journal.decode(sealed[cs.RUN_JOURNAL])
    status = h.call("status")
    before = view(status)
    read_only = (status.returncode == 0 and not status.stderr and h.snapshot() == sealed
                 and before.get("id") == "7" and before.get("active") == []
                 and "terminal" in before and before["terminal"] is None
                 and not before.get("stepFailures"))
    expect(read_only, "Gather status must leave the nonterminal cut unchanged " + describe(status))
    blobs = {name: data for name, data in sealed.items() if "/r-" in name}
    batch_only = len(blobs) == 1
    expect(batch_only, f"Gather cut must contain only the source blob, found {len(blobs)}")
    if not read_only or not batch_only:
        return
    batch_blob, = blobs.values()
    expected = [((1, 0, 0, 0, 1), b"{}"), ((2, 1, 0, 0, 2), batch_blob), ((3, 2, 2, 0, 3), batches[0])]
    if not gather_receipts(journal, prefix, before, expected):
        return
    batch_name = f"{cs.HOST_DIR}/{cs.result_name(prefix[5]['key'].raw, batch_blob)}"
    cut_head = (before.get("revision") == str(prefix[-1]["revision"])
                and all(row["cause"] == journal.CAUSE_NONE and row["sink"] == (0, bytes(32))
                        for row in prefix))
    expect(cut_head, "Gather cut must end at the accepted child with no join or sink")
    batch_bound = blobs == {batch_name: batch_blob}
    expect(batch_bound, f"Gather cut must store the batch result under {batch_name}, found {list(blobs)}")
    if not cut_head or not batch_bound:
        return

    resume = h.call("resume")
    after = view(resume)
    success = resume.returncode == 0 and not resume.stderr and cause(resume) == "succeeded"
    expect(success, "Gather resumes and succeeds " + describe(resume))
    if not success:
        return
    finished = h.snapshot()
    records = journal.decode(finished[cs.RUN_JOURNAL])
    identity = ("id", "definition", "policy", "planRevision", "planInstance")
    expect(records[:len(prefix)] == prefix and all(after[field] == before[field] for field in identity)
           and after["receipts"][:len(expected)] == before["receipts"] and after["active"] == [],
           "Gather resume preserves the sealed prefix, run identity and accepted receipts")
    expected += [((4, 2, 2, 1, 4), batches[1]), ((5, 3, 0, 0, 5), want)]
    if not gather_receipts(journal, records, after, expected):
        return

    batch = json.loads(batch_blob)
    digests = [gather_output(data)["hash"] for data in batches]
    expect(batch["batchCount"] == 2 and batch["itemCount"] == 3
           and [canonical(items).encode() for items in batch["items"]] == batches
           and batch["receipt"]["batchDigests"] == digests,
           "the stored source batches and their digests match both child receipts in index order")
    join = records[-1]
    sink = gather_output(want)
    expect(after["terminal"] == {"cause": "succeeded", "decisive": list(map(str, join["key"][1:])),
                                 "sink": sink, "uncertain": []}
           and after["revision"] == str(join["revision"])
           and join["cause"] == journal.CAUSE_SUCCEEDED and join["uncertain"] == 0
           and join["sink"] == (len(want), bytes.fromhex(sink["hash"]))
           and all(row["cause"] == journal.CAUSE_NONE for row in records[:-1]),
           "the Gather receipt is the sole terminal success and names the ordered sink")
    join_name = f"{cs.HOST_DIR}/{cs.result_name(join['key'].raw, want)}"
    expect({name: data for name, data in finished.items() if "/r-" in name}
           == {batch_name: batch_blob, join_name: want},
           "Gather publishes exactly one ordered result alongside the unchanged source blob")

    for verb in ("status", "resume"):
        reopened = h.call(verb)
        expect(reopened.returncode == 0 and not reopened.stderr
               and view(reopened) == after and h.snapshot() == finished,
               f"terminal Gather {verb} leaves the full view and store unchanged " + describe(reopened))


def case_agent_and_data(driver, scratch):
    h = cs.Home(driver, scratch, "mixed")
    (h.work / "agent").mkdir(mode=0o700)
    agent = ["--authorize-launch", "--claude", "/usr/bin/true", "--workdir", str(h.work), "--home", str(h.work / "agent"),
             "--model", "fixture-model"]
    nodes = [literal("s", "{}"), data("c", "noko/json-compose", {"payload": {}}), {"id": "a", "kind": "agent"}]
    cs.crashed(h, "after_dispatch:2", write_plan(h, nodes), *agent, grant=[])
    stored = h.snapshot()
    done = h.call("resume")
    expect(done.returncode == 1 and "denied" in done.stderr and h.snapshot() == stored,
           "a repeat before an agent needs its grant " + describe(done))


def process(binary, scratch):
    driver = Path(binary).name != "noko"
    cases = [(case_values,), (case_branch,), (case_gather,), (case_failure,), (case_sleep,), (case_cancel,),
             (case_deadline,), (case_killed,), (case_refusals,)]
    if driver:
        cases += [(case_crash, p) for p in ("after_reserve:2", "after_dispatch:2", "after_result_sync")]
        cases.append((case_gather_reopen,))
        cases.append((case_agent_and_data,))

    def one(case):
        try:
            case[0](binary, scratch, *case[1:])
        except Exception:
            cs.expect(False, "%s%r raised %s" % (case[0].__name__, case[1:], traceback.format_exc()[-800:]))

    cs.collected_jobs(one, cases)
    for case in (cw.manifest_chains, cw.tracker_chains, cw.branches, cw.control_failures, cw.host_limits):
        case(CONTROL_HARNESS, binary, scratch)
    if driver:
        cw.replay(CONTROL_HARNESS, binary, scratch)


# ---------------------------------------------------------------- records

def build_driver(scratch, commit):
    """The driver of an older commit. Unavailable means failed."""
    work = Path(tempfile.mkdtemp(prefix="old.", dir=scratch))
    archive = subprocess.run(["git", "-C", str(ROOT), "archive", commit, "odin"], capture_output=True, timeout=TIMEOUT)
    if archive.returncode != 0:
        raise RuntimeError("commit %s is unavailable: %r" % (commit, archive.stderr))
    with tarfile.open(fileobj=io.BytesIO(archive.stdout)) as tar:
        tar.extractall(work, filter="data")
    (work / "vendor").symlink_to(ROOT / "vendor")
    out = work / "driver"
    built = subprocess.run(["odin", "build", str(work / "odin/runhost/tests/driver"), *cs.check_modes.plain(),
                            "-define:RUNHOST_DRIVER=true", "-out:" + str(out)],
                           capture_output=True, text=True, timeout=TIMEOUT, cwd=work)
    if built.returncode != 0:
        raise RuntimeError("the driver of %s does not build: %s" % (commit, built.stderr[-800:]))
    return str(out)


def records(driver, scratch):
    base, old = build_driver(scratch, BASE_COMMIT), build_driver(scratch, OLD_COMMIT)
    h = cs.Home(driver, scratch, "store")
    plan = write_plan(h, [literal("s", "{}"), data("c", "noko/json-compose", {"payload": {}})])
    cs.crashed(h, "after_dispatch:2", plan, grant=[])
    binding = h.snapshot()["h-0000000000000007/binding"]
    expect(binding.startswith(b"NOKOPLN1"), "a data run writes the plan magic %r" % binding[:8])
    before = h.snapshot()
    for binary, word, label in ((base, "invalid_plan", "the base binary"), (old, "unsupported_validate", "the old binary")):
        h.binary = binary
        for verb in ("status", "resume"):
            done = h.call(verb)
            expect(done.returncode == 1 and word in done.stderr, "%s refuses %s %s" % (label, verb, describe(done)))
        expect(h.snapshot() == before, label + " leaves the store unchanged")


# ---------------------------------------------------------------- noko

def case_validate(noko, scratch):
    h = cs.Home(noko, scratch, "validate")
    plan = write_plan(h, [literal("s", "{}"), data("pick", "noko/array-select", {"items": []}), sleep("wait", 5)])
    done = subprocess.run([h.binary, "workflow", "validate", "--check-agent", "--file", plan], env=h.env(None),
                          cwd=h.root, capture_output=True, text=True, timeout=TIMEOUT)
    expect(done.returncode == 0 and view(done).get("stepKinds") ==
           [{"node": "pick", "kind": "data", "op": "noko/array-select"}, {"node": "wait", "kind": "sleep"}],
           "validate lists the new steps " + describe(done))
    bad = write_plan(h, [literal("s", "{}"), data("pick", "noko/array-select", {"itemz": []})], name="bad.json")
    done = subprocess.run([h.binary, "workflow", "validate", "--check-agent", "--file", bad], env=h.env(None),
                          cwd=h.root, capture_output=True, text=True, timeout=TIMEOUT)
    expect(done.returncode != 0 and not any(h.store.iterdir()), "a misspelled member is refused " + describe(done))
    for args, word in ((["workflow", "run", plan], ""), (["workflow", "run", "--file", plan], "Admission Denied Kind")):
        done = subprocess.run([h.binary, *args], env=h.env(None), cwd=h.root, capture_output=True, text=True,
                              timeout=TIMEOUT, stdin=subprocess.DEVNULL)
        expect(done.returncode != 0 and word in done.stderr,
               "a run without a store refuses %r %s" % (args, describe(done)))
    cw.validate(CONTROL_HARNESS, h)


NODE_CASES = [
    ("noko/json-compose", {"payload": {"a": "{{x}}"}}, {"x": 1}, {"a": 1}),
    ("noko/json-transform", {"input": "{{rows}}", "steps": [{"take": 1}]}, {"rows": [5, 6]}, {"value": [5]}),
    ("noko/json-transform", {"input": "{{rows}}", "steps": [{"take": 2}]}, {"rows": [1, 2, 3]}, {"value": [1, 2]}),
    ("noko/array-select", {"items": "{{rows}}", "limit": 1}, {"rows": [1, 2]},
     {"inputCount": 2, "items": [1], "matchedCount": 2}),
    ("noko/array-batch", {"items": "{{rows}}", "size": 2}, {"rows": [1, 2, 3]},
     {"batchCount": 2, "itemCount": 3, "items": [[1, 2], [3]]}),
    ("sleep", {"durationMs": 5}, {}, {}),
    *cv.BASELINE,
]


def case_node_run(noko, scratch):
    h = cs.Home(noko, scratch, "node")
    state = h.root / "state"
    state.mkdir(mode=0o700)
    env = h.env({"NOKO_STATE_DIR": str(state)})

    def call(*args):
        return subprocess.run([h.binary, "node", "run", *args], env=env, cwd=h.root, capture_output=True, text=True,
                              timeout=TIMEOUT, stdin=subprocess.DEVNULL)

    for op, config, variables, want in NODE_CASES:
        done = call(op, "--config", json.dumps(config), "--variables", json.dumps(variables), "--output", "json")
        answer = view(done)
        expect(done.returncode == 0 and answer.get("output") == want and answer.get("status") == "completed",
               "node run %s %s" % (op, describe(done)))
    done = call("noko/array-gather", "--config", '{"groupId":"g"}')
    expect(done.returncode != 0 and not done.stdout, "node run gather is unsupported " + describe(done))
    for op, config, variables, _ in cv.BASELINE:
        denied = call(op, "--config", json.dumps(config), "--variables", json.dumps(variables), "--env", '{"FIXTURE":"unused"}')
        expect(denied.returncode != 0 and not denied.stdout, f"node run {op} refuses host options " + describe(denied))
    unknown = call("noko/unknown-control", "--config", "{}")
    expect(unknown.returncode != 0 and not unknown.stdout, "node run refuses unknown op " + describe(unknown))


def noko_cases(noko, scratch):
    case_validate(noko, scratch)
    case_node_run(noko, scratch)


def one_case(name, binary, scratch):
    """One named group, for the mutation controls."""
    if name == "killed_data":
        case_crash(binary, scratch, "after_dispatch:2")
        return
    table = {"failure": case_failure, "gather": case_gather, "validate": case_validate}
    table[name](binary, scratch)


def main():
    if len(sys.argv) == 5 and sys.argv[1] == "case":
        mode = "case " + sys.argv[2]
        binary, scratch = str(Path(sys.argv[3]).resolve()), Path(sys.argv[4]).resolve()
        scratch.mkdir(parents=True, exist_ok=True)
        one_case(sys.argv[2], binary, scratch)
    elif len(sys.argv) == 5 and sys.argv[1] == "noko":
        mode = "noko"
        noko, _, scratch = (str(Path(a).resolve()) for a in sys.argv[2:])
        scratch = Path(scratch)
        scratch.mkdir(parents=True, exist_ok=True)
        noko_cases(noko, scratch)
    elif len(sys.argv) == 4 and sys.argv[1] in ("pure", "records", "process"):
        mode, binary, scratch = sys.argv[1], str(Path(sys.argv[2]).resolve()), Path(sys.argv[3]).resolve()
        scratch.mkdir(parents=True, exist_ok=True)
        {"pure": pure, "records": records, "process": process}[mode](binary, scratch)
    else:
        sys.exit(__doc__)
    print("data_steps %s: %d checks, %d failures" % (mode, cs.checks, len(cs.failures)))
    sys.exit(1 if cs.failures else 0)


CONTROL_HARNESS = SimpleNamespace(
    cs=cs, TIMEOUT=TIMEOUT, MARKER=MARKER, canonical=canonical, literal=literal,
    data=data, chain=chain, write_plan=write_plan, run_plan=run_plan, gather_output=gather_output,
)


if __name__ == "__main__":
    main()
