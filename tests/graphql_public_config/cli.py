"""Process acceptance of the configuration and provider grants of
`noko serve --graphql-public`.

Every case uses private synthetic roots below the work directory and IPv4
loopback only. Each server is owned by a context manager and reaped on failure.
"""
import importlib.util
import json
from pathlib import Path
import sys

ROOT = Path(__file__).resolve().parents[2]


def load(name, path):
    spec = importlib.util.spec_from_file_location(name, ROOT / path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


host = load("graphql_web_host_cli", "tests/graphql_web_host/cli.py")
owners = load("local_web_owner", "tests/local_web/owner.py")
check, private_dir, no_data = host.check, host.private_dir, host.no_data
World, Server = host.World, host.Server

PUBLIC = "--graphql-public"
CONFIG = "--graphql-config"
PROVIDER = "--graphql-provider"
CONFLICT = "CONFIGURATION_CONFLICT"
MODEL = "shared-model"

COMBINED = """query Combined($one: String, $skip: Boolean!) {
  webProbe { port instanceStore }
  workflowInstances
  view: configuration { ...View }
  providers { revision providers { instanceId } }
  provider(instanceId: "team") { provider { instanceId driver origin { remote verified } } }
  chosen: modelCatalog(providerInstanceId: $one) { providers { instanceId models { id label sources } } }
  none: modelCatalog(providerInstanceId: "absent") { providers { instanceId } }
  hidden: configuration @skip(if: $skip) { revision }
}
query Other { webProbe { port } }
fragment View on Configuration {
  profile revision appearance { colorScheme }
  server { boundPort state }
  assistant { modelCatalogs { vendor models } }
}"""


def data(reply):
    check(not reply.get("errors") and isinstance(reply.get("data"), dict), f"expected data: {reply}")
    return reply["data"]


def code(reply):
    no_data(reply)
    return reply["errors"][0].get("extensions", {}).get("code")


def combined(server, one):
    value = {"query": COMBINED, "variables": {"one": one, "skip": True}, "operationName": "Combined"}
    status, _, body = server.post(json.dumps(value).encode())
    check(status == 200, f"status {status}")
    return data(json.loads(body))


def provider_cli(world, root, verb, *args):
    done = world.run("provider", verb, *args, "--profile-dir", root, "--profile", "default")
    check(done.returncode == 0, f"provider {verb}: {done.returncode} {done.stderr!r}")
    return done.stdout


def listed(world, root):
    return json.loads(provider_cli(world, root, "list", "--output", "json"))


def image(root):
    """The owner files, without the provider database and lock files."""
    return {str(p.relative_to(root)): p.read_bytes() for p in sorted(root.rglob("*"))
            if p.is_file() and not any(mark in p.name for mark in ("sqlite", ".db", "lock"))}


def refused_start(world, args, status):
    done = world.run("serve", "--port", "0", *args, timeout=30)
    check(done.returncode == status and not done.stdout and done.stderr,
          f"startup {args}: {done.returncode} {done.stderr!r}")
    check(not world.record.exists(), "a refused start published")


def fixture(work, binary, name):
    world = World(work, binary, name)
    owner = owners.Owner(binary, world.base, world.env)
    owner.adopt()
    return world, owner.root


def startup(work, binary):
    world, root = fixture(work, binary, "startup")
    granted = [PUBLIC, "--profile-dir", root]
    read = [CONFIG, "configuration"]
    for args in ([PUBLIC, *read], ["--profile-dir", root, *read], [*granted, "--storage", root]):
        refused_start(world, args, 2)
    fresh = private_dir(world.base / "fresh")
    for args in ([*granted, *read, *read],
                 [*granted, CONFIG, "updateAppearanceConfiguration", CONFIG, "updateHTTPServerConfiguration"],
                 [*granted, PROVIDER, "add"],
                 [*granted, PROVIDER, "list", "--expected-revision", "0"],
                 [PUBLIC, "--profile-dir", fresh, *read],
                 [*granted, *read, "--store", root, "--scope", "user"]):
        refused_start(world, args, 1)


def reads(work, binary):
    world, root = fixture(work, binary, "reads")
    store = private_dir(world.base / "instances")
    provider_cli(world, root, "add", "--id", "team", "--driver", "codex", "--custom-model", MODEL,
                 "--expected-revision", "0")
    grant = [PUBLIC, "--store", store, "--scope", "user", "--profile-dir", root, CONFIG, "configuration",
             PROVIDER, "list", PROVIDER, "show"]
    with Server(world, *grant) as server:
        first = combined(server, "team")
        view = first["view"]
        check(first["webProbe"] == {"port": server.port, "instanceStore": True}, f"probe {first['webProbe']}")
        check(view["profile"] == "default" and view["revision"] == 2
              and view["appearance"] == {"colorScheme": "dark"}
              and view["server"] == {"boundPort": server.port, "state": "running"}, f"view {view}")
        check("hidden" not in first and first["none"] == {"providers": []}, f"filters {first}")
        check(first["provider"]["provider"]["driver"] == "codex"
              and first["provider"]["provider"]["origin"] == {"remote": "local", "verified": True}, f"show {first}")
        chosen = first["chosen"]["providers"]
        check([row["instanceId"] for row in chosen] == ["team"], f"selected {chosen}")
        custom = [m for m in chosen[0]["models"] if m["id"] == MODEL]
        check(custom == [{"id": MODEL, "label": MODEL, "sources": ["custom"]}], f"custom {custom}")
        check(first["providers"]["revision"] == "1", f"revision {first['providers']}")

        provider_cli(world, root, "add", "--id", "other", "--driver", "claude-code", "--custom-model", MODEL,
                     "--expected-revision", "1")
        second = combined(server, "other")
        check(second["providers"]["revision"] == "2"
              and [row["instanceId"] for row in second["chosen"]["providers"]] == ["other"], f"fresh {second}")

        before = image(root)
        no_data(server.query('{ provider(instanceId: "absent") { revision } }'))
        no_data(server.query('mutation { removeProviderInstance(input: {instanceId: "team"}) { revision } }'))
        check(image(root) == before and listed(world, root)["revision"] == "2", "a refused request wrote")
        server.stop()


def writes(work, binary):
    world, root = fixture(work, binary, "writes")
    appearance = ("mutation($i: UpdateAppearanceConfigurationInput!) { updateAppearanceConfiguration(input: $i)"
                  " { revision appearance { colorScheme } } }")
    save = ("mutation($i: SaveProviderInstanceInput!) { saveProviderInstance(input: $i)"
            " { revision provider { instanceId } } }")
    entry = {"instanceId": "team", "driver": "codex", "customModels": [MODEL]}
    value = {"expectedRevision": 2, "expectedProfile": "default", "colorScheme": "light"}
    grant = [PUBLIC, "--profile-dir", root, CONFIG, "updateAppearanceConfiguration",
             PROVIDER, "add", "--expected-revision", "0"]
    with Server(world, *grant) as server:
        before = image(root)
        check(code(server.query(appearance, {"i": {**value, "expectedRevision": 1}})) == CONFLICT, "stale revision")
        check(code(server.query(appearance, {"i": {**value, "expectedProfile": "other"}})) == CONFLICT, "stale profile")
        no_data(server.query(
            "mutation($i: UpdateAppearanceConfigurationInput!) { a: updateAppearanceConfiguration(input: $i)"
            " { revision } b: updateAppearanceConfiguration(input: $i) { revision } }", {"i": value}))
        no_data(server.query("{ configuration { revision } }"))
        check(image(root) == before, "a refused request wrote")
        server.query(
            "mutation($i: UpdateAppearanceConfigurationInput!) { updateAppearanceConfiguration(input: $i)"
            " @skip(if: true) { revision } }", {"i": value})
        check(image(root) == before, "a skipped mutation wrote")

        reply = data(server.query(appearance, {"i": value}))["updateAppearanceConfiguration"]
        check(reply == {"revision": 3, "appearance": {"colorScheme": "light"}}, f"appearance {reply}")
        saved = data(server.query(save, {"i": entry}))["saveProviderInstance"]
        check(saved == {"revision": "1", "provider": {"instanceId": "team"}}, f"saved {saved}")
        check(code(server.query(save, {"i": {**entry, "instanceId": "late"}})) == "PROVIDER_ERROR", "stale add")
        check(listed(world, root)["revision"] == "1", "a stale add wrote")
        server.stop()

    read = [PUBLIC, "--profile-dir", root, CONFIG, "configuration", PROVIDER, "list"]
    with Server(world, *read) as server:
        got = data(server.query("{ configuration { revision appearance { colorScheme } } providers { revision } }"))
        check(got == {"configuration": {"revision": 3, "appearance": {"colorScheme": "light"}},
                      "providers": {"revision": "1"}}, f"reopened {got}")
        server.stop()


def profiles(work, binary):
    world, root = fixture(work, binary, "profiles")
    create = ("mutation($i: ProfileConfigurationInput!) { createProfileConfiguration(input: $i)"
              " { revision profiles } }")
    switch = ("mutation($i: ProfileConfigurationInput!) { switchProfileConfiguration(input: $i)"
              " { revision profile } }")
    value = {"expectedRevision": 2, "expectedProfile": "default", "name": "team"}
    granted = [PUBLIC, "--profile-dir", root]
    with Server(world, *granted, CONFIG, "createProfileConfiguration") as server:
        made = data(server.query(create, {"i": value}))["createProfileConfiguration"]
        check(made == {"revision": 3, "profiles": ["default", "team"]}, f"created {made}")
        server.stop()
    grant = [*granted, CONFIG, "configuration", CONFIG, "switchProfileConfiguration"]
    with Server(world, *grant) as server:
        moved = data(server.query(switch, {"i": {**value, "expectedRevision": 3}}))["switchProfileConfiguration"]
        check(moved == {"revision": 4, "profile": "team"}, f"switched {moved}")
        check(code(server.query("{ configuration { revision } }")) == CONFLICT, "the old pin stayed open")
        server.stop()


def apply(server, field, kind, selection, value):
    document = f"mutation($i: {kind}!) {{ {field}(input: $i) {{ {selection} }} }}"
    return data(server.query(document, {"i": value}))[field]


def settings(root):
    return b"".join(image(root).values())


def settings_writes(work, binary):
    """Assistant, server, storage, directory, instance and event mutations."""
    world, root = fixture(work, binary, "settings")
    granted = [PUBLIC, "--profile-dir", root, CONFIG, "configuration", CONFIG]
    extra = private_dir(world.base / "extra")
    custom = private_dir(world.base / "custom")
    default = private_dir(root / "default" / ".workflow-storage")
    for tree in (custom, default):
        private_dir(tree / "workflows")
        private_dir(tree / "packages")
    fence = {"expectedProfile": "default"}

    with Server(world, *granted, "updateAssistantConfiguration") as server:
        got = apply(server, "updateAssistantConfiguration", "UpdateAssistantConfigurationInput",
                    "revision assistant { assistance }", {**fence, "expectedRevision": 2, "assistance": "helper"})
        check(got == {"revision": 3, "assistant": {"assistance": "helper"}}, f"assistant {got}")
        server.stop()

    with Server(world, *granted, "updateHTTPServerConfiguration") as server:
        got = apply(server, "updateHTTPServerConfiguration", "UpdateHTTPServerConfigurationInput",
                    "revision server { isEnabled configuredPort boundPort restartRequired state }",
                    {"expectedRevision": 3, "configuredPort": 65535, "isEnabled": True})
        check(got == {"revision": 4, "server": {"isEnabled": True, "configuredPort": 65535, "boundPort": server.port,
                                                 "restartRequired": True, "state": "running"}}, f"http {got}")
        server.stop()

    selection = "revision workflowStorage { directory isDefault }"
    for revision, target, value in ((4, custom, {"directory": str(custom)}), (5, default, {})):
        with Server(world, *granted, "updateWorkflowStorageConfiguration", "--storage", target) as server:
            got = apply(server, "updateWorkflowStorageConfiguration", "UpdateWorkflowStorageConfigurationInput",
                        selection, {**fence, "expectedRevision": revision, **value})
            check(got == {"revision": revision + 1, "workflowStorage": {
                "directory": str(target), "isDefault": target == default}}, f"storage {got}")
            server.stop()

    stamp = "profile revision"
    with Server(world, *granted, "addWorkflowDirectoryConfiguration", "--directory", extra) as server:
        got = apply(server, "addWorkflowDirectoryConfiguration", "WorkflowDirectoryConfigurationInput", stamp,
                    {**fence, "expectedRevision": 6, "path": str(extra)})
        check(got == {"profile": "default", "revision": 7}, f"directory {got}")
        seen = data(server.query("{ configuration { workflowDirectories } }"))["configuration"]
        check(seen == {"workflowDirectories": [str(extra)]}, f"directories {seen}")
        server.stop()

    binding = ["--instance", "opaque", "--workflow", "flow", "--source-identity", "source"]
    with Server(world, *granted, "updateWorkflowInstanceConfiguration", *binding) as server:
        got = apply(server, "updateWorkflowInstanceConfiguration", "WorkflowInstanceConfigurationInput", stamp,
                    {**fence, "expectedRevision": 7, "identity": "opaque",
                     "workflowVariables": {"note": "synthetic-variable"}})
        check(got == {"profile": "default", "revision": 8}, f"instance {got}")
        check(b"synthetic-variable" in settings(root), "the variables were not saved")
        server.stop()

    event = {**fence, "expectedRevision": 8, "identity": "opaque",
             "source": {"id": "event", "kind": "cron", "schedule": "* * * * *"},
             "binding": {"id": "synthetic-binding", "sourceId": "event", "workflowName": "flow", "enabled": True,
                         "inputMapping": {"mode": "event-input", "mirrorToHumanInput": True}}}
    with Server(world, *granted, "registerEventSourceConfiguration", *binding) as server:
        got = apply(server, "registerEventSourceConfiguration", "EventSourceConfigurationInput", stamp, event)
        check(got == {"profile": "default", "revision": 9}, f"event {got}")
        check(b"synthetic-binding" in settings(root), "the binding was not saved")
        server.stop()


def removal(work, binary):
    world, root = fixture(work, binary, "removal")
    granted = [PUBLIC, "--profile-dir", root, CONFIG]
    for field, revision, remaining in (("createProfileConfiguration", 2, ["default", "team"]),
                                       ("removeProfileConfiguration", 3, ["default"])):
        with Server(world, *granted, field) as server:
            got = apply(server, field, "ProfileConfigurationInput", "revision profiles",
                        {"expectedRevision": revision, "expectedProfile": "default", "name": "team"})
            check(got == {"revision": revision + 1, "profiles": remaining}, f"{field} {got}")
            server.stop()


def provider_changes(work, binary):
    """Guarded update with an explicit clear, then refresh and removal."""
    world, root = fixture(work, binary, "changes")
    provider_cli(world, root, "add", "--id", "team", "--driver", "codex", "--custom-model", MODEL,
                 "--expected-revision", "0")
    document = '{ modelCatalog(providerInstanceId: "team") { providers { models { id } } } }'

    def launch(operation):
        return [PUBLIC, "--profile-dir", root, PROVIDER, "list", PROVIDER, operation,
                "--expected-revision", listed(world, root)["revision"]]

    def models(server):
        rows = data(server.query(document))["modelCatalog"]["providers"]
        return [model["id"] for row in rows for model in row["models"]]

    with Server(world, *launch("update")) as server:
        check(MODEL in models(server), "the custom model is missing before the update")
        got = apply(server, "saveProviderInstance", "SaveProviderInstanceInput", "provider { instanceId }",
                    {"instanceId": "team", "customModels": []})
        check(got == {"provider": {"instanceId": "team"}}, f"update {got}")
        check(MODEL not in models(server), "an explicit empty list did not clear")
        server.stop()

    for operation, field, kind, value, kept in (
            ("refresh", "refreshProviders", "RefreshProvidersInput", {}, True),
            ("remove", "removeProviderInstance", "RemoveProviderInstanceInput", {"instanceId": "team"}, False)):
        with Server(world, *launch(operation)) as server:
            got = apply(server, field, kind, "providers { instanceId }", value)
            check(("team" in [row["instanceId"] for row in got["providers"]]) is kept, f"{operation} {got}")
            server.stop()
    check("team" not in [row["id"] for row in listed(world, root)["providers"]], "removal did not persist")


def main():
    work = Path(sys.argv[1]).resolve(strict=True)
    for binary in sys.argv[2:]:
        for case in (startup, reads, writes, profiles, settings_writes, removal, provider_changes):
            case(work, binary)
            print("ok", case.__name__, Path(binary).parent.name)


if __name__ == "__main__":
    main()
