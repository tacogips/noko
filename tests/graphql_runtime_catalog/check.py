#!/usr/bin/env python3
"""Acceptance for the runtime model catalog behind the configuration and
provider GraphQL roots.

    .raven/raven builds run -- python3 -B tests/graphql_runtime_catalog/check.py BINARY [BINARY ...]

Every case uses the real executable, fresh synthetic profiles inside
RAVEN_RUN_DIR and a real ephemeral loopback socket. Expected catalogs are
derived from the ordinary `noko provider list` command. No network, provider,
credential, user data or UI. Stdlib only.
"""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
sys.path.insert(0, str(ROOT / "tests"))
from noko_simulation import run_dir  # noqa: E402
import one_shot  # noqa: E402

if not os.environ.get("RAVEN_RUN_DIR"):
    sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
if len(sys.argv) < 2 or not all(os.path.isabs(a) for a in sys.argv[1:]):
    sys.exit("usage: check.py ABSOLUTE_PATH_TO_NOKO [...]")
RUN = Path(tempfile.mkdtemp(prefix="runtime-catalog.", dir=run_dir(ROOT))).resolve()
KEY_NAME = "NOKO_SYNTHETIC_API_KEY"
KEY_VALUE = "synthetic-credential-canary-57c"
# No model name is built in: these are the user's own defaults for the scenarios.
# The names are synthetic and differ for each route.
CLAUDE, CODEX, AGY = "synthetic-claude-a", "synthetic-codex-b", "synthetic-agy-c"


def private_home(name, codex=CODEX):
    """A private HOME whose models file configures one default per route."""
    home = Path(tempfile.mkdtemp(prefix=f"{name}.", dir=RUN))
    for directory in (home / ".noko", home / ".noko" / "nokoapp"):
        directory.mkdir(mode=0o700)
    models = home / ".noko" / "nokoapp" / "models.conf"
    models.write_text(f"format=noko-models-1\nrevision=1\nroute=claude-code\nuser={CLAUDE}\n"
                      f"route=codex\nuser={codex}\nroute=antigravity\nuser={AGY}\n")
    models.chmod(0o600)
    return {"PATH": "/usr/bin:/bin", "HOME": str(home), "XDG_CONFIG_HOME": str(home),
            "TMPDIR": str(RUN), "TMP": str(RUN), "TEMP": str(RUN), KEY_NAME: KEY_VALUE}


ENV = private_home("no-home")
VENDORS = {"claude-code": "anthropic", "codex": "openai", "antigravity": "google"}
FAILURES = []
CHECKED = [0]
OUTPUT = []

VIEW = ("profile revision profiles assistant { vendor model modelCatalogs { vendor models } } "
        "appearance { colorScheme } server { isEnabled configuredPort boundPort restartRequired state }")
INSTANCES = "providers { instanceId driver availability models { id label origin { remote } } } revision"


def check(cond, what):
    CHECKED[0] += 1
    if not cond:
        FAILURES.append(what)
        print(f"FAIL {what}", flush=True)
    return cond


def codes(body):
    return [e.get("extensions", {}).get("code") for e in body.get("errors", [])]


class Case:
    count = 0

    def __init__(self, binary, env=ENV):
        Case.count += 1
        self.binary, self.env = binary, env
        self.dir = Path(tempfile.mkdtemp(prefix=f"case{Case.count}.", dir=RUN))
        self.root = self.dir / "profiles"
        self.root.mkdir(mode=0o700)
        self.root.chmod(0o700)
        self.init("default")

    def run(self, *args):
        p = subprocess.run([self.binary, *args], capture_output=True, env=self.env, cwd=RUN, timeout=60)
        out = p.stdout.decode()
        OUTPUT.append(out + p.stderr.decode())
        return p.returncode, out

    def init(self, name):
        code, _ = self.run("config", "init", "--profile-dir", str(self.root), "--profile", name, "--output", "json")
        check(code == 0, f"init {name}")

    def pair(self, profile):
        return ["--profile-dir", str(self.root), "--profile", profile]

    def provider_list(self, profile="default"):
        code, out = self.run("provider", "list", "--output", "json", *self.pair(profile))
        check(code == 0, f"provider list {profile}: {out}")
        return json.loads(out) if code == 0 else {"revision": "0", "providers": []}

    def revision(self, profile="default"):
        return self.provider_list(profile)["revision"]

    def provider(self, verb, *args, profile="default"):
        revision = self.revision(profile)
        code, out = self.run("provider", verb, *args, "--expected-revision", revision, *self.pair(profile))
        check(code == 0, f"provider {verb} {args}: {out}")

    def add(self, ident, driver, *models, profile="default", extra=()):
        custom = [part for model in models for part in ("--custom-model", model)]
        self.provider("add", "--id", ident, "--driver", driver, *custom, *extra, profile=profile)

    def expected_catalogs(self, profile="default"):
        """Independent derivation from the ordinary provider command."""
        out = []
        for item in self.provider_list(profile)["providers"]:
            models = [m["id"] for m in item["models"]]
            if not models or item["availability"] in ("failed", "unavailable"):
                continue
            if item["built_in"]:
                if item["driver"] not in VENDORS:
                    continue
                vendor = VENDORS[item["driver"]]
            else:
                vendor = "instance/" + item["id"]
            out.append({"vendor": vendor, "models": models})
        return out

    def serve(self, argv, document, token=None):
        """One host and one request. Returns (status, parsed body)."""
        host = one_shot.Host([self.binary, *argv], self.env, RUN)
        answer = host.send(json.dumps({"query": document}), token)
        # An answer that echoed a bearer holds nothing of what the child wrote.
        check(not answer.echoed, "the bearer is never echoed")
        check(answer.failure is None, f"host {argv[1:]}: {answer.failure} {answer.output!r}")
        OUTPUT.append(answer.text + answer.output)
        try:
            body = json.loads(answer.text)
        except ValueError:
            body = {}
        return answer.status, body

    def unified(self, field, document):
        argv = ["workflow", "serve", "--configuration", "--profiles", "--profile-dir", str(self.root),
                "--allow", field, "--once"]
        return self.serve(argv, document)[1]

    def view(self):
        body = self.unified("configuration", f"{{ configuration {{ {VIEW} }} }}")
        return body.get("data", {}).get("configuration") if "errors" not in body else None

    def view_code(self):
        return codes(self.unified("configuration", f"{{ configuration {{ {VIEW} }} }}"))

    def change(self, field, **values):
        """One fenced unified mutation at the current revision and profile."""
        current = self.unified("configuration", "{ configuration { profile revision } }")
        here = (current.get("data") or {}).get("configuration")
        if here is None:
            # The view can be unavailable. The fence values then come from the
            # last mutation or the older settings file.
            here = self.fence
        fields = {"expectedRevision": here["revision"], "expectedProfile": here["profile"], **values}
        literal = ", ".join(f"{k}: {json.dumps(v)}" for k, v in fields.items())
        body = self.unified(field, f"mutation {{ {field}(input: {{{literal}}}) {{ {VIEW} }} }}")
        done = body.get("data") or {}
        if field in done:
            self.fence = {"profile": done[field]["profile"], "revision": done[field]["revision"]}
        return body

    def choose(self, vendor, model):
        return self.change("updateAssistantConfiguration", vendor=vendor, model=model)

    def chosen(self, vendor, model, label):
        body = self.choose(vendor, model)
        got = (body.get("data") or {}).get("updateAssistantConfiguration", {}).get("assistant", {})
        check((got.get("vendor"), got.get("model")) == (vendor, model), f"{label}: {body}")

    def stored(self):
        """Every durable configuration byte of the root."""
        return {str(p.relative_to(self.root)): p.read_bytes() for p in self.root.rglob("*")
                if p.is_file() and p.name in ("settings", ".profiles", ".adopted")}

    def refused(self, body_of, code, label):
        before = self.stored()
        body = body_of()
        check(codes(body) == [code], f"{label}: expected {code}, got {body}")
        check(self.stored() == before, f"{label}: stored bytes are unchanged")

    def serve_provider(self, operation, document, profile="default", expected=None):
        argv = ["provider", "serve", "--once", "--operation", operation, *self.pair(profile)]
        if expected is not None:
            argv += ["--expected-revision", expected]
        return self.serve(argv, document)[1]

    def instances(self, filter_id=None):
        operand = f"(providerInstanceId: {json.dumps(filter_id)})" if filter_id else ""
        body = self.serve_provider("list", f"{{ modelCatalog{operand} {{ {INSTANCES} }} }}")
        check("errors" not in body, f"modelCatalog: {body}")
        return body.get("data", {}).get("modelCatalog", {}).get("providers", [])


def agreement(c, label):
    """The provider command, both GraphQL catalogs and the model command agree."""
    listed = c.provider_list()["providers"]
    served = c.instances()
    check([(i["id"], i["driver"], [m["id"] for m in i["models"]]) for i in listed] ==
          [(i["instanceId"], i["driver"], [m["id"] for m in i["models"]]) for i in served],
          f"{label}: modelCatalog equals provider list")
    view = c.view()
    if not check(view is not None, f"{label}: configuration view"):
        return view
    catalogs = view["assistant"]["modelCatalogs"]
    check(catalogs == c.expected_catalogs(), f"{label}: modelCatalogs {catalogs}")
    code, out = c.run("model", "list", "--output", "json", *c.pair("default"))
    check(code == 0, f"{label}: model list")
    known = {(m["backend"], m["id"]) for m in json.loads(out)["models"]} if code == 0 else set()
    drivers = {i["id"]: i["driver"] for i in listed}
    wire = {"openai": "open-ai", "openrouter": "open-router", "typesafe": "type-safe"}
    for group in catalogs:
        vendor = group["vendor"]
        if vendor.startswith("instance/"):
            driver = drivers[vendor[len("instance/"):]]
        else:
            driver = {v: k for k, v in VENDORS.items()}[vendor]
        for model in group["models"]:
            check((wire.get(driver, driver), model) in known, f"{label}: model list has {driver} {model}")
    return view


def mutated_view(c, field, body, label):
    """A full mutation result describes its active member from the real registry."""
    view = (body.get("data") or {}).get(field)
    if not check("errors" not in body and view is not None, f"{label}: {body}"):
        return {}
    if view["profile"] == "default":
        want = c.expected_catalogs()
    else:
        # A generated member keeps only the built-in groups.
        want = [g for g in c.expected_catalogs() if not g["vendor"].startswith("instance/")]
    check(view["assistant"]["modelCatalogs"] == want, f"{label}: result modelCatalogs {view}")
    return view


def registration_edits(c):
    """Update, clear, label, show, stale write and removal over loopback HTTP."""
    def web():
        return [i for i in c.provider_list()["providers"] if i["id"] == "web"]

    def web_models():
        return [m["id"] for i in web() for m in i["models"]]

    def save(fields, label):
        body = c.serve_provider("update", 'mutation { saveProviderInstance(input: {instanceId: "web", %s}) '
                                '{ revision } }' % fields, expected=c.revision())
        check("errors" not in body and "data" in body, f"{label}: {body}")

    def show(ident):
        return c.serve_provider("show", '{ provider(instanceId: %s) { provider { instanceId label models { id } } } }'
                                % json.dumps(ident))

    save('label: "Synthetic web"', "label update")
    shown = (show("web").get("data") or {}).get("provider", {}).get("provider", {})
    check(shown.get("label") == "Synthetic web" and "from-http" in [m["id"] for m in shown.get("models", [])],
          f"an omitted model list is preserved: {shown}")
    save('customModels: ["from-update"]', "model update")
    check("from-update" in web_models() and "from-http" not in web_models(), f"replaced models: {web_models()}")
    save("customModels: []", "model clear")
    check(web() and "from-update" not in web_models(), f"an explicit empty list clears: {web_models()}")
    c.refused(lambda: c.choose("instance/web", "from-update"), "INVALID_CONFIGURATION", "cleared model")
    check(codes(show("absent")) == ["PROVIDER_ERROR"], "an unknown show fails")

    before = c.revision()
    remove = 'mutation { removeProviderInstance(input: {instanceId: "web"}) { revision providers { instanceId } } }'
    body = c.serve_provider("remove", remove, expected="0")
    check(codes(body) == ["PROVIDER_ERROR"] and c.revision() == before and web(), f"stale provider write: {body}")
    body = c.serve_provider("remove", remove, expected=before)
    check("errors" not in body and "data" in body and not web(), f"HTTP removal: {body}")
    view = c.view()
    check(view is not None and "instance/web" not in [g["vendor"] for g in view["assistant"]["modelCatalogs"]],
          "a removed registration leaves the catalog")


def other_actor(c):
    """A registration of another actor never reaches this actor's catalogs."""
    actor = ["--actor", "synthetic-other"]
    code, out = c.run("provider", "list", "--output", "json", *actor, *c.pair("default"))
    if not check(code == 0, f"other actor list: {out}"):
        return
    code, out = c.run("provider", "add", "--id", "foreign", "--driver", "codex", "--custom-model", "foreign-model",
                      "--expected-revision", json.loads(out)["revision"], *actor, *c.pair("default"))
    if not check(code == 0, f"other actor add: {out}"):
        return
    check("foreign" not in [i["instanceId"] for i in c.instances()], "modelCatalog is actor bound")
    view = c.view()
    check(view is not None and "instance/foreign" not in [g["vendor"] for g in view["assistant"]["modelCatalogs"]],
          "configuration is actor bound")
    c.refused(lambda: c.choose("instance/foreign", "foreign-model"), "INVALID_CONFIGURATION", "foreign actor model")


def shapes(binary):
    c = Case(binary)
    view = agreement(c, "empty registry")
    check([g["vendor"] for g in view["assistant"]["modelCatalogs"]] == ["anthropic", "openai", "google"],
          "an empty registry offers the built-in defaults only")
    check((view["assistant"]["vendor"], view["assistant"]["model"]) == ("anthropic", CLAUDE), "default selection")
    c.fence = {"profile": view["profile"], "revision": view["revision"]}

    c.add("a", "claude-code", "shared")
    c.add("b", "codex", "shared", "only-b")
    c.add("empty", "openai")
    c.add("route", "cursor-acp", "explicit-model")
    c.add("keyed", "gemini", "api-model", extra=("--api-key-env", KEY_NAME))
    view = agreement(c, "distinct shapes")
    offered = [g["vendor"] for g in view["assistant"]["modelCatalogs"]]
    check(offered == ["anthropic", "openai", "google", "instance/a", "instance/b", "instance/keyed", "instance/route"],
          f"eligible instances: {offered}")
    one = c.instances("route")
    check([(i["instanceId"], [m["id"] for m in i["models"]]) for i in one] == [("route", ["explicit-model"])],
          f"filtered catalog: {one}")
    check(one and one[0]["models"][0]["label"] is None and one[0]["models"][0]["origin"] is None,
          "the serve mount keeps the older model projection")
    check(c.instances("absent") == [], "a filter that names nothing is empty")

    # Save over HTTP and read by the command.
    body = c.serve_provider("add", 'mutation { saveProviderInstance(input: {instanceId: "web", driver: "codex", '
                            'customModels: ["from-http"]}) { revision provider { instanceId } } }',
                            expected=c.revision())
    check("errors" not in body and "data" in body, f"HTTP save: {body}")
    saved = [i for i in c.provider_list()["providers"] if i["id"] == "web"]
    check(saved and "from-http" in [m["id"] for m in saved[0]["models"]], "the command reads the HTTP save")
    c.chosen("instance/web", "from-http", "select the HTTP registration")
    c.chosen("instance/a", "shared", "select instance a")
    c.chosen("instance/b", "only-b", "select instance b")
    view = c.view()
    check(view and (view["assistant"]["vendor"], view["assistant"]["model"]) == ("instance/b", "only-b"),
          "the selection survives a new process")

    c.refused(lambda: c.choose("instance/a", "only-b"), "INVALID_CONFIGURATION", "sibling model")
    c.refused(lambda: c.choose("instance/absent", "shared"), "INVALID_CONFIGURATION", "absent instance")
    c.refused(lambda: c.choose("instance/empty", CLAUDE), "INVALID_CONFIGURATION", "empty instance")
    c.refused(lambda: c.choose("openai", CLAUDE), "INVALID_CONFIGURATION", "vendor without that model")

    before = c.revision()
    body = c.serve_provider("add", 'mutation { saveProviderInstance(input: {instanceId: "acct", driver: "codex", '
                            'account: "someone"}) { revision } }', expected=before)
    check(codes(body) == ["PROVIDER_ERROR"] and c.revision() == before, f"account metadata is refused: {body}")

    status, _ = c.serve(["workflow", "serve", "--configuration", "--profiles", "--profile-dir", str(c.root),
                         "--allow", "configuration", "--once"], "{ configuration { revision } }", token="0" * 64)
    check(status == 401, f"bad bearer: {status}")

    registration_edits(c)
    other_actor(c)

    here = dict(c.fence)
    stale = ('mutation { updateAssistantConfiguration(input: {expectedRevision: %d, expectedProfile: %s, '
             'vendor: "anthropic", model: "%s"}) { revision } }')
    for revision, profile, label in ((here["revision"] - 1, here["profile"], "stale revision"),
                                     (here["revision"], "elsewhere", "foreign profile")):
        document = stale % (revision, json.dumps(profile), CLAUDE)
        c.refused(lambda: c.unified("updateAssistantConfiguration", document), "CONFIGURATION_CONFLICT", label)

    body = c.change_http()
    server = (body.get("data") or {}).get("updateHTTPServerConfiguration", {}).get("server")
    check(server == {"isEnabled": True, "configuredPort": 4321, "boundPort": None, "restartRequired": True,
                     "state": "stopped"}, f"no listener is observed: {body}")


def change_http(c):
    here = c.fence
    return c.unified("updateHTTPServerConfiguration",
                     "mutation { updateHTTPServerConfiguration(input: {expectedRevision: %d, configuredPort: 4321, "
                     "isEnabled: true}) { %s } }" % (here["revision"], VIEW))


Case.change_http = change_http


def availability(binary):
    """Disabled, removed and recreated instances never leak or fall back."""
    c = Case(binary)
    c.add("a", "claude-code", "shared")
    c.add("b", "codex", "shared", "only-b")
    view = c.view()
    c.fence = {"profile": view["profile"], "revision": view["revision"]}
    c.chosen("instance/b", "shared", "select before disabling")

    declared = c.root / "default" / "provider-observations"

    def observe(state):
        declared.write_text(f"local b codex {state}\n")
        declared.chmod(0o600)
        c.provider("refresh")

    observe("unavailable")
    check(c.view_code() == ["CONFIGURATION_UNAVAILABLE"], "a disabled selection is not replaced")
    c.refused(lambda: c.choose("instance/b", "only-b"), "INVALID_CONFIGURATION", "select a disabled instance")
    observe("configured")
    view = agreement(c, "enabled again")
    check(view and view["assistant"]["vendor"] == "instance/b", "the saved selection returns unchanged")

    observe("failed")
    c.chosen("instance/a", "shared", "repair by selecting an eligible instance")
    check("instance/b" not in [g["vendor"] for g in c.view()["assistant"]["modelCatalogs"]], "failed is hidden")
    observe("configured")
    c.chosen("instance/b", "only-b", "select before removal")

    c.provider("remove", "b")
    check(c.view_code() == ["CONFIGURATION_UNAVAILABLE"], "a removed selection is not replaced")
    c.add("b", "claude-code", "fresh")
    check(c.view_code() == ["CONFIGURATION_UNAVAILABLE"], "the recreated instance does not serve the old model")
    c.refused(lambda: c.choose("instance/b", "only-b"), "INVALID_CONFIGURATION", "model of the removed registration")
    c.chosen("instance/b", "fresh", "select the recreated instance")
    agreement(c, "recreated")


def profiles(binary):
    """A generated member has no registration owner and reads no stale store."""
    c = Case(binary)
    c.init("other")
    c.add("stale", "claude-code", "stale-model", profile="other")
    c.add("a", "claude-code", "shared")
    view = c.view()
    c.fence = {"profile": view["profile"], "revision": view["revision"]}
    c.chosen("instance/a", "shared", "custom selection before create")
    c.refused(lambda: c.change("createProfileConfiguration", name="other"), "CONFIGURATION_UNAVAILABLE",
              "a custom selection is not copied into a new member")
    c.chosen("anthropic", CLAUDE, "built-in selection before create")
    c.refused(lambda: c.change("updateAppearanceConfiguration", colorScheme="DARK"), "INVALID_CONFIGURATION",
              "unified appearance options are exact")
    body = c.change("updateAppearanceConfiguration", colorScheme="dark")
    mutated_view(c, "updateAppearanceConfiguration", body, "appearance")
    body = c.change("createProfileConfiguration", name="other")
    mutated_view(c, "createProfileConfiguration", body, "create")
    if c.fence["profile"] != "other":
        body = c.change("switchProfileConfiguration", name="other")
        mutated_view(c, "switchProfileConfiguration", body, "switch")
    view = c.view()
    check(view is not None and view["appearance"]["colorScheme"] == "dark", f"copied appearance: {view}")
    check(view is not None and view["profile"] == "other", f"reopened member: {view}")
    if view:
        check([g["vendor"] for g in view["assistant"]["modelCatalogs"]] == ["anthropic", "openai", "google"],
              "a generated member offers built-in descriptors only")
    c.refused(lambda: c.choose("instance/stale", "stale-model"), "INVALID_CONFIGURATION", "stale directory")
    body = c.serve_provider("list", f"{{ modelCatalog {{ {INSTANCES} }} }}", profile="other")
    check(codes(body) == ["PROVIDER_ERROR"], f"no registration owner: {body}")
    c.refused(lambda: c.change("removeProfileConfiguration", name="other"), "INVALID_CONFIGURATION",
              "the active member is not removed")
    body = c.change("switchProfileConfiguration", name="default")
    mutated_view(c, "switchProfileConfiguration", body, "switch back")
    view = c.view()
    check(view and "instance/a" in [g["vendor"] for g in view["assistant"]["modelCatalogs"]],
          "the default member keeps its registry")
    body = c.change("removeProfileConfiguration", name="other")
    removed = mutated_view(c, "removeProfileConfiguration", body, "remove")
    check("other" not in removed.get("profiles", ["other"]), f"the member is removed: {removed}")


def named_admin(binary):
    """The named administrative mount shows the stored appearance."""
    c = Case(binary)
    c.init("p")
    c.add("a", "claude-code", "shared", profile="p")
    body = c.serve(["workflow", "serve", "--configuration", "--profile-dir", str(c.root), "--profile", "p",
                    "--allow", "update-appearance", "--once"],
                   'mutation { updateAppearanceConfiguration(input: {expectedProfile: "p", expectedRevision: "1", '
                   'colorScheme: "DARK"}) { revision } }')[1]
    check("errors" not in body and "data" in body, f"older appearance mount: {body}")
    field = "updateAssistantConfiguration"
    body = c.serve(["workflow", "serve", "--configuration-admin", "p", "--root", str(c.root), "--once",
                    "--allow", field],
                   f'mutation {{ {field}(input: {{expectedRevision: 2, expectedProfile: "p", vendor: "instance/a", '
                   f'model: "shared"}}) {{ {VIEW} }} }}')[1]
    view = (body.get("data") or {}).get(field)
    check(view is not None and view["appearance"]["colorScheme"] == "dark", f"stored appearance: {body}")
    check(view is not None and view["assistant"]["model"] == "shared"
          and view["assistant"]["modelCatalogs"] == c.expected_catalogs("p"), f"named catalog: {body}")


def chosen_default(binary):
    """Another configured default, in a fresh profile and HOME."""
    other = "synthetic-codex-z"
    c = Case(binary, private_home("other-home", codex=other))
    view = agreement(c, "chosen default")
    catalogs = {group["vendor"]: group["models"] for group in view["assistant"]["modelCatalogs"]}
    check(catalogs == {"anthropic": [CLAUDE], "openai": [other], "google": [AGY]}, f"chosen catalog: {catalogs}")
    c.fence = {"profile": view["profile"], "revision": view["revision"]}
    c.refused(lambda: c.choose("openai", CODEX), "INVALID_CONFIGURATION", "another HOME's default")
    c.chosen("openai", other, "select the chosen default")
    view = c.view()
    check(view and (view["assistant"]["vendor"], view["assistant"]["model"]) == ("openai", other),
          "the chosen default survives a new process")


def broken_store(binary):
    c = Case(binary)
    c.add("a", "claude-code", "shared")
    database = c.root / "default" / "providers.db"
    broken = b"not a database " * 64
    database.write_bytes(broken)
    check(c.view_code() == ["CONFIGURATION_IO_FAILURE"], "a broken store is not an empty registry")
    c.fence = {"profile": "default", "revision": 1}
    c.refused(lambda: c.choose("anthropic", CLAUDE), "CONFIGURATION_IO_FAILURE", "mutation over a broken store")
    check(database.read_bytes() == broken, "the broken store is not repaired")


for binary in sys.argv[1:]:
    for scenario in (shapes, availability, profiles, named_admin, chosen_default, broken_store):
        scenario(binary)
        print(f"{scenario.__name__} finished for {binary}", flush=True)
check(not any(KEY_VALUE in text or KEY_NAME in text for text in OUTPUT), "no credential reference is ever shown")
check(not any(KEY_VALUE.encode() in p.read_bytes() for p in RUN.rglob("*") if p.is_file()),
      "no credential value is ever stored")
if FAILURES:
    print(f"{len(FAILURES)} of {CHECKED[0]} checks failed", *FAILURES, sep="\n  ")
    sys.exit(1)
print(f"graphql runtime catalog acceptance ok: {CHECKED[0]} checks, {Case.count} fixtures")
