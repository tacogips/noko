"""Process journey of the historical GraphQL instance callers.

    python -B tests/instance_graphql_legacy/journey.py WORK BINARY [BINARY ...]

Real binaries, private synthetic roots, the real catalog CLI and one
authenticated long-running loopback server at a time. Failure messages never
print configured values.
"""
import importlib.util
import json
from pathlib import Path
import secrets
import sqlite3
import subprocess
import sys
import threading

ROOT = Path(__file__).resolve().parents[2]


def load_host():
    spec = importlib.util.spec_from_file_location("graphql_web_host_cli", ROOT / "tests/graphql_web_host/cli.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


host = load_host()
check, private_dir, private_file = host.check, host.private_dir, host.private_file
World, Server, no_data = host.World, host.Server, host.no_data

SECRET = "synthetic-private-value-3b9d"
CREATE = "mutation($i: JSON!) { createWorkflowInstance(input: $i) }"
UPDATE = "mutation($i: JSON!) { updateWorkflowInstance(input: $i) }"
EMPTY = {"environmentVariables": [], "defaultVariables": {}, "nodePatches": {}}


def plan(identity):
    return {"format": "noko-local-v1", "id": identity, "entryStepId": "s",
            "nodes": [{"id": "n", "kind": "literal", "text": "synthetic"}],
            "steps": [{"id": "s", "nodeId": "n"}], "transitions": []}


def catalog_process(world, project, *args, env=None):
    return subprocess.run([world.binary, "workflow", "catalog", *map(str, args)],
                          env=world.env if env is None else env, cwd=project,
                          stdin=subprocess.DEVNULL, capture_output=True, timeout=60)


def initialized(done):
    check((done.returncode, done.stdout, done.stderr) == (0, b"catalog initialized\n", b""),
          f"catalog init: {done.returncode} {done.stdout!r} {done.stderr!r}")


def unsafe_catalog_ancestor(world):
    parent = private_dir(world.base / "unsafe-ancestor")
    config = private_dir(parent / "config")
    store = private_dir(parent / "store")
    project = private_dir(parent / "project")
    env = dict(world.env, NOKO_CATALOG_CONFIG=str(config), NOKO_CATALOG_STORE=str(store),
               NOKO_CATALOG_PROJECT=str(project))
    home_before = sorted(world.home.rglob("*"))
    parent.chmod(0o770)
    try:
        done = catalog_process(world, project, "init", env=env)
        check((done.returncode, done.stdout, done.stderr) == (1, b"", b""),
              f"unsafe catalog init: {done.returncode} {done.stdout!r} {done.stderr!r}")
        check(set(parent.iterdir()) == {config, store, project}
              and all(not list(path.iterdir()) for path in (config, store, project))
              and sorted(world.home.rglob("*")) == home_before,
              "unsafe catalog init changed directories or fell back to HOME")
    finally:
        parent.chmod(0o700)
    initialized(catalog_process(world, project, "init", env=env))


class Fixture:
    def __init__(self, work, binary, name):
        self.world = world = World(work, binary, name)
        base = world.base
        self.store = private_dir(base / "instances")
        self.project = private_dir(base / "project")
        config, catalog = private_dir(base / "catalog-config"), private_dir(base / "catalog-store")
        definition = private_file(base / "report.json", json.dumps(plan("report")))
        self.definition = definition
        world.env.update({"NOKO_CATALOG_CONFIG": str(config), "NOKO_CATALOG_STORE": str(catalog),
                          "NOKO_CATALOG_PROJECT": str(self.project)})
        initialized(catalog_process(world, self.project, "init"))
        self.heads = {}
        for identity in ("alpha-flow", "beta-flow", "gone-flow"):
            private_file(self.project / f"{identity}.json", json.dumps(plan(identity)))
            out = self.catalog("import", identity, f"{identity}.json", "--request", secrets.token_hex(16),
                               "--reason", "fixture")
            self.heads[identity] = json.loads(out)["snapshots"][0]
        world.env.update({"NOKO_WEB_INSTANCE_WRITES": "1", "NOKO_WEB_INSTANCE_DEFINITION": str(definition),
                          "NOKO_WEB_INSTANCE_RUNS": str(private_dir(base / "writer-runs")),
                          "NOKO_WEB_INSTANCE_CATALOG_PROFILE": "default",
                          "NOKO_WEB_INSTANCE_CATALOG_SCOPE": "user",
                          "NOKO_WEB_INSTANCE_EXTRA_SCOPE": "project"})
        self.args = ["--graphql-public", "--store", self.store, "--scope", "user", "--graphql-write"]

    def catalog(self, *args):
        done = catalog_process(self.world, self.project, *args)
        check(done.returncode == 0, f"catalog {args[0]}: {done.returncode} {done.stderr[:300]!r}")
        return done.stdout

    def server(self):
        return Server(self.world, *self.args)

    def cli(self, scope="user"):
        keys = ("identity", "revision", "workflowId")
        listed = self.world.instance(self.store, "list", scope=scope)["instances"]
        return [{k: row[k] for k in keys} for row in listed]

    def image(self):
        path = self.store / "instances.img"
        return path.read_bytes() if path.exists() else b""

    def document(self, identity):
        """The private stored document, read from a copy of the image."""
        copy = private_file(self.world.base / "image-copy.db", self.image())
        connection = sqlite3.connect(copy)
        try:
            row = connection.execute("SELECT document FROM configurations WHERE scope=0 AND identity=?",
                                     (identity,)).fetchone()
        finally:
            connection.close()
            copy.unlink()
        return None if row is None else json.loads(bytes(row[0]))


def reply_of(server, document, variables=None):
    reply = server.query(document, variables)
    check(SECRET not in json.dumps(reply), "a configured value reached a reply")
    return reply


def data(server, document, variables=None):
    reply = reply_of(server, document, variables)
    check(not reply.get("errors") and isinstance(reply.get("data"), dict), f"expected data: {reply}")
    return reply["data"]


def public(rows):
    return [{k: row[k] for k in ("identity", "revision", "workflowId")} for row in rows]


def journey(work, binary):
    fx = Fixture(work, binary, "journey")
    unsafe_catalog_ancestor(fx.world)
    fx.world.create(fx.store, "alpha", fx.definition)
    with fx.server() as server:
        got = data(server, "{ workflowInstances }")
        check(public(got["workflowInstances"]) == fx.cli(), "the CLI row differs from the public list")
        made = data(server, CREATE, {"i": {"identity": "beta", "workflow": "beta-flow"}})["createWorkflowInstance"]
        check(made["workflowId"] == "beta-flow" and made["revision"] == "1" and "displayName" not in made
              and "sourceIdentity" not in made and made["configuration"] == EMPTY, f"created {made}")
        named = data(server, UPDATE, {"i": {"identity": "beta", "displayName": "Beta"}})["updateWorkflowInstance"]
        check(named["displayName"] == "Beta" and named["revision"] == "2", f"updated {named}")
        removed = data(server, 'mutation { deleteWorkflowInstance(identity: "beta") }')
        check(removed == {"deleteWorkflowInstance": {"identity": "beta", "removed": True}}, f"removed {removed}")

        # One identity in both partitions with different definitions.
        for scope, flow in (("user", "alpha-flow"), ("project", "beta-flow")):
            data(server, CREATE, {"i": {"identity": "shared", "workflow": flow, "scope": scope}})
        data(server, UPDATE, {"i": {"identity": "shared", "scope": "project", "displayName": "Second"}})
        data(server, UPDATE, {"i": {"identity": "shared", "scope": "user", "displayName": "First"}})
        both = data(server, """{
          first: workflowInstance(identity: "shared")
          second: workflowInstance(identity: "shared", scope: "project")
          users: workflowInstances(scope: "user")
          filtered: workflowInstances(scope: "project", workflow: "beta-flow")
          none: workflowInstances(scope: "project", workflow: "alpha-flow")
        }""")
        check((both["first"]["workflowId"], both["first"]["displayName"]) == ("alpha-flow", "First"), "user row")
        check((both["second"]["workflowId"], both["second"]["displayName"]) == ("beta-flow", "Second"), "project row")
        check(public(both["users"]) == fx.cli() and public(both["filtered"]) == fx.cli("project")
              and both["none"] == [], "partition lists differ from the CLI")

        # Zero, maximum and tombstone revisions over the server.
        def refused_stale(document, variables):
            before = fx.image()
            reply = reply_of(server, document, variables)
            no_data(reply)
            check(reply["errors"][0].get("extensions", {}).get("reason") == "Stale", f"wanted Stale {reply}")
            check(fx.image() == before, "a stale request changed the store")

        cycle = {"identity": "cycle", "workflow": "alpha-flow"}
        first = data(server, CREATE, {"i": {**cycle, "ifRevision": "0"}})["createWorkflowInstance"]
        check(first["revision"] == "1", f"explicit zero create {first}")
        for revision in ("0", "9223372036854775807"):
            refused_stale(UPDATE, {"i": {"identity": "cycle", "displayName": "No", "ifRevision": revision}})
        data(server, 'mutation { deleteWorkflowInstance(identity: "cycle", ifRevision: "1") }')
        refused_stale(CREATE, {"i": {**cycle, "ifRevision": "0"}})
        reused = data(server, CREATE, {"i": {**cycle, "ifRevision": "2"}})["createWorkflowInstance"]
        check(reused["revision"] == "3", f"tombstone reuse {reused}")
        server.stop()


def configuration(work, binary):
    fx = Fixture(work, binary, "configuration")
    first = {
        "workingDirectory": f"/{SECRET}", "environmentFilePath": f"/{SECRET}/env",
        "environmentResolution": {"required": ["A"], "sources": [{"id": "s", "names": ["A"], "command": [SECRET]}]},
        "environmentVariables": {"KEPT": SECRET}, "defaultVariables": {"one": SECRET, "none": None},
        "nodePatches": {"n": {"model": SECRET, "effort": "low", "sandbox": {"readPaths": [f"/{SECRET}"]}}},
    }
    second = {"environmentVariables": {"ADDED": SECRET}, "defaultVariables": {"two": 2},
              "nodePatches": {"n": {"effort": "high"}, "m": {}}}
    merged = {
        "workingDirectory": f"/{SECRET}", "environmentFilePath": f"/{SECRET}/env",
        "environmentResolution": {"required": ["A"], "sources": [
            {"id": "s", "names": ["A"], "command": [SECRET], "format": "json", "timeoutSeconds": 30}]},
        "defaultVariables": {"one": SECRET, "none": None, "two": 2},
        "nodePatches": {"n": {"model": SECRET, "effort": "high", "sandbox": {"readPaths": [f"/{SECRET}"]}}, "m": {}},
    }
    shown = {"environmentVariables": ["ADDED", "KEPT"], "defaultVariables": {"none": None, "one": None, "two": None},
             "nodePatches": {"m": None, "n": None}}
    with fx.server() as server:
        data(server, CREATE, {"i": {"identity": "full", "workflow": "alpha-flow", "configuration": first}})
        got = data(server, UPDATE, {"i": {"identity": "full", "configuration": second}})["updateWorkflowInstance"]
        check(got["configuration"] == shown and got["workflowId"] == "alpha-flow", f"projection {got}")
        check(fx.document("full") == merged, "the stored document differs from the expected merge")
        moved = data(server, UPDATE, {"i": {"identity": "full", "workflow": "beta-flow"}})["updateWorkflowInstance"]
        check(moved["workflowId"] == "beta-flow" and moved["configuration"] == shown, f"rebound {moved}")
        server.stop()
    with fx.server() as server:
        got = data(server, '{ workflowInstance(identity: "full") workflowInstances }')
        check(got["workflowInstances"] == [got["workflowInstance"]] and got["workflowInstance"]["revision"] == "3"
              and got["workflowInstance"]["configuration"] == shown, f"reopened {got}")
        check(fx.document("full") == merged, "the reopened document differs")
        data(server, 'mutation { deleteWorkflowInstance(identity: "full") }')
        check(fx.document("full") is None, "delete kept the private document")
        again = data(server, CREATE, {"i": {"identity": "full", "workflow": "alpha-flow"}})["createWorkflowInstance"]
        check(again["revision"] == "5" and again["configuration"] == EMPTY, f"recreated {again}")
        server.stop()


def refusals(work, binary):
    fx = Fixture(work, binary, "refusals")
    base = {"identity": "kept", "workflow": "alpha-flow"}
    with fx.server() as server:
        data(server, CREATE, {"i": base})
        data(server, UPDATE, {"i": {"identity": "kept", "displayName": "Two", "ifRevision": "1"}})
        fx.catalog("delete", "gone-flow", "--expected", fx.heads["gone-flow"], "--request", secrets.token_hex(16),
                   "--reason", "fixture")
        before = fx.image()

        def refused(document, variables=None, reason=None, message=None):
            reply = reply_of(server, document, variables)
            no_data(reply)
            error = reply["errors"][0]
            if reason is not None:
                check(error.get("extensions", {}).get("reason") == reason, f"reason {reply} wanted {reason}")
            if message is not None:
                check(error.get("message") == message, f"message {reply}")
            check(fx.image() == before, f"a refused request changed the store: {document}")

        def change(**members):
            return {"i": {"identity": "kept", **members}}

        refused(UPDATE, change(displayName="No", ifRevision="1"), "Stale")
        for revision in (None, "", "02", "-1", "+1", "9223372036854775808"):
            refused(UPDATE, change(displayName="No", ifRevision=revision), "InvalidInput")
        refused('mutation { deleteWorkflowInstance(identity: "kept", ifRevision: null) }', None, "InvalidInput")
        for members in ({"scope": "all"}, {"workflowId": "alpha-flow", "workflow": "alpha-flow"},
                        {"workflow": None, "identity": None}, {"configuration": {"unknown": 1}},
                        {"configuration": {"nodePatches": {"n": {"effort": "max"}}}}, {"sourceIdentity": "x"}):
            refused(UPDATE, change(**members), "InvalidInput")
        refused(UPDATE, change(configuration={"environmentVariables": {"BAD-NAME": SECRET}}),
                "InvalidInput", "invalid environment name")
        for members in ({"workflow": "absent"}, {"workflow": "gone-flow"}, {"workflowScope": "project"}):
            refused(UPDATE, change(**members), "DefinitionDenied")
            refused(CREATE, {"i": {**base, "identity": "other", **members}}, "DefinitionDenied")
        refused(CREATE, {"i": base}, "AlreadyExists")
        refused('{ workflowInstance(identity: "kept", workflowScope: "user") }', None, "NotFound")

        # Concurrent implicit writers of disjoint names both land.
        replies = []

        def write(name):
            replies.append(server.query(UPDATE, change(configuration={"environmentVariables": {name: "v"}})))

        writers = [threading.Thread(target=write, args=(name,)) for name in ("LEFT", "RIGHT")]
        for writer in writers:
            writer.start()
        for writer in writers:
            writer.join(timeout=60)
        check(len(replies) == 2 and all(not r.get("errors") for r in replies), f"concurrent writes {replies}")
        got = data(server, '{ workflowInstance(identity: "kept") }')["workflowInstance"]
        check(got["revision"] == "4" and got["configuration"]["environmentVariables"] == ["LEFT", "RIGHT"],
              f"concurrent merge {got}")
        server.stop()

    # Partial and mismatched grants refuse the launch.
    for name, value in (("NOKO_WEB_INSTANCE_CATALOG_PROFILE", "other"), ("NOKO_WEB_INSTANCE_CATALOG_SCOPE", "auto"),
                        ("NOKO_WEB_INSTANCE_EXTRA_SCOPE", "user")):
        held = fx.world.env[name]
        fx.world.env[name] = value
        done = fx.world.run("serve", "--port", "0", *fx.args, timeout=30)
        check(done.returncode != 0 and not done.stdout, f"{name} was accepted")
        fx.world.env[name] = held

    # Without the catalog grant the single definition contract is unchanged.
    for name in ("NOKO_WEB_INSTANCE_CATALOG_PROFILE", "NOKO_WEB_INSTANCE_CATALOG_SCOPE",
                 "NOKO_WEB_INSTANCE_EXTRA_SCOPE"):
        del fx.world.env[name]
    with fx.server() as server:
        before = fx.image()
        for document, variables in ((CREATE, {"i": {"identity": "n", "workflow": "report"}}),
                                    ('mutation { deleteWorkflowInstance(identity: "kept") }', None),
                                    ('{ workflowInstance(identity: "kept", scope: "project") }', None)):
            no_data(reply_of(server, document, variables))
        check(fx.image() == before, "an ungranted request changed the store")
        got = data(server, '{ workflowInstance(identity: "kept") }')["workflowInstance"]
        check(set(got["configuration"]) == {"environmentVariables"}, f"single file projection {got}")
        server.stop()


def main():
    work = Path(sys.argv[1]).resolve(strict=True)
    for binary in sys.argv[2:]:
        for case in (journey, configuration, refusals):
            case(work, binary)
            print("ok", case.__name__, Path(binary).parent.name)


if __name__ == "__main__":
    main()
