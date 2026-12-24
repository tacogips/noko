#!/usr/bin/env python3
"""Acceptance for `noko workflow serve --configuration-admin`.

    .raven/raven builds run -- python -B tests/graphql_admin_configuration/check.py BINARY [BINARY ...]

Every case uses the real executable, a fresh synthetic profile inside
RAVEN_RUN_DIR and a real ephemeral loopback socket. Durable state is read back
by an independent decoder here and by ordinary `noko config` commands. No
network, provider, credential, user data or UI. Stdlib only.
"""
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import select
import socket
import subprocess
import sys
import tempfile
import threading

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
from noko_simulation import run_dir  # noqa: E402

if not os.environ.get("RAVEN_RUN_DIR"):
    sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
if len(sys.argv) < 2 or not all(os.path.isabs(a) for a in sys.argv[1:]):
    sys.exit("usage: check.py ABSOLUTE_PATH_TO_NOKO [...]")
RUN = Path(tempfile.mkdtemp(prefix="admin-config.", dir=run_dir(ROOT))).resolve()
(RUN / "no-home").mkdir(mode=0o700)
# No model name is built in: these are the user's own defaults for the scenarios.
(RUN / "no-home" / ".noko").mkdir(mode=0o700)
(RUN / "no-home" / ".noko" / "nokoapp").mkdir(mode=0o700)
(RUN / "no-home" / ".noko" / "nokoapp" / "models.conf").write_text(
    "format=noko-models-1\nrevision=1\nroute=claude-code\nuser=claude-sonnet-5-6\n"
    "route=codex\nuser=gpt-6.3-astra\nroute=antigravity\nuser=gemini-4-neon\n")
(RUN / "no-home" / ".noko" / "nokoapp" / "models.conf").chmod(0o600)
ENV = {"PATH": "/usr/bin:/bin", "HOME": str(RUN / "no-home"), "XDG_CONFIG_HOME": str(RUN / "no-home"),
       "TMPDIR": str(RUN), "TMP": str(RUN), "TEMP": str(RUN)}
SENTINEL = "private-variable-sentinel-94a"
FAILURES = []
CHECKED = [0]
OUTPUT = []


def check(cond, what):
    CHECKED[0] += 1
    if not cond:
        FAILURES.append(what)
        print(f"FAIL {what}", flush=True)
    return cond


def netstrings(text):
    data, pos, out = text.encode(), 0, []
    while pos < len(data):
        colon = data.index(b":", pos)
        end = colon + 1 + int(data[pos:colon])
        out.append(data[colon + 1:end].decode())
        pos = end
    return out


def record(text):
    """Independent decoder of the extension record."""
    it = iter(netstrings(text))
    assert next(it) == "1"
    r = {k: next(it) for k in ("assistance", "vendor", "model", "port", "enabled", "storage")}
    r["directories"] = [next(it) for _ in range(int(next(it)))]
    r["instances"] = []
    for _ in range(int(next(it))):
        inst = {k: next(it) for k in ("identity", "workflow", "source", "workdir", "variables")}
        inst["events"] = [{k: next(it) for k in ("binding", "sourceId", "kind", "schedule", "sourceEnabled",
                                                 "bindingEnabled", "mapped", "mirror")}
                          for _ in range(int(next(it)))]
        r["instances"].append(inst)
    return r


class Case:
    count = 0

    def __init__(self, binary):
        Case.count += 1
        self.binary = binary
        self.dir = Path(tempfile.mkdtemp(prefix=f"case{Case.count}.", dir=RUN))
        self.root = self.mkdir("profiles")
        check(self.cli("config", "init")[0] == 0, "profile init")
        self.settings = self.root / "p" / "settings"
        self.default_storage = self.root / "p" / ".workflow-storage"

    def mkdir(self, rel, base=None):
        path = (base or self.dir) / rel
        path.mkdir(mode=0o700)
        path.chmod(0o700)
        return path

    def cli(self, group, *args):
        tail = ["--profile-dir", str(self.root), "--profile", "p", "--output", "json"]
        p = subprocess.run([self.binary, group, *args, *tail], capture_output=True, env=ENV, cwd=RUN, timeout=60)
        out = p.stdout.decode()
        OUTPUT.append(out + p.stderr.decode())
        return p.returncode, json.loads(out) if out.startswith("{") else {}

    def disk(self):
        lines = dict(line.split("=", 1) for line in self.settings.read_text().splitlines())
        rec = record(lines["admin"]) if "admin" in lines else None
        return int(lines["revision"]), lines, rec

    def image(self):
        return self.settings.read_bytes(), self.settings.stat().st_ino

    def args(self, field, grants):
        return ["workflow", "serve", "--configuration-admin", "p", "--root", str(self.root), "--once",
                "--allow", field, *map(str, grants)]


class Host:
    def __init__(self, case, field, grants):
        self.token = hashlib.sha256(os.urandom(32)).hexdigest()
        self.proc = subprocess.Popen([case.binary, *case.args(field, grants)], stdin=subprocess.PIPE,
                                     stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=ENV, cwd=RUN)
        self.proc.stdin.write(self.token.encode() + b"\n")
        self.proc.stdin.close()
        ready = select.select([self.proc.stdout], [], [], 20)[0]
        self.line = self.proc.stdout.readline().decode() if ready else ""
        m = re.fullmatch(r"http://127\.0\.0\.1:([0-9]{1,5})/graphql\n", self.line)
        self.port = int(m.group(1)) if m else None

    def send(self, body, token=None, host=None):
        """One request. Returns (status, body text). Always reaps the process."""
        reply = b""
        if check(self.port is not None, f"no announced URL: {self.line!r}"):
            raw = body.encode()
            head = ["POST /graphql HTTP/1.1", f"Host: {host or '127.0.0.1:%d' % self.port}",
                    "Content-Type: application/json", f"Content-Length: {len(raw)}",
                    f"Authorization: Bearer {token or self.token}"]
            with socket.create_connection(("127.0.0.1", self.port), timeout=60) as s:
                try:
                    s.sendall("\r\n".join(head).encode() + b"\r\n\r\n" + raw)
                    while chunk := s.recv(65536):
                        reply += chunk
                except OSError:
                    pass
        try:
            out, err = self.proc.stdout.read(), self.proc.stderr.read()
            self.proc.wait(timeout=70)
        except subprocess.TimeoutExpired:
            self.proc.kill()
            self.proc.wait()
            out, err = b"", b""
            check(False, "the one-shot host never exited")
        self.proc.stdout.close()
        self.proc.stderr.close()
        head, _, payload = reply.partition(b"\r\n\r\n")
        m = re.match(rb"HTTP/1\.[01] (\d{3}) ", head)
        text = payload.decode("utf-8", "replace")
        OUTPUT.append(text + out.decode() + err.decode())
        check(self.token not in OUTPUT[-1], "the bearer is never echoed")
        return (int(m.group(1)) if m else None), text


def request(query, variables=None):
    body = {"query": query}
    if variables is not None:
        body["variables"] = variables
    return json.dumps(body)


def call(case, field, grants, query, variables=None):
    status, text = Host(case, field, grants).send(request(query, variables))
    try:
        return status, json.loads(text)
    except ValueError:
        return status, {}


ASSIST = "updateAssistantConfiguration"
HTTP = "updateHTTPServerConfiguration"
ADD = "addWorkflowDirectoryConfiguration"
STORE = "updateWorkflowStorageConfiguration"
INSTANCE = "updateWorkflowInstanceConfiguration"
EVENT = "registerEventSourceConfiguration"
TYPES = {ASSIST: "UpdateAssistantConfigurationInput", HTTP: "UpdateHTTPServerConfigurationInput",
         ADD: "WorkflowDirectoryConfigurationInput", STORE: "UpdateWorkflowStorageConfigurationInput",
         INSTANCE: "WorkflowInstanceConfigurationInput", EVENT: "EventSourceConfigurationInput"}
BINDING = ["--instance", "opaque", "--workflow", "flow", "--source-identity", "source"]


def mutate(case, field, grants, values, selection="profile revision"):
    query = f"mutation M($in: {TYPES[field]}!) {{ {field}(input: $in) {{ {selection} }} }}"
    return call(case, field, grants, query, {"in": values})


def fenced(case, **extra):
    return {"expectedRevision": case.disk()[0], "expectedProfile": "p", **extra}


def refused(case, code, field, grants, values, label):
    before = case.image()
    _, body = mutate(case, field, grants, values)
    codes = [e.get("extensions", {}).get("code") for e in body.get("errors", [])]
    check(codes == [code], f"{label}: expected {code}, got {body}")
    check(case.image() == before, f"{label}: bytes and inode are unchanged")


def event_values(case, schedule="* * * * *", binding="binding", **extra):
    return fenced(case, identity="opaque", source={"id": "event", "kind": "cron", "schedule": schedule},
                  binding={"id": binding, "sourceId": "event", "workflowName": "flow", "enabled": True,
                           "inputMapping": {"mode": "event-input", "mirrorToHumanInput": True}}, **extra)


def lifecycle(binary):
    """Adapted from the historical server configuration integration tests."""
    c = Case(binary)
    c.settings.write_text("format=1\nrevision=7\nrun_store=legacy runs\n")
    extra = c.mkdir("extra")
    a, z = c.mkdir("a", extra), c.mkdir("z", extra)

    for path, revision in ((z, 8), (a, 9), (a, 10)):
        status, body = mutate(c, ADD, ["--directory", path], fenced(c, path=str(path)))
        check(status == 200 and body == {"data": {ADD: {"profile": "p", "revision": revision}}}, f"add: {body}")
    check(c.disk()[2]["directories"] == [str(a), str(z)], "sorted unique directories")

    # Literal document with an alias and a fragment.
    query = ('mutation { done: %s(input: {expectedRevision: 10, expectedProfile: "p", assistance: "helper", '
             'vendor: "openai", model: "gpt-6.3-astra"}) { ...F } } fragment F on Configuration '
             '{ revision assistant { a: assistance vendor model modelCatalogs { vendor models } } '
             'appearance { colorScheme options } profiles workflowDirectories }' % ASSIST)
    _, body = call(c, ASSIST, [], query)
    view = body.get("data", {}).get("done", {})
    check(view.get("revision") == 11 and view.get("profiles") == ["p"], f"assistant view: {body}")
    check(view.get("assistant", {}).get("a") == "helper" and view["assistant"]["model"] == "gpt-6.3-astra", "assistant")
    check({"vendor": "anthropic", "models": ["claude-sonnet-5-6"]} in view.get("assistant", {}).get("modelCatalogs", []),
          "catalog retains Sonnet")
    check(view.get("workflowDirectories") == [str(a), str(z)], "projected directories")
    check(c.disk()[2]["assistance"] == "helper", "assistance on disk")

    select_http = "revision server { isEnabled configuredPort boundPort restartRequired state }"
    _, body = mutate(c, HTTP, [], {"expectedRevision": 11, "configuredPort": 65535, "isEnabled": True}, select_http)
    check(body.get("data", {}).get(HTTP) == {"revision": 12, "server": {
        "isEnabled": True, "configuredPort": 65535, "boundPort": None, "restartRequired": True, "state": "stopped"}},
          f"http: {body}")
    _, body = mutate(c, HTTP, [], {"expectedRevision": 12, "isEnabled": False, "configuredPort": None}, select_http)
    check(body.get("data", {}).get(HTTP, {}).get("server", {}).get("configuredPort") == 65535, "null keeps the port")
    rec = c.disk()[2]
    check(rec["port"] == "65535" and rec["enabled"] == "0" and rec["assistance"] == "helper", "explicit false is stored")

    # Ordinary writers keep the record and remain able to read the file.
    code, _ = c.cli("config", "set", "artifact_root", "art", "--expected-revision", "13")
    check(code == 0 and c.disk()[0] == 14 and c.disk()[2] == rec, "config set preserves the record")

    # Storage: a blocking packages file, then retry, then reset.
    storage = c.mkdir("storage")
    custom = c.mkdir("custom", storage)
    c.mkdir("workflows", custom)
    blocked = custom / "packages"
    blocked.write_text("keep me")
    refused(c, "INVALID_CONFIGURATION", STORE, ["--storage", custom], fenced(c, directory=str(custom)), "blocked tree")
    check(blocked.read_text() == "keep me", "blocking file preserved")
    blocked.unlink()
    refused(c, "CONFIGURATION_UNAVAILABLE", STORE, ["--storage", custom], fenced(c, directory=str(custom)), "missing tree")
    check(not blocked.exists(), "nothing is provisioned")
    c.mkdir("packages", custom)
    (custom / "workflows" / "marker").write_text("preserve")
    select_store = "revision workflowStorage { directory defaultDirectory isDefault cliWorkflowHome }"
    _, body = mutate(c, STORE, ["--storage", custom], fenced(c, directory=str(custom)), select_store)
    check(body.get("data", {}).get(STORE, {}).get("workflowStorage") == {
        "directory": str(custom), "defaultDirectory": str(c.default_storage), "isDefault": False,
        "cliWorkflowHome": str(c.root / "p" / ".workflow-home")}, f"storage: {body}")
    check(c.disk()[2]["storage"] == str(custom), "storage on disk")
    reset = ["--storage", c.default_storage]
    refused(c, "CONFIGURATION_UNAVAILABLE", STORE, reset, fenced(c), "default tree is not provisioned")
    c.mkdir(".workflow-storage", c.root / "p")
    c.mkdir("workflows", c.default_storage)
    c.mkdir("packages", c.default_storage)
    for spelled in ({"directory": "  "}, {}, {"directory": None}):
        _, body = mutate(c, STORE, reset, fenced(c, **spelled), select_store)
        check(body.get("data", {}).get(STORE, {}).get("workflowStorage", {}).get("isDefault") is True, f"reset {spelled}: {body}")
    check(c.disk()[2]["storage"] == "" and (custom / "workflows" / "marker").read_text() == "preserve",
          "reset preserves prior data")

    work = BINDING + ["--workdir", a]
    values = fenced(c, identity="opaque", workingDirectory=str(a), workflowVariables={"number": 3, "note": SENTINEL})
    _, body = mutate(c, INSTANCE, work, values)
    check(body.get("data", {}).get(INSTANCE, {}).get("profile") == "p", f"instance: {body}")
    inst = c.disk()[2]["instances"][0]
    check(inst["workdir"] == str(a) and json.loads(inst["variables"]) == {"number": 3, "note": SENTINEL}, "variables on disk")

    _, body = mutate(c, EVENT, BINDING, event_values(c))
    check("data" in body and "errors" not in body, f"event: {body}")
    _, body = mutate(c, EVENT, BINDING, event_values(c, schedule="0 * * * *", binding="second"))
    events = c.disk()[2]["instances"][0]["events"]
    check([e["binding"] for e in events] == ["binding", "second"], "two bindings")
    check({e["schedule"] for e in events} == {"0 * * * *"}, "the shared source is refreshed")
    check(events[0]["mapped"] == "1" and events[0]["mirror"] == "1" and events[0]["bindingEnabled"] == "1", "mapping")
    check(json.loads(c.disk()[2]["instances"][0]["variables"])["number"] == 3, "events preserve variables")

    _, body = mutate(c, INSTANCE, BINDING, fenced(c, identity="opaque", workingDirectory=" ", workflowVariables={}))
    inst = c.disk()[2]["instances"][0]
    check(inst["workdir"] == "" and inst["variables"] == "" and len(inst["events"]) == 2, f"clearing: {body}")

    final_revision, lines, _ = c.disk()
    check(lines["run_store"] == "legacy runs" and lines["artifact_root"] == "art", "unrelated settings")
    code, show = c.cli("config", "show")
    check(code == 0 and show["data"]["revision"] == str(final_revision), "ordinary reader")
    check("admin" not in json.dumps(show), "ordinary reader does not expose the record")
    check(c.cli("environment", "reload")[0] == 0, "reload")


def refusals(binary):
    c = Case(binary)
    extra, other = c.mkdir("extra"), c.mkdir("other")
    (c.dir / "link").symlink_to(other)
    base = {"identity": "opaque"}
    refused(c, "CONFIGURATION_CONFLICT", ASSIST, [], {"expectedRevision": 2, "expectedProfile": "p", "assistance": "x"}, "future revision")
    refused(c, "CONFIGURATION_CONFLICT", ASSIST, [], {"expectedRevision": 0, "expectedProfile": "p", "assistance": "x"}, "zero revision")
    refused(c, "CONFIGURATION_CONFLICT", ASSIST, [], {"expectedRevision": 1, "expectedProfile": "q", "assistance": "x"}, "profile")
    for label, values in (("empty patch", {}), ("blank", {"assistance": " "}), ("control", {"assistance": "a\nb"}),
                          ("model mismatch", {"vendor": "openai"}), ("null only", {"model": None})):
        refused(c, "INVALID_CONFIGURATION", ASSIST, [], fenced(c, **values), label)
    for port in (0, -1, 65536):
        refused(c, "INVALID_CONFIGURATION", HTTP, [], {"expectedRevision": 1, "configuredPort": port}, f"port {port}")
    refused(c, "COERCION", HTTP, [], {"expectedRevision": 1, "expectedProfile": "p", "isEnabled": True}, "HTTP has no profile")
    refused(c, "COERCION", HTTP, [], {"expectedRevision": 1, "isEnabled": "yes"}, "string boolean")
    refused(c, "FORBIDDEN", ADD, ["--directory", extra], fenced(c, path=str(other)), "ungranted directory")
    for path in ("relative", f"{extra}/../other", str(c.dir / "link"), str(c.root), str(c.root / "p"), str(c.dir / "absent")):
        code = "CONFIGURATION_UNAVAILABLE" if path.endswith("absent") else "INVALID_CONFIGURATION"
        if path == "relative" or ".." in path:
            continue  # not an admissible grant operand, covered by the argv cases
        refused(c, code, ADD, ["--directory", path], fenced(c, path=path), f"directory {path}")
    refused(c, "FORBIDDEN", STORE, ["--storage", extra], fenced(c, directory=str(other)), "ungranted storage")
    refused(c, "FORBIDDEN", INSTANCE, BINDING, fenced(c, identity="unknown", workflowVariables={}), "unknown instance")
    refused(c, "FORBIDDEN", INSTANCE, BINDING, fenced(c, **base, workingDirectory=str(extra)), "workdir without grant")
    for name, value in (("environmentFilePath", ""), ("environmentVariableUpdates", {}), ("environmentVariablesToClear", []),
                        ("environmentResolution", {}), ("clearEnvironmentResolution", False)):
        refused(c, "CONFIGURATION_UNAVAILABLE", INSTANCE, BINDING, fenced(c, **base, **{name: value}), name)
    refused(c, "INVALID_CONFIGURATION", INSTANCE, BINDING, fenced(c, **base, workflowVariables=[1]), "variables list")

    def event(label, code, edit):
        values = event_values(c)
        edit(values)
        refused(c, code, EVENT, BINDING, values, label)

    event("wrong sourceId", "INVALID_CONFIGURATION", lambda v: v["binding"].update(sourceId="wrong"))
    event("wrong workflow", "INVALID_CONFIGURATION", lambda v: v["binding"].update(workflowName="other"))
    event("string enabled", "INVALID_CONFIGURATION", lambda v: v["binding"].update(enabled="yes"))
    event("string mirror", "INVALID_CONFIGURATION", lambda v: v["binding"]["inputMapping"].update(mirrorToHumanInput="yes"))
    event("template", "CONFIGURATION_UNAVAILABLE", lambda v: v["binding"]["inputMapping"].update(mode="template"))
    event("matrix", "CONFIGURATION_UNAVAILABLE", lambda v: v["source"].update(kind="matrix"))
    event("secret reference", "CONFIGURATION_UNAVAILABLE", lambda v: v["source"].update(secretEnv="X"))
    event("destinations", "CONFIGURATION_UNAVAILABLE", lambda v: v["binding"].update(outputDestinations=[]))
    event("blank schedule", "INVALID_CONFIGURATION", lambda v: v["source"].update(schedule=" "))

    # A saved tuple is never rebound.
    _, body = mutate(c, EVENT, BINDING, event_values(c))
    check("data" in body and "errors" not in body, f"event for rebinding: {body}")
    rebound = ["--instance", "opaque", "--workflow", "flow", "--source-identity", "changed"]
    refused(c, "CONFIGURATION_UNAVAILABLE", EVENT, rebound, event_values(c), "changed inventory")

    # Document shape: nothing but one effective granted root publishes.
    ok = 'input: {expectedRevision: %d, isEnabled: true}' % c.disk()[0]
    for label, query in (
            ("two aliases", f"mutation {{ a: {HTTP}({ok}) {{ revision }} b: {HTTP}({ok}) {{ revision }} }}"),
            ("skipped", f"mutation {{ {HTTP}({ok}) @skip(if: true) {{ revision }} }}"),
            ("other root", f"mutation {{ {ASSIST}({ok}) {{ revision }} }}"),
            ("query", "query { configuration { revision } }"),
            ("bad selection", f"mutation {{ {HTTP}({ok}) {{ secret }} }}"),
            ("unknown key", f'mutation {{ {HTTP}(input: {{expectedRevision: 1, isEnabled: true, path: "/x"}}) {{ revision }} }}'),
            ("duplicate key", f"mutation {{ {HTTP}(input: {{expectedRevision: 1, isEnabled: true, isEnabled: false}}) {{ revision }} }}")):
        before = c.image()
        _, body = call(c, HTTP, [], query)
        check("errors" in body, f"{label}: {body}")
        check(c.image() == before, f"{label}: unchanged")

    good = request(f"mutation {{ {HTTP}({ok}) {{ revision }} }}")
    for label, kwargs in (("bad bearer", {"token": "0" * 64}), ("bad host", {"host": "localhost:1"})):
        before = c.image()
        status, _ = Host(c, HTTP, []).send(good, **kwargs)
        check(status == 401 and c.image() == before, f"{label}: status {status}")
    before = c.image()
    Host(c, HTTP, []).send(json.dumps([json.loads(good)]))
    check(c.image() == before, "a batch publishes nothing")

    # Stale after another ordinary writer, while the host is already listening.
    host = Host(c, HTTP, [])
    revision = c.disk()[0]
    check(c.cli("config", "set", "run_store", "raced", "--expected-revision", str(revision))[0] == 0, "competing set")
    before = c.image()
    _, text = host.send(good)
    check("CONFIGURATION_CONFLICT" in text and c.image() == before, f"competing writer: {text}")

    # Unsafe or corrupt state is never repaired or overwritten.
    saved = c.settings.read_bytes()
    for label, code in (("corrupt", "CONFIGURATION_IO_FAILURE"), ("mode", "CONFIGURATION_IO_FAILURE")):
        if label == "corrupt":
            c.settings.write_bytes(saved + b"admin=1:2\n" if b"admin=" not in saved else saved + b"junk\n")
        else:
            c.settings.write_bytes(saved)
            c.settings.chmod(0o644)
        bad = c.image()
        _, body = mutate(c, HTTP, [], {"expectedRevision": 1, "isEnabled": True})
        check(code in json.dumps(body) and c.image() == bad, f"{label}: {body}")
    c.settings.chmod(0o600)
    check(c.cli("config", "show")[0] == 0, "restored")
    check(not list((c.root / "p").glob(".settings.*")), "no staging file remains")


def overflow_and_capacity(binary):
    c = Case(binary)
    extra = c.mkdir("extra")
    added = 0
    for i in range(40):
        path = c.mkdir(f"{i:02d}" + "d" * 110, extra)
        before = c.image()
        _, body = mutate(c, ADD, ["--directory", path], fenced(c, path=str(path)))
        if "errors" in body:
            check("CONFIGURATION_UNAVAILABLE" in json.dumps(body) and c.image() == before, f"record capacity: {body}")
            break
        added += 1
    check(8 <= added < 40, f"the bounded record filled after {added} directories")
    check(c.cli("config", "show")[0] == 0, "a full record still loads")
    # Response overflow happens before publication.
    aliases = " ".join(f"w{i}: workflowDirectories" for i in range(30))
    before = c.image()
    query = f"mutation {{ {HTTP}(input: {{expectedRevision: {c.disk()[0]}, isEnabled: true}}) {{ {aliases} }} }}"
    _, body = call(c, HTTP, [], query)
    check("errors" in body and c.image() == before, "response overflow publishes nothing")


def races(binary):
    c = Case(binary)
    for round_ in range(6):
        revision = c.disk()[0]
        host = Host(c, HTTP, [])
        result = {}
        writer = threading.Thread(target=lambda: result.update(code=c.cli(
            "config", "set", "run_store", f"r{round_}", "--expected-revision", str(revision))[0]))
        writer.start()
        _, text = host.send(request(
            f"mutation {{ {HTTP}(input: {{expectedRevision: {revision}, configuredPort: {1000 + round_}}}) {{ revision }} }}"))
        writer.join()
        won = '"data":{"' in text
        final, lines, rec = c.disk()
        check(final == revision + 1, f"race {round_}: exactly one increment ({final})")
        check(won != (result.get("code") == 0), f"race {round_}: exactly one winner")
        if won:
            check(rec["port"] == str(1000 + round_), "winner is durable")
        else:
            check(lines["run_store"] == f"r{round_}", "ordinary winner is durable")


def literals(binary):
    """Every other row with a literal document, an alias and a fragment."""
    c = Case(binary)
    extra = c.mkdir("extra")
    custom = c.mkdir("custom", extra)
    c.mkdir("workflows", custom)
    c.mkdir("packages", custom)

    def literal(field, grants, fields, selection="profile revision"):
        revision = c.disk()[0]
        profile = "" if field == HTTP else 'expectedProfile: "p", '
        result = "Configuration" if field in (HTTP, STORE) else "ConfigurationRevision"
        query = (f"mutation {{ done: {field}(input: {{expectedRevision: {revision}, {profile}{fields}}}) "
                 f"{{ ...F }} }} fragment F on {result} {{ {selection} }}")
        status, body = call(c, field, grants, query)
        check(status == 200 and "errors" not in body and body.get("data", {}).get("done", {}).get("revision") == revision + 1,
              f"literal {field}: {body}")
        check(c.disk()[0] == revision + 1, f"literal {field}: revision on disk")

    literal(HTTP, [], "configuredPort: 4321, isEnabled: true", "revision")
    check((c.disk()[2]["port"], c.disk()[2]["enabled"]) == ("4321", "1"), "literal http on disk")
    literal(ADD, ["--directory", extra], f"path: {json.dumps(str(extra))}")
    check(c.disk()[2]["directories"] == [str(extra)], "literal directory on disk")
    literal(STORE, ["--storage", custom], f"directory: {json.dumps(str(custom))}", "revision")
    check(c.disk()[2]["storage"] == str(custom), "literal storage on disk")
    literal(INSTANCE, BINDING, 'identity: "opaque", workflowVariables: {number: 7, nested: {flag: false}}')
    check(json.loads(c.disk()[2]["instances"][0]["variables"]) == {"number": 7, "nested": {"flag": False}},
          "literal variables on disk")
    literal(EVENT, BINDING, 'identity: "opaque", source: {id: "event", kind: "cron", schedule: "5 * * * *", enabled: false}, '
            'binding: {id: "binding", sourceId: "event", workflowName: "flow"}')
    event = c.disk()[2]["instances"][0]["events"][0]
    check((event["schedule"], event["sourceEnabled"], event["bindingEnabled"], event["mapped"]) == ("5 * * * *", "0", "", ""),
          f"literal event on disk: {event}")


def bearers_and_lock(binary):
    """Retired and swapped launch bearers, then a profile lock held elsewhere."""
    c = Case(binary)

    def update():
        return request(f"mutation {{ {HTTP}(input: {{expectedRevision: {c.disk()[0]}, isEnabled: true}}) {{ revision }} }}")

    retired = Host(c, HTTP, [])
    status, text = retired.send(update())
    check(status == 200 and '"data":{"' in text, f"first launch publishes: {status} {text}")
    other = Host(c, ASSIST, [])
    for label, token in (("retired bearer", retired.token), ("swapped bearer", other.token)):
        before = c.image()
        status, _ = Host(c, HTTP, []).send(update(), token=token)
        check(status == 401 and c.image() == before, f"{label}: status {status}")
    before = c.image()
    other.send(update())
    check(c.image() == before, "another field's grant publishes nothing")

    fd = os.open(c.root / "p", os.O_RDONLY)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        before = c.image()
        _, text = Host(c, HTTP, []).send(update())
        check("CONFIGURATION_IO_FAILURE" in text and c.image() == before, f"held lock: {text}")
    finally:
        os.close(fd)
    _, text = Host(c, HTTP, []).send(update())
    check('"data":{"' in text and c.image() != before, f"released lock: {text}")


def arguments(binary):
    c = Case(binary)
    good = c.args(HTTP, [])
    cases = [
        good[:-1], good + ["extra"], good + ["--once"],
        ["workflow", "serve", "--control", "1", "--configuration-admin", "p"],
        ["workflow", "serve", "--runtime", *good[2:]],
        c.args("configuration", []), c.args(ASSIST, ["--directory", "/x"]), c.args(ADD, []),
        c.args(ADD, ["--directory", "relative"]), c.args(ADD, ["--directory", "/a/../b"]),
        c.args(STORE, ["--storage", "--once"]), c.args(INSTANCE, BINDING[:4]),
        c.args(EVENT, BINDING + ["--workdir", "/x"]),
    ]
    for argv in cases:
        # stdin stays open and unwritten, so reading it would time out.
        proc = subprocess.Popen([binary, *argv], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                stderr=subprocess.PIPE, env=ENV, cwd=RUN)
        try:
            code = proc.wait(timeout=10)
        except subprocess.TimeoutExpired:
            proc.kill()
            code = None
        out, err = proc.communicate()
        check(code == 2 and out == b"", f"misuse {argv[2:]}: exit {code} {err!r}")
    p = subprocess.run([binary, "workflow", "serve", "--configuration-admin", "--help"], capture_output=True, env=ENV, cwd=RUN, timeout=20)
    check(p.returncode == 0 and b"registerEventSourceConfiguration" in p.stdout, "help")


for binary in sys.argv[1:]:
    for scenario in (lifecycle, literals, refusals, bearers_and_lock, overflow_and_capacity, races,
                     arguments):
        scenario(binary)
        print(f"{scenario.__name__} finished for {binary}", flush=True)
check(not any(SENTINEL in text for text in OUTPUT), "private variables never appear in any output")
if FAILURES:
    print(f"{len(FAILURES)} of {CHECKED[0]} checks failed", *FAILURES, sep="\n  ")
    sys.exit(1)
print(f"graphql admin configuration acceptance ok: {CHECKED[0]} checks, {Case.count} fixtures")
