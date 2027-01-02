"""Loopback acceptance of the public catalog registry on `noko serve --graphql-public`.

Loaded by check.py. Every case runs a real executable over a synthetic private
Hako SQLite store and compares wire outcomes with the stored rows. Loopback only.
"""
import json
import secrets
from contextlib import ExitStack

# The 15 members of the historical WorkflowRegistryEntry.
ENTRY = ("originId workflowId name description scope sourceKind provenance mutable activationState valid "
         "packageName packageVersion definition definitionRevision diagnostics { severity path message }")
MEMBERS = frozenset(ENTRY.split(" {")[0].split())
LIST = "query($f: WorkflowFilter) { workflows(filter: $f) { workflows { %s } errors { code } } }" % ENTRY
DETAIL = "query($t: WorkflowTargetInput!) { workflow(target: $t) { workflow { %s } errors { code } } }" % ENTRY
PAYLOAD = "accepted overwritten workflow { %s } retiredWorkflows { %s } errors { code }" % (ENTRY, ENTRY)
EMPTY_LIST = "{ workflows { workflows { workflowId } errors { code } } }"
# Operation to root name and input type.
MUTATIONS = {
    "register": ("registerMutableWorkflow", "RegisterMutableWorkflowInput"),
    "update": ("updateMutableWorkflow", "UpdateMutableWorkflowInput"),
    "delete": ("deleteMutableWorkflow", "DeleteMutableWorkflowInput"),
    "activate": ("activateWorkflow", "SetWorkflowActivationInput"),
    "deactivate": ("deactivateWorkflow", "SetWorkflowActivationInput"),
    "consolidate": ("consolidateWorkflows", "ConsolidateWorkflowsInput"),
}
REGISTRY = "--graphql-catalog-registry"
ALL_GRANTS = tuple("--graphql-catalog-" + name for name in ("source", "author", "delete", "activate", "deactivate",
                                                            "consolidate"))
# Managed handle to the workflow ID its registered bundle file declares.
BUNDLES = (("first", "merged"), ("second", "final"))


class Suite:
    def __init__(self, edits, web):
        self.edits, self.web, self.require = edits, web, edits.require

    def definition(self, name, text):
        return json.loads(self.edits.document(name, text))

    def send(self, server, operation, value):
        root, kind = MUTATIONS[operation]
        body = server.query("mutation($i: %s!) { %s(input: $i) { %s } }" % (kind, root, PAYLOAD), {"i": value})
        return body, (body.get("data") or {}).get(root)

    def accepted(self, server, operation, value, overwritten=False):
        body, result = self.send(server, operation, value)
        self.require(result is not None and "errors" not in body and result["errors"] == []
                     and result["accepted"] is True and result["overwritten"] is overwritten,
                     f"{operation} was not accepted: {body}")
        for entry in [result["workflow"], *result["retiredWorkflows"]]:
            self.require(entry is None or set(entry) == MEMBERS, f"{operation} entry members: {entry}")
        return result

    def refused(self, fixture, server, operation, value, *codes):
        before = fixture.state()
        body, result = self.send(server, operation, value)
        self.require(result is not None and result["accepted"] is False and len(result["errors"]) == 1
                     and result["errors"][0]["code"] in codes, f"{operation} wanted {codes}: {body}")
        self.require(fixture.state() == before, f"refused {operation} ({codes}) changed the store")

    def inspect(self, server, target):
        body = server.query(DETAIL, {"t": target})
        self.require("errors" not in body, f"inspect {target}: {body}")
        result = body["data"]["workflow"]
        return result["workflow"], [e["code"] for e in result["errors"]]

    def listed(self, server, filters=None):
        body = server.query(LIST, {"f": filters})
        self.require("errors" not in body and body["data"]["workflows"]["errors"] == [], f"list {filters}: {body}")
        entries = body["data"]["workflows"]["workflows"]
        for entry in entries:
            self.require(set(entry) == MEMBERS and entry["definition"] is None
                         and entry["definitionRevision"] is None, f"list entry shape: {entry}")
        return sorted(e["workflowId"] for e in entries)

    def authoring(self, fixture, server):
        require, demo = self.require, {"workflowId": "demo"}
        made = self.accepted(server, "register", {"definition": self.definition("demo", "one")})["workflow"]
        require(made["workflowId"] == "demo" and made["scope"] == "USER" and made["sourceKind"] == "WORKFLOW"
                and made["provenance"] == "MUTABLE" and made["mutable"] is True
                and made["activationState"] == "ACTIVE" and made["valid"] is True and made["definitionRevision"]
                and made["definition"], f"registered entry: {made}")
        self.refused(fixture, server, "register", {"definition": self.definition("demo", "two")},
                     "DUPLICATE_WORKFLOW")
        replaced = self.accepted(server, "register",
                                 {"definition": self.definition("demo", "two"), "overwrite": True},
                                 overwritten=True)["workflow"]
        require(replaced["definitionRevision"] != made["definitionRevision"], "overwrite kept the revision")
        self.accepted(server, "register", {"definition": self.definition("fresh", "f"), "overwrite": True})
        # AUTO resolution needs neither an origin nor a revision.
        found, codes = self.inspect(server, demo)
        require(codes == [] and found["originId"] == replaced["originId"]
                and found["definitionRevision"] == replaced["definitionRevision"], f"AUTO inspect: {found} {codes}")
        require(self.inspect(server, {**demo, "scope": "PROJECT"}) == (None, ["WORKFLOW_NOT_FOUND"]),
                "PROJECT resolved a USER entry")
        require(self.inspect(server, {**demo, "originId": "foreign"}) == (None, ["INVALID_ORIGIN"]),
                "a foreign origin resolved")
        change = {"target": demo, "definition": self.definition("demo", "three")}
        for extra, code in (({"expectedDefinitionRevision": made["definitionRevision"]}, "REGISTRY_CONFLICT"),
                            ({"expectedDefinitionRevision": " "}, "INVALID_WORKFLOW"),
                            ({"target": {**demo, "originId": "foreign"}}, "INVALID_ORIGIN"),
                            ({"bundle": {"kind": "MANAGED_REFERENCE", "value": "first"}}, "INVALID_WORKFLOW")):
            self.refused(fixture, server, "update", {**change, **extra}, code)
        for bundle in ({"kind": "MANAGED_REFERENCE", "value": "unregistered"},
                       {"kind": "LOCAL_PATH", "value": str(fixture.job / "first.json")}):
            self.refused(fixture, server, "register", {"bundle": bundle}, "UNSUPPORTED_BUNDLE_REFERENCE")
        # A handle the host never issued cannot stand in for stored text.
        for member in ("$nokoRetain", "$rielaRetain"):
            forged = self.definition("demo", "three")
            forged["nodes"][0]["text"] = {member: "forged"}
            self.refused(fixture, server, "update", {"target": demo, "definition": forged},
                         "INVALID_WORKFLOW", "FORBIDDEN")
        self.accepted(server, "update", change)
        # The projected definition goes back unchanged. Any handle in it is
        # replaced by the stored text before the write.
        shown, codes = self.inspect(server, demo)
        require(codes == [] and shown["definition"], f"inspect before the round trip: {shown} {codes}")
        # Every authored text is withheld behind a handle.
        withheld = [node["text"] for node in shown["definition"]["nodes"]]
        require(withheld and all(isinstance(text, dict) and list(text) == ["$nokoRetain"] for text in withheld),
                f"authored text was projected: {withheld}")
        self.accepted(server, "update", {"target": demo, "definition": shown["definition"]})
        again, codes = self.inspect(server, demo)
        require(codes == [] and again["definition"] == shown["definition"], f"round trip changed: {again} {codes}")
        stored = repr(fixture.state())
        require("nokoRetain" not in stored and "rielaRetain" not in stored, "a retained handle was stored")

    def activation(self, fixture, server):
        require, demo = self.require, {"workflowId": "demo"}
        off = self.accepted(server, "deactivate", {"target": demo})["workflow"]
        require(off["activationState"] == "DEACTIVATED", f"deactivate: {off}")
        self.refused(fixture, server, "deactivate", {"target": demo, "expectedActivationState": "ACTIVE"},
                     "REGISTRY_CONFLICT")
        require(self.listed(server, {"activationState": "DEACTIVATED"}) == ["demo"], "deactivated filter")
        on = self.accepted(server, "activate", {"target": demo, "expectedActivationState": "DEACTIVATED"})["workflow"]
        require(on["activationState"] == "ACTIVE", f"activate: {on}")
        for filters in ({"scope": "PROJECT"}, {"sourceKind": "PACKAGE"}, {"provenance": "IMMUTABLE"},
                        {"mutable": False}, {"description": "no such description"}):
            require(self.listed(server, filters) == [], f"filter {filters} admitted a user entry")
        for filters in (None, {"scope": "AUTO"}, {"scope": "USER"}, {"sourceKind": "WORKFLOW"},
                        {"provenance": "MUTABLE"}, {"mutable": True}):
            require(self.listed(server, filters) == ["demo", "fresh"], f"filter {filters} lost an entry")
        require(self.listed(server, {"query": "FRE"}) == ["fresh"], "query filter")

    def consolidation(self, fixture, server):
        require = self.require
        sources = [{"workflowId": "demo"}, {"workflowId": "fresh"}]
        result = self.accepted(server, "consolidate", {
            "sources": sources, "replacement": {"kind": "MANAGED_REFERENCE", "value": "first"},
            "retireMode": "DELETE"})
        require(result["workflow"]["workflowId"] == "merged"
                and [e["workflowId"] for e in result["retiredWorkflows"]] == ["demo", "fresh"], f"DELETE: {result}")
        for target in sources:
            require(self.inspect(server, target) == (None, ["WORKFLOW_NOT_FOUND"]), f"{target} survived DELETE")
        # One source is admitted only because the launch bound is one.
        result = self.accepted(server, "consolidate", {
            "sources": [{"workflowId": "merged"}], "replacement": {"kind": "MANAGED_REFERENCE", "value": "second"},
            "retireMode": "DEACTIVATE"})
        require([(e["workflowId"], e["activationState"]) for e in result["retiredWorkflows"]]
                == [("merged", "DEACTIVATED")], f"DEACTIVATE: {result}")
        gone = self.accepted(server, "delete", {"target": {"workflowId": "final"}})
        require(gone["workflow"] is None and gone["retiredWorkflows"] == [], f"delete payload: {gone}")
        require(self.inspect(server, {"workflowId": "final"}) == (None, ["WORKFLOW_NOT_FOUND"]),
                "delete left the entry")
        # A deleted ID stays reserved, with or without overwrite.
        for overwrite in (False, True):
            self.refused(fixture, server, "register",
                         {"definition": self.definition("final", "again"), "overwrite": overwrite},
                         "DUPLICATE_WORKFLOW")

    def ungranted(self, fixture, server):
        """The registry grant alone reads. It never projects source or writes."""
        found, codes = self.inspect(server, {"workflowId": "merged"})
        self.require(codes == [] and found["definition"] is None, f"source without its grant: {found} {codes}")
        before = fixture.state()
        for operation, value in (("register", {"definition": self.definition("other", "o")}),
                                 ("delete", {"target": {"workflowId": "merged"}}),
                                 ("activate", {"target": {"workflowId": "merged"}})):
            body, result = self.send(server, operation, value)
            self.require(result is None or result["accepted"] is False, f"{operation} without its grant: {body}")
        self.require(fixture.state() == before, "an ungranted mutation changed the store")

    def siblings(self, fixture, world, grant):
        """Instance and session domains compose with every registry root in one schema."""
        require, web = self.require, self.web
        store, runs = (web.private_dir(world.base / name) for name in ("instances", "runs"))
        definition = world.base / "report.json"
        definition.write_bytes(self.edits.document("report", "r"))
        definition.chmod(0o600)
        world.create(store, "a-alpha", definition)
        before = fixture.state()
        with web.Server(world, *grant, "--store", store, "--scope", "user", "--graphql-runs", runs, REGISTRY,
                        *ALL_GRANTS) as server:
            # On the public profile the instance list is one JSON value.
            body = server.query("{ workflowInstances workflows { workflows { workflowId } errors { code } } }")
            data = body.get("data") or {}
            require("errors" not in body
                    and [row["identity"] for row in data.get("workflowInstances") or []] == ["a-alpha"]
                    and data.get("workflows") == {"workflows": [{"workflowId": "merged"}], "errors": []},
                    f"sibling domains: {body}")
            server.stop()
        require(fixture.state() == before, "a sibling read changed the catalog")

    def bounds(self, fixture, world, grant):
        """Default source bounds, the DELETE grant, stale revisions, an agent node and a local bundle."""
        require, web = self.require, self.web
        root = fixture.job / "bundles"
        root.mkdir(mode=0o700)
        local = root / "local.json"
        local.write_bytes(self.edits.document("local", "l"))
        local.chmod(0o600)
        (root / "link.json").symlink_to(local)
        spare = fixture.job / "third.json"
        spare.write_bytes(self.edits.document("spare", "third"))
        spare.chmod(0o600)
        # Every grant except delete, and no source bound override.
        grants = [flag for flag in ALL_GRANTS if flag != "--graphql-catalog-delete"]
        with web.Server(world, *grant, REGISTRY, *grants, "--graphql-catalog-local-root", root,
                        "--graphql-catalog-bundle", f"third={spare}") as server:
            # The grammar admits an agent only after a literal entry step.
            agent = {"format": "noko-local-v1", "id": "agent", "entryStepId": "s",
                     "nodes": [{"id": "n", "kind": "literal", "text": "seed"}, {"id": "a", "kind": "agent"}],
                     "steps": [{"id": "s", "nodeId": "n"}, {"id": "t", "nodeId": "a"}],
                     "transitions": [{"fromStepId": "s", "target": {"kind": "local", "toStepId": "t"}}]}
            made = self.accepted(server, "register", {"definition": agent})["workflow"]
            require(made["valid"] is True
                    and [n["kind"] for n in made["definition"]["nodes"]] == ["literal", "agent"],
                    f"agent node entry: {made}")
            for path in (root / "link.json", root / ".." / "third.json", spare):
                self.refused(fixture, server, "register", {"bundle": {"kind": "LOCAL_PATH", "value": str(path)}},
                             "UNSUPPORTED_BUNDLE_REFERENCE")
            found = self.accepted(server, "register",
                                  {"bundle": {"kind": "LOCAL_PATH", "value": str(local)}})["workflow"]
            require(found["workflowId"] == "local", f"LOCAL_PATH register: {found}")
            replacement = {"kind": "MANAGED_REFERENCE", "value": "third"}
            self.refused(fixture, server, "consolidate", {
                "sources": [{"workflowId": "agent"}], "replacement": replacement,
                "retireMode": "DEACTIVATE"}, "INVALID_WORKFLOW")
            self.refused(fixture, server, "consolidate", {
                "sources": [{"workflowId": "agent"}, {"workflowId": "local"}], "replacement": replacement,
                "retireMode": "DELETE"}, "FORBIDDEN")
            self.refused(fixture, server, "deactivate", {
                "target": {"workflowId": "agent"}, "expectedDefinitionRevision": "stale"}, "REGISTRY_CONFLICT")
            server.stop()

    def precedence(self, binary, stack, world):
        """A mounted project root shadows the user entry under AUTO and stays read only."""
        require, web, demo = self.require, self.web, {"workflowId": "demo"}
        user, project = (self.edits.Fixture(binary, None, stack) for _ in range(2))
        grants = []
        # Each store is filled through the public surface before the project is mounted.
        for owner, text in ((user, "user"), (project, "project")):
            owner.call("catalog", "init")
            grants.append(("--graphql-public", "--graphql-catalog", owner.job / "store",
                           "--graphql-catalog-config", owner.job / "config"))
            with web.Server(world, *grants[-1], REGISTRY, *ALL_GRANTS) as server:
                self.accepted(server, "register", {"definition": self.definition("demo", text)})
                server.stop()
        seeded = project.state()
        with web.Server(world, *grants[0], REGISTRY, *ALL_GRANTS, "--graphql-catalog-project",
                        project.job / "store", "--graphql-catalog-project-config", project.job / "config") as server:
            shadow, codes = self.inspect(server, demo)
            require(codes == [] and shadow["scope"] == "PROJECT" and shadow["provenance"] == "IMMUTABLE"
                    and shadow["mutable"] is False, f"AUTO did not prefer the project entry: {shadow} {codes}")
            own, codes = self.inspect(server, {**demo, "scope": "USER"})
            require(codes == [] and own["scope"] == "USER" and own["originId"] != shadow["originId"],
                    f"USER scope: {own} {codes}")
            pinned, codes = self.inspect(server, {**demo, "originId": own["originId"]})
            require(codes == [] and pinned["scope"] == "USER", f"a user origin did not pin: {pinned} {codes}")
            for filters in ({"scope": "PROJECT"}, {"provenance": "IMMUTABLE"}, {"mutable": False}):
                require(self.listed(server, filters) == ["demo"], f"filter {filters} lost the project entry")
            require(self.listed(server) == ["demo", "demo"], "the list lost a partition")
            for operation, value in (
                    ("update", {"target": demo, "definition": self.definition("demo", "changed")}),
                    ("delete", {"target": demo}),
                    ("deactivate", {"target": demo}),
                    ("register", {"definition": self.definition("demo", "changed"), "overwrite": True})):
                self.refused(user, server, operation, value, "IMMUTABLE_WORKFLOW")
            server.stop()
        require(project.state() == seeded, "the read only project store changed")
        done = world.run("serve", "--port", "0", *grants[0], REGISTRY, "--graphql-catalog-project",
                         user.job / "store", "--graphql-catalog-project-config", user.job / "config")
        require(done.returncode != 0 and not done.stdout, f"overlapping project root listened: {done.returncode}")

    def whole(self, entry, workflow_id, state):
        """One standalone entry carries all 15 members and no ungranted source."""
        self.require(entry is not None and set(entry) == MEMBERS and entry["workflowId"] == workflow_id
                     and entry["activationState"] == state and entry["scope"] == "USER"
                     and entry["definition"] is None, f"standalone entry of {workflow_id}: {entry}")

    def standalone(self, binary, stack, world):
        """The retained --catalog, activation and consolidation hosts project the same entry."""
        # odin/catalog is on the import path once the definition gate is loaded.
        from check_server import Server
        require, web = self.require, self.web
        fixture = self.edits.Fixture(binary, None, stack)
        fixture.call("catalog", "init")
        grant = ("--graphql-public", "--graphql-catalog", fixture.job / "store",
                 "--graphql-catalog-config", fixture.job / "config")
        made = {}
        with web.Server(world, *grant, REGISTRY, *ALL_GRANTS) as server:
            for name in ("demo", "other"):
                made[name] = self.accepted(server, "register",
                                           {"definition": self.definition(name, name)})["workflow"]
            server.stop()
        replacement = fixture.job / "project" / "merged.json"
        replacement.write_bytes(self.edits.document("merged", "m"))
        replacement.chmod(0o600)

        def host(name, *flags):
            return Server(binary, fixture.env, fixture.fds, fixture.job / "cwd", fixture.job, name, flags,
                          secrets.token_hex(32))

        def answer(served, query, root):
            status, raw = served.gql(query)
            body = json.loads(raw) if status == 200 else {}
            require(body.get("data") and "errors" not in body, f"standalone {root}: {status} {raw[:600]!r}")
            return body["data"][root]

        def target(name):
            return '{workflowId: "%s", scope: USER, originId: "%s"}' % (name, made[name]["originId"])

        before = fixture.state()
        with host("standalone-read", "--read") as served:
            listed = answer(served, "{ workflows { workflows { %s } errors { code } } }" % ENTRY, "workflows")
        require(listed["errors"] == [] and len(listed["workflows"]) == 2, f"standalone list: {listed}")
        for entry in listed["workflows"]:
            self.whole(entry, entry["workflowId"], "ACTIVE")
            require(entry["definitionRevision"] is None, f"standalone list revision: {entry}")
        require(fixture.state() == before, "the standalone read changed the store")

        with host("standalone-activation", "--activate", "--deactivate") as served:
            for root, expected, state in (("deactivateWorkflow", "ACTIVE", "DEACTIVATED"),
                                          ("activateWorkflow", "DEACTIVATED", "ACTIVE")):
                query = ('mutation { %s(input: {target: %s, expectedDefinitionRevision: "%s", '
                         'expectedActivationState: %s}) { %s } }'
                         % (root, target("demo"), made["demo"]["definitionRevision"], expected, PAYLOAD))
                result = answer(served, query, root)
                require(result["accepted"] is True and result["errors"] == [] and result["retiredWorkflows"] == [],
                        f"standalone {root}: {result}")
                self.whole(result["workflow"], "demo", state)

        with host("standalone-consolidation", "--once", "--consolidate", "--replacement-bundle",
                  "bundle=merged.json") as served:
            query = ('mutation { consolidateWorkflows(input: {sources: [%s, %s], replacement: '
                     '{kind: MANAGED_REFERENCE, value: "bundle"}, retireMode: DEACTIVATE, request: "%s"}) { %s } }'
                     % (target("other"), target("demo"), secrets.token_hex(16), PAYLOAD))
            result = answer(served, query, "consolidateWorkflows")
        require(result["accepted"] is True and result["errors"] == [], f"standalone consolidation: {result}")
        self.whole(result["workflow"], "merged", "ACTIVE")
        require(len(result["retiredWorkflows"]) == 2, f"standalone retirement: {result}")
        for entry, name in zip(result["retiredWorkflows"], ("other", "demo")):
            self.whole(entry, name, "DEACTIVATED")

    def run(self, binary):
        require, web = self.require, self.web
        with ExitStack() as stack:
            fixture = self.edits.Fixture(binary, None, stack)
            fixture.call("catalog", "init")
            world = web.World(self.edits.SCRATCH, binary, "public-catalog")
            grant = ("--graphql-public", "--graphql-catalog", fixture.job / "store",
                     "--graphql-catalog-config", fixture.job / "config")
            bundles = []
            for handle, name in BUNDLES:
                path = fixture.job / f"{handle}.json"
                path.write_bytes(self.edits.document(name, handle))
                path.chmod(0o600)
                bundles += ["--graphql-catalog-bundle", f"{handle}={path}"]
            try:
                server = web.Server(world, *grant, REGISTRY, *ALL_GRANTS, *bundles,
                                    "--graphql-catalog-consolidate-min", "1")
            except AssertionError as error:
                require(False, f"noko serve --graphql-public does not mount the public catalog registry: {error}")
            with server:
                body = server.query(EMPTY_LIST)
                require(body == {"data": {"workflows": {"workflows": [], "errors": []}}}, f"empty registry: {body}")
                self.authoring(fixture, server)
                self.activation(fixture, server)
                self.consolidation(fixture, server)
                server.stop()
            # A restarted process reads the committed outcome and writes nothing.
            state = fixture.state()
            with web.Server(world, *grant, REGISTRY) as server:
                require(self.listed(server) == ["merged"], "the restarted host lost the committed outcome")
                self.ungranted(fixture, server)
                server.stop()
            require(fixture.state() == state, "the read only host changed the store")
            self.siblings(fixture, world, grant)
            self.bounds(fixture, world, grant)
            self.precedence(binary, stack, world)
            self.standalone(binary, stack, world)
            # The history grant alone declares no registry root.
            with web.Server(world, *grant) as server:
                web.no_data(server.query(EMPTY_LIST))
                server.stop()
            for bad in (("--graphql-catalog-consolidate-max", "8"), ("--graphql-catalog-consolidate-min", "0"),
                        (REGISTRY,)):
                done = world.run("serve", "--port", "0", *grant, REGISTRY, *bad)
                require(done.returncode != 0 and not done.stdout, f"{bad} listened: {done.returncode}")
