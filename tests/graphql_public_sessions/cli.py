"""Loopback acceptance of the public GraphQL session reads.

Every case uses a private HOME below the work directory, runs written through
the real `noko` CLI or its crash-point driver build beside it, a synthetic
local provider and IPv4 loopback only. The process helpers are those of the
public dispatch acceptance.
"""
import importlib.util
import json
from pathlib import Path
import shutil
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[2]


def load(name, relative):
    spec = importlib.util.spec_from_file_location(name, ROOT / relative)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


base = load("graphql_dispatch_cli", "tests/graphql_dispatch/cli.py")
check, private_dir, private_file = base.check, base.private_dir, base.private_file
World, Server, no_data, data = base.World, base.Server, base.no_data, base.data

PARENT, FAILED, MONITORED, CHILD, GRANDCHILD = "7", "8", "9", "10", "11"
PAUSED, CANCELLED = "12", "13"
CREATED, RUNNING = "14", "15"
OPEN = ("created", "running", "paused")
CRASH_EXIT = 42
NOT_FOUND = "SESSION_NOT_FOUND"
KEYS = ["sessionId", "revision", "terminal", "status", "engine", "latestBackendEventAgeMs", "parentSessionId",
        "workflowId", "previousStatus", "failureKind", "currentStep", "currentStage", "newExecutionCount",
        "effectiveStepBudget", "gateVisitCounts", "activeBackend", "createdAt", "updatedAt"]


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
        done = world.run(*args, timeout=120)
        check(done.returncode == 0, f"{args[:3]}: {done.returncode} {done.stderr!r}")

    # A rerun carries only accepted agent bytes, so `a` must follow an agent step.
    noko("workflow", "run", "--store", runs, "--run-id", PARENT, *grant, agent_plan("parent", ("draft", "a")))
    noko("workflow", "rerun", "--store", runs, "--run-id", CHILD, "--from-run", PARENT, "--from-step", "a", *grant)
    noko("workflow", "rerun", "--store", runs, "--run-id", GRANDCHILD, "--from-run", CHILD, "--from-step", "a", *grant)
    failing = private_file(world.base / "failing.json", json.dumps({
        "format": "noko-local-v1", "id": "failing", "entryStepId": "s", "nodes": [{"id": "n", "kind": "fail"}],
        "steps": [{"id": "s", "nodeId": "n"}], "transitions": []}))
    done = world.run("workflow", "run", "--store", runs, "--run-id", FAILED, failing)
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
        done = world.run("workflow", "run", "--store", runs, "--run-id", identity, *grant, path, timeout=120)
        check(b"pending_question" in done.stdout, f"run {identity} parks: {done.returncode} {done.stderr!r}")
    noko("workflow", "cancel", "--store", runs, "--run-id", CANCELLED)
    driver = Path(world.binary).with_name("noko-driver")
    for identity, name, point in ((CREATED, "stopped-created", "after_create"),
                                  (RUNNING, "stopped-running", "after_dispatch")):
        path = private_file(world.base / f"{name}.json", json.dumps(base.literal(name)))
        done = subprocess.run([str(driver), "workflow", "run", "--store", str(runs), "--run-id", identity, str(path)],
                              env={**world.env, "RH_CRASH_POINT": point}, cwd=world.base,
                              stdin=subprocess.DEVNULL, capture_output=True, timeout=120)
        check(done.returncode == CRASH_EXIT, f"stop at {point}: {done.returncode} {done.stderr!r}")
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


def lineage_cycle(world, runs, grant):
    """A missing ancestor, then a two-run cycle, are both refused.

    The writer cannot rerun from a run whose parent is gone, so each half of the
    cycle is written by the real CLI in its own side store and then moved into
    the store."""
    refused = (f'{{ workflowSession(sessionId: "{GRANDCHILD}") }}',
               f'{{ sessionProgress(sessionId: "{GRANDCHILD}") }}',
               f'{{ sessionProgress(sessionId: "{GRANDCHILD}", includeChildren: true) }}')
    serve = [base.PUBLIC, "--graphql-runs", runs]
    forget(runs, CHILD)
    with Server(world, *serve) as server:
        for document in refused:
            no_data(server.query(document))
        server.stop()

    halves = []
    for side_name, above, below in (("side-a", CHILD, GRANDCHILD), ("side-b", GRANDCHILD, CHILD)):
        side = private_dir(world.base / side_name)
        for args in (("run", "--store", side, "--run-id", above, *grant, world.base / "parent.json"),
                     ("rerun", "--store", side, "--run-id", below, "--from-run", above, "--from-step", "a", *grant)):
            done = world.run("workflow", *args, timeout=120)
            check(done.returncode == 0, f"{side_name} {args[0]}: {done.returncode} {done.stderr!r}")
        halves.append((side, below))
    forget(runs, GRANDCHILD)
    for side, identity in halves:
        transplant(side, runs, identity)

    with Server(world, *serve) as server:
        # Both members are confirmed runs, so the refusals below are the cycle.
        listed = data(server.query("{ workflowSessions(limit: 64) }"))["workflowSessions"]
        check({CHILD, GRANDCHILD} <= {r["sessionId"] for r in listed}, f"cycle members {listed}")
        for document in (*refused, f'{{ workflowSession(sessionId: "{CHILD}") }}'):
            no_data(server.query(document))
        root = data(server.query(f'{{ sessionProgress(sessionId: "{PARENT}", includeChildren: true) }}'))
        check(root["sessionProgress"]["children"] == [], f"cycle reached the root tree {root}")
        server.stop()


def reads(server, world):
    listed = data(server.query("{ workflowSessions(limit: 64) }"))["workflowSessions"]
    every = {PARENT, FAILED, MONITORED, CHILD, GRANDCHILD, PAUSED, CANCELLED, CREATED, RUNNING}
    check({r["sessionId"] for r in listed} == every, f"list {listed}")
    got = data(server.query(
        """{ done: workflowSessions(status: "completed") bad: workflowSessions(status: "failed")
             open: workflowSessions(status: "nonterminal") named: workflowSessions(workflow: "watched")
             head: workflowSessions(limit: 2) }"""))
    check(got["done"] == [r for r in listed if r["status"] == "completed"], f"completed {got['done']}")
    check([r["sessionId"] for r in got["bad"]] == [FAILED]
          and got["open"] == [r for r in listed if r["status"] in OPEN]
          and {r["sessionId"] for r in got["open"]} == {PAUSED, CREATED, RUNNING}, f"failed or open {got}")
    check([r["sessionId"] for r in got["named"]] == [MONITORED] and got["head"] == listed[:2], f"filter {got}")

    states = data(server.query(
        """{ paused: workflowSessions(status: "paused") suspended: workflowSessions(status: "suspended")
             cancelled: workflowSessions(status: "cancelled") running: workflowSessions(status: "running")
             created: workflowSessions(status: "created") none: workflowSessions(limit: 0) }"""))
    ids = {name: [r["sessionId"] for r in found] for name, found in states.items()}
    check(ids == {"paused": [PAUSED], "suspended": [PAUSED], "cancelled": [CANCELLED], "running": [RUNNING],
                  "created": [CREATED], "none": []}, f"state filters {ids}")
    live = data(server.query(f"""{{ made: workflowSession(sessionId: "{CREATED}")
                                  going: workflowSession(sessionId: "{RUNNING}")
                                  p: sessionProgress(sessionId: "{RUNNING}") }}"""))
    check(live["made"]["status"] == "created" and live["made"]["executions"] == [], f"created {live['made']}")
    check(live["going"]["status"] == "running" and live["going"]["currentStepId"] == "s"
          and [e["status"] for e in live["going"]["executions"]] == ["running"], f"running {live['going']}")
    check(live["p"]["status"] == "running" and live["p"]["terminal"] is None, f"running progress {live['p']}")
    states = data(server.query(f"""{{ parked: workflowSession(sessionId: "{PAUSED}")
                                    dropped: workflowSession(sessionId: "{CANCELLED}") }}"""))
    parked, dropped = states["parked"], states["dropped"]
    check(parked["status"] == "paused" and parked["failureKind"] is None and parked["currentStepId"] is not None,
          f"paused snapshot {parked}")
    check(dropped["status"] == "cancelled" and dropped["failureKind"] == "cancelled"
          and dropped["currentStepId"] is None, f"cancelled snapshot {dropped}")

    got = data(server.query(
        f"""{{ child: workflowSession(sessionId: "{GRANDCHILD}") failed: workflowSession(sessionId: "{FAILED}")
              p: sessionProgress(sessionId: "{PARENT}") m: sessionHealth(sessionId: "{MONITORED}") }}"""))
    child = got["child"]
    check(list(child)[:3] == ["parentSessionId", "rootSessionId", "sessionId"], f"key order {list(child)}")
    check(child["parentSessionId"] == CHILD and child["rootSessionId"] == PARENT and child["workflowId"] == "parent"
          and child["status"] == "completed" and child["currentStepId"] is None, f"lineage {child}")
    check([e["stepId"] for e in child["executions"]] == ["a"], f"derived executions {child['executions']}")
    check(child["metadata"]["monitored"] is False and "lineageRevision" in child["metadata"], f"metadata {child}")
    check(got["failed"]["status"] == "failed" and got["failed"]["failureKind"] == "adapterFailure",
          f"failed snapshot {got['failed']}")
    check(list(got["p"]) == KEYS and got["p"]["engine"] is None and got["p"]["newExecutionCount"] == 3,
          f"progress {got['p']}")
    health = got["m"]
    check(health["backendActivity"] in ("active", "quiet") and health["progress"]["engine"] is not None
          and list(health["progress"]) == KEYS, f"health {health}")

    tree = data(server.query(f'{{ sessionProgress(sessionId: "{PARENT}", includeChildren: true) }}'))["sessionProgress"]
    check(tree["truncated"] is False and [c["digest"]["sessionId"] for c in tree["children"]] == [CHILD], f"tree {tree}")
    nested = tree["children"][0]
    check(nested["truncatedChildren"] is False
          and [c["digest"]["sessionId"] for c in nested["children"]] == [GRANDCHILD], f"nested {nested}")

    text = json.dumps([listed, got, tree])
    check(str(world.base) not in text and "SENTINEL" not in text, "a private value reached a session field")

    for document in ('{ workflowSessions(status: "Completed") }', '{ workflowSessions(status: "") }',
                     '{ workflowSessions(limit: 65) }', '{ workflowSession(sessionId: "07") }',
                     '{ sessionProgress(sessionId: "99") }', f'{{ sessionHealth(sessionId: "{PARENT}") }}'):
        no_data(server.query(document))
    reply = server.query('{ workflowSession(sessionId: "99") }')
    no_data(reply)
    check(reply["errors"][0]["extensions"]["code"] == NOT_FOUND, f"missing run {reply}")
    return listed


def sessions(work, binary):
    world = World(work, binary, "public-sessions")
    runs = private_dir(world.base / "runs")
    agent_grant = build_runs(world, runs)
    grant = [base.PUBLIC, "--graphql-runs", runs]
    with Server(world, *grant) as server:
        first = reads(server, world)
        refused = server.post(b'{"query":"{ workflowSessions }"}', server.headers(bearer=False))
        base.refused(refused, 401, "invalid_bearer")
        foreign = server.post(b'{"query":"{ workflowSessions }"}', [*server.headers(), "Origin: http://example.test"])
        base.refused(foreign, 403, "invalid_origin")
        server.stop()

    # A corrupt receipt fails closed and the restored bytes recover.
    receipt = runs / ("h-%016x" % int(CHILD)) / "receipt"
    original = receipt.read_bytes()
    private_file(receipt, original[:-1] + bytes([original[-1] ^ 1]))
    with Server(world, *grant) as server:
        for document in ("{ workflowSessions }", f'{{ workflowSession(sessionId: "{GRANDCHILD}") }}',
                         f'{{ sessionProgress(sessionId: "{PARENT}", includeChildren: true) }}'):
            no_data(server.query(document))
        private_file(receipt, original)
        check(data(server.query("{ workflowSessions(limit: 64) }"))["workflowSessions"] == first, "no recovery")
        server.stop()

    # Without the run grant no session field exists.
    with Server(world, base.PUBLIC) as server:
        no_data(server.query("{ workflowSessions }"))
        server.stop()

    lineage_cycle(world, runs, agent_grant)


def main():
    work = Path(sys.argv[1]).resolve(strict=True)
    for binary in sys.argv[2:]:
        sessions(work, binary)
        print("ok sessions", Path(binary).parent.name)


if __name__ == "__main__":
    main()
