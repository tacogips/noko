"""Process acceptance of `noko serve --graphql-public --graphql-console`.

Every case uses a private HOME below the work directory, synthetic instances and
runs written through the real `noko` CLI and IPv4 loopback only. The process
helpers are those of tests/graphql_web_host/cli.py.
"""
import importlib.util
import json
from pathlib import Path
import sys

ROOT = Path(__file__).resolve().parents[2]


def load_host():
    spec = importlib.util.spec_from_file_location("graphql_web_host_cli", ROOT / "tests/graphql_web_host/cli.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


host = load_host()
check, private_dir, private_file = host.check, host.private_dir, host.private_file
World, Server, no_data, refused = host.World, host.Server, host.no_data, host.refused

PUBLIC, CONSOLE = "--graphql-public", "--graphql-console"
SECRET = "synthetic-console-value-4b2d"
ROWS = 40
RUN_NUMBER = "7"
OVERLAP = b"the GraphQL console grants are unsafe or overlap another grant"
UNAVAILABLE = {"data": None, "errors": [{"message": "console unavailable",
                                         "extensions": {"code": "CONSOLE_UNAVAILABLE"}}]}
ITEM = ("id workflowId sourceId sourceKind isDefault enabledAtLaunch name status statusDetail active generation "
        "admissionOpen running queued environmentVariables { name isSet masked } requiredEnvironment { name present }")
LIST = "{ consoleInstances { profile revision items { %s } } }" % ITEM
ONE = "query($i: String!) { consoleInstance(identity: $i) { profile revision item { %s } } }" % ITEM
OVERVIEW = ("{ opsOverview { profile revision instances { %s } workflows { sourceId name workflowId scope sourceKind "
            "entryStepId managerStepId stepsTruncated steps { id nodeId role transitions { toStepId label "
            "fanoutJoinStepId } } nodes { id kind role addon } } workflowsTruncated runs { instanceId sessionId "
            "workflowId status currentStepId activeStepIds updatedAt } runsTruncated } }") % ITEM
FLOW = {"format": "noko-local-v1", "id": "report", "entryStepId": "s",
        "nodes": [{"id": "n", "kind": "literal", "text": "synthetic"}],
        "steps": [{"id": "s", "nodeId": "n"}], "transitions": []}


def identity(number):
    return f"row-{number:02d}"


def answer(server, document, variables=None):
    value = {"query": document}
    if variables is not None:
        value["variables"] = variables
    status, _, body = server.post(json.dumps(value, separators=(",", ":")).encode())
    check(status == 200, f"status {status} for {document}")
    check(SECRET.encode() not in body, "environment value echoed")
    return json.loads(body)


def data(server, document, variables=None):
    reply = answer(server, document, variables)
    check(not reply.get("errors") and isinstance(reply.get("data"), dict), f"expected data: {reply}")
    return reply["data"]


def unavailable(server, document):
    reply = answer(server, document)
    check(reply == UNAVAILABLE, f"expected CONSOLE_UNAVAILABLE for {document}: {reply}")


class Fixture:
    """Forty durable instances, one of them configured, and one confirmed run."""

    def __init__(self, work, binary):
        self.world = world = World(work, binary, "console")
        self.store = private_dir(world.base / "instances")
        self.runs = private_dir(world.base / "runs")
        flows = private_dir(world.base / "flows")
        definitions = private_dir(world.base / "definitions")
        writer_runs = private_dir(world.base / "writer-runs")
        self.source = private_file(flows / "report.json", json.dumps(FLOW))
        definition = private_file(definitions / "report.json", json.dumps(FLOW))
        self.grant = ["--store", self.store, "--scope", "user"]
        # Only the writer can put environment values into a row.
        plain = dict(world.env)
        world.env.update({"NOKO_WEB_INSTANCE_WRITES": "1", "NOKO_WEB_INSTANCE_DEFINITION": str(definition),
                          "NOKO_WEB_INSTANCE_RUNS": str(writer_runs)})
        with Server(world, PUBLIC, *self.grant, "--graphql-write") as server:
            created = {"identity": identity(0), "workflow": "report", "ifRevision": "0", "displayName": "Configured",
                       "configuration": {"environmentVariables": {"SYNTH_NAME": SECRET}}}
            data(server, "mutation($i: JSON!) { createWorkflowInstance(input: $i) }", {"i": created})
            server.stop()
        world.env = plain
        for number in range(1, ROWS):
            world.create(self.store, identity(number), definition)
        done = world.run("workflow", "run", "--store", self.runs, "--run-id", RUN_NUMBER, self.source)
        check(done.returncode == 0, f"confirmed run: {done.returncode} {done.stderr!r}")

    def args(self, sources=True, runs=True):
        args = [PUBLIC, CONSOLE, *self.grant]
        if sources:
            args += ["--console-source", self.source]
        if runs:
            args += ["--console-runs", self.runs, "--console-run", RUN_NUMBER, identity(0)]
        return args


def startup(fixture):
    world = fixture.world

    def refuse(args, code=1, diagnostic=b""):
        done = world.run("serve", "--port", "0", *args, timeout=30)
        check(done.returncode == code and not done.stdout and done.stderr and diagnostic in done.stderr,
              f"startup {args}: {done.returncode} {done.stderr!r}")
        check(not world.record.exists(), "a refused start published")

    for args in ([CONSOLE], [CONSOLE, *fixture.grant], [PUBLIC, CONSOLE],
                 [PUBLIC, *fixture.grant, CONSOLE, CONSOLE], [PUBLIC, *fixture.grant, CONSOLE + "=yes"]):
        refuse(args, code=2)
    loose = world.base / "loose"
    loose.mkdir(mode=0o755)
    loose.chmod(0o755)
    nested = private_dir(fixture.store / "nested")
    link = world.base / "linked"
    link.symlink_to(world.base / "flows")
    for folder in (loose, nested, link):
        target = folder / "report.json"
        if folder != link:
            private_file(target, json.dumps(FLOW))
        refuse([PUBLIC, CONSOLE, *fixture.grant, "--console-source", target], diagnostic=OVERLAP)
    # A private source inside the session store is refused for the overlap alone.
    sessions = private_dir(world.base / "sessions")
    shared = private_file(sessions / "report.json", json.dumps(FLOW))
    refuse([PUBLIC, CONSOLE, *fixture.grant, "--graphql-runs", sessions, "--console-source", shared],
           diagnostic=OVERLAP)
    # The run root may not be the session store.
    refuse([*fixture.args(), "--graphql-runs", fixture.runs])


def reads(fixture):
    world = fixture.world
    ids = [identity(number) for number in range(ROWS)]
    with Server(world, *fixture.args()) as server:
        listed = data(server, LIST)["consoleInstances"]
        check([item["id"] for item in listed["items"]] == ids, "not every row in store order")
        check(listed["profile"] == "default" and listed["revision"] == 1, f"snapshot {listed['revision']}")
        first = listed["items"][0]
        check(first["environmentVariables"] == [{"name": "SYNTH_NAME", "isSet": True, "masked": "********"}],
              f"environment {first['environmentVariables']}")
        check(first["status"] == "stopped" and first["active"] is False and first["generation"] is None
              and first["admissionOpen"] is None and first["running"] == 0 and first["queued"] == 0
              and first["sourceId"] == "report" and first["sourceKind"] == "directory"
              and first["name"] == "Configured" and first["requiredEnvironment"] == [], f"item {first}")
        found = data(server, ONE, {"i": identity(39)})["consoleInstance"]
        check(found["item"] == listed["items"][39] and found["revision"] == 1, f"detail {found}")
        check(data(server, ONE, {"i": "absent"})["consoleInstance"]["item"] is None, "absent identity")

        overview = data(server, OVERVIEW)["opsOverview"]
        check(overview["instances"] == listed["items"], "overview instances differ")
        check([w["workflowId"] for w in overview["workflows"]] == ["report"], f"workflows {overview['workflows']}")
        check(overview["workflows"][0]["steps"] == [{"id": "s", "nodeId": "n", "role": None, "transitions": []}],
              f"steps {overview['workflows'][0]['steps']}")
        check(overview["runs"] == [{"instanceId": identity(0), "sessionId": RUN_NUMBER, "workflowId": "report",
                                    "status": "succeeded", "currentStepId": None, "activeStepIds": [],
                                    "updatedAt": "1970-01-01T00:00:00Z"}], f"runs {overview['runs']}")
        check(overview["runsTruncated"] is False and overview["workflowsTruncated"] is False, "truncation flags")
        check(str(world.base) not in json.dumps(overview), "a host path reached the overview")

        combined = data(server, '{ p: webProbe { instanceStore } one: workflowInstance(identity: "row-01") '
                                'a: consoleInstances { items { id } } o: opsOverview { workflows { workflowId } } }')
        check(combined["p"] == {"instanceStore": True} and combined["one"]["identity"] == identity(1)
              and len(combined["a"]["items"]) == ROWS and combined["o"]["workflows"], "combined query")

        # The console routes keep their own answer over the same grants.
        status, _, body = server.raw([f"Host: 127.0.0.1:{server.port}"], method="GET",
                                     target="/api/v1/workflows/sources")
        check(status == 200 and b'"workflowId":"report"' in body, f"console route {status} {body!r}")
        payload = json.dumps({"query": LIST}).encode()
        refused(server.post(payload, server.headers(bearer=False)), 401, "invalid_bearer")

        # A store that is no longer private is a failure, never an empty list.
        fixture.store.chmod(0o755)
        try:
            for document in (LIST, OVERVIEW, '{ consoleInstance(identity: "row-01") { revision } }'):
                unavailable(server, document)
        finally:
            fixture.store.chmod(0o700)
        check(data(server, LIST)["consoleInstances"] == listed, "no recovery")

        fixture.runs.chmod(0o755)
        try:
            unavailable(server, OVERVIEW)
        finally:
            fixture.runs.chmod(0o700)
        check(data(server, OVERVIEW)["opsOverview"] == overview, "no run recovery")
        server.stop()

    with Server(world, *fixture.args(sources=False, runs=False)) as server:
        check(len(data(server, LIST)["consoleInstances"]["items"]) == ROWS, "list needs no source")
        unavailable(server, OVERVIEW)
        server.stop()

    # Without the opt-in the roots do not exist.
    with Server(world, PUBLIC, *fixture.grant) as server:
        no_data(answer(server, LIST))
        server.stop()

    with Server(world, *fixture.args()) as server:
        world.instance(fixture.store, "update", "--identity", identity(0), "--display-name", "Renamed",
                       "--if-revision", 1)
        unavailable(server, OVERVIEW)
        check(data(server, LIST)["consoleInstances"]["revision"] == 2, "revision after update")
        server.stop()


def main():
    work = Path(sys.argv[1]).resolve(strict=True)
    for binary in sys.argv[2:]:
        name = Path(binary).parent.name
        directory = private_dir(work / name)
        fixture = Fixture(directory, binary)
        for case in (startup, reads):
            case(fixture)
            print("ok", case.__name__, name)


if __name__ == "__main__":
    main()
