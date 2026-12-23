"""Cross-mode acceptance of the shared configuration owner.

usage: check.py NOKO [NOKO...]

Each binary serves real authenticated loopback requests over one private
synthetic root. The CLI and every GraphQL mode must see one revision.
"""
import http.client
import json
import os
import pathlib
import subprocess
import sys
import tempfile

TOKEN = "0123456789abcdef" * 4
failures = []


def check(cond, what, detail=""):
    if not cond:
        failures.append(what)
        print(f"FAIL: {what} {detail}")


class Env:
    def __init__(self, binary):
        base = pathlib.Path(tempfile.mkdtemp(prefix="owner-", dir=os.environ["RAVEN_RUN_DIR"]))
        self.base = pathlib.Path(os.path.realpath(base))
        self.bin = os.path.realpath(binary)
        self.root = self.base / "root"
        for path in (self.root, self.base / "home", self.base / "tmp"):
            path.mkdir(mode=0o700)
            os.chmod(path, 0o700)
        tmp = str(self.base / "tmp")
        self.env = {"PATH": "/usr/bin:/bin", "HOME": str(self.base / "home"),
                    "TMPDIR": tmp, "TMP": tmp, "TEMP": tmp}

    def cli(self, *args):
        return subprocess.run([self.bin, *map(str, args)], capture_output=True, text=True,
                              timeout=60, env=self.env, cwd=self.base)

    def config(self, *args):
        return self.cli("config", *args, "--profile-dir", self.root, "--profile", "default",
                        "--output", "json")

    def revision(self):
        done = self.config("show")
        check(done.returncode == 0, "config show", done.stdout + done.stderr)
        return json.loads(done.stdout)["data"]["revision"] if done.returncode == 0 else None

    def serve(self, args):
        proc = subprocess.Popen([self.bin, "workflow", "serve", *map(str, args)],
                                stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                stderr=subprocess.PIPE, env=self.env, cwd=self.base)
        proc.stdin.write((TOKEN + "\n").encode())
        proc.stdin.close()
        line = proc.stdout.readline().decode()
        if not (line.startswith("http://127.0.0.1:") and line.endswith("/graphql\n")):
            proc.kill()
            proc.wait()
            raise SystemExit(f"server did not start: {args} {line!r}")
        return proc, int(line.split(":")[2].split("/")[0])

    def post(self, server, document, variables=None):
        proc, port = server
        conn = http.client.HTTPConnection("127.0.0.1", port, timeout=30)
        payload = {"query": document}
        if variables is not None:
            payload["variables"] = variables
        try:
            conn.request("POST", "/graphql", json.dumps(payload),
                         {"Authorization": f"Bearer {TOKEN}", "Content-Type": "application/json"})
            body = conn.getresponse().read()
        finally:
            conn.close()
            try:
                proc.wait(timeout=60)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait()
            proc.stdout.close()
            proc.stderr.close()
        return json.loads(body)

    def unified(self, field):
        return ["--configuration", "--profiles", "--profile-dir", self.root, "--allow", field, "--once"]

    def ask(self, args, document, variables=None):
        return self.post(self.serve(args), document, variables)

    def mkdir(self, name):
        path = self.base / name
        path.mkdir(mode=0o700)
        os.chmod(path, 0o700)
        return path

    def image(self):
        path = self.root / ".profiles"
        return path.read_bytes() if path.exists() else None


def code(doc):
    try:
        return doc["errors"][0]["extensions"]["code"]
    except (KeyError, IndexError, TypeError):
        return None


def mutation(field, fields, selection="revision"):
    return f"mutation {{ {field}(input: {{{fields}}}) {{ {selection} }} }}"


def switch_document(revision, expected, name):
    return mutation("switchProfileConfiguration",
                    f'expectedRevision: {revision}, expectedProfile: "{expected}", name: "{name}"',
                    "profile revision profiles")


def scenario(binary):
    env = Env(binary)
    init = env.config("init")
    check(init.returncode == 0, "init", init.stdout + init.stderr)
    done = env.config("set", "run_store", "kept runs", "--expected-revision", "1")
    check(done.returncode == 0, "set before adoption", done.stdout + done.stderr)

    old_paint = ["--configuration", "--profile-dir", env.root, "--profile", "default",
                 "--allow", "update-appearance", "--once"]
    doc = env.ask(old_paint, mutation(
        "updateAppearanceConfiguration",
        'expectedProfile: "default", expectedRevision: "2", colorScheme: "DARK"'))
    check(doc.get("data") == {"updateAppearanceConfiguration": {"revision": "3"}}, "old paint", doc)
    check(not (env.root / ".adopted").exists(), "older forms alone do not adopt")

    create = "createProfileConfiguration"
    doc = env.ask(env.unified(create), mutation(
        create, 'expectedRevision: 3, expectedProfile: "default", name: "other"'))
    check(doc.get("data") == {create: {"revision": 4}}, "create adopts", doc)
    frozen = (env.root / "default" / "settings").read_bytes()

    stale = env.config("set", "artifact_root", "out", "--expected-revision", "3")
    check(stale.returncode == 3, "stale CLI write", stale.stdout + stale.stderr)
    check(env.revision() == "4", "CLI reads the shared revision")

    old_switch = ["--configuration-profiles", "--profile-dir", env.root,
                  "--allow", "switch-profile", "--once"]
    doc = env.ask(old_switch, switch_document(4, "default", "other"))
    check(doc.get("data") == {"switchProfileConfiguration": {
        "profile": "other", "revision": 5, "profiles": ["default", "other"]}}, "old switch", doc)

    paint = "updateAppearanceConfiguration"
    doc = env.ask(env.unified(paint), mutation(
        paint, 'expectedRevision: 5, expectedProfile: "other", colorScheme: "light"'))
    check(doc.get("data") == {paint: {"revision": 6}}, "unified paint", doc)

    admin = ["--configuration-admin", "default", "--root", env.root, "--once",
             "--allow", "updateHTTPServerConfiguration"]
    doc = env.ask(admin, mutation(
        "updateHTTPServerConfiguration", "expectedRevision: 6, configuredPort: 9100"))
    check(doc.get("data") == {"updateHTTPServerConfiguration": {"revision": 7}}, "old admin", doc)

    query = ("{ configuration { profile revision profiles appearance { colorScheme } "
             "server { configuredPort } } }")
    doc = env.ask(env.unified("configuration"), query)
    check(doc.get("data") == {"configuration": {
        "profile": "other", "revision": 7, "profiles": ["default", "other"],
        "appearance": {"colorScheme": "light"}, "server": {"configuredPort": 9100}}},
        "one snapshot", doc)

    # Two live processes hold the same expectation. Exactly one commits.
    field = "switchProfileConfiguration"
    first = env.serve(env.unified(field))
    second = env.serve(env.unified(field))
    won = env.post(first, switch_document(7, "other", "default"))
    lost = env.post(second, switch_document(7, "other", "default"))
    check(won.get("data", {}).get(field, {}).get("revision") == 8, "winner", won)
    check(code(lost) == "CONFIGURATION_CONFLICT", "loser", lost)
    check(env.revision() == "8", "exactly one commit")

    # A process that dies before its request leaves the store unchanged.
    before = (env.root / ".profiles").read_bytes()
    proc, _ = env.serve(env.unified(field))
    proc.kill()
    proc.wait()
    proc.stdout.close()
    proc.stderr.close()
    check((env.root / ".profiles").read_bytes() == before, "killed launch")
    check((env.root / "default" / "settings").read_bytes() == frozen, "older file frozen")

    # Aliases, the single root limit and error paths through the real binary.
    def third(alias, revision):
        return (f'{alias}: {create}(input: {{expectedRevision: {revision}, '
                f'expectedProfile: "default", name: "third"}}) {{ r: revision }}')

    doc = env.ask(env.unified(create), f"mutation {{ {third('a', 8)} {third('b', 8)} }}")
    check(bool(doc.get("errors")) and not doc.get("data"), "two aliased roots", doc)
    check((env.root / ".profiles").read_bytes() == before, "two aliased roots publish nothing")
    doc = env.ask(env.unified(create), f"mutation {{ {third('made', 7)} }}")
    check(code(doc) == "CONFIGURATION_CONFLICT" and doc["errors"][0].get("path") == ["made"],
          "stale alias path", doc)
    check((env.root / ".profiles").read_bytes() == before, "stale alias publishes nothing")
    doc = env.ask(env.unified(create), f"mutation {{ {third('made', 8)} }}")
    check(doc.get("data") == {"made": {"r": 9}}, "aliased create", doc)
    check(env.revision() == "9", "CLI reads the aliased commit")

    for mixed in (["--configuration", "--configuration-profiles"],
                  ["--configuration", "--configuration-admin", "default"],
                  env.unified("unknownField")):
        refused = env.cli("workflow", "serve", *mixed)
        check(refused.returncode == 2, "mixed form exits 2", mixed)


def refusals(binary):
    """Missing, mixed and foreign authority through the real binary."""
    env = Env(binary)
    check(env.config("init").returncode == 0, "refusals init")
    settings = env.root / "default" / "settings"
    before = settings.read_bytes()
    directory = str(env.mkdir("granted"))
    binding = ["--instance", "i", "--workflow", "w", "--source-identity", "s"]
    launches = [
        ("addWorkflowDirectoryConfiguration", []),
        ("addWorkflowDirectoryConfiguration", ["--storage", directory]),
        ("updateWorkflowStorageConfiguration", []),
        ("updateWorkflowStorageConfiguration", ["--directory", directory]),
        ("updateWorkflowInstanceConfiguration", binding[:4]),
        ("registerEventSourceConfiguration", []),
        ("registerEventSourceConfiguration", binding + ["--workdir", directory]),
        ("createProfileConfiguration", ["--directory", directory]),
        ("updateHTTPServerConfiguration", binding),
        ("configuration", ["--directory", directory]),
    ]
    for field, grants in launches:
        done = env.cli("workflow", "serve", *env.unified(field), *grants)
        check(done.returncode == 2 and done.stdout == "", "refused launch", f"{field} {grants}")

    create = "createProfileConfiguration"
    document = mutation(create, 'expectedRevision: 1, expectedProfile: "default", name: "other"')
    for label, headers in (("wrong bearer", {"Authorization": "Bearer " + "f" * 64}), ("no bearer", {})):
        proc, port = env.serve(env.unified(create))
        conn = http.client.HTTPConnection("127.0.0.1", port, timeout=30)
        try:
            conn.request("POST", "/graphql", json.dumps({"query": document}),
                         {**headers, "Content-Type": "application/json"})
            response = conn.getresponse()
            response.read()
            check(response.status == 401, label, response.status)
        finally:
            conn.close()
            proc.kill()
            proc.wait()
            proc.stdout.close()
            proc.stderr.close()
    check(env.image() is None and not (env.root / ".adopted").exists(), "refusals do not adopt")
    check(settings.read_bytes() == before, "refusals keep the older settings")


def reference_fixture(binary):
    """Port of the Rust a5e62e1 workflow path and instance tests.

    The legacy state is revision 7 and dark. Local differences from Rust are
    absolute paths, one exact grant per launch, no provisioning and refusal of
    environment fields.
    """
    env = Env(binary)
    check(env.config("init").returncode == 0, "fixture init")
    for revision in range(1, 6):
        done = env.config("set", "run_store", f"runs {revision}", "--expected-revision", revision)
        check(done.returncode == 0, "fixture seed", done.stdout + done.stderr)
    paint = ["--configuration", "--profile-dir", env.root, "--profile", "default",
             "--allow", "update-appearance", "--once"]
    doc = env.ask(paint, mutation(
        "updateAppearanceConfiguration",
        'expectedProfile: "default", expectedRevision: "6", colorScheme: "dark"'))
    check(doc.get("data") == {"updateAppearanceConfiguration": {"revision": "7"}}, "fixture dark", doc)

    for name in ("extra", "extra/a", "extra/z", "external", "storage", "storage/data",
                 "storage/data/workflows", "storage/data/packages", "storage/partial",
                 "storage/partial/workflows"):
        env.mkdir(name)
    path_a, path_z = str(env.base / "extra" / "a"), str(env.base / "extra" / "z")
    selected, partial = str(env.base / "storage" / "data"), str(env.base / "storage" / "partial")
    default_storage = env.root / "default" / ".workflow-storage"

    state = ("{ configuration { revision appearance { colorScheme } "
             "workflowStorage { directory isDefault } } }")
    doc = env.ask(env.unified("configuration"), state)
    check(doc.get("data") == {"configuration": {
        "revision": 7, "appearance": {"colorScheme": "dark"},
        "workflowStorage": {"directory": str(default_storage), "isDefault": True}}},
        "legacy state read", doc)
    check(not default_storage.exists() and env.image() is None, "a read provisions nothing")

    add = "addWorkflowDirectoryConfiguration"
    for revision, path in ((7, path_z), (8, path_a), (9, path_a)):
        doc = env.ask(env.unified(add) + ["--directory", path], mutation(
            add, f'expectedRevision: {revision}, expectedProfile: "default", path: {json.dumps(path)}',
            "profile revision"))
        check(doc.get("data") == {add: {"profile": "default", "revision": revision + 1}},
              "fixture add", doc)

    store = "updateWorkflowStorageConfiguration"

    def storage(grant, revision, profile, directory, selection="revision"):
        document = (f"mutation($i: UpdateWorkflowStorageConfigurationInput!) "
                    f"{{ {store}(input: $i) {{ {selection} }} }}")
        return env.ask(env.unified(store) + ["--storage", grant], document,
                       {"i": {"expectedRevision": revision, "expectedProfile": profile,
                              "directory": directory}})

    before = env.image()
    for grant, revision, profile, want in (
            (partial, 10, "default", "CONFIGURATION_UNAVAILABLE"),
            (selected, 9, "default", "CONFIGURATION_CONFLICT"),
            (selected, 10, "other", "CONFIGURATION_CONFLICT")):
        doc = storage(grant, revision, profile, grant)
        check(code(doc) == want, "refused storage", (want, doc))
        check(env.image() == before, "refused storage publishes nothing")
    check(not os.path.exists(os.path.join(partial, "packages")), "nothing is provisioned")

    full = "revision workflowDirectories workflowStorage { directory isDefault }"
    doc = storage(selected, 10, "default", selected, full)
    check(doc.get("data") == {store: {
        "revision": 11, "workflowDirectories": [path_a, path_z],
        "workflowStorage": {"directory": selected, "isDefault": False}}}, "fixture storage", doc)

    create, switch = "createProfileConfiguration", "switchProfileConfiguration"
    doc = env.ask(env.unified(create), mutation(
        create, 'expectedRevision: 11, expectedProfile: "default", name: "other"'))
    check(doc.get("data") == {create: {"revision": 12}}, "fixture create", doc)
    doc = env.ask(env.unified(switch), mutation(
        switch, 'expectedRevision: 12, expectedProfile: "default", name: "other"', full))
    check(doc.get("data") == {switch: {
        "revision": 13, "workflowDirectories": [],
        "workflowStorage": {"directory": str(env.root / "other" / ".workflow-storage"),
                            "isDefault": True}}},
        "a new profile starts with default paths", doc)
    doc = env.ask(env.unified(switch), switch_document(13, "other", "default"))
    check((doc.get("data") or {}).get(switch, {}).get("revision") == 14, "switch back", doc)

    # Blank text with a newline means reset, as in the Rust test.
    blank = " \n "
    before = env.image()
    doc = storage(str(default_storage), 14, "default", blank)
    check(code(doc) == "CONFIGURATION_UNAVAILABLE" and env.image() == before,
          "reset needs the default tree", doc)
    check(not default_storage.exists(), "reset provisions nothing")
    for path in (default_storage, default_storage / "workflows", default_storage / "packages"):
        path.mkdir(mode=0o700)
        os.chmod(path, 0o700)
    doc = storage(str(default_storage), 14, "default", blank, full)
    check(doc.get("data") == {store: {
        "revision": 15, "workflowDirectories": [path_a, path_z],
        "workflowStorage": {"directory": str(default_storage), "isDefault": True}}},
        "fixture reset", doc)
    check(os.path.isdir(os.path.join(selected, "workflows")), "reset keeps prior data")

    instance, event = "updateWorkflowInstanceConfiguration", "registerEventSourceConfiguration"

    def binding(workflow):
        return ["--instance", "opaque", "--workflow", workflow, "--source-identity", "source"]

    def patch(revision, **fields):
        document = (f"mutation($i: WorkflowInstanceConfigurationInput!) "
                    f"{{ {instance}(input: $i) {{ profile revision }} }}")
        values = {"expectedRevision": revision, "expectedProfile": "default",
                  "identity": "opaque", "workingDirectory": path_a,
                  "workflowVariables": {"number": 3}, **fields}
        return env.ask(env.unified(instance) + binding("workflow") + ["--workdir", path_a],
                       document, {"i": values})

    secret = "sensitive-fixture-value-94a"
    before = env.image()
    doc = patch(15, environmentVariableUpdates={"SECRET": secret, "EMPTY": ""})
    check(code(doc) == "CONFIGURATION_UNAVAILABLE" and secret not in json.dumps(doc),
          "environment updates are refused", doc)
    doc = patch(15, workingDirectory=str(env.base / "external"))
    check(code(doc) == "FORBIDDEN", "ungranted working directory", doc)
    check(env.image() == before, "refused instance patches publish nothing")
    doc = patch(15)
    check(doc.get("data") == {instance: {"profile": "default", "revision": 16}}, "fixture instance", doc)
    check(code(patch(15)) == "CONFIGURATION_CONFLICT", "stale instance replay")

    def register(revision, workflow="workflow", change=None, grant="workflow"):
        source = {"id": "event", "kind": "cron", "schedule": "* * * * *"}
        bound = {"id": "binding", "sourceId": "event", "workflowName": workflow, "enabled": True,
                 "inputMapping": {"mode": "event-input", "mirrorToHumanInput": True}}
        if change:
            change(bound)
        document = (f"mutation($i: EventSourceConfigurationInput!) "
                    f"{{ {event}(input: $i) {{ profile revision }} }}")
        return env.ask(env.unified(event) + binding(grant), document, {"i": {
            "expectedRevision": revision, "expectedProfile": "default", "identity": "opaque",
            "source": source, "binding": bound}})

    before = env.image()
    for label, workflow, change, want in (
            ("wrong workflow", "other", None, "INVALID_CONFIGURATION"),
            ("wrong source", "workflow", lambda b: b.update(sourceId="wrong"), "INVALID_CONFIGURATION"),
            ("malformed enabled", "workflow", lambda b: b.update(enabled="yes"), "INVALID_CONFIGURATION"),
            ("malformed mirror", "workflow",
             lambda b: b["inputMapping"].update(mirrorToHumanInput="yes"), "INVALID_CONFIGURATION"),
            ("template", "workflow",
             lambda b: b["inputMapping"].update(mode="template"), "CONFIGURATION_UNAVAILABLE")):
        doc = register(16, workflow, change)
        check(code(doc) == want, label, doc)
        check(env.image() == before, f"{label} publishes nothing")
    doc = register(16)
    check(doc.get("data") == {event: {"profile": "default", "revision": 17}}, "fixture event", doc)
    check(code(register(16)) == "CONFIGURATION_CONFLICT", "stale event replay")
    after = env.image() or b""
    doc = register(17, "other", grant="other")
    check(code(doc) == "CONFIGURATION_UNAVAILABLE", "a saved instance is never rebound", doc)
    check(env.image() == after, "rebinding publishes nothing")

    for value in (b'{"number":3}', b"* * * * *", path_a.encode()):
        check(value in after, "reopened private value", value)
    check(secret.encode() not in after, "no environment value is stored")
    doc = env.ask(env.unified("configuration"),
                  "{ configuration { revision profile profiles workflowDirectories } }")
    check(doc.get("data") == {"configuration": {
        "revision": 17, "profile": "default", "profiles": ["default", "other"],
        "workflowDirectories": [path_a, path_z]}}, "public snapshot", doc)


if len(sys.argv) < 2 or not os.environ.get("RAVEN_RUN_DIR"):
    sys.exit("usage: check.py NOKO [NOKO...] with RAVEN_RUN_DIR set")
for binary in sys.argv[1:]:
    scenario(binary)
    refusals(binary)
    reference_fixture(binary)
if failures:
    sys.exit(f"{len(failures)} checks failed")
print("shared owner acceptance ok")
