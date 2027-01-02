"""Process acceptance of `noko serve --graphql-public`.

Every case uses a private HOME below the work directory, synthetic instances
and runs written through the real `noko` CLI, a synthetic local provider and
IPv4 loopback only. Every server is owned by a context manager and reaped on
failure. The process helpers are those of tests/graphql_web_host/cli.py.
"""
import importlib.util
import json
from pathlib import Path
import socket
import sys

ROOT = Path(__file__).resolve().parents[2]


def load_host():
    spec = importlib.util.spec_from_file_location("graphql_web_host_cli", ROOT / "tests/graphql_web_host/cli.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


host = load_host()
check, private_dir, private_file = host.check, host.private_dir, host.private_file
World, Server, no_data, refused, sample = host.World, host.Server, host.no_data, host.refused, host.sample

PUBLIC = "--graphql-public"
SECRET_VALUE = "synthetic-env-value-7c1e"
LITERAL_RUN, FIRST_RUN, SECOND_RUN, OUTSIDE_RUN = "7", "9", "10", "77"
NOT_FOUND = "SESSION_NOT_FOUND"
PROVIDER = (ROOT / "tests/run_progress/provider.py").read_text()


def literal(identity):
    return {"format": "noko-local-v1", "id": identity, "entryStepId": "s",
            "nodes": [{"id": "n", "kind": "literal", "text": "synthetic"}],
            "steps": [{"id": "s", "nodeId": "n"}], "transitions": []}


def script(body):
    interpreter = sys.executable
    if len(interpreter) < 100 and not any(ch.isspace() for ch in interpreter):
        return f"#!{interpreter}\n{body}"
    check(not any(ch in interpreter for ch in '"\\$`\n'), "interpreter path cannot be quoted")
    return f'#!/bin/sh\n"exec" "{interpreter}" "$0" "$@"\n{body}'


def literal_run(world, store, number, identity):
    path = private_file(world.base / f"{identity}.json", json.dumps(literal(identity)))
    done = world.run("workflow", "run", "--store", store, "--run-id", number, path)
    check(done.returncode == 0, f"literal run: {done.returncode} {done.stderr!r}")


def monitored_runs(world, store, runs):
    """One monitored run per (number, workflow id) through the synthetic provider."""
    record, workdir, home, bindir = (private_dir(world.base / n) for n in ("record", "wd", "agent-home", "bin"))
    provider = private_file(bindir / "claude", script(PROVIDER.replace("__RECORD__", str(record))), 0o755)
    private_file(record / "plan-default", "delta ok\neffect\nresult ok\n")
    for number, identity in runs:
        workflow = private_file(world.base / f"{identity}.json", json.dumps({
            "format": "noko-local-v1", "id": identity, "entryStepId": "start",
            "nodes": [{"id": "seed", "kind": "literal", "text": "synthetic"}, {"id": "ag", "kind": "agent"}],
            "steps": [{"id": "start", "nodeId": "seed"}, {"id": "a", "nodeId": "ag"}],
            "transitions": [{"fromStepId": "start", "target": {"kind": "local", "toStepId": "a"}}]}))
        done = world.run("workflow", "run", "--store", store, "--run-id", number, "--max-steps", 4,
                         "--deadline-ms", 60000, "--authorize-launch", "--claude", provider, "--workdir", workdir,
                         "--home", home, "--model", "m-1", "--stall-seconds", 3, "--max-replacements", 1, workflow,
                         timeout=120)
        check(done.returncode == 0, f"monitored run {number}: {done.returncode} {done.stderr!r}")


def data(reply):
    check(not reply.get("errors") and isinstance(reply.get("data"), dict), f"expected data: {reply}")
    return reply["data"]


def rows(world, store, profile="default"):
    """The reopened CLI view, the oracle of every durable effect."""
    keys = ("identity", "revision", "displayName", "workflowId")
    listed = world.instance(store, "list", profile=profile)["instances"]
    return [{k: row[k] for k in keys} for row in listed]


def public_rows(server):
    listed = data(server.query("{ workflowInstances }"))["workflowInstances"]
    return [{"identity": r["identity"], "revision": r["revision"], "displayName": r.get("displayName", ""),
             "workflowId": r["workflowId"]} for r in listed]


def refused_start(world, args, code=1):
    done = world.run("serve", "--port", "0", *args, timeout=30)
    check(done.returncode == code and not done.stdout and done.stderr, f"startup {args}: {done.returncode} {done.stderr!r}")
    check(not world.record.exists(), "a refused start published")


def profiles(work, binary):
    world = World(work, binary, "profiles")
    with Server(world, PUBLIC) as server:
        world.probe(sample(server.port, None))
        for document in ("{ workflowInstances }", "{ workflowSessions }", '{ sessionHealth(sessionId: "1") }'):
            no_data(server.query(document))
        server.stop()
    # The default profile keeps its typed single root.
    store = private_dir(world.base / "instances")
    with Server(world, "--store", store, "--scope", "user") as server:
        check(data(server.query("{ workflowInstances { hasMore } }")) == {"workflowInstances": {"hasMore": False}},
              "typed default list")
        no_data(server.query("{ workflowSessions }"))
        no_data(server.query("{ a: webProbe { port } b: webProbe { port } }"))
        server.stop()


def startup(work, binary):
    world = World(work, binary, "startup")
    store = private_dir(world.base / "instances")
    runs = private_dir(world.base / "runs")
    grant = ["--store", store, "--scope", "user"]
    for args in (["--graphql-runs", runs], ["--graphql-write", *grant], [PUBLIC, PUBLIC],
                 [PUBLIC, "--graphql-runs", runs, "--graphql-runs", runs]):
        refused_start(world, args, code=2)
    loose = world.base / "loose"
    loose.mkdir()
    loose.chmod(0o755)
    link = world.base / "link"
    link.symlink_to(runs)
    for unsafe in (store, private_dir(store / "nested"), world.base, loose, link, world.base / "absent"):
        refused_start(world, [PUBLIC, *grant, "--graphql-runs", unsafe])
    refused_start(world, [PUBLIC, *grant, "--graphql-write"])
    # Writes enabled without a definition is an invalid environment.
    world.env["NOKO_WEB_INSTANCE_WRITES"] = "1"
    refused_start(world, [PUBLIC, *grant, "--graphql-write"])


def sessions(work, binary):
    world = World(work, binary, "sessions")
    store = private_dir(world.base / "instances")
    definition = private_file(world.base / "report.json", json.dumps(literal("report")))
    world.create(store, "a-alpha", definition)
    runs = private_dir(world.base / "runs")
    literal_run(world, runs, LITERAL_RUN, "lit")
    monitored_runs(world, runs, [(FIRST_RUN, "first"), (SECOND_RUN, "second")])
    outside = private_dir(world.base / "outside")
    literal_run(world, outside, OUTSIDE_RUN, "outsider")
    combined = """query($a: String!, $b: String!) {
      probe: webProbe { instanceStore instances { identity revision } }
      all: workflowInstances
      one: workflowInstance(identity: "a-alpha")
      list: workflowSessions(limit: 10)
      first: workflowSession(sessionId: $a)
      second: workflowSession(sessionId: $b)
      progress: sessionProgress(sessionId: $a)
      health: sessionHealth(sessionId: $b)
      kids: sessionProgress(sessionId: $a, includeChildren: true)
    }"""
    variables = {"a": FIRST_RUN, "b": SECOND_RUN}

    def verify(server):
        got = data(server.query(combined, variables))
        check(got["probe"] == {"instanceStore": True, "instances": [{"identity": "a-alpha", "revision": "1"}]},
              f"probe {got['probe']}")
        check(got["all"] == [got["one"]] and got["one"]["identity"] == "a-alpha", f"instances {got['all']}")
        listed = {row["sessionId"]: row["workflowId"] for row in got["list"]}
        check(listed == {LITERAL_RUN: "lit", FIRST_RUN: "first", SECOND_RUN: "second"}, f"sessions {listed}")
        for key, number in (("first", FIRST_RUN), ("second", SECOND_RUN)):
            view = got[key]
            check(view["sessionId"] == number and view["rootSessionId"] == number
                  and view["parentSessionId"] is None and view["status"], f"snapshot {view}")
        check(got["health"]["sessionId"] == SECOND_RUN, f"health {got['health']}")
        check(got["kids"]["children"] == [] and got["kids"]["truncated"] is False, f"children {got['kids']}")
        check(set(got["kids"]) == set(got["progress"]) | {"children", "truncated"}, "progress keys")
        session_fields = {k: v for k, v in got.items() if k not in ("probe", "all", "one")}
        check(str(world.base) not in json.dumps(session_fields), "a host path reached a session field")
        filters(server, got["list"])

    def filters(server, full):
        status = full[0]["status"]
        got = data(server.query(
            """query($w: String!, $s: String!) {
              named: workflowSessions(workflow: $w)
              state: workflowSessions(status: $s)
              head: workflowSessions(limit: 2)
              none: workflowSessions(workflow: "absent")
              again: workflowSessions
            }""", {"w": "second", "s": status}))
        check(got["again"] == full, f"session order changed {got['again']} {full}")
        check(got["named"] == [r for r in full if r["workflowId"] == "second"], f"workflow filter {got['named']}")
        check(got["state"] == [r for r in full if r["status"] == status], f"status filter {got['state']}")
        check(got["head"] == full[:2] and got["none"] == [], f"limit or empty filter {got}")
        no_data(server.query('{ workflowSessions(status: "nope") }'))

    grant = [PUBLIC, "--store", store, "--scope", "user", "--graphql-runs", runs]
    with Server(world, *grant) as server:
        verify(server)
        reply = server.query("query($i: String!) { workflowSession(sessionId: $i) }", {"i": OUTSIDE_RUN})
        no_data(reply)
        check(reply["errors"][0]["extensions"]["code"] == NOT_FOUND, f"outside run {reply}")
        for root in ("sessionHealth", "sessionProgress"):
            no_data(server.query(f'{{ {root}(sessionId: "{OUTSIDE_RUN}") }}'))
        for document in ('{ workflowSession(sessionId: "07") }', '{ workflowSession(sessionId: "0") }',
                         '{ workflowSession(sessionId: "../7") }', '{ workflowSessions(limit: -1) }',
                         '{ sessionHealth(sessionId: "7") }'):
            no_data(server.query(document))
        server.stop()
    with Server(world, *grant) as server:
        verify(server)
        server.stop()
    # Without the instance store the session grant stands alone.
    with Server(world, PUBLIC, "--graphql-runs", runs) as server:
        check(len(data(server.query("{ workflowSessions }"))["workflowSessions"]) == 3, "session grant alone")
        no_data(server.query("{ workflowInstances }"))
        server.stop()


def lifecycle(work, binary):
    world = World(work, binary, "lifecycle")
    store = private_dir(world.base / "instances")
    writer_runs = private_dir(world.base / "writer-runs")
    definitions = private_dir(world.base / "definitions")
    definition = private_file(definitions / "report.json", json.dumps(literal("report")))
    world.create(store, "a-keep", definition)
    world.create(store, "a-other", definition, profile="other")
    world.env.update({"NOKO_WEB_INSTANCE_WRITES": "1", "NOKO_WEB_INSTANCE_DEFINITION": str(definition),
                      "NOKO_WEB_INSTANCE_RUNS": str(writer_runs)})
    read = [PUBLIC, "--store", store, "--scope", "user"]
    write = [*read, "--graphql-write"]
    create = "mutation($i: JSON!) { made: createWorkflowInstance(input: $i) }"
    update = "mutation($i: JSON!) { updateWorkflowInstance(input: $i) }"
    delete = 'mutation($r: String!) { deleteWorkflowInstance(identity: "w-new", ifRevision: $r) }'
    fresh = {"identity": "w-new", "workflow": "report", "ifRevision": "0", "displayName": "Created",
             "configuration": {"environmentVariables": {"SYNTH_NAME": SECRET_VALUE}}}

    def unchanged(server, document, variables, before, **extra):
        value = {"query": document, "variables": variables, **extra}
        status, _, body = server.post(json.dumps(value).encode())
        check(status == 200, f"status {status} for {document}")
        check(SECRET_VALUE.encode() not in body, "environment value echoed")
        no_data(json.loads(body))
        check(rows(world, store) == before, f"a refused request changed the store: {document}")

    with Server(world, *read) as server:
        before = rows(world, store)
        unchanged(server, create, {"i": fresh}, before)
        unchanged(server, 'mutation { deleteWorkflowInstance(identity: "a-keep", ifRevision: "1") }', {}, before)
        server.stop()

    with Server(world, *write) as server:
        before = rows(world, store)
        unchanged(server, "mutation($i: JSON!) { createWorkflowInstance(input: $i) nothing }", {"i": fresh}, before)
        unchanged(server, create, {}, before)
        unchanged(server, create, {"i": fresh}, before, operationName="Absent")
        unchanged(server, "mutation($i: JSON!) { a: createWorkflowInstance(input: $i) b: createWorkflowInstance(input: $i) }",
                  {"i": fresh}, before)
        unchanged(server, create, {"i": {**fresh, "workflowId": "report"}}, before)
        unchanged(server, create, {"i": {**fresh, "configuration": {"environmentVariables": {"A": 1}}}}, before)
        unchanged(server, create, {"i": {k: v for k, v in fresh.items() if k != "ifRevision"}}, before)
        unchanged(server, update, {"i": {"identity": "a-keep", "displayName": "No", "ifRevision": "9"}}, before)
        unchanged(server, create, {"i": {**fresh, "workflow": "another"}}, before)
        unchanged(server, create, {"i": {**fresh, "ifRevision": "00"}}, before)
        moved = definition.rename(definitions / "moved.json")
        unchanged(server, create, {"i": fresh}, before)
        moved.rename(definition)
        skipped = 'mutation { deleteWorkflowInstance(identity: "a-keep", ifRevision: "1") @skip(if: true) }'
        server.query(skipped)
        check(rows(world, store) == before, "a skipped mutation wrote")

        reply = server.query(create, {"i": fresh})
        made = data(reply)["made"]
        check(made["identity"] == "w-new" and made["revision"] == "1" and made["workflowId"] == "report"
              and made["configuration"] == {"environmentVariables": ["SYNTH_NAME"]}, f"created {made}")
        check(SECRET_VALUE not in json.dumps(reply), "environment value echoed")
        check(public_rows(server) == rows(world, store), "list differs from the CLI after create")
        updated = data(server.query(update, {"i": {"identity": "w-new", "displayName": "Renamed", "ifRevision": "1"}}))
        check(updated["updateWorkflowInstance"]["revision"] == "2"
              and updated["updateWorkflowInstance"]["displayName"] == "Renamed", f"updated {updated}")
        server.stop()

    with Server(world, *write) as server:
        after = rows(world, store)
        check(public_rows(server) == after and [r for r in after if r["identity"] != "w-new"] == before,
              "restart lost the update or touched another row")
        unchanged(server, delete, {"r": "1"}, after)
        removed = data(server.query(delete, {"r": "2"}))["deleteWorkflowInstance"]
        check(removed == {"identity": "w-new", "removed": True}, f"removed {removed}")
        server.stop()

    with Server(world, *write) as server:
        check(public_rows(server) == before and rows(world, store) == before, "restart revived the row")
        no_data(server.query('{ workflowInstance(identity: "w-new") }'))
        unchanged(server, create, {"i": fresh}, before)
        no_data(server.query('{ workflowInstance(identity: "a-other") }'))
        no_data(server.query('{ workflowInstance(identity: "a-keep", scope: "project") }'))

        for length in (host.ROUTE_CAP + 1, 2 ** 70):
            refused(server.raw([*server.headers(), "Expect: 100-continue", f"Content-Length: {length}"]),
                    413, "body_too_large")
        body = json.dumps({"query": create, "variables": {"i": fresh}}).encode()
        refused(server.post(body, server.headers(bearer=False)), 401, "invalid_bearer")
        private_file(world.record, world.record.read_bytes().replace(server.token.encode(), host.TOKEN.encode()))
        refused(server.post(body), 503, "unavailable")
        check(rows(world, store) == before, "a replaced publication wrote")
        stale, port = server.token, server.port
        server.stop()

    try:
        socket.create_connection(("127.0.0.1", port), timeout=5).close()
        raise AssertionError("the listener outlived the server")
    except ConnectionRefusedError:
        pass
    world.record.unlink()
    with Server(world, *write) as server:
        lines = [*server.headers(bearer=False), f"Authorization: Bearer {stale}"]
        refused(server.post(json.dumps({"query": "{ workflowInstances }"}).encode(), lines), 401, "invalid_bearer")
        server.stop()


def main():
    work = Path(sys.argv[1]).resolve(strict=True)
    for binary in sys.argv[2:]:
        for case in (profiles, startup, sessions, lifecycle):
            case(work, binary)
            print("ok", case.__name__, Path(binary).parent.name)


if __name__ == "__main__":
    main()
