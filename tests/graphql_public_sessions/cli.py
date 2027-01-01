"""Loopback acceptance of the public GraphQL session reads.

Every case uses a private HOME below the work directory, runs written through
the real `noko` CLI or its crash-point driver build beside it, a synthetic
local provider and IPv4 loopback only. The process helpers are those of the
public dispatch acceptance.
"""
from contextlib import contextmanager
from copy import deepcopy
import importlib.util
import json
import os
from pathlib import Path
import re
import select
import shutil
import stat
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parents[2]


def load(name, relative):
    spec = importlib.util.spec_from_file_location(name, ROOT / relative)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


base = load("graphql_dispatch_cli", "tests/graphql_dispatch/cli.py")
check, private_dir, private_file = base.check, base.private_dir, base.private_file
World = base.World

PARENT, FAILED, MONITORED, CHILD, GRANDCHILD = "7", "8", "9", "10", "11"
PAUSED, CANCELLED = "12", "13"
CREATED, RUNNING = "14", "15"
OPEN = ("created", "running", "paused")
CRASH_EXIT = 42
NOT_FOUND = "SESSION_NOT_FOUND"
KEYS = ["sessionId", "revision", "terminal", "status", "engine", "latestBackendEventAgeMs", "parentSessionId",
        "workflowId", "previousStatus", "failureKind", "currentStep", "currentStage", "newExecutionCount",
        "effectiveStepBudget", "gateVisitCounts", "activeBackend", "createdAt", "updatedAt"]
FAMILY = (PARENT, CHILD, GRANDCHILD)
PREFIXES = ("gql", "graphql")
OUTPUTS = ((), ("--output", "json"), ("--output", "text"))
USAGE_ERROR = (b"INVALID_SESSION_ID\n"
               b"usage: noko graphql|gql session-progress N --store ROOT [--output json|text]\n")
UNMONITORED = b"SESSION_STORE_ERROR UNMONITORED\n"
AGE = "latestBackendEventAgeMs"
ENGINE_KEYS = ["engineRevision", "attempts", "receipts", "allowanceUsed", "allowanceLeft"]
Object = dict[str, object]


def object_of(value, case):
    check(type(value) is dict, f"{case}: expected object")
    return value


def decode_object(raw, case):
    def unique(pairs):
        value = dict(pairs)
        check(len(value) == len(pairs), f"{case}: duplicate JSON key")
        return value

    def invalid_constant(_):
        raise AssertionError(f"{case}: invalid JSON constant")

    try:
        return object_of(json.loads(raw.decode("utf-8"), object_pairs_hook=unique,
                                    parse_constant=invalid_constant), case)
    except (ValueError, RecursionError):
        raise AssertionError(f"{case}: malformed JSON") from None


def compact(value):
    return json.dumps(value, separators=(",", ":"), allow_nan=False).encode()


def same(actual, expected, case):
    # Preserve object order and distinguish Boolean, integral and decimal values.
    check(compact(actual) == compact(expected), f"{case}: value, type or order mismatch")


def uint(value, case):
    check(type(value) is int and 0 <= value < 2**64, f"{case}: expected u64")
    return value


def decimal(value, case):
    check(type(value) is str and re.fullmatch(r"0|[1-9][0-9]{0,19}", value),
          f"{case}: expected canonical decimal")
    return uint(int(value), case)


def now_ms():
    return time.time_ns() // 1_000_000


def invoke(world, case, *args, timeout=60):
    try:
        return world.run(*args, timeout=timeout)
    except (OSError, subprocess.TimeoutExpired):
        raise AssertionError(f"{case}: CLI process failed or timed out") from None


def cli_result(done, code, err, case):
    check(done.returncode == code, f"{case}: unexpected exit status")
    check(done.stderr == err, f"{case}: unexpected stderr")
    if code:
        check(done.stdout == b"", f"{case}: refusal wrote stdout")


def inventory(root):
    """Relative entries, kinds, modes and contents, including an unfollowed link."""
    entries = {}

    def visit(path):
        mode = path.lstat().st_mode
        kind = stat.S_IFMT(mode)
        content = None
        if stat.S_ISLNK(mode):
            content = os.readlink(path)
        elif stat.S_ISREG(mode):
            with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW), "rb") as stream:
                content = stream.read()
        else:
            check(stat.S_ISDIR(mode), "fixture inventory: unexpected entry type")
        entries[path.relative_to(root)] = (kind, stat.S_IMODE(mode), content)
        if stat.S_ISDIR(mode):
            for child in path.iterdir():
                visit(child)

    visit(root)
    return entries


@contextmanager
def unchanged(world, case, *runs):
    roots = (*runs, world.base / "record")
    before = [inventory(root) for root in roots]
    yield
    check([inventory(root) for root in roots] == before, f"{case}: read changed store or launch records")


class Server(base.Server):
    """Share the owned host's stop, reap and HTTP paths with strict discovery."""

    def __init__(self, world, *args):
        self.world = world
        check(not os.path.lexists(world.record), "host startup: stale discovery record")
        try:
            self.process = subprocess.Popen([world.binary, "serve", "--port", "0", *map(str, args)], env=world.env,
                                            cwd=world.base, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                            stderr=subprocess.PIPE)
        except OSError:
            raise AssertionError("host startup: process launch failed") from None
        try:
            end = time.monotonic() + 30
            line = b""
            while not line.endswith(b"\n"):
                ready, _, _ = select.select([self.process.stdout], [], [], max(0, end - time.monotonic()))
                check(ready, "host startup: readiness timeout")
                chunk = os.read(self.process.stdout.fileno(), 32)
                check(chunk and len(line) + len(chunk) <= 32, "host startup: malformed readiness line")
                line += chunk
            match = re.fullmatch(rb"http://127\.0\.0\.1:([1-9][0-9]{0,4})\n", line)
            check(match, "host startup: malformed readiness line")
            self.port = int(match.group(1))
            check(self.port <= 65535, "host discovery: invalid port")

            self.publication = self.read_publication()
            record = decode_object(self.publication, "host discovery")
            self.token = record.get("probe_token")
            check(type(self.token) is str and re.fullmatch(r"[0-9a-f]{64}", self.token), "host discovery: invalid bearer")
            same(record, {"host": "127.0.0.1", "pid": self.process.pid, "port": self.port, "probe_token": self.token},
                 "host discovery")
        except BaseException:
            self.kill()
            raise

    def read_publication(self):
        try:
            state = os.open(self.world.state, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
            try:
                fd = os.open(self.world.record.name, os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW, dir_fd=state)
                with os.fdopen(fd, "rb") as stream:
                    info = os.fstat(stream.fileno())
                    check(stat.S_ISREG(info.st_mode) and stat.S_IMODE(info.st_mode) == 0o600
                          and info.st_uid == os.geteuid() and info.st_nlink == 1, "host discovery: unsafe record")
                    record = stream.read(16385)
                    check(0 < len(record) <= 16384, "host discovery: invalid record length")
                    return record
            finally:
                os.close(state)
        except OSError:
            raise AssertionError("host discovery: private record unavailable") from None

    def stop(self):
        check(self.read_publication() == self.publication, "host discovery: read changed publication")
        try:
            super().stop()
        except (AssertionError, OSError, subprocess.TimeoutExpired):
            raise AssertionError("host shutdown: nonempty stream, bad exit or timeout") from None
        check(not os.path.lexists(self.world.record), "host shutdown: discovery record remained")

    def exchange(self, document, case, headers=None):
        try:
            return self.post(compact({"query": document}), headers)
        except (AssertionError, OSError, ValueError, IndexError):
            raise AssertionError(f"{case}: HTTP exchange failed") from None

    def query(self, document, case="existing session reads"):
        status, headers, body = self.exchange(document, case)
        check(status == 200, f"{case}: unexpected HTTP status {status}")
        check([line for line in headers if line.lower().startswith("content-length:")]
              == [f"Content-Length: {len(body)}"], f"{case}: invalid HTTP body length")
        value = decode_object(body, case)
        encoded = compact(value)
        check(all(marker not in encoded for marker in (str(self.world.base).encode(), self.token.encode(),
                                                        b"SENTINEL", b"Publish result?")),
              f"{case}: private value in response")
        return value


def data(reply):
    check(list(reply) == ["data"], "existing session reads: unexpected envelope")
    return object_of(reply["data"], "existing session reads")


def no_data(reply, case="existing GraphQL refusal"):
    check(set(reply) <= {"data", "errors"} and reply.get("data") is None,
          f"{case}: extra or partial data")
    errors = reply.get("errors")
    check(type(errors) is list and errors, f"{case}: missing errors")
    for error in errors:
        error = object_of(error, case)
        check(set(error) <= {"message", "extensions", "locations", "path"}
              and type(error.get("message")) is str and error["message"], f"{case}: malformed error")
        check(all(f'"{key}":'.encode() not in compact(error)
                  for key in (*KEYS, "digest", "children", "truncatedChildren", "truncated", "executions")),
              f"{case}: session data in errors")


def refused_http(response, status, code, case):
    # Keep the shared transport oracle, with local safe diagnostics.
    try:
        base.refused(response, status, code)
    except AssertionError:
        raise AssertionError(f"{case}: unexpected transport refusal") from None


def question_plan(identity):
    """A local question. The first item runs on the agent and the second parks.

    The questioned worker must be an agent, so the run needs the launch grant."""
    question = {"item": 1, "prompt": "Publish result?", "response": "boolean"}
    return {"format": "noko-local-v1", "id": identity, "entryStepId": "start",
            "nodes": [{"id": "seed", "kind": "literal", "text": "synthetic"}, {"id": "ag", "kind": "agent"},
                      {"id": "cp", "kind": "pass"}],
            "steps": [{"id": "start", "nodeId": "seed"}, {"id": "each", "nodeId": "ag"}, {"id": "end", "nodeId": "cp"}],
            "transitions": [{"fromStepId": "start", "target": {
                "kind": "fanout", "targetStepId": "each", "joinStepId": "end",
                "fanoutDecl": {"items": ["left", "right"], "concurrency": 1, "question": question}}}]}


def build_runs(world, runs):
    """A parent with a derived child and grandchild, and one run in each other state.

    Returns the launch grant of the agent runs."""
    record, workdir, home, bindir = (private_dir(world.base / n) for n in ("record", "wd", "agent-home", "bin"))
    provider = private_file(bindir / "claude", base.script(base.PROVIDER.replace("__RECORD__", str(record))), 0o755)
    private_file(record / "plan-default", "delta ok\neffect\nresult ok\n")
    grant = ["--authorize-launch", "--claude", provider, "--workdir", workdir, "--home", home]

    def agent_plan(identity, agents=("a",)):
        order = ("start", *agents)
        return private_file(world.base / f"{identity}.json", json.dumps({
            "format": "noko-local-v1", "id": identity, "entryStepId": "start",
            "nodes": [{"id": "seed", "kind": "literal", "text": "synthetic"}, {"id": "ag", "kind": "agent"}],
            "steps": [{"id": "start", "nodeId": "seed"}, *({"id": step, "nodeId": "ag"} for step in agents)],
            "transitions": [{"fromStepId": source, "target": {"kind": "local", "toStepId": target}}
                            for source, target in zip(order, order[1:])]}))

    def noko(*args):
        done = invoke(world, "original fixture writer", *args, timeout=120)
        check(done.returncode == 0, f"original fixture writer: {args[1]} failed")

    # A rerun carries only accepted agent bytes, so `a` must follow an agent step.
    noko("workflow", "run", "--store", runs, "--run-id", PARENT, *grant, agent_plan("parent", ("draft", "a")))
    noko("workflow", "rerun", "--store", runs, "--run-id", CHILD, "--from-run", PARENT, "--from-step", "a", *grant)
    noko("workflow", "rerun", "--store", runs, "--run-id", GRANDCHILD, "--from-run", CHILD, "--from-step", "a", *grant)
    failing = private_file(world.base / "failing.json", json.dumps({
        "format": "noko-local-v1", "id": "failing", "entryStepId": "s", "nodes": [{"id": "n", "kind": "fail"}],
        "steps": [{"id": "s", "nodeId": "n"}], "transitions": []}))
    done = invoke(world, "failed fixture writer", "workflow", "run", "--store", runs, "--run-id", FAILED, failing)
    check(done.returncode != 0, "the failing run succeeded")
    # Only a progress tick stores a receipt time (the usage-paired completion
    # carries none), so this provider outlives the first tick at the 3 s stall
    # window. A run that ends sooner has `unknown` activity.
    quick = (record / "plan-default").read_text()
    private_file(record / "plan-default", "delta a\nsleep 2\ndelta b\nsleep 2\ndelta c\nsleep 2\neffect\nresult ok\n")
    noko("workflow", "run", "--store", runs, "--run-id", MONITORED, "--max-steps", 4, "--deadline-ms", 60000,
         "--model", "m-1", "--stall-seconds", 3, "--max-replacements", 1, *grant, agent_plan("watched"))
    private_file(record / "plan-default", quick)
    for identity, name in ((PAUSED, "waiting"), (CANCELLED, "dropped")):
        path = private_file(world.base / f"{name}.json", json.dumps(question_plan(name)))
        done = invoke(world, "parked fixture writer", "workflow", "run", "--store", runs, "--run-id",
                      identity, *grant, path, timeout=120)
        check(b"pending_question" in done.stdout, f"run {identity}: pending question absent")
    noko("workflow", "cancel", "--store", runs, "--run-id", CANCELLED)
    driver = Path(world.binary).with_name("noko-driver")
    for identity, name, point in ((CREATED, "stopped-created", "after_create"),
                                  (RUNNING, "stopped-running", "after_dispatch")):
        path = private_file(world.base / f"{name}.json", json.dumps(base.literal(name)))
        done = subprocess.run([str(driver), "workflow", "run", "--store", str(runs), "--run-id", identity, str(path)],
                              env={**world.env, "RH_CRASH_POINT": point}, cwd=world.base,
                              stdin=subprocess.DEVNULL, capture_output=True, timeout=120)
        check(done.returncode == CRASH_EXIT, f"stop at {point}: wrong driver exit")
    return grant


def forget(runs, identity):
    """Remove both entries of one run from a synthetic store."""
    name = "%016x" % int(identity)
    for entry in (runs / f"h-{name}", runs / name):
        if entry.is_dir():
            shutil.rmtree(entry)
        else:
            entry.unlink()


def transplant(source, runs, identity):
    """Copy one run between synthetic stores with its private modes."""
    name = "%016x" % int(identity)
    for leaf in (f"h-{name}", name):
        entry = source / leaf
        if entry.is_dir():
            shutil.copytree(entry, runs / leaf)
        else:
            shutil.copy2(entry, runs / leaf)


def session_doc(field, identity, children=None):
    flag = "" if children is None else f", includeChildren: {str(children).lower()}"
    return f'{{ {field}(sessionId: "{identity}"{flag}) }}'


def field(server, name, identity, children=None, *, case):
    reply = server.query(session_doc(name, identity, children), case)
    check(list(reply) == ["data"], f"{case}: {name} did not return a complete success")
    value = object_of(reply["data"], case)
    check(list(value) == [name], f"{case}: unexpected data field")
    return object_of(value[name], case)


def refusal(server, document, case, code=None, forbidden=()):
    reply = server.query(document, case)
    no_data(reply, case)
    check(all(marker not in compact(reply) for marker in forbidden), f"{case}: private fixture in errors")
    if code == NOT_FOUND:
        same(reply, {"data": None, "errors": [{"message": "Session not found", "extensions": {"code": code}}]}, case)


def receipts(world: World, runs: Path, ids: tuple[str, ...]) -> dict[str, int]:
    revisions = {}
    for identity in ids:
        case = f"native receipt {identity}"
        done = invoke(world, case, "session", "progress", identity, "--store", runs)
        cli_result(done, 0, b"", case)
        receipt = decode_object(done.stdout, case)
        revision = uint(receipt.get("revision"), f"{case} revision")
        expected = {"revision": revision, "sessionId": identity, "terminal": True}
        check(done.stdout == compact(expected) + b"\n", f"{case}: wrong receipt bytes")
        revisions[identity] = revision
    return revisions


def refused_activity(world, runs, ids, diagnostic):
    for prefix in PREFIXES:
        for identity in ids:
            for mode in OUTPUTS:
                case = f"{prefix} activity refusal {identity} {mode[-1] if mode else 'default'}"
                done = invoke(world, case, prefix, "session-progress", identity, "--store", runs, *mode)
                cli_result(done, 1, diagnostic, case)


def activity_grammar(world, runs):
    bad = [("children", (identity, "--store", runs, "--include-children"))
           for identity in (*FAMILY, MONITORED)]
    bad += [("missing store", (PARENT,)), ("missing store value", (PARENT, "--store")),
            ("leading zero", ("09", "--store", runs)), ("jsonl", (PARENT, "--store", runs, "--output", "jsonl"))]
    for prefix in PREFIXES:
        for grammar, args in bad:
            case = f"{prefix} activity parser {grammar}"
            done = invoke(world, case, prefix, "session-progress", *args)
            cli_result(done, 2, USAGE_ERROR, case)


def snapshot_header(snapshot, identity, parent, root, case):
    same({key: snapshot.get(key) for key in ("parentSessionId", "rootSessionId", "sessionId", "status")},
         {"parentSessionId": parent, "rootSessionId": root, "sessionId": identity, "status": "completed"}, case)


def ordinary_projection(server, identity, parent, root, workflow, revision, steps, case):
    snapshot = field(server, "workflowSession", identity, case=case)
    snapshot_header(snapshot, identity, parent, root, case)
    same(list(snapshot), ["parentSessionId", "rootSessionId", "sessionId", "workflowId", "status",
                          "failureKind", "currentStepId", "revision", "executions", "metadata"],
         f"{case} snapshot keys")
    same([snapshot["workflowId"], snapshot["failureKind"], snapshot["currentStepId"], snapshot["revision"]],
         [workflow, None, None, str(revision)], f"{case} snapshot fields")
    metadata = object_of(snapshot["metadata"], f"{case} metadata")
    keys = ["revision", "effectiveStepBudget", "startMs", "deadlineMs", "monitored"]
    same(list(metadata), keys + (["lineageRevision"] if parent is not None else []), f"{case} metadata keys")
    same([metadata["revision"], metadata["monitored"]], [str(revision), False], f"{case} metadata revision and mode")
    decimal(metadata["startMs"], f"{case} startMs")
    decimal(metadata["deadlineMs"], f"{case} deadlineMs")
    if parent is not None:
        check(decimal(metadata["lineageRevision"], f"{case} lineageRevision") > 0,
              f"{case}: zero lineage revision")
    budget = uint(metadata["effectiveStepBudget"], f"{case} metadata budget")
    executions = snapshot["executions"]
    check(type(executions) is list, f"{case}: executions must be a list")
    same([object_of(execution, case).get("stepId") for execution in executions], list(steps), f"{case} steps")
    for execution in executions:
        same(list(execution), ["executionId", "stepId", "attempt", "status"], f"{case} execution keys")
        check(type(execution["executionId"]) is str and re.fullmatch(r"exec-[0-9]+-[0-9]+", execution["executionId"]),
              f"{case}: invalid execution ID")
        decimal(execution["attempt"], f"{case} execution attempt")
        same(execution["status"], "completed", f"{case} execution status")

    expected = dict.fromkeys(KEYS)
    expected.update(sessionId=identity, revision=str(revision), terminal="succeeded", status="completed",
                    parentSessionId=parent, workflowId=workflow, newExecutionCount=len(steps),
                    effectiveStepBudget=budget or None, gateVisitCounts={})
    for children in (None, False):
        digest = field(server, "sessionProgress", identity, children, case=case)
        same(digest, expected, f"{case} progress {'default' if children is None else 'false'}")
    return snapshot, digest


def tree(server, identity, case):
    return field(server, "sessionProgress", identity, True, case=case)


def check_tree(value, root, edges, case, *, digests=None, cut=None):
    """Check the expected ordered adjacency, with one visit per expected ID."""
    seen = []

    def visit(digest, children, identity):
        check(identity not in seen, f"{case}: duplicate visit")
        seen.append(identity)
        digest = object_of(digest, case)
        same(list(digest), KEYS, f"{case} {identity} digest keys")
        same(digest["sessionId"], identity, f"{case} {identity} digest ID")
        if digests is not None and identity in digests:
            same(digest, digests[identity], f"{case} {identity} standalone digest")
        expected = edges.get(identity, ())
        check(type(children) is list and len(children) == len(expected), f"{case} {identity}: wrong child count")
        for child, child_id in zip(children, expected):
            child = object_of(child, case)
            same(list(child), ["digest", "children", "truncatedChildren"], f"{case} {child_id} node keys")
            same(child["truncatedChildren"], child_id == cut, f"{case} {child_id} cut flag")
            check(object_of(child["digest"], case).get("parentSessionId") == identity,
                  f"{case} {child_id}: wrong parent")
            visit(child["digest"], child["children"], child_id)

    same(list(value), KEYS + ["children", "truncated"], f"{case} root keys")
    same(value["truncated"], cut is not None, f"{case} global cut")
    visit({key: value[key] for key in KEYS}, value["children"], root)
    return seen


def views(server: Server, revisions: dict[str, int]) -> dict[str, Object]:
    snapshots, digests, trees = {}, {}, {}
    for identity, parent, steps in ((PARENT, None, ("start", "draft", "a")),
                                    (CHILD, PARENT, ("a",)), (GRANDCHILD, CHILD, ("a",))):
        case = f"ordinary run {identity}"
        snapshot, digest = ordinary_projection(server, identity, parent, PARENT, "parent", revisions[identity], steps, case)
        if parent is not None:
            same(snapshot["metadata"]["lineageRevision"], str(revisions[parent]), f"{case} parent revision")
        snapshots[identity], digests[identity] = snapshot, digest
    edges = {PARENT: (CHILD,), CHILD: (GRANDCHILD,)}
    for index, identity in enumerate(FAMILY):
        case = f"ordinary tree {identity}"
        value = tree(server, identity, case)
        same(check_tree(value, identity, edges, case, digests=digests), list(FAMILY[index:]), f"{case} preorder")
        trees[identity] = value
    return {"snapshots": snapshots, "digests": digests, "trees": trees}


def bounded_age(age, before, after, started_ms, ended_ms, case):
    uint(age, f"{case} event age")
    check(max(0, before - ended_ms - 5) <= age <= after - started_ms + 5,
          f"{case}: event age outside fixture window")


def dotted_lines(value, prefix=""):
    for key, item in value.items():
        name = prefix + key
        if type(item) is dict:
            yield from dotted_lines(item, name + ".")
        else:
            yield f"{name}: {'null' if item is None else item}\n"


def monitored(world, runs, server, revision, started_ms, ended_ms):
    case = "monitored public progress"
    snapshot = field(server, "workflowSession", MONITORED, case=case)
    snapshot_header(snapshot, MONITORED, None, MONITORED, case)
    metadata = object_of(snapshot.get("metadata"), case)
    same([snapshot.get("revision"), metadata.get("revision"), metadata.get("monitored")],
         [str(revision), str(revision), True], f"{case} snapshot evidence")
    budget = uint(metadata.get("effectiveStepBudget"), f"{case} metadata budget")
    check(0 < budget <= 4, f"{case}: effective budget outside the requested limit")
    before = now_ms()
    progress = field(server, "sessionProgress", MONITORED, case=case)
    bounded_age(progress.get(AGE), before, now_ms(), started_ms, ended_ms, case)
    engine = object_of(progress.get("engine"), case)
    same(list(engine), ENGINE_KEYS, f"{case} engine keys")
    for key, count in engine.items():
        decimal(count, f"{case} {key}")
    expected = dict.fromkeys(KEYS)
    expected.update(sessionId=MONITORED, revision=str(revision), terminal="succeeded", status="completed", engine=engine,
                    workflowId="watched", newExecutionCount=2, effectiveStepBudget=budget, gateVisitCounts={})
    same(progress, {**expected, AGE: progress[AGE]}, case)

    activity = dict.fromkeys(KEYS)
    activity.update(sessionId=MONITORED, revision=str(revision), terminal="succeeded", status="succeeded", engine=engine)
    for prefix in PREFIXES:
        for mode in OUTPUTS:
            case = f"{prefix} monitored activity {mode[-1] if mode else 'default'}"
            before = now_ms()
            done = invoke(world, case, prefix, "session-progress", MONITORED, "--store", runs, *mode)
            after = now_ms()
            cli_result(done, 0, b"", case)
            if mode[-1:] == ("text",):
                age = re.search(rb"^latestBackendEventAgeMs: (0|[1-9][0-9]{0,19})\n", done.stdout, re.MULTILINE)
                check(age is not None, f"{case}: missing or malformed text age")
                value = int(age.group(1))
                want = "".join(dotted_lines({**activity, AGE: value})).encode()
            else:
                decoded = decode_object(done.stdout, case)
                value = decoded.get(AGE)
                want = compact({**activity, AGE: value}) + b"\n"
            bounded_age(value, before, after, started_ms, ended_ms, case)
            check(done.stdout == want, f"{case}: report differs from expected compatibility fields")
    return {"snapshot": snapshot, "activity": activity, "public": expected}


def descendant_progress(world: World, runs: Path, grant: list[str | Path],
                        started_ms: int, ended_ms: int) -> dict[str, Object]:
    first, old_token = None, None
    for case in ("same-session comparison", "same-session restart"):
        with unchanged(world, case, runs), Server(world, *grant) as server:
            if old_token is not None:
                check(server.token != old_token, f"{case}: bearer reused")
                stale = [*server.headers(bearer=False), f"Authorization: Bearer {old_token}"]
                with unchanged(world, "stale bearer denial", runs):
                    response = server.exchange(session_doc("sessionProgress", PARENT, True), case, stale)
                    refused_http(response, 401, "invalid_bearer", case)
            with unchanged(world, "native receipts", runs):
                revisions = receipts(world, runs, (*FAMILY, MONITORED))
            with unchanged(world, "activity parser and unmonitored denials", runs):
                refused_activity(world, runs, FAMILY, UNMONITORED)
                refused_activity(world, runs, ("99",), b"SESSION_NOT_FOUND\n")
                activity_grammar(world, runs)
            with unchanged(world, "ordinary family views", runs):
                found = {"receipts": revisions, **views(server, revisions)}
            with unchanged(world, "monitored activity and public progress", runs):
                found["monitored"] = monitored(world, runs, server, revisions[MONITORED], started_ms, ended_ms)
            if first is None:
                first, old_token = found, server.token
            else:
                same(found, first, case)
            server.stop()
        print(f"ok {case}", flush=True)
    return first


def write_run(world, runs, identity, plan, case, *grant):
    done = invoke(world, case, "workflow", "run", "--store", runs, "--run-id", identity, *grant, plan, timeout=120)
    check(done.returncode == 0, f"{case}: workflow run failed")


def write_rerun(world, runs, parent, child, grant, case):
    done = invoke(world, case, "workflow", "rerun", "--store", runs, "--run-id", child, "--from-run", parent,
                  "--from-step", "a", *grant, timeout=120)
    check(done.returncode == 0, f"{case}: workflow rerun failed")


def copied_store(world, runs, name):
    return shutil.copytree(runs, world.base / name, symlinks=True)


def isolation(world, runs, agent_grant, baseline):
    case = "descendant isolation"
    outside = private_dir(world.base / "outside")
    foreign_id, marker = "77", "outside-family"
    plan = json.loads((world.base / "parent.json").read_bytes())
    plan["id"] = marker
    path = private_file(world.base / "outside.json", compact(plan))
    before_a = inventory(runs)
    write_run(world, outside, PARENT, path, case, *agent_grant)
    write_rerun(world, outside, PARENT, foreign_id, agent_grant, case)
    check(inventory(runs) == before_a, f"{case}: outside writer changed the original store")
    document = session_doc("sessionProgress", PARENT, True)
    with unchanged(world, case, runs, outside), Server(world, base.PUBLIC, "--graphql-runs", outside) as server:
        revisions = receipts(world, outside, (PARENT, foreign_id))
        digests = {}
        for identity, parent, steps in ((PARENT, None, ("start", "draft", "a")), (foreign_id, PARENT, ("a",))):
            _, digests[identity] = ordinary_projection(server, identity, parent, PARENT, marker,
                                                       revisions[identity], steps, case)
        check_tree(tree(server, PARENT, case), PARENT, {PARENT: (foreign_id,)}, case, digests=digests)
        server.stop()

    with unchanged(world, case, runs, outside), Server(world, base.PUBLIC, "--graphql-runs", runs) as server:
        with unchanged(world, "tree transport denial", runs, outside):
            no_bearer = server.headers(bearer=False)
            wrong = "0" * 64 if server.token != "0" * 64 else "1" * 64
            for label, headers in (("missing bearer", no_bearer),
                                   ("wrong bearer", [*no_bearer, f"Authorization: Bearer {wrong}"])):
                refused_http(server.exchange(document, label, headers), 401, "invalid_bearer", label)
            foreign_origin = [*server.headers(), "Origin: http://example.test"]
            refused_http(server.exchange(document, case, foreign_origin), 403, "invalid_origin", "foreign origin")
        for name, children in (("workflowSession", None), ("sessionProgress", None), ("sessionProgress", True)):
            refusal(server, session_doc(name, foreign_id, children), case, NOT_FOUND, (marker.encode(),))
        same(tree(server, PARENT, case), baseline, case)
        server.stop()

    with unchanged(world, "no runs grant", runs, outside), Server(world, base.PUBLIC) as server:
        refusal(server, document, "no runs grant", forbidden=(marker.encode(),))
        server.stop()
    with unchanged(world, case, runs, outside), Server(world, base.PUBLIC, "--graphql-runs", runs) as server:
        same(tree(server, PARENT, case), baseline, "authorized after missing grant")
        server.stop()

    damaged = copied_store(world, runs, "linked-candidate")
    before = inventory(damaged)
    # The unrelated failed run still has its other half, and the root pair is intact.
    half = damaged / f"h-{int(FAILED):016x}"
    saved = world.base / "candidate-half"
    half.rename(saved)
    half.symlink_to(outside / f"h-{int(foreign_id):016x}")
    with unchanged(world, "candidate link", runs, outside, damaged), Server(
            world, base.PUBLIC, "--graphql-runs", damaged) as server:
        root = field(server, "sessionProgress", PARENT, case="candidate link intact root")
        same(root, {key: baseline[key] for key in KEYS}, "candidate link intact root")
        refusal(server, document, "candidate link", forbidden=(marker.encode(),))
        server.stop()
    half.unlink()
    saved.rename(half)
    check(inventory(damaged) == before, "candidate link: restoration mismatch")
    with unchanged(world, case, runs, outside, damaged), Server(world, base.PUBLIC, "--graphql-runs", damaged) as server:
        same(tree(server, PARENT, case), baseline, "candidate link recovery")
        server.stop()
    print(f"ok {case}", flush=True)


def sibling_order(world, runs, grant, baseline):
    case = "sibling start order"
    siblings = copied_store(world, runs, "siblings")
    sibling = "6"
    start = decimal(baseline["snapshots"][CHILD]["metadata"]["startMs"], case)
    write_rerun(world, siblings, PARENT, sibling, grant, case)
    with unchanged(world, case, runs, siblings), Server(world, base.PUBLIC, "--graphql-runs", siblings) as server:
        revision = receipts(world, siblings, (sibling,))[sibling]
        snapshot, digest = ordinary_projection(server, sibling, PARENT, PARENT, "parent", revision, ("a",), case)
        check(decimal(snapshot["metadata"]["startMs"], case) > start and int(sibling) < int(CHILD),
              f"{case}: fixture must have later start and lower ID")
        digests = {**baseline["digests"], sibling: digest}
        found = check_tree(tree(server, PARENT, case), PARENT, {PARENT: (CHILD, sibling), CHILD: (GRANDCHILD,)},
                           case, digests=digests)
        same(found, [*FAMILY, sibling], f"{case} preorder")
        server.stop()
    print(f"ok {case}", flush=True)


def inline_family(world, runs, baseline):
    case = "inline family refusal"
    inline = private_dir(world.base / "inline")
    mixed = copied_store(world, runs, "mixed-inline")
    forget(mixed, FAILED)

    def step(name, target):
        return {"fromStepId": name, "target": {"kind": "local", "toStepId": target}}

    def plan(identity):
        # Match tests/graphql_session_snapshot/check.py's family documents.
        return {"format": "noko-local-v1", "id": identity, "entryStepId": "start",
                "nodes": [{"id": "seed", "kind": "literal", "text": "CANARY-SNAPSHOT-PROMPT-51c2"},
                          {"id": "last", "kind": "pass"}],
                "steps": [{"id": "start", "nodeId": "seed"}, {"id": "end", "nodeId": "last"}],
                "transitions": [step("start", "end")]}

    parent, child = plan("parent"), plan("child")
    parent["steps"].append({"id": "after", "nodeId": "last"})
    parent["transitions"].append(step("end", "after"))
    child["entryStepId"], child["transitions"] = "end", [step("end", "start")]
    documents = private_dir(world.base / "inline-documents")
    paths = [private_file(documents / f"{doc['id']}.json", json.dumps(doc)) for doc in (parent, child)]
    expected = {"parentSessionId": None, "rootSessionId": FAILED, "sessionId": FAILED, "status": "completed"}

    def write_family(store, label):
        done = invoke(world, label, "workflow", "run-child", "--store", store, "--run-id", FAILED, "--max-steps", 6,
                      *paths, timeout=120)
        check(done.returncode == 0, f"{label}: run-child fixture failed with exit {done.returncode}")

    def base_snapshot(store, label):
        done = invoke(world, label, "graphql", "session", FAILED, "--store", store)
        cli_result(done, 0, b"", label)
        check(done.stdout == compact(expected) + b"\n", f"{label}: wrong snapshot bytes")

    write_family(inline, case)
    with unchanged(world, case, runs, inline, mixed), Server(world, base.PUBLIC, "--graphql-runs", inline) as server:
        base_snapshot(inline, "isolated inline base snapshot")
        snapshot = field(server, "workflowSession", FAILED, case=case)
        same(snapshot, expected, case)
        # Inline runs carry fbind/frcpt rather than the ordinary monitored binding.
        refused_activity(world, inline, (FAILED,), b"SESSION_STORE_ERROR MISSING\n")
        for children in (None, False, True):
            refusal(server, session_doc("sessionProgress", FAILED, children), case)
        refusal(server, session_doc("sessionHealth", FAILED), case)
        server.stop()

    before = inventory(mixed)
    with unchanged(world, "mixed store before inline insertion", runs, inline, mixed), Server(
            world, base.PUBLIC, "--graphql-runs", mixed) as server:
        listed = data(server.query("{ workflowSessions(limit: 64) }", "mixed store before inline insertion"))
        same(tree(server, PARENT, "mixed store before inline insertion"), baseline["trees"][PARENT], case)
        server.stop()
    # A family binding pins its store inode, so write the family in this root.
    write_family(mixed, "mixed inline family")
    with unchanged(world, case, runs, inline, mixed), Server(world, base.PUBLIC, "--graphql-runs", mixed) as server:
        base_snapshot(mixed, "mixed inline base snapshot")
        for identity in FAMILY:
            same(field(server, "workflowSession", identity, case=case), baseline["snapshots"][identity], case)
            same(field(server, "sessionProgress", identity, case=case), baseline["digests"][identity], case)
        same(field(server, "workflowSession", FAILED, case=case), snapshot, case)
        refusal(server, "{ workflowSessions }", case)
        refusal(server, session_doc("sessionProgress", PARENT, True), case)
        server.stop()
    forget(mixed, FAILED)
    check(inventory(mixed) == before, f"{case}: removal changed the ordinary store")
    with unchanged(world, case, runs, inline, mixed), Server(world, base.PUBLIC, "--graphql-runs", mixed) as server:
        same(data(server.query("{ workflowSessions(limit: 64) }", "inline removal recovery")), listed,
             "inline removal list recovery")
        same(tree(server, PARENT, case), baseline["trees"][PARENT], "inline removal recovery")
        server.stop()
    print(f"ok {case}", flush=True)


def depth_bound(world, grant):
    runs = private_dir(world.base / "depth")
    plan = world.base / "parent.json"
    ids = tuple(str(number) for number in range(100, 166))
    root, leaf, extra = ids[0], ids[-2], ids[-1]
    prefix = ids[:-1]
    edges = {parent: (child,) for parent, child in zip(prefix, prefix[1:])}
    # The writer has a separate, smaller ancestry bound. Produce each edge
    # locally, then use the intact confirmed child pair as in lineage_cycle.
    for index, (parent, child) in enumerate(zip(ids, ids[1:]), 1):
        side = private_dir(world.base / f"depth-edge-{index}")
        case = f"depth writer edge {index}"
        write_run(world, side, parent, plan, case, *grant)
        write_rerun(world, side, parent, child, grant, case)
        if parent == root:
            transplant(side, runs, root)
        if child != extra:
            transplant(side, runs, child)

    def wire(server, case, cut=None):
        snapshot = field(server, "workflowSession", leaf, case=f"{case} direct snapshot")
        snapshot_header(snapshot, leaf, prefix[-2], root, case)
        digest = field(server, "sessionProgress", leaf, case=f"{case} direct progress")
        same([digest.get("revision"), digest.get("parentSessionId"), digest.get("terminal"), digest.get("status")],
             [snapshot.get("revision"), prefix[-2], "succeeded", "completed"], f"{case} direct ancestry")
        value = tree(server, root, f"{case} tree wire projection")
        same(check_tree(value, root, edges, case, digests={leaf: digest}, cut=cut), list(prefix), f"{case} preorder")
        return {"snapshot": snapshot, "tree": value}

    clean = inventory(runs)
    case = "depth 64 edges"
    with unchanged(world, case, runs), Server(world, base.PUBLIC, "--graphql-runs", runs) as server:
        first = wire(server, case)
        server.stop()
    print(f"ok {case}", flush=True)

    transplant(side, runs, extra)
    expected_cut = deepcopy(first)
    expected_cut["tree"]["truncated"] = True
    last = expected_cut["tree"]
    for _ in range(64):
        last = last["children"][0]
    last["truncatedChildren"] = True
    cut_result, old_token = None, None
    for case in ("depth 65 edges", "depth 65 restart"):
        with unchanged(world, case, runs), Server(world, base.PUBLIC, "--graphql-runs", runs) as server:
            if old_token is not None:
                check(server.token != old_token, f"{case}: bearer reused")
            found = wire(server, case, cut=leaf)
            same(found, expected_cut, f"{case} unchanged prefix")
            for name, children in (("workflowSession", None), ("sessionProgress", None), ("sessionProgress", True)):
                refusal(server, session_doc(name, extra, children), f"{case} over-depth direct read")
            if cut_result is None:
                cut_result, old_token = found, server.token
            else:
                same(found, cut_result, case)
            server.stop()
        print(f"ok {case}", flush=True)
    forget(runs, extra)
    check(inventory(runs) == clean, "depth recovery: removal changed the prefix store")
    with unchanged(world, "depth recovery", runs), Server(world, base.PUBLIC, "--graphql-runs", runs) as server:
        same(wire(server, "depth recovery"), first, "depth recovery")
        server.stop()
    print("ok depth recovery", flush=True)


def capacity_bound(world):
    runs = private_dir(world.base / "capacity")
    plan = private_file(world.base / "capacity.json", compact(base.literal("capacity")))
    root = "1"
    for number in range(1, 257):
        write_run(world, runs, str(number), plan, f"capacity writer {number}")
    serve = (base.PUBLIC, "--graphql-runs", runs)
    with unchanged(world, "capacity 256", runs), Server(world, *serve) as server:
        revision = receipts(world, runs, (root,))[root]
        _, digest = ordinary_projection(server, root, None, root, "capacity", revision, ("s",), "capacity 256")
        single = tree(server, root, "capacity 256")
        check_tree(single, root, {}, "capacity 256", digests={root: digest})
        server.stop()
    print("ok capacity 256", flush=True)
    before = inventory(runs)
    write_run(world, runs, "257", plan, "capacity writer 257")
    with unchanged(world, "capacity 257", runs), Server(world, *serve) as server:
        extra = field(server, "workflowSession", "257", case="capacity 257 direct snapshot")
        snapshot_header(extra, "257", None, "257", "capacity 257 direct snapshot")
        same(field(server, "sessionProgress", root, case="capacity 257 direct root"), digest, "capacity 257 direct root")
        refusal(server, session_doc("sessionProgress", root, True), "capacity 257 scan refusal")
        server.stop()
    forget(runs, "257")
    check(inventory(runs) == before, "capacity recovery: removal changed the store")
    with unchanged(world, "capacity recovery", runs), Server(world, *serve) as server:
        same(tree(server, root, "capacity recovery"), single, "capacity recovery")
        server.stop()
    print("ok capacity 257 refusal and recovery", flush=True)


def lineage_cycle(world, runs, grant, baseline):
    """A missing ancestor, then a two-run cycle, are both refused.

    The writer cannot rerun from a run whose parent is gone, so each half of the
    cycle is written by the real CLI in its own side store and then moved into
    the store."""
    def direct_reads(identity):
        return (session_doc("workflowSession", identity), session_doc("sessionProgress", identity),
                session_doc("sessionProgress", identity, True))

    serve = [base.PUBLIC, "--graphql-runs", runs]
    saved = private_dir(world.base / "cycle-original")
    before = inventory(runs)
    for identity in (CHILD, GRANDCHILD):
        transplant(runs, saved, identity)
    forget(runs, CHILD)
    with unchanged(world, "missing ancestor", runs, saved), Server(world, *serve) as server:
        for document in direct_reads(GRANDCHILD):
            refusal(server, document, "missing ancestor")
        check_tree(tree(server, PARENT, "missing ancestor disconnected tree"), PARENT, {}, "missing ancestor",
                   digests=baseline["digests"])
        server.stop()

    halves = []
    for side_name, above, below in (("side-a", CHILD, GRANDCHILD), ("side-b", GRANDCHILD, CHILD)):
        side = private_dir(world.base / side_name)
        write_run(world, side, above, world.base / "parent.json", side_name, *grant)
        write_rerun(world, side, above, below, grant, side_name)
        halves.append((side, below))
    forget(runs, GRANDCHILD)
    for side, identity in halves:
        transplant(side, runs, identity)

    with unchanged(world, "lineage cycle", runs, saved), Server(world, *serve) as server:
        # Both members are confirmed runs, so the refusals below are the cycle.
        listed = data(server.query("{ workflowSessions(limit: 64) }"))["workflowSessions"]
        check({CHILD, GRANDCHILD} <= {r["sessionId"] for r in listed}, "cycle members missing from list")
        for document in (*direct_reads(GRANDCHILD), *direct_reads(CHILD)):
            refusal(server, document, "cyclic ancestry")
        root = tree(server, PARENT, "cyclic ancestry disconnected tree")
        check(root["children"] == [], "cycle reached the root tree")
        check_tree(root, PARENT, {}, "lineage cycle", digests=baseline["digests"])
        server.stop()
    for identity in (CHILD, GRANDCHILD):
        forget(runs, identity)
        transplant(saved, runs, identity)
    check(inventory(runs) == before, "lineage cycle: restoration mismatch")
    with unchanged(world, "lineage recovery", runs, saved), Server(world, *serve) as server:
        same(views(server, baseline["receipts"]), {key: baseline[key] for key in ("snapshots", "digests", "trees")},
             "lineage recovery")
        server.stop()
    print("ok missing and cyclic ancestry recovery", flush=True)


def reads(server, world):
    listed = data(server.query("{ workflowSessions(limit: 64) }"))["workflowSessions"]
    every = {PARENT, FAILED, MONITORED, CHILD, GRANDCHILD, PAUSED, CANCELLED, CREATED, RUNNING}
    check({r["sessionId"] for r in listed} == every and len(listed) == len(every), "wrong list membership")
    got = data(server.query(
        """{ done: workflowSessions(status: "completed") bad: workflowSessions(status: "failed")
             open: workflowSessions(status: "nonterminal") named: workflowSessions(workflow: "watched")
             head: workflowSessions(limit: 2) }"""))
    check(got["done"] == [r for r in listed if r["status"] == "completed"], "wrong completed filter")
    check([r["sessionId"] for r in got["bad"]] == [FAILED]
          and got["open"] == [r for r in listed if r["status"] in OPEN]
          and {r["sessionId"] for r in got["open"]} == {PAUSED, CREATED, RUNNING}, "wrong failed or open filter")
    check([r["sessionId"] for r in got["named"]] == [MONITORED] and got["head"] == listed[:2], "wrong workflow or limit filter")

    states = data(server.query(
        """{ paused: workflowSessions(status: "paused") suspended: workflowSessions(status: "suspended")
             cancelled: workflowSessions(status: "cancelled") running: workflowSessions(status: "running")
             created: workflowSessions(status: "created") none: workflowSessions(limit: 0) }"""))
    ids = {name: [r["sessionId"] for r in found] for name, found in states.items()}
    check(ids == {"paused": [PAUSED], "suspended": [PAUSED], "cancelled": [CANCELLED], "running": [RUNNING],
                  "created": [CREATED], "none": []}, "wrong state filters")
    live = data(server.query(f"""{{ made: workflowSession(sessionId: "{CREATED}")
                                  going: workflowSession(sessionId: "{RUNNING}")
                                  p: sessionProgress(sessionId: "{RUNNING}") }}"""))
    check(live["made"]["status"] == "created" and live["made"]["executions"] == [], "wrong created snapshot")
    check(live["going"]["status"] == "running" and live["going"]["currentStepId"] == "s"
          and [e["status"] for e in live["going"]["executions"]] == ["running"], "wrong running snapshot")
    check(live["p"]["status"] == "running" and live["p"]["terminal"] is None, "wrong running progress")
    states = data(server.query(f"""{{ parked: workflowSession(sessionId: "{PAUSED}")
                                    dropped: workflowSession(sessionId: "{CANCELLED}") }}"""))
    parked, dropped = states["parked"], states["dropped"]
    check(parked["status"] == "paused" and parked["failureKind"] is None and parked["currentStepId"] is not None,
          "wrong paused snapshot")
    check(dropped["status"] == "cancelled" and dropped["failureKind"] == "cancelled"
          and dropped["currentStepId"] is None, "wrong cancelled snapshot")

    got = data(server.query(
        f"""{{ child: workflowSession(sessionId: "{GRANDCHILD}") failed: workflowSession(sessionId: "{FAILED}")
              p: sessionProgress(sessionId: "{PARENT}") m: sessionHealth(sessionId: "{MONITORED}") }}"""))
    child = got["child"]
    check(list(child)[:3] == ["parentSessionId", "rootSessionId", "sessionId"], "wrong snapshot key order")
    check(child["parentSessionId"] == CHILD and child["rootSessionId"] == PARENT and child["workflowId"] == "parent"
          and child["status"] == "completed" and child["currentStepId"] is None, "wrong grandchild lineage")
    check([e["stepId"] for e in child["executions"]] == ["a"], "wrong derived executions")
    check(child["metadata"]["monitored"] is False and "lineageRevision" in child["metadata"], "wrong derived metadata")
    check(got["failed"]["status"] == "failed" and got["failed"]["failureKind"] == "adapterFailure",
          "wrong failed snapshot")
    check(list(got["p"]) == KEYS and got["p"]["engine"] is None and got["p"]["newExecutionCount"] == 3,
          "wrong ordinary progress")
    health = got["m"]
    check(health["backendActivity"] in ("active", "quiet") and health["progress"]["engine"] is not None
          and list(health["progress"]) == KEYS, "wrong monitored health")

    tree = data(server.query(f'{{ sessionProgress(sessionId: "{PARENT}", includeChildren: true) }}'))["sessionProgress"]
    check(tree["truncated"] is False and [c["digest"]["sessionId"] for c in tree["children"]] == [CHILD], "wrong tree children or cut")
    nested = tree["children"][0]
    check(nested["truncatedChildren"] is False
          and [c["digest"]["sessionId"] for c in nested["children"]] == [GRANDCHILD], "wrong nested children or cut")

    text = json.dumps([listed, got, tree])
    check(str(world.base) not in text and "SENTINEL" not in text, "a private value reached a session field")

    for document in ('{ workflowSessions(status: "Completed") }', '{ workflowSessions(status: "") }',
                     '{ workflowSessions(limit: 65) }', '{ workflowSession(sessionId: "07") }',
                     '{ sessionProgress(sessionId: "99") }', f'{{ sessionHealth(sessionId: "{PARENT}") }}'):
        no_data(server.query(document))
    reply = server.query('{ workflowSession(sessionId: "99") }')
    no_data(reply)
    check(reply["errors"][0]["extensions"]["code"] == NOT_FOUND, "wrong missing run error")
    return listed


def session_cases(world):
    runs = private_dir(world.base / "runs")
    started_ms = now_ms()
    agent_grant = build_runs(world, runs)
    ended_ms = now_ms()
    grant = [base.PUBLIC, "--graphql-runs", runs]
    with unchanged(world, "existing clean reads", runs), Server(world, *grant) as server:
        first = reads(server, world)
        refused = server.exchange("{ workflowSessions }", "list without bearer", server.headers(bearer=False))
        refused_http(refused, 401, "invalid_bearer", "list without bearer")
        foreign = server.exchange("{ workflowSessions }", "foreign origin list",
                                  [*server.headers(), "Origin: http://example.test"])
        refused_http(foreign, 403, "invalid_origin", "foreign origin list")
        server.stop()

    baseline = descendant_progress(world, runs, grant, started_ms, ended_ms)

    # A corrupt receipt fails closed and the restored bytes recover.
    receipt = runs / ("h-%016x" % int(CHILD)) / "receipt"
    original = receipt.read_bytes()
    before = inventory(runs)
    private_file(receipt, original[:-1] + bytes([original[-1] ^ 1]))
    with Server(world, *grant) as server:
        with unchanged(world, "corrupt receipt", runs):
            for document in ("{ workflowSessions }", session_doc("workflowSession", GRANDCHILD),
                             session_doc("sessionProgress", PARENT, True)):
                refusal(server, document, "corrupt receipt")
        private_file(receipt, original)
        check(inventory(runs) == before, "corrupt receipt: restoration mismatch")
        with unchanged(world, "same-host receipt recovery", runs):
            check(data(server.query("{ workflowSessions(limit: 64) }"))["workflowSessions"] == first, "no recovery")
            same(tree(server, PARENT, "same-host receipt recovery"), baseline["trees"][PARENT], "same-host receipt recovery")
        server.stop()
    with unchanged(world, "restarted receipt recovery", runs), Server(world, *grant) as server:
        same(tree(server, PARENT, "restarted receipt recovery"), baseline["trees"][PARENT], "restarted receipt recovery")
        server.stop()
    print("ok corrupt receipt recovery", flush=True)

    # Without the run grant no session field exists.
    with unchanged(world, "list without runs grant", runs), Server(world, base.PUBLIC) as server:
        no_data(server.query("{ workflowSessions }"))
        server.stop()

    lineage_cycle(world, runs, agent_grant, baseline)
    isolation(world, runs, agent_grant, baseline["trees"][PARENT])
    sibling_order(world, runs, agent_grant, baseline)
    inline_family(world, runs, baseline)
    depth_bound(world, agent_grant)
    capacity_bound(world)


def sessions(work, binary):
    world = World(work, binary, "public-sessions")
    try:
        session_cases(world)
    finally:
        shutil.rmtree(world.base)


def main():
    work = Path(sys.argv[1]).resolve(strict=True)
    check(len(sys.argv) >= 3, "usage: cli.py WORK BINARY [BINARY ...]")
    mask = os.umask(0o077)
    try:
        for binary in sys.argv[2:]:
            mode = Path(binary).parent.name
            print(f"sessions mode {mode}", flush=True)
            sessions(work, binary)
            print("ok sessions", mode, flush=True)
    finally:
        os.umask(mask)


if __name__ == "__main__":
    try:
        main()
    except AssertionError as error:
        sys.exit(str(error))
    except Exception as error:
        sys.exit(f"session fixture failed: {type(error).__name__}")
