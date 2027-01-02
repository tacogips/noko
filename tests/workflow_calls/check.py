#!/usr/bin/env python3
"""Black box checks of workflow call steps
(docs/migration/noko-workflow-calls.md sections 15.2 to 15.4).

    check.py records DRIVER SCRATCH     stores without calls and the base binary
    check.py process BINARY SCRATCH     real runs: BINARY is the runhost driver
                                        or noko; crash cuts need the driver
    check.py noko NOKO SCRATCH          validate, refusing surfaces and reads
    check.py case NAME BINARY SCRATCH   one group, for mutations.py

Expected values are typed here or computed here from the plan; child names come
from a second implementation of the naming rule. Everything runs below SCRATCH
with its own HOME. No provider, network or user file is touched."""
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import shutil
import select
import signal
import struct
import subprocess
import sys
import time
import traceback

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]


def _load(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


# The harness of the command checks (private HOME, store and binary) and the
# older-binary builder of the fan-out checks, which uses the same harness.
df = _load("fanout_checks", ROOT / "tests" / "dynamic_fanout" / "check.py")
cs = df.cs
expect, view, cause, describe = cs.expect, cs.view, cs.cause, cs.describe
TIMEOUT = cs.TIMEOUT

BASE_COMMIT = "5bb4574ca338ac2d722b1bfe825b0a6a620e38cd"
RUN_DIR = "h-0000000000000007"
MARKER = "canary-5e1c-call"


# ---------------------------------------------------------------- expected

def call_name(parent, serial, attempt):
    """docs section 7.1: the name and run id of one try."""
    digest = hashlib.sha256(b"noko-call-1" + parent + struct.pack("<I", serial) + bytes([attempt])).digest()
    return digest[:16], struct.unpack("<Q", digest[16:24])[0] or 1


ROOT_RUN = bytes(16)


def entry(name):
    return "c-" + name.hex()


def failed(reason, child=None):
    result = {"status": "failed", "op": "workflow", "reason": reason}
    if child is not None:
        result["call"] = entry(child)
    return result


def ref(data):
    return df.ref(data)


def sink(done):
    return df.sink(done)


def calls(done):
    return view(done).get("calls") or {}


def rows(done):
    return calls(done).get("shown") or []


def failure(done):
    return (view(done).get("stepFailures") or [{}])[0].get("result")


def output(done):
    return done.stdout + done.stderr


# ---------------------------------------------------------------- plans

def literal(identity, text):
    return {"id": identity, "kind": "literal", "text": text}


def from_param(identity, name):
    return {"id": identity, "kind": "literal", "text": {"param": name}}


def call(identity, callee, **members):
    return {"id": identity, "kind": "workflow", "workflow": {"id": callee, **members}}


def text_call(identity, callee, parameter="p"):
    return call(identity, callee, inputAs="text", parameter=parameter)


def plain(identity, kind="pass"):
    return {"id": identity, "kind": kind}


def command(identity, body):
    return {"id": identity, "kind": "command", "command": body}


def param(name, default=None):
    row = {"name": name, "type": "text"}
    if default is not None:
        row["default"] = default
    return row


def chain(name, nodes, parameters=(), **root):
    """A plan whose nodes are steps in a line."""
    ids = [n["id"] for n in nodes]
    plan = {"format": "noko-plan-2", "id": name, "entryStepId": ids[0], "nodes": nodes,
            "steps": [{"id": i, "nodeId": i} for i in ids],
            "transitions": [df.local(a, b) for a, b in zip(ids, ids[1:])], **root}
    if parameters:
        plan["parameters"] = list(parameters)
    return plan


def wave(name, text, worker, join=None, parameters=(), **decl):
    """A literal source, one worker step and one join step."""
    nodes = [literal("s", text), dict(worker, id="w"), join or plain("j")]
    plan = chain(name, nodes, parameters)
    plan["transitions"] = [df.fanout("s", "w", "j", **(decl or {"itemsFrom": ""}))]
    return plan


def echo(name="echo"):
    return chain(name, [from_param("v", "p")], [param("p")])


class Tree:
    """One Home with a directory of callee definitions."""

    def __init__(self, binary, scratch, name):
        self.h = cs.Home(binary, scratch, name)
        self.defs = self.h.root / "defs"
        self.defs.mkdir(mode=0o700)

    def define(self, *plans):
        for plan in plans:
            (self.defs / (plan["id"] + ".json")).write_text(json.dumps(plan))

    def write(self, plan, name="plan.json"):
        path = self.h.root / name
        path.write_text(json.dumps(plan))
        return str(path)

    def flags(self, grant=False):
        return ["--workflows", str(self.defs), *(self.h.grant() if grant else [])]

    def run(self, plan, *more, grant=False, env=None):
        return self.h.call("run", *self.flags(grant), *more, self.write(plan), env=env)

    def marks(self):
        path = self.h.work / "marks"
        return len(path.read_text().splitlines()) if path.exists() else 0


def nothing_stored(t):
    return df.nothing_stored(t.h)


def succeeded(done, what):
    expect(done.returncode == 0 and cause(done) == "succeeded", what + " succeeds " + describe(done))


# ---------------------------------------------------------------- process

def case_values(binary, scratch):
    t = Tree(binary, scratch, "values")
    t.define(echo())
    done = t.run(chain("t", [literal("s", "hello"), text_call("w", "echo"), plain("p")]))
    succeeded(done, "a call with a text parameter")
    expect(sink(done) == ref(b"hello"), "the child's text is the result " + describe(done))
    name, run_id = call_name(ROOT_RUN, 2, 0)
    want = [{"call": entry(name), "parent": None, "step": "w", "item": "0", "workflow": "echo",
             "sessionId": str(run_id), "status": "succeeded"}]
    expect(calls(done).get("total") == "1" and rows(done) == want, "one row %r" % calls(done))
    status = t.h.call("status")
    expect(status.stdout == done.stdout, "status repeats the report " + describe(status))


def case_object(binary, scratch):
    """Members bind by name; a member overrides a default."""
    for name, source, picked, want in (("override", '{"a":"A","b":"B"}', "b", b"B"),
                                       ("default", '{"a":"A"}', "b", b"def"),
                                       ("escape", r'{"a":"x\u0041"}', "a", b"xA"),
                                       ("compact", '{"a":[1, 2]}', "a", b"[1,2]")):
        t = Tree(binary, scratch, "object_" + name)
        t.define(chain("pick", [from_param("v", picked)], [param("a"), param("b", "def")]))
        done = t.run(chain("t", [literal("s", source), call("w", "pick")]))
        succeeded(done, name)
        expect(sink(done) == ref(want), "%s gives %r %s" % (name, want, describe(done)))


def case_wave(binary, scratch):
    t = Tree(binary, scratch, "wave")
    t.define(echo())
    done = t.run(wave("t", '["a","b","c"]', text_call("w", "echo")))
    succeeded(done, "a wave of calls")
    expect(sink(done) == ref(b'["a","b","c"]'), "the join is in item order " + describe(done))
    expect(calls(done).get("total") == "3" and sorted(r["item"] for r in rows(done)) == ["0", "1", "2"],
           "one child per item %r" % calls(done))


def case_join(binary, scratch):
    t = Tree(binary, scratch, "join")
    t.define(echo())
    plan = wave("t", "x", plain("w"), text_call("j", "echo"), items=["x", "y"], concurrency=1)
    done = t.run(plan)
    succeeded(done, "a call as the join")
    expect(sink(done) == ref(b'["x","y"]'), "the child receives the array text " + describe(done))


def case_nested(binary, scratch):
    t = Tree(binary, scratch, "nested")
    t.define(echo("leaf"), chain("mid", [from_param("v", "p"), text_call("w", "leaf")], [param("p")]))
    done = t.run(chain("t", [literal("s", "deep"), text_call("w", "mid")]))
    succeeded(done, "a nested call")
    expect(sink(done) == ref(b"deep"), "the value returns through both " + describe(done))
    mid, _ = call_name(ROOT_RUN, 2, 0)
    leaf, _ = call_name(mid, 2, 0)
    got = [(r.get("call"), r.get("parent"), r.get("workflow"), r.get("status")) for r in rows(done)]
    expect(calls(done).get("total") == "2" and
           got == [(entry(mid), None, "mid", "succeeded"), (entry(leaf), entry(mid), "leaf", "succeeded")],
           "rows by depth with their parents %r" % got)


def case_failure(binary, scratch):
    t = Tree(binary, scratch, "failure")
    t.define(chain("bad", [literal("v", "x"), plain("f", "fail")]))
    done = t.run(chain("t", [literal("s", "x"), call("w", "bad", inputAs="none")]))
    name, _ = call_name(ROOT_RUN, 2, 0)
    expect(done.returncode == 1 and cause(done) == "failed" and failure(done) == failed("child_failed", name),
           "a failed child fails the step " + describe(done))
    expect([r.get("status") for r in rows(done)] == ["failed"], "the row says failed %r" % rows(done))
    expect(t.h.call("status").stdout == done.stdout, "status shows the same failure")


def case_size(binary, scratch):
    """A 4097-byte result fits an ordinary step and not a worker."""
    # {"a":"…","b":"…"} has 15 bytes around the two values.
    big = chain("big", [literal("v", "{}"),
                        df.data("d", "noko/json-compose", {"payload": {"a": "a" * 2041, "b": "b" * 2041}})])
    want = ('{"a":"%s","b":"%s"}' % ("a" * 2041, "b" * 2041)).encode()
    t = Tree(binary, scratch, "size_step")
    t.define(big)
    done = t.run(chain("t", [literal("s", "x"), call("w", "big", inputAs="none")]))
    succeeded(done, "an ordinary step takes 4097 bytes")
    expect(len(want) == 4097 and sink(done) == ref(want) and want in cs.results(t.h),
           "the whole result " + describe(done))
    t = Tree(binary, scratch, "size_worker")
    t.define(big)
    done = t.run(wave("t", '["a"]', call("w", "big", inputAs="none")))
    name_rows = rows(done)
    expect(cause(done) == "failed" and (failure(done) or {}).get("reason") == "result_size" and
           [r.get("status") for r in name_rows] == ["succeeded"], "a worker refuses it " + describe(done))


def case_inputs(binary, scratch):
    many = "{" + ",".join('"p%d":"1"' % i for i in range(65)) + "}"
    for reason, source, required, total in (
            ("input_json", "{", False, "0"), ("input_object", "[]", False, "0"),
            ("input_count", many, False, "0"), ("input_name", '{"a":1,"a":2}', False, "0"),
            ("input_value", '{"a":""}', False, "0"), ("input_unknown", '{"zz":"1"}', False, "1"),
            ("input_missing", "{}", True, "1")):
        t = Tree(binary, scratch, reason)
        t.define(chain("child", [from_param("v", "a")], [param("a", None if required else "d")]))
        done = t.run(chain("t", [literal("s", source), call("w", "child")]))
        name = call_name(ROOT_RUN, 2, 0)[0] if total == "1" else None
        expect(cause(done) == "failed" and failure(done) == failed(reason, name), reason + " " + describe(done))
        expect(calls(done).get("total") == total and
               [r.get("status") for r in rows(done)] == ["not_started"] * int(total),
               "%s rows %r" % (reason, calls(done)))


def spawn(t, plan, *flags, grant=False, env=None):
    return subprocess.Popen(t.h.argv("run", [*t.flags(grant), *flags, t.write(plan)]), env=t.h.env(env), cwd=t.h.root,
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)


def case_cancel(binary, scratch):
    t = Tree(binary, scratch, "cancel")
    pids = t.h.root / "pids"
    # Ignores TERM, so the child commits its end only after the group is killed.
    t.define(chain("slow", [literal("v", "x"), command("c", t.h.recorder("stubborn", pids, output="stdout"))]))
    child = spawn(t, chain("t", [literal("s", "x"), call("w", "slow", inputAs="none")]), grant=True)
    started = []
    with cs.owned_driver(child, started, lambda: cs.marked_pids(pids), "no process of the child is left",
                         cs.stopper(t.h.log)):
        started.extend(cs.wait_pids(cs.marked_pids, pids))
        child.send_signal(signal.SIGINT)
        out, err = child.communicate(timeout=TIMEOUT)
    done = subprocess.CompletedProcess([], child.returncode, out, err)
    expect(done.returncode == 130 and cause(done) == "cancelled", "the root is cancelled " + describe(done))
    expect([r.get("status") for r in rows(done)] == ["cancelled"], "the child row is cancelled %r" % rows(done))


def case_traced_cancel(binary, scratch):
    t = Tree(binary, scratch, "traced")
    pids = t.h.root / "pids"
    events, release = (t.h.root / name for name in ("events", "release"))
    for pipe in (events, release):
        os.mkfifo(pipe, 0o600)
    trace_fd = os.open(events, os.O_RDWR | os.O_NONBLOCK)
    release_fd = os.open(release, os.O_RDWR | os.O_NONBLOCK)
    t.define(chain("slow", [literal("v", "x"), command("c", t.h.recorder("stubborn", pids, output="stdout"))]))
    trace = []
    received = bytearray()

    def read_events():
        while select.select([trace_fd], [], [], 0)[0]:
            received.extend(os.read(trace_fd, 4096))
        while b"\n" in received:
            line, _, remainder = received.partition(b"\n")
            received[:] = remainder
            trace.append(line.decode("ascii"))

    try:
        child = spawn(t, chain("t", [literal("s", "x"), call("w", "slow", inputAs="none")]),
                      grant=True, env={"NOKO_CALL_EVENT_PIPE": str(events), "NOKO_CALL_RELEASE_PIPE": str(release)})
        started = []
        with cs.owned_driver(child, started, lambda: cs.marked_pids(pids), "no process of the child is left",
                             cs.stopper(t.h.log)):
            released = False
            try:
                started.extend(cs.wait_pids(cs.marked_pids, pids))
                trace.append("child-started")
                child.send_signal(signal.SIGINT)
                trace.append("SIGINT")
                deadline = time.monotonic() + 35
                while not released:
                    remaining = deadline - time.monotonic()
                    if remaining <= 0 or not select.select([trace_fd], [], [], remaining)[0]:
                        raise RuntimeError("timed out waiting for child barrier and release event")
                    read_events()
                    triggers = ("root-drain-enter", "row-interrupted", "join-workflow-enter", "drain-workflow-enter")
                    if "child-barrier" in trace and any(event in trace for event in triggers):
                        os.write(release_fd, b"R")
                        released = True
                        trace.append("release")
                out, err = child.communicate(timeout=TIMEOUT)
            finally:
                if not released:
                    os.write(release_fd, b"R")
                    trace.append("cleanup-release")
        read_events()
        print("driver exit", child.returncode, "stdout", out, "stderr", err, flush=True)
    finally:
        read_events()
        print("cancel trace:", json.dumps(trace), flush=True)
        os.close(trace_fd)
        os.close(release_fd)

    def ordered(*events):
        try:
            indices = [trace.index(event) for event in events]
        except ValueError:
            return False
        return indices == sorted(set(indices))

    done = subprocess.CompletedProcess([], child.returncode, out, err)
    status = [r.get("status") for r in rows(done)]
    expect(not received and "barrier-failed" not in trace and trace.count("child-barrier") == 1,
           "the trace has exactly one completed child barrier")
    expect(ordered("SIGINT", "root-stop", "report-drain-site", "report-row-ready"), "root stop and report order")
    expect(ordered("child-started", "child-barrier", "release", "child-terminal"), "child publication follows the release")
    expect(done.returncode == 130 and cause(done) == "cancelled", "the root is cancelled " + describe(done))
    preceding_join = [event for event in ("join-workflow-enter", "drain-workflow-enter")
                      if ordered(event, "report-drain-site")]
    expect(not preceding_join, f"an earlier workflow join covered the terminal drain: {preceding_join}")
    if status == ["cancelled"]:
        expect(ordered("report-drain-site", "root-drain-enter", "release", "child-terminal",
                       "drain-workflow-exit", "root-drain-exit", "row-cancelled", "report-row-ready"),
               "terminal drain joins before the child row read")
    elif status == ["interrupted"]:
        expect(ordered("report-drain-site", "row-interrupted", "release", "child-terminal"),
               "the mutant sampled the nonterminal child before release")
    expect(status in (["cancelled"], ["interrupted"]), "the trace must show a cancelled or interrupted row")
    expect(status == ["cancelled"], "the child row is cancelled %r" % rows(done))


def case_timeout(binary, scratch):
    t = Tree(binary, scratch, "timeout")
    t.define(chain("slow", [literal("v", "x"), command("c", t.h.recorder("sleep", 60, output="stdout"))]))
    done = t.run(chain("t", [literal("s", "x"), call("w", "slow", inputAs="none")]), "--deadline-ms", "1500", grant=True)
    expect(done.returncode == 124 and cause(done) == "timeout", "the root times out " + describe(done))
    expect(all(r.get("status") in ("cancelled", "timeout") for r in rows(done)), "no child is left open %r" % rows(done))


def case_limit(binary, scratch):
    """400 runs are asked for and 256 exist."""
    t = Tree(binary, scratch, "limit")
    t.define(chain("leaf", [literal("v", "x")]),
             chain("mid", [literal("v", "x"), call("w", "leaf", inputAs="none")]))
    items = json.dumps(list(range(200)), separators=(",", ":"))
    done = t.run(wave("t", items, call("w", "mid", inputAs="none")), "--deadline-ms", "3600000")
    expect(cause(done) == "failed" and (failure(done) or {}).get("reason") in ("call_limit", "child_failed"),
           "the tree stops at its limit " + describe(done))
    expect(calls(done).get("total") == "256" and len(rows(done)) == 16, "256 runs, 16 shown %r" % calls(done).get("total"))


def refused(t, plan, word, about, what, grant=False, env=None, flags=None):
    path = t.write(plan)
    used = t.flags(grant) if flags is None else flags
    done = t.h.call("run", *used, path, env=env)
    text = output(done)
    expect(done.returncode == 1 and word in text and (about is None or "workflow=" + about in text),
           "%s: %s %s %s" % (what, word, about, describe(done)))
    expect(nothing_stored(t), what + " stores nothing")


def case_refusals(binary, scratch):
    def tree(name, *plans):
        t = Tree(binary, scratch, "refuse_" + name)
        t.define(*plans)
        return t

    def root(callee="child", **members):
        return chain("t", [literal("s", "x"), call("w", callee, **(members or {"inputAs": "none"}))])

    leaf = chain("child", [literal("v", "x")])
    refused(tree("missing"), root(), "call_missing", "child", "no file")
    t = tree("invalid")
    (t.defs / "child.json").write_text("{")
    refused(t, root(), "call_invalid", "child", "not a plan")
    t = tree("id")
    (t.defs / "child.json").write_text(json.dumps(chain("other", [literal("v", "x")])))
    refused(t, root(), "call_id", "child", "another id")
    refused(tree("input", leaf), root(inputAs="text", parameter="zz"), "call_input", "child", "undeclared parameter")
    refused(tree("input_required", chain("child", [from_param("v", "a")], [param("a")])), root(), "call_input", "child",
            "a required parameter gets no value")
    refused(tree("input_object", leaf), chain("t", [literal("s", "{}"), call("w", "child")]), "call_input", "child",
            "object without parameters")

    asking = chain("child", [literal("s", "hi"), plain("a", "agent"), plain("p")])
    asking["steps"] = [{"id": "s", "nodeId": "s"}, {"id": "w", "nodeId": "a"}, {"id": "j", "nodeId": "p"}]
    asking["transitions"] = [df.fanout("s", "w", "j", items=["x"], concurrency=1, question={
        "id": "q", "item": 0, "prompt": "ok?", "response": "boolean", "required": True})]
    refused(tree("question", asking), root(), "call_question", "child", "a question")

    refused(tree("cycle", chain("child", [literal("v", "x"), call("w", "other", inputAs="none")]),
                 chain("other", [literal("v", "x"), call("w", "child", inputAs="none")])),
            root(), "call_cycle", None, "a cycle")
    refused(tree("self", chain("child", [literal("v", "x"), call("w", "t", inputAs="none")])),
            root(), "call_cycle", "t", "the root's own id")

    deep = [chain("d%d" % i, [literal("v", "x"), call("w", "d%d" % (i + 1), inputAs="none")]) for i in range(1, 9)]
    refused(tree("depth", *deep, chain("d9", [literal("v", "x")])), root("d1"), "call_depth", None, "nine calls deep")
    for name, levels, decl, word in (
            ("fanout", 5, {"itemsFrom": ""}, "call_fanout"),
            ("width", 4, {"itemsFrom": "", "concurrency": 2, "writeOwnership": {"mode": "shared-workspace"}},
             "call_width")):
        plans = [wave("n%d" % i, '["a"]', call("w", "n%d" % (i + 1), inputAs="none"), **decl) for i in range(1, levels)]
        # The root's own fan-out is the first of the `levels` calls; the last
        # definition calls nothing.
        plans.append(chain("n%d" % levels, [literal("v", "x")]))
        refused(tree(name, *plans), wave("t", '["a"]', call("w", "n1", inputAs="none"), **decl), word, None,
                "%d nested waves" % levels)

    many = [chain("m%d" % i, [literal("v", "x")]) for i in range(17)]
    wide = chain("t", [literal("s", "x")] + [call("w%d" % i, "m%d" % i, inputAs="none") for i in range(17)])
    refused(tree("many", *many), wide, "call_limit", "m16", "17 definitions")

    touch = {"argv": ["/usr/bin/true"], "output": "status"}
    working = chain("child", [literal("v", "x"), command("c", touch)])
    t = tree("grant", working)
    refused(t, root(), "denied", None, "the tree needs the commands grant")
    narrow = chain("child", [literal("v", "x"), dict(command("c", touch), agentSandbox="read-only")])
    refused(tree("access", narrow), root(), "access_unsupported", "child", "a read-only command in a child", grant=True)
    secret = dict(touch, env=[{"name": "K", "secret": "MY_SECRET"}])
    refused(tree("secret", chain("child", [literal("v", "x"), command("c", secret)])), root(), "secret_missing", "child",
            "a secret of a child", grant=True)

    t = tree("no_option", leaf)
    refused(t, root(), "denied", None, "calls without --workflows", flags=[])
    refused(t, chain("t", [literal("s", "x")]), "denied", None, "--workflows without calls")
    done = t.h.call("resume", "--workflows", str(t.defs))
    expect(done.returncode != 0 and "usage" in output(done), "resume takes no --workflows " + describe(done))


def case_canary(binary, scratch):
    t = Tree(binary, scratch, "canary")
    t.define(echo())
    done = t.run(chain("t", [literal("s", MARKER), text_call("w", "echo"), plain("p")]))
    succeeded(done, "canary")
    expect(MARKER not in output(done), "no value in the output")
    for name, data in t.h.snapshot().items():
        leaf = name.rsplit("/", 1)[-1]
        if "/calls/r-" in name or leaf == "journal":
            expect(MARKER.encode() not in data, "no value in " + name)


# ---------------------------------------------------------------- crashes

def crash_tree(driver, scratch, name, repeatable=False, script=None):
    """A root that calls a child with one command."""
    t = Tree(driver, scratch, name)
    if script is None:
        script = "echo x >> marks; printf done"
    body = {"argv": ["/bin/sh", "-c", script], "output": "stdout", "repeatable": repeatable}
    t.define(chain("child", [literal("v", "from-child"), command("c", body)]))
    plan = chain("t", [literal("s", "x"), call("w", "child", inputAs="none")])
    return t, plan


def denied_without_grant(t, what):
    before = t.h.snapshot()
    denied = t.h.call("resume")
    expect(denied.returncode == 1 and "denied" in denied.stderr, what + " resume needs the grant " + describe(denied))
    expect(t.h.snapshot() == before, what + " a refusal changes nothing")


def case_crash(driver, scratch, key, value, total, before):
    name = "crash_%s" % value.replace(":", "_")
    t, plan = crash_tree(driver, scratch, name)
    done = t.run(plan, grant=True, env={key: value})
    expect(done.returncode == 42, "cut %s reached %s" % (value, describe(done)))
    expect(t.marks() == before, "%s starts before %d" % (value, t.marks()))
    denied_without_grant(t, value)
    # The definitions are frozen: the directory is not needed again.
    shutil.rmtree(t.defs)
    done = t.h.call("resume", *t.h.grant())
    succeeded(done, value + " resumes")
    expect(t.marks() == 1, "%s the command ran once, %d" % (value, t.marks()))
    states = sorted(r.get("status") for r in rows(done))
    expect(calls(done).get("total") == str(total) and states == sorted(["not_started"] * (total - 1) + ["succeeded"]),
           "%s rows %r" % (value, calls(done)))


def killed(t, plan, marks):
    """A real SIGKILL once `marks` commands run."""
    child = spawn(t, plan, grant=True)
    try:
        deadline = cs.time.monotonic() + 600
        while t.marks() < marks and child.poll() is None and cs.time.monotonic() < deadline:
            cs.time.sleep(0.05)
        expect(t.marks() == marks and child.poll() is None, "%d commands run" % marks)
    finally:
        child.kill()
        child.communicate(timeout=TIMEOUT)


def case_running(binary, scratch, repeatable=True):
    t, plan = crash_tree(binary, scratch, "running_%s" % repeatable, repeatable,
                         "echo x >> marks; sleep 8; printf done")
    killed(t, plan, 1)
    denied_without_grant(t, "killed")
    done = t.h.call("resume", *t.h.grant())
    if repeatable:
        succeeded(done, "a repeatable command in a child")
        expect(t.marks() == 2, "it repeats %d" % t.marks())
    else:
        expect(cause(done) == "ambiguous" and t.marks() == 1, "it is not repeated " + describe(done))
    expect(calls(done).get("total") == "1", "the same child is reopened: total %r" % calls(done).get("total"))


def case_two_workers(binary, scratch):
    t = Tree(binary, scratch, "two_workers")
    body = {"argv": ["/bin/sh", "-c", "echo x >> marks; sleep 8; cat"], "output": "stdout", "repeatable": True}
    t.define(chain("child", [from_param("v", "p"), command("c", body)], [param("p")]))
    plan = wave("t", '["a","b"]', text_call("w", "child"), itemsFrom="", concurrency=2,
                writeOwnership={"mode": "shared-workspace"})
    killed(t, plan, 2)
    denied_without_grant(t, "two workers")
    done = t.h.call("resume", *t.h.grant())
    succeeded(done, "two killed workers")
    expect(t.marks() == 4 and sink(done) == ref(b'["a","b"]'), "both repeat, join in order " + describe(done))
    expect(calls(done).get("total") == "2", "no new child %r" % calls(done))


def case_tampered(driver, scratch):
    """A changed source byte that still decodes is found by the digest."""
    t, plan = crash_tree(driver, scratch, "tampered")
    done = t.run(plan, grant=True, env={"RH_CRASH_POINT": "after_dispatch:2"})
    expect(done.returncode == 42, "cut reached " + describe(done))
    path = t.h.store / RUN_DIR / "callees"
    data = path.read_bytes()
    expect(data.count(b"from-child") == 1, "the source is frozen")
    path.chmod(0o600)
    path.write_bytes(data.replace(b"from-child", b"from-chilD"))
    before = t.h.snapshot()
    done = t.h.call("resume", *t.h.grant())
    expect(done.returncode == 1 and "corrupt_validate" in done.stderr and t.marks() == 0,
           "a tampered callees file is refused " + describe(done))
    expect(t.h.snapshot() == before, "nothing is written")


def reopened_tree(driver, scratch, name):
    """A root that stopped after its child finished and before it used the result.
    A command follows the call, so a consumed result shows as a second mark."""
    t = Tree(driver, scratch, name)
    body = {"argv": ["/bin/sh", "-c", "echo x >> marks; printf done"], "output": "stdout", "repeatable": False}
    after = {"argv": ["/bin/sh", "-c", "echo y >> marks; printf next"], "output": "stdout", "repeatable": False}
    t.define(chain("child", [literal("v", "from-child"), command("c", body)]))
    plan = chain("t", [literal("s", "x"), call("w", "child", inputAs="none"), command("after", after)])
    done = t.run(plan, grant=True, env={"RH_CUT_EXIT": "call_child_done"})
    expect(done.returncode == 42 and t.marks() == 1, name + " cut reached " + describe(done))
    return t


def only(t, pattern):
    found = sorted((t.h.store / RUN_DIR / "calls").glob(pattern))
    expect(len(found) == 1, "one %s: %r" % (pattern, found))
    return found[0]


def children(t):
    return sorted(p.name for p in (t.h.store / RUN_DIR / "calls").iterdir())


def case_damaged(driver, scratch):
    """A published child behind a broken reservation is conflicting evidence.
    No try is created beside it and its effect is not repeated."""
    for damage in ("truncated", "oversized", "removed"):
        t = reopened_tree(driver, scratch, "damaged_" + damage)
        record = only(t, "r-*")
        record.chmod(0o600)
        if damage == "truncated":
            record.write_bytes(record.read_bytes()[:20])
        elif damage == "oversized":
            record.write_bytes(record.read_bytes() + b"x" * 64)
        else:
            record.unlink()
        before = children(t)
        done = t.h.call("resume", *t.h.grant())
        expect(cause(done) == "ambiguous" and t.marks() == 1,
               "%s: a damaged reservation starts nothing, marks %d %s" % (damage, t.marks(), describe(done)))
        expect(children(t) == before, "%s: no new child %r" % (damage, children(t)))


def case_gap(driver, scratch):
    """The reservation of try 0 is lost while try 1 holds a published child.
    Absence of try 0 is then no proof, and the effect is not repeated."""
    t = Tree(driver, scratch, "gap")
    body = {"argv": ["/bin/sh", "-c", "echo x >> marks; printf done"], "output": "stdout", "repeatable": False}
    t.define(chain("child", [literal("v", "from-child"), command("c", body)]))
    plan = chain("t", [literal("s", "x"), call("w", "child", inputAs="none")])
    done = t.run(plan, grant=True, env={"RH_CUT_EXIT": "call_record"})
    expect(done.returncode == 42 and t.marks() == 0, "gap: the first cut is reached " + describe(done))
    first = only(t, "r-*")
    expect(not list(first.parent.glob("c-*")), "gap: the first try has no child directory")
    done = t.h.call("resume", *t.h.grant(), env={"RH_CUT_EXIT": "call_child_done"})
    expect(done.returncode == 42 and t.marks() == 1, "gap: the second cut is reached " + describe(done))
    child = only(t, "c-*")
    expect(child.name[2:] != first.name[2:], "gap: the child belongs to a later try")
    expect(len(list(first.parent.glob("r-*"))) == 2, "gap: two reservations")
    first.chmod(0o600)
    first.unlink()
    before = children(t)
    done = t.h.call("resume", *t.h.grant())
    expect(cause(done) == "ambiguous" and t.marks() == 1,
           "gap: a lost earlier reservation starts nothing, marks %d %s" % (t.marks(), describe(done)))
    expect(children(t) == before, "gap: no new child %r" % children(t))


def case_unacknowledged(driver, scratch):
    """The child ended and its receipt cannot be repaired, so its result is
    neither consumed nor followed. The effect happened exactly once."""
    t = reopened_tree(driver, scratch, "unacknowledged")
    receipt = only(t, "c-*/h-*/receipt")
    receipt.unlink()
    receipt.mkdir(mode=0o700)
    done = t.h.call("resume", *t.h.grant())
    expect(cause(done) == "ambiguous" and t.marks() == 1,
           "an unacknowledged child end authorizes nothing, marks %d %s" % (t.marks(), describe(done)))
    receipt.rmdir()
    done = t.h.call("resume", *t.h.grant())
    expect(cause(done) == "ambiguous" and t.marks() == 1,
           "the recovery starts nothing, marks %d %s" % (t.marks(), describe(done)))


CUTS = (("RH_CRASH_POINT", "after_dispatch:2", 1, 0), ("RH_CUT_EXIT", "call_record", 2, 0),
        ("RH_CUT_EXIT", "call_dir", 2, 0), ("RH_CUT_EXIT", "call_host", 2, 0),
        ("RH_CUT_EXIT", "call_child_done", 1, 1))


def case_mixed_pin(binary, scratch):
    try:
        df.mixed_fixture().admission(df, binary, scratch)
    except AssertionError as error:
        expect(False, "mixed pinned callee refuses before source: " + str(error))
    else:
        expect(True, "mixed pinned callee refuses before source")


def case_mixed_transplant(binary, scratch):
    try:
        df.mixed_fixture().transplant(df, binary, scratch)
    except AssertionError as error:
        expect(False, "mixed live resume refuses the other parent's acknowledged child: " + str(error))
    else:
        expect(True, "mixed live resume refuses the other parent's acknowledged child")


def process(binary, scratch):
    driver = Path(binary).name != "noko"
    cases = [(case_values,), (case_object,), (case_wave,), (case_join,), (case_nested,), (case_failure,),
             (case_size,), (case_inputs,), (case_cancel,), (case_timeout,), (case_limit,), (case_refusals,),
             (case_canary,), (case_mixed_pin,)]
    if driver:
        cases += [(case_crash, *cut) for cut in CUTS]
        cases += [(case_running, False), (case_running, True), (case_two_workers,), (case_tampered,),
                  (case_damaged,), (case_gap,), (case_unacknowledged,), (case_mixed_transplant,)]

    def one(case):
        try:
            case[0](binary, scratch, *case[1:])
        except Exception:
            cs.expect(False, "%s%r raised %s" % (case[0].__name__, case[1:], traceback.format_exc()[-800:]))

    cs.collected_jobs(one, cases)


# ---------------------------------------------------------------- records

def old_stores(driver, scratch, base):
    """Stores of the base binary keep their reports, bytes and versions, and new
    stores of the same plans have the same files and sizes."""
    agentless = (("chain", chain("t", [literal("s", "x"), plain("p")]), None),
                 ("wave", wave("t", "x", plain("w"), items=["a", "b"], concurrency=2), None),
                 ("data", chain("t", [literal("s", "{}"), df.data("c", "noko/json-compose", {"payload": {}})]),
                  "after_dispatch:2"))
    for name, plan, point in agentless:
        sizes = []
        for binary in (base, driver):
            h = cs.Home(binary, scratch, "old_" + name)
            path = h.root / "plan.json"
            path.write_text(json.dumps(plan))
            if point:
                cs.crashed(h, point, str(path), grant=[])
            else:
                done = h.call("run", str(path))
                expect(cause(done) == "succeeded", name + " run " + describe(done))
            files = h.snapshot()
            sizes.append({k: len(v) for k, v in files.items()})
            if binary == base:
                was = h.call("status")
                h.binary = str(Path(driver).resolve())
                now = h.call("status")
                expect(now.stdout == was.stdout and now.returncode == was.returncode,
                       name + " same report " + describe(now))
                expect(h.snapshot() == files, name + " status changes no byte")
                if point:
                    done = h.call("resume")
                    expect(cause(done) == "succeeded", name + " resumes " + describe(done))
        expect(sizes[0] == sizes[1], "%s: the same files and sizes %r %r" % (name, *sizes))


def records(driver, scratch):
    base = df.build_driver(scratch, BASE_COMMIT)
    old_stores(driver, scratch, base)
    t, plan = crash_tree(driver, scratch, "new_store")
    done = t.run(plan, grant=True, env={"RH_CRASH_POINT": "after_dispatch:2"})
    expect(done.returncode == 42, "cut reached " + describe(done))
    stored = t.h.snapshot()
    t.h.binary = base
    for verb, flags in (("status", []), ("resume", t.h.grant())):
        done = t.h.call(verb, *flags)
        expect(done.returncode == 1 and "invalid_plan" in done.stderr, "the base binary refuses %s %s" % (verb, describe(done)))
    expect(t.h.snapshot() == stored and t.marks() == 0, "the base binary changes nothing")


# ---------------------------------------------------------------- noko

def noko_cases(noko, scratch):
    t = Tree(noko, scratch, "surfaces")
    t.define(echo())
    plan_value = chain("t", [literal("s", "x"), text_call("w", "echo")])
    plan = t.write(plan_value)

    def invoke(*args):
        return subprocess.run([t.h.binary, *args], env=t.h.env(None), cwd=t.h.root, capture_output=True, text=True,
                              timeout=TIMEOUT, stdin=subprocess.DEVNULL)

    done = invoke("workflow", "validate", "--file", plan)
    expect(done.returncode == 0 and view(done).get("stepKinds") == [{"node": "w", "kind": "workflow", "workflow": "echo"}],
           "validate lists the call " + describe(done))
    expect(nothing_stored(t), "validate stores nothing")
    for args in (["workflow", "run", plan], ["workflow", "run", "--file", plan],
                 ["workflow", "run", "--store", str(t.h.store), "--run-id", "9", "--durable-window", plan],
                 ["workflow", "run", "--store", str(t.h.store), "--run-id", "9", "--durable-window",
                  "--workflows", str(t.defs), plan]):
        done = invoke(*args)
        expect(done.returncode != 0 and nothing_stored(t), "refused %r %s" % (args[:-1], describe(done)))

    for part in ("config", "project"):
        (t.h.root / part).mkdir(mode=0o700)
    plain_plan = ('{"format":"noko-local-v1","id":"q","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"q"}],'
                  '"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}')
    for name, text in (("q.json", plain_plan), ("t.json", json.dumps(plan_value))):
        (t.h.root / "project" / name).write_text(text)
        (t.h.root / "project" / name).chmod(0o600)
    with cs.fixture_fds(t.h.root) as fds:
        def catalog(*args):
            env = t.h.env(None)
            cs.fd_env(env, fds)
            return subprocess.run([t.h.binary, "workflow", "catalog", *args], env=env, cwd=t.h.root,
                                  capture_output=True, text=True, pass_fds=fds, timeout=TIMEOUT,
                                  stdin=subprocess.DEVNULL)

        expect(catalog("init").returncode == 0, "the catalog is created")
        control = catalog("import", "q", "q.json", "--request", "1" * 32, "--reason", "control")
        expect(control.returncode == 0, "a plain plan is imported " + describe(control))
        before = catalog("list").stdout
        done = catalog("import", "t", "t.json", "--request", "2" * 32, "--reason", "calls")
        expect(done.returncode != 0 and catalog("list").stdout == before, "the catalog refuses it " + describe(done))

    done = t.h.call("run", "--workflows", str(t.defs), plan)
    succeeded(done, "a root run with a call")
    before = t.h.snapshot()
    for args in (["status", "7"], ["list"]):
        read = invoke("session", *args, "--store", str(t.h.store))
        expect(read.returncode == 0, "session %s reads a root with calls %s" % (args[0], describe(read)))
    expect(t.h.snapshot() == before, "the reads change nothing")


CASES = {"refusals": case_refusals, "cancel": case_cancel, "traced-cancel": case_traced_cancel, "tampered": case_tampered, "running": case_running,
         "values": case_values, "damaged": case_damaged, "gap": case_gap,
         "unacknowledged": case_unacknowledged, "mixed_pin": case_mixed_pin, "mixed_transplant": case_mixed_transplant}


def main():
    if len(sys.argv) == 5 and sys.argv[1] == "case":
        mode = "case " + sys.argv[2]
        binary, scratch = str(Path(sys.argv[3]).resolve()), Path(sys.argv[4]).resolve()
        scratch.mkdir(parents=True, exist_ok=True)
        CASES[sys.argv[2]](binary, scratch)
    elif len(sys.argv) == 4 and sys.argv[1] in ("records", "process", "noko"):
        mode, binary, scratch = sys.argv[1], str(Path(sys.argv[2]).resolve()), Path(sys.argv[3]).resolve()
        scratch.mkdir(parents=True, exist_ok=True)
        {"records": records, "process": process, "noko": noko_cases}[mode](binary, scratch)
    else:
        sys.exit(__doc__)
    print("workflow_calls %s: %d checks, %d failures" % (mode, cs.checks, len(cs.failures)))
    sys.exit(1 if cs.failures else 0)


if __name__ == "__main__":
    main()
