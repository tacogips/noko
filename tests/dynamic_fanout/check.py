#!/usr/bin/env python3
"""Black box checks of fan-out over items of a step result
(docs/migration/noko-dynamic-fanout.md section 16.2).

    check.py records DRIVER SCRATCH     new stores, and what older binaries do
    check.py process BINARY SCRATCH     real runs: BINARY is the runhost driver
                                        or noko; crash cuts need the driver
    check.py noko NOKO SCRATCH          validate, refusing surfaces and reads
    check.py case NAME BINARY SCRATCH   one group, for mutations.py

Every expected value is typed here or computed here from the plan's items.
Everything runs below SCRATCH with its own HOME. No provider, network or user
file is touched."""
import hashlib
import importlib.util
import io
import json
from pathlib import Path
import subprocess
import sys
import tarfile
import tempfile
import time
import traceback

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]

# The harness of the command checks: private HOME, store and binary.
_spec = importlib.util.spec_from_file_location("command_checks", ROOT / "tests" / "command_steps" / "check.py")
cs = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(cs)
expect, view, cause, describe = cs.expect, cs.view, cs.cause, cs.describe
TIMEOUT = cs.TIMEOUT

# The commit this slice starts from, and the one before command steps.
BASE_COMMIT = "9b6f091c003b09ae7ef76bc98b7a0dd85127aa21"
OLD_COMMIT = cs.BASE_COMMIT
MARKER = "canary-9d3e-items"


# ---------------------------------------------------------------- expected

def canonical(value):
    """serde_json's compact form of a map with sorted keys."""
    return json.dumps(value, sort_keys=True, separators=(",", ":"), ensure_ascii=False)


def joined(texts):
    """The join input of a wave: the results as JSON strings, controls as \\u00XX."""
    def escape(text):
        out = []
        for char in text:
            if char in '"\\':
                out.append("\\" + char)
            elif ord(char) < 0x20:
                out.append("\\u00%02x" % ord(char))
            else:
                out.append(char)
        return '"' + "".join(out) + '"'
    return ("[" + ",".join(escape(t) for t in texts) + "]").encode()


def ref(data):
    return {"size": str(len(data)), "hash": hashlib.sha256(data).hexdigest()}


def sink(done):
    return (view(done).get("terminal") or {}).get("sink")


def receipts(done):
    return view(done).get("receipts") or []


# ---------------------------------------------------------------- plans

def literal(identity, text):
    return {"id": identity, "kind": "literal", "text": text}


def passing(identity):
    return {"id": identity, "kind": "pass"}


def data(identity, op, config, **more):
    return {"id": identity, "kind": "data", "data": {"op": op, "config": config, **more}}


def command(identity, argv, **more):
    return {"id": identity, "kind": "command", "command": {"argv": argv, "output": "stdout", **more}}


def local(source, target):
    return {"fromStepId": source, "target": {"kind": "local", "toStepId": target}}


def fanout(source, worker, join, **decl):
    return {"fromStepId": source,
            "target": {"kind": "fanout", "targetStepId": worker, "joinStepId": join, "fanoutDecl": decl}}


def write_plan(h, nodes, transitions, name="plan.json", **root):
    path = h.root / name
    path.write_text(json.dumps({"format": "noko-plan-2", "id": "t", "entryStepId": nodes[0]["id"], "nodes": nodes,
                                "steps": [{"id": n["id"], "nodeId": n["id"]} for n in nodes],
                                "transitions": transitions, **root}))
    return str(path)


def wave_plan(h, text, pointer="", worker=None, join=None, name="plan.json", root=None, **decl):
    """A literal source, one worker step and one join step."""
    nodes = [literal("s", text), worker or passing("w"), join or passing("j")]
    return write_plan(h, nodes, [fanout("s", "w", "j", itemsFrom=pointer, **decl)], name, **(root or {}))


def nothing_stored(h):
    return not any(p.name != "owner.lock" for p in h.store.iterdir())


# ---------------------------------------------------------------- process

def case_values(binary, scratch):
    h = cs.Home(binary, scratch, "values")
    done = h.call("run", wave_plan(h, '{"items":["a","b"]}', "/items"))
    expect(done.returncode == 0 and cause(done) == "succeeded", "two items " + describe(done))
    expect(sink(done) == ref(b'["a","b"]'), "the join is in item order " + describe(done))
    expect(view(done).get("revision") == "13" and len(receipts(done)) == 4, "1 + 3 * 4 revisions " + describe(done))
    status = h.call("status")
    expect(status.stdout == done.stdout, "status repeats the run " + describe(status))


VECTOR = r'{"x/y":[0, ["a\n\u00e9", {"k" : [1, "p q\u0041"]}, 1.0e5, "\ud83d\ude00", true]]}'
VECTOR_ITEMS = ["a\n\u00e9", r'{"k":[1,"p q\u0041"]}', "1.0e5", "\U0001F600", "true"]


def case_forms(binary, scratch):
    h = cs.Home(binary, scratch, "forms")
    done = h.call("run", wave_plan(h, VECTOR, "/x~1y/1"))
    expect(cause(done) == "succeeded" and sink(done) == ref(joined(VECTOR_ITEMS)),
           "strings as text, other values compact " + describe(done))
    expect([r.get("output") for r in receipts(done)[1:6]] == [ref(t.encode()) for t in VECTOR_ITEMS],
           "each worker sees its item " + describe(done))


def case_empty(binary, scratch):
    h = cs.Home(binary, scratch, "empty")
    done = h.call("run", wave_plan(h, "[]"))
    expect(cause(done) == "succeeded" and len(receipts(done)) == 2 and sink(done) == ref(b"[]"),
           "no item runs the join at once " + describe(done))


def case_full(binary, scratch):
    h = cs.Home(binary, scratch, "full")
    done = h.call("run", wave_plan(h, json.dumps(list(range(254)))))
    expect(cause(done) == "succeeded" and len(receipts(done)) == 256 and view(done).get("revision") == "769",
           "254 items fill the run " + describe(done))
    expect(sink(done) == ref(joined([str(i) for i in range(254)])), "254 results in order " + describe(done))
    over = cs.Home(binary, scratch, "over")
    done = over.call("run", wave_plan(over, json.dumps(list(range(255)))))
    result = (view(done).get("stepFailures") or [{}])[0].get("result")
    expect(cause(done) == "failed" and len(receipts(done)) == 1 and
           result == {"status": "failed", "op": "fanout", "reason": "items_count"}, "255 items " + describe(done))


def case_budget(binary, scratch):
    for limit, want, count in ((5, "succeeded", 5), (4, "step_limit", 1)):
        h = cs.Home(binary, scratch, "budget%d" % limit)
        done = h.call("run", wave_plan(h, '["a","b","c"]', root={"maxIssues": limit}))
        expect(cause(done) == want and len(receipts(done)) == count,
               "3 items with %d issues %s" % (limit, describe(done)))


def case_order(binary, scratch):
    h = cs.Home(binary, scratch, "order")
    slow = command("w", ["/bin/sh", "-c", 'x=$(cat); if [ "$x" = a ]; then sleep 1; fi; printf %s "$x"'])
    plan = wave_plan(h, '["a","b","c"]', worker=slow, concurrency=2, writeOwnership={"mode": "shared-workspace"})
    done = h.call("run", *h.grant(), plan)
    expect(cause(done) == "succeeded" and sink(done) == ref(b'["a","b","c"]'),
           "a slow first item keeps its place " + describe(done))


def case_gather(binary, scratch):
    h = cs.Home(binary, scratch, "gather")
    rows = [{"id": i} for i in "abcde"]
    nodes = [literal("s", "{}"),
             data("batch", "noko/array-batch", {"items": rows, "size": 2, "bindItems": True, "uniqueBy": "id"}),
             passing("each"), data("join", "noko/array-gather", {"groupId": "batch"})]
    plan = write_plan(h, nodes, [local("s", "batch"), fanout("batch", "each", "join", itemsFrom="/items", concurrency=2)])
    done = h.call("run", plan)
    want = canonical({"context": None, "itemCount": 5, "items": rows, "selectedCount": 5}).encode()
    expect(cause(done) == "succeeded" and sink(done) == ref(want) and want in cs.results(h),
           "gather returns every item in order " + describe(done))


def case_source_kinds(binary, scratch):
    text = '{"items":["a","b"]}'
    h = cs.Home(binary, scratch, "from_data")
    nodes = [literal("s", "{}"), data("src", "noko/json-compose", {"payload": {"items": ["a", "b"]}}),
             passing("w"), passing("j")]
    done = h.call("run", write_plan(h, nodes, [local("s", "src"), fanout("src", "w", "j", itemsFrom="/items")]))
    expect(cause(done) == "succeeded" and sink(done) == ref(b'["a","b"]'), "a data source " + describe(done))

    h = cs.Home(binary, scratch, "from_command")
    nodes = [literal("s", text), command("src", ["/bin/cat"]), passing("w"), passing("j")]
    plan = write_plan(h, nodes, [local("s", "src"), fanout("src", "w", "j", itemsFrom="/items")])
    done = h.call("run", *h.grant(), plan)
    expect(cause(done) == "succeeded" and sink(done) == ref(b'["a","b"]'), "a command source " + describe(done))

    h = cs.Home(binary, scratch, "from_join")
    nodes = [literal("s", "x"), passing("w1"), passing("j1"), passing("list"), passing("w"), passing("j")]
    plan = write_plan(h, nodes, [fanout("s", "w1", "j1", items=["a", "b"], concurrency=1), local("j1", "list"),
                                 fanout("list", "w", "j", itemsFrom="")])
    done = h.call("run", plan)
    expect(cause(done) == "succeeded" and sink(done) == ref(b'["a","b"]'), "a pass after a join " + describe(done))


def refused_items(binary, scratch, reason, build, grant, count):
    h = cs.Home(binary, scratch, reason)
    plan = build(h)
    flags = h.grant() if grant else []
    done = h.call("run", *flags, plan)
    want = {"status": "failed", "op": "fanout", "reason": reason}
    expect(done.returncode == 1 and cause(done) == "failed" and len(receipts(done)) == count,
           reason + " fails the run " + describe(done))
    for verb, answer in (("run", done), ("status", h.call("status")), ("resume", h.call("resume", *flags))):
        rows = view(answer).get("stepFailures") or []
        expect(len(rows) == 1 and rows[0].get("result") == want,
               "%s %s holds the fixed object %s" % (reason, verb, describe(answer)))
        expect(MARKER not in answer.stdout + answer.stderr, "%s %s quotes nothing" % (reason, verb))
        expect("commandFailures" not in view(answer), "%s %s lists no command failure" % (reason, verb))


def from_command(text, pointer):
    """A command that echoes the literal is the source."""
    def build(h):
        nodes = [literal("s", text), command("src", ["/bin/cat"]), passing("w"), passing("j")]
        return write_plan(h, nodes, [local("s", "src"), fanout("src", "w", "j", itemsFrom=pointer)])
    return build


def case_refusals(binary, scratch):
    for reason, text, pointer in (("items_json", MARKER + " is no JSON", ""),
                                  ("items_missing", '{"x":"%s"}' % MARKER, "/files"),
                                  ("items_type", '{"files":"%s"}' % MARKER, "/files"),
                                  ("item_text", '["%s",""]' % MARKER, "")):
        # literal, then the failed command source
        refused_items(binary, scratch, reason, from_command(text, pointer), True, 2)
    # A literal holds at most 4096 bytes: one marker and 254 numbers.
    refused_items(binary, scratch, "items_count", lambda h: wave_plan(h, json.dumps([MARKER, *range(254)])), False, 1)

    def source_size(h):
        # Three results of 4096 control bytes join to more than 65,536 bytes.
        big = [MARKER + "\x01" * (4096 - len(MARKER)), "\x01" * 4096, "\x01" * 4096]
        nodes = [literal("s", "x"), passing("w1"), passing("j1"), passing("list"), passing("w"), passing("j")]
        return write_plan(h, nodes, [fanout("s", "w1", "j1", items=big, concurrency=1), local("j1", "list"),
                                     fanout("list", "w", "j", itemsFrom="")])
    # literal, three workers, join, the failed source
    refused_items(binary, scratch, "source_size", source_size, False, 6)

    def join_size(h):
        script = "printf %%s '%s'; head -c %d /dev/zero | tr '\\0' '\\001'" % (MARKER, 4096 - len(MARKER))
        worker = command("w", ["/bin/sh", "-c", script])
        return wave_plan(h, json.dumps(list("abcdefghi")), worker=worker)
    # literal and nine workers: the ninth result no longer fits
    refused_items(binary, scratch, "join_size", join_size, True, 10)


def case_agent_grant(binary, scratch):
    h = cs.Home(binary, scratch, "agent")
    done = h.call("run", wave_plan(h, '["a"]', worker={"id": "w", "kind": "agent"}))
    expect(done.returncode != 0 and "denied" in done.stderr, "an agent worker needs a grant " + describe(done))
    expect(nothing_stored(h), "the refusal stores nothing")


def crash_plan(h):
    """literal (serial 1), data source (2), items (3 to 5) and a data join (6)."""
    nodes = [literal("s", "{}"), data("src", "noko/json-compose", {"payload": {"items": ["a", "b", "c"]}}),
             data("w", "noko/json-compose", {"payload": {"v": "{{input}}"}}, inputAs="text"),
             data("j", "noko/json-compose", {"payload": {"got": "{{input}}"}})]
    return write_plan(h, nodes, [local("s", "src"), fanout("src", "w", "j", itemsFrom="/items")])


CRASH_WANT = canonical({"got": [canonical({"v": v}) for v in "abc"]}).encode()
# What result sync k of crash_plan stages: the source, three workers, the join.
CRASH_STAGED = [canonical({"items": ["a", "b", "c"]}).encode(), *[canonical({"v": v}).encode() for v in "abc"],
                CRASH_WANT]


def case_crash(driver, scratch, point):
    h = cs.Home(driver, scratch, "crash_" + point.replace(":", "_"))
    name, _, occurrence = point.partition(":")
    staged = CRASH_STAGED[int(occurrence) - 1] if name == "after_result_sync" else None
    cs.crashed(h, point, crash_plan(h), grant=[], result=staged)
    done = h.call("resume")
    expect(cause(done) == "succeeded" and sink(done) == ref(CRASH_WANT) and len(receipts(done)) == 6,
           point + " resumes to the uncut join " + describe(done))


def crash_points():
    # Sites: source, first, middle and last worker, join. Only data steps stage a
    # result, so the literal before them is not counted by after_result_sync.
    points = []
    for serial in range(2, 7):
        points += ["after_reserve:%d" % serial, "after_dispatch:%d" % serial,
                   "after_result_sync:%d" % (serial - 1), "after_receipt_commit:%d" % serial]
    return points


def case_crash_command(driver, scratch):
    h = cs.Home(driver, scratch, "crash_command")
    # The stdout form: the sync cut stages exactly the text, not a JSON report.
    plan = wave_plan(h, '["a","b"]', worker={"id": "w", "kind": "command",
                                             "command": h.recorder("say", "x", output="stdout")})
    cs.crashed(h, "after_result_sync:1", plan, result=b"x")
    done = h.call("resume")
    expect(done.returncode == 1 and cause(done) == "ambiguous" and len(h.starts()) == 1,
           "a command worker that may have run is not repeated " + describe(done))


def case_cancel(binary, scratch):
    h = cs.Home(binary, scratch, "cancel")
    nap = {"id": "w", "kind": "sleep", "sleep": {"durationMs": 60000}}
    plan = wave_plan(h, '["a","b","c"]', worker=nap, concurrency=2)
    child = subprocess.Popen(h.argv("run", [plan]), env=h.env(None), cwd=h.root,
                             stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    try:
        # Items 0 and 1 of the wave of the source serial 1, at step 1.
        if not cs.observe_dispatched(h, child, {(7, 2, 1, 1, 0), (7, 3, 1, 1, 1)}):
            expect(False, "two sleeps are dispatched")
            return
        start = time.monotonic()
        expect(h.call("cancel").returncode in (0, 1), "cancel is accepted")
        out, err = child.communicate(timeout=TIMEOUT)
    finally:
        expect(cs.reap(child), "the cancelled driver is reaped")
    done = subprocess.CompletedProcess([], child.returncode, out, err)
    expect(cause(done) == "cancelled" and time.monotonic() - start < 30, "cancel ends the wave " + describe(done))
    states = [r.get("disposition") for r in receipts(done)]
    expect(states.count("success") == 1 and len(states) == 3, "only the source succeeded %r" % states)
    before = h.snapshot()
    later = h.call("status")
    expect(receipts(later) == receipts(done) and h.snapshot() == before, "no further receipt " + describe(later))


def process(binary, scratch):
    driver = Path(binary).name != "noko"
    cases = [(case_values,), (case_forms,), (case_empty,), (case_full,), (case_budget,), (case_order,),
             (case_gather,), (case_source_kinds,), (case_refusals,), (case_agent_grant,), (case_cancel,)]
    if driver:
        cases += [(case_crash, p) for p in crash_points()]
        cases.append((case_crash_command,))

    def one(case):
        try:
            case[0](binary, scratch, *case[1:])
        except Exception:
            cs.expect(False, "%s%r raised %s" % (case[0].__name__, case[1:], traceback.format_exc()[-800:]))

    cs.collected_jobs(one, cases)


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


def new_store(driver, scratch, older):
    """A store of this binary is refused by every older one before any write."""
    h = cs.Home(driver, scratch, "new")
    cs.crashed(h, "after_dispatch:10", wave_plan(h, json.dumps(list("abcdefghi"))), grant=[])
    stored = h.snapshot()
    binding, journal = stored[cs.HOST_BINDING], stored[cs.RUN_JOURNAL]
    expect(binding[:16] == b"NOKOHST2NOKORUN2", "the binding pair %r" % binding[:16])
    expect(journal[:10] == b"NOKORUN1\x05\x00", "journal version five %r" % journal[:10])
    for binary, label in older:
        h.binary = binary
        for verb in ("status", "resume"):
            done = h.call(verb)
            expect(done.returncode == 1 and "policy_validate" in done.stderr,
                   "%s refuses %s %s" % (label, verb, describe(done)))
        expect(h.snapshot() == stored, label + " leaves the store unchanged")


def old_stores(driver, scratch, base):
    """Stores of the base binary keep their reports, bytes and versions."""
    def static(h):
        return write_plan(h, [literal("s", "x"), passing("w"), passing("j")],
                          [fanout("s", "w", "j", items=["a", "b"], concurrency=2)])

    def gather(h):
        nodes = [literal("s", "{}"),
                 data("batch", "noko/array-batch", {"items": [{"id": "a"}, {"id": "b"}], "size": 2, "bindItems": True, "uniqueBy": "id"}),
                 passing("w"), data("j", "noko/array-gather", {"groupId": "batch"})]
        return write_plan(h, nodes, [local("s", "batch"),
                                     fanout("batch", "w", "j", items=['[{"id":"a"},{"id":"b"}]'], concurrency=1)])

    def crashed(h):
        return write_plan(h, [literal("s", "{}"), data("c", "noko/json-compose", {"payload": {}})], [local("s", "c")])

    for name, build, version, point in (("static", static, 1, None), ("gather", gather, 4, None),
                                        ("crashed", crashed, 4, "after_dispatch:2")):
        h = cs.Home(base, scratch, "old_" + name)
        plan = build(h)
        if point:
            cs.crashed(h, point, plan, grant=[])
        else:
            done = h.call("run", plan)
            expect(cause(done) == "succeeded", name + " base run " + describe(done))
        before, was = h.snapshot(), h.call("status")
        expect(before[cs.RUN_JOURNAL][8:10] == bytes((version, 0)), name + " base version")
        h.binary = str(Path(driver).resolve())
        now = h.call("status")
        expect(now.stdout == was.stdout and now.returncode == was.returncode, name + " same report " + describe(now))
        expect(h.snapshot() == before, name + " status changes no byte")
        if point:
            done = h.call("resume")
            expect(cause(done) == "succeeded", name + " resumes " + describe(done))
            expect(h.snapshot()[cs.RUN_JOURNAL][8:10] == bytes((version, 0)), name + " keeps its version")


def records(driver, scratch):
    base, old = build_driver(scratch, BASE_COMMIT), build_driver(scratch, OLD_COMMIT)
    new_store(driver, scratch, ((base, "the base binary"), (old, "the old binary")))
    old_stores(driver, scratch, base)


# ---------------------------------------------------------------- noko

def case_surfaces(noko, scratch):
    h = cs.Home(noko, scratch, "surfaces")
    plan = wave_plan(h, '["a"]')

    def call(*args):
        return subprocess.run([h.binary, *args], env=h.env(None), cwd=h.root, capture_output=True, text=True,
                              timeout=TIMEOUT, stdin=subprocess.DEVNULL)

    done = call("workflow", "validate", "--check-agent", "--file", plan)
    expect(done.returncode == 0 and nothing_stored(h), "validate accepts " + describe(done))
    for args in (["workflow", "run", plan], ["workflow", "run", "--file", plan],
                 ["workflow", "run", "--store", str(h.store), "--run-id", "9", "--durable-window", plan]):
        done = call(*args)
        expect(done.returncode != 0 and nothing_stored(h), "refused %r %s" % (args[:-1], describe(done)))

    for part in ("config", "project"):
        (h.root / part).mkdir(mode=0o700)
    plain = ('{"format":"noko-local-v1","id":"q","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"q"}],'
             '"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}')
    for name, text in (("q.json", plain), ("t.json", Path(plan).read_text())):
        (h.root / "project" / name).write_text(text)
        (h.root / "project" / name).chmod(0o600)
    with cs.fixture_fds(h.root) as fds:
        def catalog(*args):
            env = h.env(None)
            cs.fd_env(env, fds)
            return subprocess.run([h.binary, "workflow", "catalog", *args], env=env, cwd=h.root, capture_output=True,
                                  text=True, pass_fds=fds, timeout=TIMEOUT, stdin=subprocess.DEVNULL)

        expect(catalog("init").returncode == 0, "the catalog is created")
        control = catalog("import", "q", "q.json", "--request", "1" * 32, "--reason", "control")
        expect(control.returncode == 0, "a plain plan is imported " + describe(control))
        before = catalog("list").stdout
        done = catalog("import", "t", "t.json", "--request", "2" * 32, "--reason", "dynamic")
        expect(done.returncode != 0 and catalog("list").stdout == before, "the catalog refuses it " + describe(done))


def case_reads(noko, scratch):
    h = cs.Home(noko, scratch, "reads")
    done = h.call("run", wave_plan(h, json.dumps(list("abcdefghi"))))
    expect(cause(done) == "succeeded" and len(receipts(done)) == 11, "nine items " + describe(done))
    before = h.snapshot()
    for args, word in ((["status", "7"], ""), (["list"], ""), (["diff", "7", "7"], '"equal":true')):
        argv = [h.binary, "session", *args, "--store", str(h.store)]
        if args[0] == "diff":
            argv += ["--output", "json"]
        read = subprocess.run(argv, env=h.env(None), cwd=h.root, capture_output=True, text=True, timeout=TIMEOUT,
                              stdin=subprocess.DEVNULL)
        expect(read.returncode == 0 and word in read.stdout, "session %s %s" % (args[0], describe(read)))
    expect(h.snapshot() == before, "the reads change nothing")


def noko_cases(noko, scratch):
    case_surfaces(noko, scratch)
    case_reads(noko, scratch)


def main():
    if len(sys.argv) == 5 and sys.argv[1] == "case":
        mode = "case " + sys.argv[2]
        binary, scratch = str(Path(sys.argv[3]).resolve()), Path(sys.argv[4]).resolve()
        scratch.mkdir(parents=True, exist_ok=True)
        {"refusals": case_refusals, "gather": case_gather}[sys.argv[2]](binary, scratch)
    elif len(sys.argv) == 4 and sys.argv[1] in ("records", "process", "noko"):
        mode, binary, scratch = sys.argv[1], str(Path(sys.argv[2]).resolve()), Path(sys.argv[3]).resolve()
        scratch.mkdir(parents=True, exist_ok=True)
        {"records": records, "process": process, "noko": noko_cases}[mode](binary, scratch)
    else:
        sys.exit(__doc__)
    print("dynamic_fanout %s: %d checks, %d failures" % (mode, cs.checks, len(cs.failures)))
    sys.exit(1 if cs.failures else 0)


if __name__ == "__main__":
    main()
