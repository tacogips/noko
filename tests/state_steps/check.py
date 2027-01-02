#!/usr/bin/env python3
"""Black box checks of records steps (docs/migration/noko-state-steps.md
section 15).

    check.py pure CONSUMER SCRATCH      the collection checkpoint against a
                                        separate model written here
    check.py records DRIVER SCRATCH     what the base binary does with a new
                                        store
    check.py process BINARY SCRATCH     real runs: BINARY is the runhost driver
                                        or noko; crash cuts need the driver
    check.py noko NOKO DRIVER SCRATCH   routines, validate, node run
    check.py case NAME BINARY SCRATCH   one group, for mutations.py
                                        (STATE_NOKO names noko when a group
                                        needs both binaries)

The expected values are written here or computed by code that shares nothing
with the product. Every run has its own HOME and its own state directory below
a private directory of the per-user temporary directory, which custody
requires. No provider, network or user file is touched."""
import atexit
import datetime
import importlib.util
import json
import os
from pathlib import Path
import random
import shutil
import subprocess
import sys
import tempfile
import traceback

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
# Step combinations also loads this harness directly by file path.
sys.path.insert(0, str(HERE))
import transactions
import transaction_recovery

# The plan writers of the data checks, and through them the command harness.
_spec = importlib.util.spec_from_file_location("data_checks", ROOT / "tests" / "data_steps" / "check.py")
ds = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(ds)
cs = ds.cs
expect, view, cause, describe = cs.expect, cs.view, cs.cause, cs.describe
literal, write_plan, chain = ds.literal, ds.write_plan, ds.chain
TIMEOUT = cs.TIMEOUT

# The commit this slice starts from.
BASE_COMMIT = "9b6f091c003b09ae7ef76bc98b7a0dd85127aa21"


def private_base():
    done = subprocess.run(["getconf", "DARWIN_USER_TEMP_DIR"], check=True, capture_output=True, text=True,
                          timeout=60)
    path = Path(tempfile.mkdtemp(prefix="state-steps.", dir=os.path.realpath(done.stdout.strip()))).resolve()
    atexit.register(shutil.rmtree, path, True)
    return path


class Box:
    """One Home with a private state directory."""

    def __init__(self, binary, scratch, name):
        self.h = cs.Home(binary, scratch, name)
        self.state = self.h.root / "state"
        self.state.mkdir(mode=0o700)

    def call(self, verb, *args, run_id=7, env=None, state=True, allow=()):
        argv = self.argv(verb, *args, run_id=run_id, state=state, allow=allow)
        return subprocess.run(argv, env=self.h.env(env), capture_output=True, text=True, timeout=TIMEOUT,
                              stdin=subprocess.DEVNULL, cwd=self.h.root)

    def argv(self, verb, *args, run_id=7, state=True, allow=()):
        flags = []
        if state:
            flags += ["--state", str(self.state if state is True else state)]
        for entry in allow:
            flags += ["--state-allow", entry]
        return [self.h.binary, *self.h.prefix, verb, "--store", str(self.h.store), "--run-id", str(run_id),
                *flags, *args]

    def run(self, nodes, run_id=7, transitions=None, **more):
        plan = write_plan(self.h, nodes, transitions, name="plan%d.json" % run_id)
        return self.call("run", plan, run_id=run_id, **more)

    def outputs(self, op_word):
        """The stored results of one operation word, as JSON."""
        found = []
        for data in cs.results(self.h):
            try:
                value = json.loads(data)
            except ValueError:
                continue
            if isinstance(value, dict) and value.get("operation") == op_word:
                found.append(value)
        return found

    def payloads(self):
        out = []
        for data in cs.results(self.h):
            try:
                value = json.loads(data)
            except ValueError:
                continue
            if isinstance(value, dict) and "payload" in value:
                out.append(value["payload"])
        return out

    def state_files(self):
        return sorted(str(p.relative_to(self.state)) for p in self.state.rglob("*"))

    def no_user_state(self):
        expect(not list((self.h.root / "home").rglob(".noko")), "no .noko below the private HOME")


def records(identity, op, config, **more):
    step = {"op": "noko/" + op, "config": config}
    step.update(more)
    return {"id": identity, "kind": "records", "records": step}


def failure(done):
    rows = view(done).get("stepFailures") or [{}]
    return rows[0].get("result")


def refused(done, op, reason):
    expect(cause(done) == "failed" and failure(done) == {"status": "failed", "op": "noko/" + op, "reason": reason},
           "%s is refused with %s %s" % (op, reason, describe(done)))


def succeeded(done, what):
    expect(done.returncode == 0 and cause(done) == "succeeded", what + " " + describe(done))


def seed(text="{}"):
    return literal("s", text)


# ---------------------------------------------------------------- pure

class Checkpoint:
    """The rules of section 5.4, written again."""

    def __init__(self):
        self.cursor, self.complete, self.pending, self.acked, self.revision = None, False, [], [], 0

    def apply(self, change):
        items = change["items"]
        keys = [(i["id"], i["version"]) for i in items]
        if any(not i.strip() or not v.strip() for i, v in keys) or len(set(keys)) != len(keys):
            return "!value"
        pending, acked = list(self.pending), list(self.acked)
        cursor, complete = self.cursor, self.complete
        if change["action"] == "record":
            if isinstance(change["cursor"], str) and not change["cursor"].strip():
                return "!value"
            pending += [k for k in keys if k not in pending and k not in acked]
            cursor, complete = change["cursor"], change["complete"]
        else:
            if any(k not in pending and k not in acked for k in keys):
                return "!missing"
            acked += [k for k in keys if k in pending]
            pending = [k for k in pending if k not in keys]
        if len(pending) > 10000:
            return "!limit"
        self.cursor, self.complete, self.pending, self.acked = cursor, complete, pending, acked[-10000:]
        self.revision += 1
        rows = lambda side: [{"id": i, "version": v} for i, v in side]
        return {"when": {"always": True, "acquire": not complete, "process": bool(pending)},
                "payload": {"format": 1, "revision": self.revision, "cursor": cursor,
                            "acquisitionComplete": complete, "pending": rows(pending),
                            "acknowledged": rows(self.acked), "pendingCount": len(pending),
                            "processingComplete": not pending}}


def pure(consumer, scratch):
    work = Path(tempfile.mkdtemp(prefix="pure.", dir=scratch))
    rng = random.Random(20261226)

    def item():
        return {"id": rng.choice(["0", "1", "2", "3", "é", "q\"q", " "] if rng.random() < 0.05 else
                                 ["0", "1", "2", "3", "é", "q\"q"]), "version": rng.choice("ab")}

    sequences = []
    for _ in range(500):
        changes = []
        for _ in range(rng.randrange(1, 9)):
            items = [item() for _ in range(rng.randrange(0, 4))]
            if rng.random() < 0.55:
                cursor = rng.choice([None, "c", {"p": 1}, [2, "x"], " "])
                changes.append({"action": "record", "items": items, "cursor": cursor,
                                "complete": rng.random() < 0.5})
            else:
                changes.append({"action": "acknowledge", "items": items})
        sequences.append(changes)

    def one(pair):
        index, changes = pair
        path = work / ("seq%d.json" % index)
        path.write_text(json.dumps(changes))
        got = subprocess.run([consumer, str(path)], capture_output=True, text=True, timeout=TIMEOUT)
        model = Checkpoint()
        want = [model.apply(c) for c in changes]
        lines = got.stdout.split("\n")[:-1]
        seen = [line if line.startswith("!") else json.loads(line) for line in lines]
        expect(got.returncode == 0 and seen == want,
               "sequence %d: rc=%d got %r want %r" % (index, got.returncode, seen[:3], want[:3]))

    cs.run_jobs(one, enumerate(sequences))


# ---------------------------------------------------------------- process

def case_kv(binary, scratch):
    """Section 3: a value stored by one run is seen by the next."""
    b = Box(binary, scratch, "kv")
    nodes = [seed('{"n":3}'), records("set", "kv-set", {"key": "last", "valueTemplate": {"count": "{{n}}"}}),
             records("get", "kv-get", {"key": "last"})]
    succeeded(b.run(nodes), "set then get")
    got = b.outputs("get")
    expect(len(got) == 1 and got[0]["found"] is True and got[0]["value"] == {"count": 3} and
           got[0]["scope"] == "t", "the value is read back %r" % got)
    succeeded(b.run([seed(), records("get", "kv-get", {"key": "last"})], run_id=8), "a second run")
    expect([g["value"] for g in b.outputs("get")] == [{"count": 3}] * 2, "the second run sees it %r" % b.outputs("get"))
    nodes = [seed(), records("a", "kv-set", {"key": "a1", "value": 1}), records("b", "kv-set", {"key": "a2", "value": 2}),
             records("c", "kv-set", {"key": "b1", "value": 3}),
             records("l", "kv-list", {"keyPrefix": "a", "limit": 1, "offset": 1})]
    succeeded(b.run(nodes, run_id=9), "three keys and a list")
    listed = b.outputs("list")
    expect(len(listed) == 1 and listed[0]["keys"] == ["a2"] and listed[0]["count"] == 1, "prefix and paging %r" % listed)
    nodes = [seed(), records("d", "kv-delete", {"key": "a1"}), records("e", "kv-delete", {"key": "a1"})]
    succeeded(b.run(nodes, run_id=10), "delete twice")
    expect(sorted(d["deleted"] for d in b.outputs("delete")) == [False, True], "deleted %r" % b.outputs("delete"))
    b.no_user_state()


def case_scope(binary, scratch):
    b = Box(binary, scratch, "scope")
    nodes = [seed(), records("w", "kv-set", {"scope": "other", "key": "k", "value": 1})]
    refused(b.run(nodes), "kv-set", "denied")
    expect(b.state_files() == [], "a refusal opens no store %r" % b.state_files())
    succeeded(b.run(nodes, run_id=8, allow=["kv:other"]), "with the allowance")
    page = [seed('{"s":"team"}'), records("p", "page-state", {"action": "load", "pageId": "p", "scope": "{{s}}"})]
    succeeded(b.run(page, run_id=9, allow=["kv:team"]), "a rendered page scope is granted")
    refused(b.run(page, run_id=10, allow=["kv:else"]), "page-state", "denied")
    other = Box(binary, scratch, "scope_memory")
    memory = [seed('{"m":"notes"}'), records("m", "memory-load", {"memoryId": "{{m}}"})]
    refused(other.run(memory), "memory-load", "denied")
    expect(other.state_files() == [], "a refused memory id makes no file %r" % other.state_files())
    succeeded(other.run(memory, run_id=8, allow=["memory:notes"]), "the rendered memory id is granted")


def case_page(binary, scratch):
    b = Box(binary, scratch, "page")
    update = {"action": "update", "pageId": "p", "expectedRevision": 0, "state": "{{s}}"}
    nodes = [seed('{"s":{"t":"{{x}}"}}'), records("u", "page-state", update),
             records("l", "page-state", {"action": "load", "pageId": "p"})]
    succeeded(b.run(nodes), "update then load")
    seen = b.payloads()
    expect(len(seen) == 2 and all(p["revision"] == 1 and p["state"] == {"t": "{{x}}"} for p in seen),
           "revision 1 and the literal text %r" % seen)
    refused(b.run(nodes[:2], run_id=8), "page-state", "conflict")
    fresh = Box(binary, scratch, "page_fresh")
    succeeded(fresh.run([seed(), records("l", "page-state", {"action": "load", "pageId": "p"})]), "a first load")
    expect([p["revision"] for p in fresh.payloads()] == [0], "a missing page is revision 0 %r" % fresh.payloads())


def case_checkpoint(binary, scratch):
    b = Box(binary, scratch, "checkpoint")
    items = [{"id": "1", "version": "a"}, {"id": "2", "version": "a"}]
    nodes = [seed(), records("r", "collection-checkpoint",
                             {"action": "record", "key": "k", "expectedRevision": 0, "items": items, "cursor": None}),
             records("a", "collection-checkpoint",
                     {"action": "acknowledge", "key": "k", "expectedRevision": 1, "items": items[:1]})]
    succeeded(b.run(nodes), "record two, acknowledge one")
    last = [p for p in b.payloads() if p.get("revision") == 2]
    expect(len(last) == 1 and last[0]["pendingCount"] == 1 and last[0]["processingComplete"] is False and
           last[0]["pending"] == items[1:] and last[0]["acknowledged"] == items[:1], "one pending %r" % last)


def case_cache(binary, scratch):
    b = Box(binary, scratch, "cache")
    now = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.000Z")
    put = {"cacheId": "c", "key": "k", "fetchedAt": now, "payload": {"marker": "cached-41"}}
    nodes = [seed(), records("p", "cache-put", put), records("g", "cache-get", {"cacheId": "c", "key": "k"})]
    succeeded(b.run(nodes), "put then get")
    hits = [r for data in cs.results(b.h) for r in [json.loads(data)] if "results" in r]
    entries = [item.get("entry") for r in hits for item in r["results"]]
    expect(any(e and "cached-41" in json.dumps(e) for e in entries), "the get returns the entry %r" % hits)
    exchange = dict(put, expectedRevision="0" * 64)
    refused(b.run([seed(), records("x", "cache-exchange", exchange)], run_id=8), "cache-exchange", "conflict")
    refused(b.run([seed(), records("m", "cache-maintain", {"cacheIds": ["c"]})], run_id=9), "cache-maintain", "denied")
    succeeded(b.run([seed(), records("m", "cache-maintain", {"cacheIds": ["c"]})], run_id=10, allow=["maintain:c"]),
              "maintenance with its allowance")


def payload_text(value):
    """The one shape used here: an object with text, or a string."""
    return value if isinstance(value, str) else value["text"]


def case_memory(binary, scratch):
    b = Box(binary, scratch, "memory")
    nodes = [seed(), records("a", "memory-save", {"payload": {"text": "first fact"}, "tags": ["t"]}),
             records("u", "memory-update", {"recordId": 1, "payload": {"text": "better fact"}}),
             records("l", "memory-load", {}),
             records("f", "memory-search", {"match": "better"})]
    succeeded(b.run(nodes), "save, update, load, search")
    for word in ("load", "search"):
        got = b.outputs(word)
        if not expect_one(got, word):
            continue
        reference = "\n".join("#%s %s [%s] %s" % (r["recordId"], r["registeredAt"], r["nodeId"],
                                                  payload_text(r["payload"])) for r in got[0]["records"])
        expect(len(got[0]["records"]) == 1 and got[0]["recordsText"] == reference and "better fact" in reference,
               "%s text %r want %r" % (word, got[0]["recordsText"], reference))
    refused(b.run([seed(), records("a", "memory-save", {"payload": {"n": 1.5}})], run_id=8), "memory-save", "value")
    if Path(b.h.binary).name == "noko":
        done = subprocess.run([b.h.binary, "memory", "load", "chat-memory", "--memory-root", str(b.state / "memory"),
                               "--workflow-id", "t"], env=b.h.env(None), cwd=b.h.root, capture_output=True, text=True,
                              timeout=TIMEOUT, stdin=subprocess.DEVNULL)
        expect(done.returncode == 0 and "better fact" in done.stdout, "noko memory reads it " + describe(done))


def expect_one(rows, what):
    expect(len(rows) == 1, "one %s result %r" % (what, rows))
    return len(rows) == 1


def case_fresh(binary, scratch):
    b = Box(binary, scratch, "fresh")
    succeeded(b.run([seed(), records("l", "routine-list", {})]), "list in a new directory")
    expect([r["count"] for r in b.outputs("list")] == [0], "no routine %r" % b.outputs("list"))
    absent = "a" * 32
    configs = {"routine-get": {"routineId": absent},
               "routine-update-status": {"routineId": absent, "status": "active"},
               "routine-complete": {"routineId": absent}, "routine-delete": {"routineId": absent}}
    refused(b.run([seed(), records("x", "routine-get", {"routineId": "r"})], run_id=12),
            "routine-get", "config")
    for run_id, (op, config) in enumerate(sorted(configs.items()), 8):
        refused(b.run([seed(), records("x", op, config)], run_id=run_id), op, "missing")
    expect(not (b.state / "routines" / "routines.db").exists(), "a reader made no database")
    succeeded(b.run([seed(), records("m", "memory-load", {})], run_id=20), "memory load without a store")
    succeeded(b.run([seed(), records("g", "cache-get", {"cacheId": "c", "key": "k"})], run_id=21), "cache miss")


def case_parallel(binary, scratch):
    b = Box(binary, scratch, "parallel")
    items = [json.dumps({"key": "k%d" % i, "value": i}) for i in range(4)]
    nodes = [seed("x"), {"id": "fan", "kind": "pass"}, records("w", "kv-set", {}), {"id": "join", "kind": "pass"}]
    transitions = [{"fromStepId": "s", "target": {"kind": "local", "toStepId": "fan"}},
                   {"fromStepId": "fan", "target": {"kind": "fanout", "targetStepId": "w", "joinStepId": "join",
                                                    "fanoutDecl": {"items": items, "concurrency": 2}}}]
    succeeded(b.run(nodes, transitions=transitions), "four parallel writes")
    reads = [seed()] + [records("g%d" % i, "kv-get", {"key": "k%d" % i}) for i in range(4)]
    succeeded(b.run(reads, run_id=8), "read them")
    got = sorted((g["key"], g["found"], g["value"]) for g in b.outputs("get"))
    expect(got == [("k%d" % i, True, i) for i in range(4)], "all four stored %r" % got)


def case_grants(binary, scratch):
    b = Box(binary, scratch, "grants")
    plan = write_plan(b.h, [seed(), records("w", "kv-set", {"key": "k", "value": 1})])
    plain = write_plan(b.h, [seed(), {"id": "p", "kind": "pass"}], name="plain.json")
    loose = b.h.root / "loose"
    loose.mkdir(mode=0o755)
    os.chmod(loose, 0o755)
    link = b.h.root / "link"
    link.symlink_to(b.state)

    def untouched(done, what, word=""):
        expect(done.returncode != 0 and word in done.stderr + done.stdout, what + " is refused " + describe(done))
        expect(not any(p.name != "owner.lock" for p in b.h.store.iterdir()), what + " leaves the run store")
        expect(b.state_files() == [] and not any(loose.iterdir()), what + " leaves the state directories")

    untouched(b.call("run", plan, state=False), "no --state", "denied")
    untouched(b.call("run", plain), "--state without records", "denied")
    untouched(b.call("run", plan, state=loose), "a 0755 directory")
    untouched(b.call("run", plan, state=link), "a link")
    untouched(b.call("run", plan, state="state"), "a relative path")
    untouched(b.call("run", plan, state=b.h.store), "the run store")


def crashed(b, point, nodes, **more):
    plan = write_plan(b.h, nodes, name="crash.json")
    done = b.call("run", plan, env={"RH_CRASH_POINT": point}, **more)
    expect(done.returncode == 42, "crash point %s reached %s" % (point, describe(done)))


def stored(b, run_id):
    succeeded(b.run([seed(), records("g", "kv-get", {"key": "k"})], run_id=run_id), "read after the crash")
    got = b.outputs("get")
    return got[-1]["found"] if got else None


def case_killed_write(driver, scratch):
    for point, written in (("after_dispatch:2", False), ("after_result_sync", True)):
        b = Box(driver, scratch, "killed_write")
        crashed(b, point, [seed(), records("w", "kv-set", {"key": "k", "value": 1})])
        done = b.call("resume")
        expect(cause(done) == "ambiguous" and view(done).get("highest_attempt") == "2",
               point + " ends ambiguous " + describe(done))
        expect(stored(b, 8) is written, point + " written %r" % written)


def case_killed_declared(driver, scratch):
    b = Box(driver, scratch, "killed_declared")
    crashed(b, "after_result_sync", [seed(), records("w", "kv-set", {"key": "k", "value": 1}, repeatable=True)])
    done = b.call("resume")
    expect(cause(done) == "succeeded" and view(done).get("highest_attempt") == "3",
           "a declared write runs again " + describe(done))


def case_killed_read(driver, scratch):
    b = Box(driver, scratch, "killed_read")
    crashed(b, "after_dispatch:2", [seed(), records("g", "kv-get", {"key": "k"})])
    before = b.h.snapshot()
    done = b.call("resume", state=False)
    expect(done.returncode == 1 and "denied" in done.stderr and b.h.snapshot() == before,
           "resume without --state " + describe(done))
    succeeded(b.call("resume"), "resume with it")


def case_resume_grant(driver, scratch):
    b = Box(driver, scratch, "resume_grant")
    crashed(b, "after_dispatch:2", [seed(), records("g", "kv-get", {"key": "k"})], allow=["kv:x"])
    other = b.h.root / "other"
    other.mkdir(mode=0o700)
    before = b.h.snapshot()
    for what, more in (("another directory", {"state": other, "allow": ["kv:x"]}), ("a missing allowance", {}),
                       ("an added allowance", {"allow": ["kv:x", "kv:y"]})):
        done = b.call("resume", **more)
        expect(done.returncode == 1 and "denied" in done.stderr and b.h.snapshot() == before,
               what + " " + describe(done))
    expect(not any(other.iterdir()), "the other directory is unused")
    succeeded(b.call("resume", allow=["kv:x"]), "the same grant")


MARKER = "canary-state-7d40"


def case_failure(binary, scratch):
    b = Box(binary, scratch, "failure")
    nodes = [seed(), records("w", "kv-set", {"scope": MARKER, "key": MARKER, "value": MARKER})]
    done = b.run(nodes)
    refused(done, "kv-set", "denied")
    for verb, answer in (("run", done), ("status", b.call("status", state=False)), ("resume", b.call("resume"))):
        expect(MARKER not in answer.stdout + answer.stderr, verb + " holds no marker " + describe(answer))


def case_workflow_owner_pid(scratch, output, base_only=False):
    spec = importlib.util.spec_from_file_location("workflow_owner",
                                                  ROOT / "tests/workflow_owner/check.py")
    observer = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(observer)
    observer.run(sys.modules[__name__], scratch, output, base_only)


def process(binary, scratch, output):
    cases = [case_kv, case_scope, case_page, case_checkpoint, case_cache, case_memory, case_fresh, case_parallel,
             case_grants, case_failure]
    if Path(binary).name != "noko":
        cases += [case_killed_write, case_killed_declared, case_killed_read, case_resume_grant]

    def one(case):
        try:
            case(binary, scratch)
        except Exception:
            expect(False, "%s raised %s" % (case.__name__, traceback.format_exc()[-800:]))

    cs.run_jobs(one, cases)
    if Path(binary).name != "noko":
        case_workflow_owner_pid(scratch, output)
    harness = sys.modules[__name__]
    for case in transactions.CASES.values():
        try:
            case(harness, binary, scratch)
        except Exception:
            expect(False, "%s raised %s" % (case.__name__, traceback.format_exc()[-800:]))
    if Path(binary).name != "noko":
        transaction_recovery.run(harness, scratch, output)


# ---------------------------------------------------------------- records

def records_group(driver, scratch):
    base = ds.build_driver(scratch, BASE_COMMIT)
    b = Box(driver, scratch, "old_store")
    crashed(b, "after_dispatch:2", [seed(), records("g", "kv-get", {"key": "k"})])
    before = b.h.snapshot()
    expect(before["h-0000000000000007/binding"].startswith(b"NOKOPLN1"), "a records run writes the plan magic")
    b.h.binary = base
    for verb in ("status", "resume"):
        done = b.call(verb, state=False)
        expect(done.returncode == 1 and "invalid_plan" in done.stderr, "the base binary refuses " + describe(done))
    expect(b.h.snapshot() == before, "the base binary changes nothing")


# ---------------------------------------------------------------- noko

WORKFLOW = ('{"format":"noko-local-v1","id":"example","entryStepId":"s",'
            '"nodes":[{"id":"n","kind":"literal","text":"a"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}')


class Catalog:
    """A private catalog with the imported workflow "example"."""

    def __init__(self, noko, scratch):
        root = Path(tempfile.mkdtemp(prefix="catalog.", dir=scratch))
        dirs = {name: root / name for name in ("config", "catalog", "project", "home")}
        for path in dirs.values():
            path.mkdir(mode=0o700)
        self.noko = noko
        self.env = {"NOKO_CATALOG_CONFIG": str(dirs["config"]), "NOKO_CATALOG_STORE": str(dirs["catalog"]),
                    "NOKO_CATALOG_PROJECT": str(dirs["project"])}
        self.base = {"PATH": "/usr/bin:/bin", "HOME": str(dirs["home"]), "TMPDIR": str(root), **self.env}
        self.project = dirs["project"]
        source = self.project / "first.json"
        source.write_text(WORKFLOW)
        os.chmod(source, 0o600)
        self.call("workflow", "catalog", "init")
        imported = self.call("workflow", "catalog", "import", "example", "first.json", "--request", "%032x" % 1,
                             "--reason", "synthetic")
        self.token = json.loads(imported)["snapshots"][0]

    def call(self, *args):
        done = subprocess.run([self.noko, *args], env=self.base, cwd=self.project, capture_output=True, text=True,
                              timeout=TIMEOUT, stdin=subprocess.DEVNULL)
        if done.returncode != 0:
            raise RuntimeError("%r failed: %s" % (args, done.stderr[-500:]))
        return done.stdout

    def create_config(self):
        return {"name": "state", "workflowName": "example", "task": "synthetic task", "catalogToken": self.token,
                "every": "30m"}

    def routine(self, state, *args):
        """noko routine on the store of a state directory."""
        root = state / "routines"
        root.mkdir(mode=0o700, exist_ok=True)
        return json.loads(self.call("routine", *args, "--routine-store", str(root)))


def case_routine(noko, scratch):
    spec = importlib.util.spec_from_file_location("routine_bound", ROOT / "tests" / "routine" / "bound.py")
    issuer = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(issuer)
    approve_routine = issuer.approve

    catalog = Catalog(noko, scratch)
    b = Box(noko, scratch, "routine")
    refused(b.run([seed(), records("c", "routine-create", catalog.create_config())]), "routine-create", "unapproved")
    nodes = [seed(), records("c", "routine-create", catalog.create_config()), records("g", "routine-get", {}),
             records("d", "routine-update-status", {"status": "disabled"}),
             records("a", "routine-update-status", {"status": "active"}),
             records("o", "routine-complete", {}), records("x", "routine-delete", {})]
    succeeded(b.run(nodes, run_id=8, env=catalog.env), "the life of a routine")
    words = ["create", "get", "update-status", "complete", "delete"]
    got = {w: b.outputs(w) for w in words}
    expect([len(got[w]) for w in words] == [1, 1, 2, 1, 1], "each step stored a result %r" % got)
    if all(got[w] for w in words):
        expect(got["create"][0]["created"] is True and got["create"][0]["routine"]["status"] == "active", "created")
        expect(sorted(r["status"] for r in got["update-status"]) == ["active", "disabled"], "disable and activate")
        expect(got["complete"][0]["completed"] is True and got["delete"][0]["deleted"] is True, "complete and delete")
    other = Box(noko, scratch, "unmet")
    made = catalog.routine(other.state, "create", "--name", "n", "--task", "t", "--workflow", "example",
                           "--catalog-token", catalog.token, "--request-id", "%032x" % 2, "--every", "30m")
    nodes = [seed(), records("o", "routine-complete", {"routineId": made["id"], "conditionMet": False})]
    succeeded(other.run(nodes), "an unmet condition")
    expect([r["completed"] for r in other.outputs("complete")] == [False], "not completed")
    expect(catalog.routine(other.state, "inspect", made["id"])["revision"] == "1", "the revision stays")

    guarded = Box(noko, scratch, "bound-routine")
    config = catalog.create_config()
    refused(guarded.run([seed(), records("c", "routine-create", dict(config, deactivateWorkflowOnCompletion=True))],
                        run_id=30, env=catalog.env), "routine-create", "unsupported")
    refused(guarded.run([seed('{"deactivateWorkflowOnCompletion":true}'),
                         records("c", "routine-create", dict(config, deactivateWorkflowOnCompletion=False))],
                        run_id=31, env=catalog.env), "routine-create", "unsupported")
    opted = catalog.routine(guarded.state, "create", "--name", "opted", "--task", "t", "--workflow", "example",
                            "--catalog-token", catalog.token, "--request-id", "%032x" % 3, "--every", "30m",
                            "--deactivate-workflow-on-completion")
    rid = opted["id"]
    catalog_config = Path(catalog.env["NOKO_CATALOG_CONFIG"])
    approve_routine(catalog.project, catalog_config, Path(catalog.env["NOKO_CATALOG_STORE"]),
                    guarded.state / "routines", rid, 1, "%032x" % 4, catalog.token)
    leaf = catalog_config / "routine-deactivation.grant"
    approval = leaf.stat().st_ino
    succeeded(guarded.run([seed(), records("o", "routine-complete", {"routineId": rid, "conditionMet": False})],
                          run_id=32, env=catalog.env), "unmet condition with an owner approval")
    refused(guarded.run([seed(), records("o", "routine-complete", {"routineId": rid})],
                        run_id=33, env=catalog.env), "routine-complete", "unapproved")
    succeeded(guarded.run([seed(), records("g", "routine-get", {"routineId": rid})],
                          run_id=34, env=catalog.env), "read the opted row")
    got = guarded.outputs("get")
    expect(len(got) == 1 and got[0]["routine"]["deactivateWorkflowOnCompletion"] is True, "stored opt-in is visible")
    expect(catalog.routine(guarded.state, "inspect", rid) == opted and leaf.stat().st_ino == approval,
           "state steps left the row and approval intact")


def case_killed_receipt(noko, driver, scratch):
    catalog = Catalog(noko, scratch)
    b = Box(driver, scratch, "killed_receipt")
    made = catalog.routine(b.state, "create", "--name", "n", "--task", "t", "--workflow", "example",
                           "--catalog-token", catalog.token, "--request-id", "%032x" % 3, "--every", "30m")
    crashed(b, "after_result_sync", [seed(), records("o", "routine-complete", {"routineId": made["id"]})])
    succeeded(b.call("resume"), "the repeat finds its receipt")
    after = catalog.routine(b.state, "inspect", made["id"])
    expect(after["revision"] == "2" and after["status"] == "completed", "completed once %r" % after)


def case_surfaces(noko, scratch):
    b = Box(noko, scratch, "surfaces")
    plan = write_plan(b.h, [seed(), records("w", "kv-set", {"key": "k", "value": 1})])

    def plain(*args):
        return subprocess.run([b.h.binary, *args], env=b.h.env(None), cwd=b.h.root, capture_output=True, text=True,
                              timeout=TIMEOUT, stdin=subprocess.DEVNULL)

    done = plain("workflow", "validate", "--check-agent", "--file", plan)
    expect(done.returncode == 0 and view(done).get("stepKinds") ==
           [{"node": "w", "kind": "records", "op": "noko/kv-set"}], "validate lists the step " + describe(done))
    for args, word in ((["workflow", "run", plan], ""), (["workflow", "run", "--file", plan], "Admission Denied Kind")):
        done = plain(*args)
        expect(done.returncode != 0 and word in done.stderr, "a run without a store refuses " + describe(done))
    done = plain("node", "run", "noko/kv-get", "--config", '{"key":"k"}', "--output", "json")
    expect(done.returncode != 0 and not done.stdout, "node run refuses " + describe(done))
    b.no_user_state()


def noko_cases(noko, driver, scratch):
    case_surfaces(noko, scratch)
    case_routine(noko, scratch)
    case_killed_receipt(noko, driver, scratch)


def one_case(name, binary, scratch, output):
    if name == "transaction_late_lock_retry":
        observer, staged, events = transaction_recovery.stage_driver(ROOT, output)
        transaction_recovery.late_lock_retry(sys.modules[__name__], staged, scratch, observer, events)
        return
    if name in ("transaction_recovery", "transaction_atomic_receipt"):
        if name == "transaction_atomic_receipt":
            transaction_recovery.run(sys.modules[__name__], scratch, output, (transactions.QUEUE,), ("after",))
        else:
            transaction_recovery.run(sys.modules[__name__], scratch, output)
        return
    if name in transactions.CASES:
        transactions.CASES[name](sys.modules[__name__], binary, scratch)
        return
    if name in ("workflow_owner_pid", "workflow_owner_pid_base"):
        case_workflow_owner_pid(scratch, output, name == "workflow_owner_pid_base")
        return
    if name == "killed_receipt":
        case_killed_receipt(os.environ["STATE_NOKO"], binary, scratch)
        return
    table = {"scope": case_scope, "page": case_page, "fresh": case_fresh, "grants": case_grants,
             "killed_write": case_killed_write, "resume_grant": case_resume_grant}
    table[name](binary, scratch)


def main():
    args = sys.argv[1:]
    shapes = {"case": 4, "noko": 4, "pure": 3, "records": 3, "process": 3}
    if not args or shapes.get(args[0]) != len(args):
        sys.exit(__doc__)
    mode = args[0]
    # The run directories are private; SCRATCH keeps only what needs no custody.
    Path(args[-1]).mkdir(parents=True, exist_ok=True)
    base = private_base()
    if mode == "case":
        one_case(args[1], str(Path(args[2]).resolve()), base, Path(args[-1]).resolve())
    elif mode == "noko":
        noko_cases(str(Path(args[1]).resolve()), str(Path(args[2]).resolve()), base)
    elif mode == "process":
        output = Path(os.environ.get("RAVEN_RUN_DIR", ROOT / ".raven")).resolve()
        process(str(Path(args[1]).resolve()), base, output)
    else:
        groups = {"pure": pure, "records": records_group}
        groups[mode](str(Path(args[1]).resolve()), base)
    # A case summary names its case: the mutation controls judge by it.
    what = "case " + args[1] if mode == "case" else mode
    print("state_steps %s: %d checks, %d failures" % (what, cs.checks, len(cs.failures)))
    sys.exit(1 if cs.failures else 0)


if __name__ == "__main__":
    main()
