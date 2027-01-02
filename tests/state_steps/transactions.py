"""Durable transaction journeys across isolated run stores and real owners."""
from concurrent.futures import ThreadPoolExecutor
import hashlib
from itertools import count
from pathlib import Path
import json
import sqlite3
import shutil
from threading import Barrier


QUEUE = "durable-queue"
SNAPSHOT = "snapshot-store"
SCAN = "snapshot-scan"
ROTATE = "snapshot-rotate"
INTENT = "write-intent-store"
MEMORY = {"memoryId": "chat-memory", "nodeId": None}
INTENT_STORAGE = {"storeId": "outbox", "scope": "write"}
GRANTS = {QUEUE: "queue:chat-memory", SNAPSHOT: "snapshot:chat-memory",
          SCAN: "snapshot:chat-memory", ROTATE: "snapshot:chat-memory",
          INTENT: "intent:outbox:write"}


def rows(state):
    """Read complete logical rows after the production owner's process exited."""
    database = state / "records" / "records.sqlite"
    if not database.exists():
        return []
    db = sqlite3.connect(database.as_uri() + "?mode=ro", uri=True)
    try:
        return db.execute("SELECT scope,kind,key,revision,live,value,created,updated "
                          "FROM streams ORDER BY scope,kind,key").fetchall()
    finally:
        db.close()


class Journey:
    def __init__(self, h, binary, scratch, name):
        self.h, self.binary, self.scratch = h, binary, scratch
        self.run_ids = count(100)
        self.state = h.Box(binary, scratch, name).state

    def box(self, name="transaction"):
        b = self.h.Box(self.binary, self.scratch, name)
        b.state = self.state
        return b

    def nodes(self, op, config, seed=None):
        storage = INTENT_STORAGE if op == INTENT else MEMORY
        return [self.h.seed(json.dumps({} if seed is None else seed)),
                self.h.records("transaction", op, {"storage": storage, **config})]

    def call(self, op, config, *, expect=None, reason=None, seed=None, allow=None, barrier=None):
        b = self.box()
        run_id = next(self.run_ids)
        nodes = self.nodes(op, config, seed)
        if barrier is not None:
            barrier.wait(timeout=self.h.TIMEOUT)
        done = b.run(nodes, run_id=run_id, allow=[GRANTS[op]] if allow is None else allow)
        if reason:
            self.h.refused(done, op, reason)
            expected = {"status": "failed", "op": "noko/" + op, "reason": reason}
            self.h.expect(expected in persisted(self.h, b, run_id), f"{op} persisted refusal {expected}")
            return None
        self.h.succeeded(done, f"{op} {config.get('action', '')}")
        actual = persisted(self.h, b, run_id)
        self.h.expect(len(actual) == 1, f"{op} persisted one transaction result: {str(actual)[:800]}")
        if len(actual) != 1:
            raise AssertionError(self.h.describe(done))
        result = actual[0]
        if expect is not None:
            self.h.expect(result == expect, f"{op} persisted output {str(result)[:800]} != {str(expect)[:800]}")
        return result

    def denied_unchanged(self, op, config, reason, **more):
        before = rows(self.state)
        self.call(op, config, reason=reason, **more)
        self.h.expect(rows(self.state) == before, f"{op} {reason} leaves rows and revisions unchanged")


def persisted_bytes(h, b, run_id=7):
    # Independently resolve the records step's result reference from the
    # sealed journal and check its stored bytes and digest.
    directory = b.h.store / f"{run_id:016x}"
    journal = h.cs.journal_decoder()
    records = journal.decode((directory / "journal").read_bytes())
    output = []
    for record in records:
        key = record["key"]
        if record["op"] != "complete" or key.step != 1:
            continue
        for receipt in record["closed"]:
            if key.raw[72:96] != receipt["ticket"] or key.attempt != receipt["attempt"]:
                continue
            size, digest = receipt["output"]
            if not size:
                continue
            name = "r-" + hashlib.sha256(key.raw + size.to_bytes(4, "little") + digest).hexdigest()
            matches = list(b.h.store.rglob(name))
            if len(matches) != 1:
                raise AssertionError(f"expected one blob for {name}, found {len(matches)}")
            data = matches[0].read_bytes()
            if len(data) != size or hashlib.sha256(data).digest() != digest:
                raise AssertionError(f"result blob does not match {name}")
            output.append(data)
    return output


def persisted(h, b, run_id=7):
    return [json.loads(data) for data in persisted_bytes(h, b, run_id)]


def routed(payload):
    return {"when": {"always": True}, "payload": payload}


def queue_answer(status, **fields):
    return routed({"status": status, **fields})


def queue_config(action, request, **fields):
    return {"action": action, "requestId": request, **fields}


def case_queue(h, binary, scratch):
    j = Journey(h, binary, scratch, "queue")
    one = {"z": 1, "a": [None, {"b": 2}]}
    j.call(QUEUE, queue_config("enqueue", "a", value=one), expect=queue_answer("enqueued"))
    j.call(QUEUE, queue_config("enqueue", "a", value={"a": one["a"], "z": 1}), expect=queue_answer("duplicate"))
    j.denied_unchanged(QUEUE, queue_config("enqueue", "a", value={"changed": 1}), "conflict")
    j.call(QUEUE, queue_config("enqueue", "b", value=None), expect=queue_answer("enqueued"))

    barrier = Barrier(2)
    with ThreadPoolExecutor(max_workers=2) as pool:
        ids = ("claim-a", "claim-b")
        futures = [pool.submit(j.call, QUEUE, queue_config("consume", identity), barrier=barrier) for identity in ids]
        answers = [f.result(timeout=h.TIMEOUT) for f in futures]
    h.expect(sorted(result["payload"]["status"] for result in answers) == ["busy", "claimed"], "one FIFO claim excludes another")
    winner = next(identity for identity, result in zip(ids, answers) if result == queue_answer("claimed", value=one))
    j.call(QUEUE, queue_config("consume", winner), expect=queue_answer("claimed", value=one))
    j.call(QUEUE, queue_config("ack", "unknown"), expect=queue_answer("missing"))
    for _ in range(2):
        j.call(QUEUE, queue_config("ack", winner), expect=queue_answer("acknowledged"))
    j.call(QUEUE, queue_config("consume", winner), expect=queue_answer("acknowledged"))
    j.call(QUEUE, queue_config("consume", "new"), expect=queue_answer("claimed", value=None))
    j.call(QUEUE, queue_config("ack", "new"), expect=queue_answer("acknowledged"))
    j.call(QUEUE, queue_config("consume", "empty"), expect=queue_answer("empty"))
    j.call(QUEUE, queue_config("enqueue", "a", value=one), expect=queue_answer("duplicate"))
    j.denied_unchanged(QUEUE, queue_config("enqueue", "a", value=3), "conflict")
    j.call(QUEUE, queue_config("enqueue", "a", value=3, storage={**MEMORY, "tag": "another"}),
           expect=queue_answer("enqueued"))
    j.call(QUEUE, queue_config("enqueue", "a", value=3, storage={**MEMORY, "nodeId": "other-node"}),
           expect=queue_answer("enqueued"))
    j.call(QUEUE, queue_config("consume", "named", storage={**MEMORY, "nodeId": "other-node"}),
           expect=queue_answer("claimed", value=3))
    j.denied_unchanged(QUEUE, queue_config("enqueue", "{{id}}", value=1), "key", seed={"id": "x"*129})
    j.call(QUEUE, queue_config("enqueue", "x"*128, value=1), expect=queue_answer("enqueued"))
    j.denied_unchanged(QUEUE, queue_config("enqueue", "x"*128, value=1.0), "conflict")


def snapshot_answer(head, value, context=None, **fields):
    found = head is not None
    return {"when": {"always": True, "found": found, "missing": not found},
            "payload": {"found": found, "head": head, "value": value, "context": context, **fields}}


def head_from(result, version):
    head = result["payload"]["head"]
    assert set(head) == {"recordId", "version", "scope"} and head["recordId"] > 0 and head["version"] == version
    assert len(head["scope"]) == 64 and all(c in "0123456789abcdef" for c in head["scope"])
    return head


def case_snapshot(h, binary, scratch):
    j = Journey(h, binary, scratch, "snapshot")
    j.call(SNAPSHOT, {"action": "load"}, expect=snapshot_answer(None, None))
    j.denied_unchanged(SNAPSHOT, {"action": "commit", "value": 1,
                                  "expectedHead": {"recordId": 1, "version": 1, "scope": "0"*64}}, "conflict")
    h.expect(not any(j.state.iterdir()), "missing load and impossible expectation create no area")
    a = {"a": 1, "b": 2}
    initial = j.call(SNAPSHOT, {"action": "commit", "value": a, "expectedHead": None})
    first = head_from(initial, 1)
    j.call(SNAPSHOT, {"action": "load", "context": ["read"]}, expect=snapshot_answer(first, a, ["read"]))
    j.call(SNAPSHOT, {"action": "commit", "value": {"b": 2, "a": 1}, "expectedHead": first},
           expect=snapshot_answer(first, a))
    for label in ("first", "also"):
        j.call(SNAPSHOT, {"action": "retain", "label": label, "expectedHead": first},
               expect=snapshot_answer(first, a))
    barrier = Barrier(2)

    def change(value):
        try:
            barrier.wait(timeout=h.TIMEOUT)
            b = j.box()
            node = j.nodes(SNAPSHOT, {"action": "commit", "expectedHead": first, "value": value})
            run_id = next(j.run_ids)
            done = b.run(node, run_id=run_id, allow=[GRANTS[SNAPSHOT]])
            return value, done, persisted(h, b, run_id)
        except OSError as exc:
            raise AssertionError("snapshot race could not start") from exc

    with ThreadPoolExecutor(max_workers=2) as pool:
        contenders = list(pool.map(change, ({"left": 1}, {"right": 2})))
    h.expect(sorted(h.cause(done) for _, done, _ in contenders) == ["failed", "succeeded"],
             "one conditional commit wins")
    winner = next((v, saved) for v, done, saved in contenders if h.cause(done) == "succeeded")
    second = {**first, "version": 2}
    h.expect(winner[1] == [snapshot_answer(second, winner[0])], "winner persisted one new generation")
    j.call(SNAPSHOT, {"action": "load"}, expect=snapshot_answer(second, winner[0]))
    j.denied_unchanged(SNAPSHOT, {"action": "commit", "value": 4, "expectedHead": first}, "conflict")
    j.denied_unchanged(SNAPSHOT, {"action": "commit", "value": 0, "expectedHead": second,
                                  "storage": {**MEMORY, "tag": "foreign"}}, "conflict")
    j.denied_unchanged(SNAPSHOT, {"action": "release", "label": "first", "expectedHead": second}, "conflict")
    j.call(SNAPSHOT, {"action": "load-retained", "label": "first"}, expect=snapshot_answer(first, a))
    j.call(SNAPSHOT, {"action": "release", "label": "first", "expectedHead": first},
           expect=snapshot_answer(None, None, released=True))
    j.call(SNAPSHOT, {"action": "release", "label": "first", "expectedHead": first},
           expect=snapshot_answer(None, None, released=False))
    j.call(SNAPSHOT, {"action": "load-retained", "label": "also"}, expect=snapshot_answer(first, a))
    j.call(SNAPSHOT, {"action": "retain", "label": "current", "expectedHead": second, "retainedLabels": []},
           expect=snapshot_answer(second, winner[0]))
    j.call(SNAPSHOT, {"action": "load-retained", "label": "also"}, expect=snapshot_answer(None, None))


def case_snapshot_scan(h, binary, scratch):
    j = Journey(h, binary, scratch, "scan")
    def commit(value, prior=None, **fields):
        return j.call(SNAPSHOT, {"action": "commit", "value": value, "expectedHead": prior, **fields})

    a = head_from(commit(1), 1)
    j.call(SNAPSHOT, {"action": "retain", "label": "z", "expectedHead": a})
    b = head_from(commit(2, a), 2)
    for label in ("b", "a"):
        j.call(SNAPSHOT, {"action": "retain", "label": label, "expectedHead": b})
    foreign = {**MEMORY, "tag": "foreign"}
    c = head_from(commit(3, storage=foreign), 1)
    j.call(SNAPSHOT, {"action": "retain", "label": "other", "expectedHead": c, "storage": foreign})
    pages = [[{"label": k, "head": head, "value": n}] for k, head, n in (("a", b, 2), ("b", b, 2), ("z", a, 1))]
    j.call(SCAN, {"pageSize": 1, "maxPages": 2}, expect=routed({"pages": pages[:2], "hasMore": True}))
    j.call(SCAN, {"pageSize": 1, "maxPages": 3}, expect=routed({"pages": pages, "hasMore": False}))
    j.denied_unchanged(SCAN, {"maxPayloadBytes": 256}, "limit")
    j.call(ROTATE, {"keep": 1}, expect=routed({"expired": 0, "removed": 2, "retained": 1}))
    j.call(SCAN, {}, expect=routed({"pages": pages[:1], "hasMore": False}))
    j.call(ROTATE, {"keep": 0}, expect=routed({"expired": 0, "removed": 1, "retained": 0}))
    j.call(SNAPSHOT, {"action": "load"}, expect=snapshot_answer(b, 2))
    j.call(SNAPSHOT, {"action": "load-retained", "label": "other", "storage": foreign}, expect=snapshot_answer(c, 3))


def case_intent(h, binary, scratch):
    j = Journey(h, binary, scratch, "intent")
    raw = '{ "literal" : "{{never_render_again}}" }'

    def stage(key, data, selected=None):
        ref = j.call(INTENT, {"action": "stage", "key": key, "serializedJSON": "{{data}}",
                              "selectedReference": "{{ref}}"}, seed={"data": data, "ref": selected})["reference"]
        h.expect(ref == {"version": 1, "ownerSHA256": ref["ownerSHA256"], "slot": 0 if selected is None else 1-selected["slot"],
                         "key": key, "sha256": hashlib.sha256(data.encode()).hexdigest()} and
                 len(ref["ownerSHA256"]) == 64, f"content-bound intent {ref}")
        return ref

    first = stage("k", raw)
    second = stage("later", "null", first)
    before = rows(j.state)
    b = j.box()
    plan = h.write_plan(b.h, j.nodes(INTENT, {"action": "load", "reference": first}))
    path = Path(plan)
    foreign = json.loads(path.read_text())
    foreign["id"] = "other-workflow"
    path.write_text(json.dumps(foreign))
    h.refused(b.call("run", plan, allow=[GRANTS[INTENT]]), INTENT, "denied")
    h.expect(rows(j.state) == before, "a different workflow cannot resolve an issued intent reference")
    for ref, data in ((first, raw), (second, "null")):
        j.call(INTENT, {"action": "load", "reference": ref}, expect={"found": True, "serializedJSON": data})
    for field, value in (("key", "forged"), ("slot", 1), ("sha256", "0"*64), ("ownerSHA256", "0"*64)):
        forged = {**first, field: value}
        reason = "denied" if field == "ownerSHA256" else "conflict"
        j.denied_unchanged(INTENT, {"action": "load", "reference": forged}, reason)
        j.denied_unchanged(INTENT, {"action": "stage", "key": "forged", "serializedJSON": "null",
                                   "selectedReference": forged}, reason)
    j.denied_unchanged(INTENT, {"action": "clear", "released": "{{release}}"}, "config", seed={"release": False})
    j.call(INTENT, {"action": "clear", "released": True}, expect={"cleared": True})
    for ref in (first, second):
        j.call(INTENT, {"action": "load", "reference": ref}, expect={"found": False, "serializedJSON": None})
    again = stage("k", ' {"n":3} ')
    j.call(INTENT, {"action": "load", "reference": again}, expect={"found": True, "serializedJSON": ' {"n":3} '})

CASES = {"queue": case_queue, "snapshot": case_snapshot,
         "snapshot_scan": case_snapshot_scan, "intent": case_intent}


def case_transaction_grants(h, binary, scratch):
    j = Journey(h, binary, scratch, "tx_grants")
    enqueue = queue_config("enqueue", "r", value=1)
    for allow in ([], ["memory:chat-memory"], ["snapshot:chat-memory"], ["queue:other"]):
        j.denied_unchanged(QUEUE, enqueue, "denied", allow=allow)
    j.denied_unchanged(QUEUE, {**enqueue, "storage": {**MEMORY, "workflowId": "another"}}, "denied")
    j.denied_unchanged(QUEUE, enqueue, "denied", seed={"rootDirectory": str(j.state)})
    j.denied_unchanged(INTENT, {"action": "clear", "released": True}, "denied",
                       allow=[GRANTS[INTENT], "intent:other:write"])
    b = j.box()
    authored_root = {**enqueue, "storage": {**MEMORY, "rootDirectory": str(j.state)}}
    denied = b.run(j.nodes(QUEUE, authored_root), allow=[GRANTS[QUEUE]])
    h.expect(denied.returncode != 0, "authored root refused at admission")
    alias = b.h.root / "state-alias"
    alias.symlink_to(j.state)
    done = b.call("run", h.write_plan(b.h, j.nodes(QUEUE, enqueue)), state=alias, allow=[GRANTS[QUEUE]])
    h.expect(done.returncode != 0, "sibling alias refused before the owner starts")
    h.expect(not any(j.state.iterdir()), "grants and authored authority leave no owner files")

    j.call(QUEUE, enqueue, expect=queue_answer("enqueued"))
    manifest = next(row[2].decode() for row in rows(j.state) if row[2].endswith(b"/manifest"))
    before = rows(j.state)
    ordinary = j.box()
    h.refused(ordinary.run([h.seed(), h.records("w", "kv-set", {"key": manifest, "value": 0})]), "kv-set", "key")
    other = j.box()
    done = other.run([h.seed(), h.records("page", "page-state", {"action": "load", "pageId": manifest})])
    h.succeeded(done, "page lookup uses its own encoded ID")
    payloads = other.payloads()
    h.expect(len(payloads) == 1 and payloads[0]["revision"] == 0 and payloads[0]["state"] == {},
             "ordinary page lookup exposes no transaction manifest")
    h.expect(rows(j.state) == before, "ordinary KV and page leave transaction rows unchanged")
    moved = j.state.with_name("original-state")
    j.state.rename(moved)
    shutil.copytree(moved, j.state)
    j.denied_unchanged(QUEUE, enqueue, "denied")
    h.expect(rows(j.state) == before == rows(moved), "copied state cannot replace the verified owner")

    read = Journey(h, binary, scratch, "tx_resume_grant")
    b = read.box()
    if b.h.prefix:
        return  # driver-only dispatch cut
    h.crashed(b, "after_dispatch:2", read.nodes(SNAPSHOT, {"action": "load"}), allow=[GRANTS[SNAPSHOT]])
    before = b.h.snapshot()
    for kinds in ([], ["queue:chat-memory"], [GRANTS[SNAPSHOT], GRANTS[QUEUE]]):
        failure = b.call("resume", allow=kinds)
        h.expect(failure.returncode != 0 and "denied" in failure.stderr and b.h.snapshot() == before,
                 "altered resume grant leaves storage and journal unchanged")
    h.succeeded(b.call("resume", allow=[GRANTS[SNAPSHOT]]), "same snapshot grant can resume")


CASES["transaction_grants"] = case_transaction_grants


def case_transaction_storage(h, binary, scratch):
    j = Journey(h, binary, scratch, "transaction_chunks")
    raw = "z" * 1_000
    exact = '[ "' + '{{input.data}}' * 288 + '" ]'
    staged = j.call(INTENT, {"action": "stage", "key": "chunked", "serializedJSON": exact,
                             "selectedReference": None}, seed={"data": raw})["reference"]
    want = '[ "' + raw * 288 + '" ]'
    h.expect(staged["sha256"] == hashlib.sha256(want.encode()).hexdigest(), "large intent hashes exact UTF-8 bytes")
    baseline = rows(j.state)
    chunks = [r for r in baseline if b"/value/" in r[2]]
    h.expect(len(chunks) == 2 and [len(json.loads(r[5])) // 2 for r in chunks] == [256 * 1024, len(want) - 256 * 1024],
             "large intent uses bounded payload rows")
    j.denied_unchanged(INTENT, {"action": "load", "reference": staged}, "limit")

    # The test alone corrupts a synthetic store, after every owner has exited.
    # Production must fail closed on the next verified open.
    db = sqlite3.connect(j.state / "records" / "records.sqlite")
    try:
        key = chunks[-1][2]
        payload = json.loads(chunks[-1][5])
        bad = ("0" if payload[0] != "0" else "1") + payload[1:]
        with db:
            db.execute("UPDATE streams SET value=? WHERE key=?", (json.dumps(bad).encode(), key))
        j.denied_unchanged(INTENT, {"action": "load", "reference": staged}, "corrupt")
        with db:
            current = next(r for r in baseline if r[2].endswith(b"/manifest"))
            extra = current[5][:-1] + b',"unknown":0}'
            db.execute("UPDATE streams SET value=? WHERE key=?", (extra, current[2]))
        j.denied_unchanged(INTENT, {"action": "clear", "released": True}, "corrupt")
    finally:
        db.close()

    missing = Journey(h, binary, scratch, "unsafe_records")
    area = missing.state / "records"
    area.mkdir(mode=0o700)
    orphan = area / "records.sqlite-journal"
    orphan.touch(mode=0o600)
    b = missing.box()
    h.refused(b.run(missing.nodes(SNAPSHOT, {"action": "load"}), allow=[GRANTS[SNAPSHOT]]), SNAPSHOT, "unsafe")
    h.expect(list(area.iterdir()) == [orphan], "unsafe absent database is never initialized")


CASES["transaction_storage"] = case_transaction_storage
